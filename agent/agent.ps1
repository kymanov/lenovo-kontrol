# LENOVO-KONTROL-AGENT
# Lenovo Kontrol ajanı. İki modda çalışır:
#   -Mode Service : SYSTEM olarak, bilgisayar açılınca başlar. Sistem/batarya/işlem bilgisi toplar,
#                   TeamViewer ve UltraViewer servislerini ayakta tutar, sunucuya rapor gönderir,
#                   sunucudan gelen komutları uygular.
#   -Mode Tracker : Oturum açan kullanıcı adına gizli çalışır. Ön plandaki programı ve boşta kalma
#                   süresini ölçer, açık pencereleri listeler, UltraViewer/TeamViewer arayüzünü açık tutar,
#                   kullanıcı oturumunda yapılması gereken komutları (mesaj, kilitle, program aç) uygular.
param(
    [ValidateSet('Service', 'Tracker')]
    [string]$Mode = 'Service'
)

$ErrorActionPreference = 'Continue'
$AgentVersion = '1.0.0'
$Root = Join-Path $env:ProgramData 'LenovoControl'
$UsageDir = Join-Path $Root 'usage'
$UCmdDir = Join-Path $Root 'ucmd'
$StateDir = Join-Path $Root 'state'      # kullanıcıların yazabildiği tek yerler: usage, ucmd, state
$LogPath = if ($Mode -eq 'Tracker') { Join-Path $StateDir ("log-tracker-{0}.txt" -f ($env:USERNAME -replace '[^\w\-]', '_')) } else { Join-Path $Root 'log-service.txt' }
$SelfPath = $PSCommandPath
$SelfHash = (Get-FileHash -LiteralPath $SelfPath -Algorithm SHA256).Hash

# ------------------------------------------------------------------ ortak yardımcılar

function Write-Log([string]$msg) {
    try {
        if ((Test-Path $LogPath) -and (Get-Item $LogPath).Length -gt 1MB) {
            Move-Item $LogPath "$LogPath.old" -Force
        }
        Add-Content -LiteralPath $LogPath -Value ("{0:yyyy-MM-dd HH:mm:ss} {1}" -f (Get-Date), $msg) -Encoding UTF8
    } catch {}
}

function Get-Epoch { [double]([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()) / 1000 }

function Read-Config {
    $cfg = @{ server = ''; token = ''; interval = 30; idle_limit = 120; keep_alive = $true }
    $p = Join-Path $Root 'config.json'
    try {
        if (Test-Path $p) {
            $j = Get-Content -LiteralPath $p -Raw -Encoding UTF8 -ErrorAction Stop | ConvertFrom-Json
            foreach ($prop in $j.PSObject.Properties) { $cfg[$prop.Name] = $prop.Value }
        }
    } catch { }   # kullanıcı modunda config okunamayabilir (bilerek kısıtlı), varsayılanlar yeter
    $cfg.server = ([string]$cfg.server).TrimEnd('/')
    return $cfg
}

function Write-JsonAtomic([string]$path, $obj) {
    $tmp = "$path.tmp"
    $json = $obj | ConvertTo-Json -Depth 10 -Compress
    [IO.File]::WriteAllText($tmp, $json, (New-Object Text.UTF8Encoding($false)))
    Move-Item -LiteralPath $tmp -Destination $path -Force
}

function Read-JsonFile([string]$path) {
    $txt = [IO.File]::ReadAllText($path, [Text.Encoding]::UTF8)
    return $txt | ConvertFrom-Json
}

function Test-SelfChanged {
    try { return ((Get-FileHash -LiteralPath $SelfPath -Algorithm SHA256).Hash -ne $SelfHash) } catch { return $false }
}

function Find-Exe([string[]]$candidates) {
    foreach ($c in $candidates) { if ($c -and (Test-Path -LiteralPath $c)) { return $c } }
    return $null
}

$PF = $env:ProgramFiles
$PF86 = ${env:ProgramFiles(x86)}
$TvExeCandidates = @("$PF\TeamViewer\TeamViewer.exe", "$PF86\TeamViewer\TeamViewer.exe")
$UvExeCandidates = @("$PF86\UltraViewer\UltraViewer_Desktop.exe", "$PF\UltraViewer\UltraViewer_Desktop.exe")

# ================================================================== TRACKER (kullanıcı oturumu)

function Start-Tracker {
    $cfg = Read-Config
    $idleLimit = [int]$cfg.idle_limit
    if ($idleLimit -lt 30) { $idleLimit = 120 }

    Add-Type -Language CSharp -TypeDefinition @'
using System;
using System.Text;
using System.Runtime.InteropServices;
public static class LkWin {
    [StructLayout(LayoutKind.Sequential)]
    struct LASTINPUTINFO { public uint cbSize; public uint dwTime; }
    [DllImport("user32.dll")] static extern bool GetLastInputInfo(ref LASTINPUTINFO plii);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hWnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int GetWindowText(IntPtr hWnd, StringBuilder s, int n);
    public static double IdleSeconds() {
        LASTINPUTINFO l = new LASTINPUTINFO();
        l.cbSize = (uint)Marshal.SizeOf(l);
        if (!GetLastInputInfo(ref l)) return 0;
        uint now = (uint)Environment.TickCount;
        return (now - l.dwTime) / 1000.0;
    }
    public static uint ForegroundPid() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return 0;
        uint pid; GetWindowThreadProcessId(h, out pid); return pid;
    }
    public static string ForegroundTitle() {
        IntPtr h = GetForegroundWindow();
        if (h == IntPtr.Zero) return "";
        StringBuilder sb = new StringBuilder(512);
        GetWindowText(h, sb, 512); return sb.ToString();
    }
}
'@

    $friendly = @{}
    function Get-AppName($proc) {
        $n = $proc.ProcessName
        if ($friendly.ContainsKey($n)) { return $friendly[$n] }
        $name = $n
        try {
            $d = $proc.MainModule.FileVersionInfo.FileDescription
            if ($d -and $d.Trim().Length -gt 1) { $name = $d.Trim() }
        } catch {}
        $friendly[$n] = $name
        return $name
    }

    $user = "$env:USERDOMAIN\$env:USERNAME"
    $statePath = Join-Path $StateDir ("tracker_state_{0}.json" -f ($env:USERNAME -replace '[^\w\-]', '_'))
    $days = @{}
    $lastTick = Get-Date
    $lastFlush = Get-Date
    $lastWindows = [datetime]::MinValue
    $lastKeepAlive = [datetime]::MinValue
    $windows = @()
    $firstRun = $true
    Write-Log "Tracker başladı ($user)"

    while ($true) {
        try {
            $now = Get-Date
            $dt = ($now - $lastTick).TotalSeconds
            $lastTick = $now
            if ($dt -gt 15) { $dt = 0 }   # uyku/hazırda bekleme sonrası boşluğu sayma
            $day = $now.ToString('yyyy-MM-dd')
            if (-not $days.ContainsKey($day)) { $days[$day] = @{ apps = @{}; active = 0.0; idle = 0.0; first = $null; last = $null } }
            $d = $days[$day]

            $idle = [LkWin]::IdleSeconds()
            $fpid = [LkWin]::ForegroundPid()
            $title = [LkWin]::ForegroundTitle()
            $app = ''
            if ($fpid -gt 0) {
                $p = Get-Process -Id $fpid -ErrorAction SilentlyContinue
                if ($p) {
                    if ($p.ProcessName -eq 'ApplicationFrameHost' -and $title) { $app = $title }
                    elseif ($p.ProcessName -in @('LockApp', 'LogonUI')) { $app = '' }
                    else { $app = Get-AppName $p }
                }
            }

            $ep = Get-Epoch
            if ($dt -gt 0) {
                if ($idle -ge $idleLimit -or -not $app) {
                    $d.idle += $dt
                } else {
                    $d.active += $dt
                    if (-not $d.apps.ContainsKey($app)) { $d.apps[$app] = 0.0 }
                    $d.apps[$app] += $dt
                    if (-not $d.first) { $d.first = $ep }
                    $d.last = $ep
                }
            }

            # Açık pencereler (15 sn'de bir)
            if (($now - $lastWindows).TotalSeconds -ge 15) {
                $lastWindows = $now
                $windows = @(Get-Process -ErrorAction SilentlyContinue |
                    Where-Object { $_.MainWindowHandle -ne 0 -and $_.MainWindowTitle } |
                    ForEach-Object { @{ pid = $_.Id; name = $_.ProcessName; app = (Get-AppName $_); title = $_.MainWindowTitle } })
            }

            Write-JsonAtomic $statePath @{
                ts = $ep; user = $user; idle_s = [math]::Round($idle); app = $app; title = $title
                windows = $windows; version = $AgentVersion
            }

            # Kullanım verisini 30 sn'de bir kuyruğa yaz
            if (($now - $lastFlush).TotalSeconds -ge 30) {
                $lastFlush = $now
                $out = @{}
                foreach ($k in $days.Keys) {
                    $v = $days[$k]
                    if ($v.active -gt 0 -or $v.idle -gt 0) {
                        $apps = @{}
                        foreach ($a in $v.apps.Keys) { $apps[$a] = [math]::Round($v.apps[$a], 1) }
                        $out[$k] = @{ apps = $apps; active = [math]::Round($v.active, 1); idle = [math]::Round($v.idle, 1); first = $v.first; last = $v.last }
                    }
                }
                if ($out.Count -gt 0) {
                    $fn = Join-Path $UsageDir ("u_{0}_{1}.json" -f ($env:USERNAME -replace '[^\w\-]', '_'), [DateTime]::UtcNow.Ticks)
                    Write-JsonAtomic $fn @{ user = $user; days = $out }
                }
                $days = @{}
            }

            # UltraViewer / TeamViewer arayüzünü açık tut
            if ($cfg.keep_alive -and (($now - $lastKeepAlive).TotalSeconds -ge 60)) {
                $lastKeepAlive = $now
                Invoke-KeepAliveGui -FirstRun:$firstRun
                $firstRun = $false
            }

            Invoke-UserCommands
        } catch {
            Write-Log "Tracker hata: $($_.Exception.Message)"
        }

        if (Test-SelfChanged) { Write-Log 'Ajan güncellendi, tracker yeniden başlıyor'; return }
        Start-Sleep -Seconds 5
    }
}

function Invoke-KeepAliveGui([switch]$FirstRun) {
    $uv = Find-Exe $UvExeCandidates
    if ($uv -and -not (Get-Process -Name 'UltraViewer_Desktop' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq (Get-Process -Id $PID).SessionId })) {
        Write-Log 'UltraViewer başlatılıyor'
        Start-Process -FilePath $uv -WindowStyle Minimized -ErrorAction SilentlyContinue
    }
    # TeamViewer servisi bağlantı kabul etmeye yeterli; arayüzü sadece servis yoksa ya da oturum açılışında başlat.
    $tv = Find-Exe $TvExeCandidates
    $tvSvc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    $tvGui = Get-Process -Name 'TeamViewer' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq (Get-Process -Id $PID).SessionId }
    if ($tv -and -not $tvGui -and ($FirstRun -or -not $tvSvc)) {
        Write-Log 'TeamViewer arayüzü başlatılıyor'
        Start-Process -FilePath $tv -WindowStyle Minimized -ErrorAction SilentlyContinue
    }
}

function Show-UserMessage([string]$text, [string]$title) {
    # Mesaj kutusu tracker döngüsünü bekletmesin diye ayrı bir süreçte açılır.
    $t = $text.Replace("'", "''")
    $h = $title.Replace("'", "''")
    $script = "Add-Type -AssemblyName PresentationFramework; [System.Windows.MessageBox]::Show('$t', '$h', 'OK', 'Information') | Out-Null"
    $enc = [Convert]::ToBase64String([Text.Encoding]::Unicode.GetBytes($script))
    Start-Process -FilePath 'powershell.exe' -ArgumentList "-NoProfile -WindowStyle Hidden -EncodedCommand $enc" -WindowStyle Hidden
}

function Invoke-UserCommands {
    $files = Get-ChildItem -LiteralPath $UCmdDir -Filter 'cmd_*.json' -ErrorAction SilentlyContinue
    foreach ($f in $files) {
        $claimed = "$($f.FullName).$PID.claimed"
        try { Move-Item -LiteralPath $f.FullName -Destination $claimed -ErrorAction Stop } catch { continue }  # başka oturum aldı
        $ok = $true; $output = ''
        $c = $null
        try {
            $c = Read-JsonFile $claimed
            switch ($c.type) {
                'message' {
                    $ttl = if ($c.args.title) { [string]$c.args.title } else { 'Bilgi İşlem' }
                    Show-UserMessage ([string]$c.args.text) $ttl
                    $output = 'Mesaj gösterildi'
                }
                'lock' { & rundll32.exe 'user32.dll,LockWorkStation'; $output = 'Ekran kilitlendi' }
                'run' {
                    $argList = [string]$c.args.args
                    if ($argList) { Start-Process -FilePath ([string]$c.args.path) -ArgumentList $argList -ErrorAction Stop }
                    else { Start-Process -FilePath ([string]$c.args.path) -ErrorAction Stop }
                    $output = "Başlatıldı: $($c.args.path)"
                }
                'start_uv' {
                    $uv = Find-Exe $UvExeCandidates
                    if (-not $uv) { throw 'UltraViewer kurulu değil' }
                    if ($c.args.restart) {
                        Get-Process -Name 'UltraViewer_Desktop' -ErrorAction SilentlyContinue | Where-Object { $_.SessionId -eq (Get-Process -Id $PID).SessionId } | Stop-Process -Force
                        Start-Sleep -Seconds 2
                    }
                    Start-Process -FilePath $uv -WindowStyle Minimized
                    $output = 'UltraViewer başlatıldı'
                }
                'start_tv' {
                    $tv = Find-Exe $TvExeCandidates
                    if (-not $tv) { throw 'TeamViewer kurulu değil' }
                    Start-Process -FilePath $tv -WindowStyle Minimized
                    $output = 'TeamViewer arayüzü başlatıldı'
                }
                default { throw "Bilinmeyen kullanıcı komutu: $($c.type)" }
            }
        } catch {
            $ok = $false; $output = $_.Exception.Message
        }
        try {
            if ($c -and $c.id) {
                Write-JsonAtomic (Join-Path $UCmdDir ("res_{0}.json" -f $c.id)) @{ id = $c.id; ok = $ok; output = "[$env:USERNAME] $output" }
            }
        } catch {}
        Remove-Item -LiteralPath $claimed -Force -ErrorAction SilentlyContinue
    }
}

# ================================================================== SERVICE (SYSTEM)

$script:StaticInfo = $null
$script:PrevCpu = @{}
$script:PrevCpuTime = $null
$script:Results = New-Object System.Collections.ArrayList

function Get-MachineId {
    try {
        $g = (Get-ItemProperty 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop).MachineGuid
        if ($g) { return $g }
    } catch {}
    return $env:COMPUTERNAME
}

function Get-StaticInfo {
    if ($script:StaticInfo) { return $script:StaticInfo }
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $csp = Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue
    $bios = Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cpu = Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Select-Object -First 1
    $model = $csp.Version          # Lenovo'da "ThinkPad T14 Gen 2" gibi okunaklı ad burada
    if (-not $model -or $model -eq 'None') { $model = $cs.Model }
    $script:StaticInfo = @{
        manufacturer = $cs.Manufacturer
        model        = $model
        model_code   = $cs.Model
        serial       = $bios.SerialNumber
        bios         = $bios.SMBIOSBIOSVersion
        os           = $os.Caption
        os_build     = $os.BuildNumber
        cpu_name     = if ($cpu) { $cpu.Name.Trim() } else { '' }
        cores        = [int]$cs.NumberOfLogicalProcessors
        ram_total_mb = [math]::Round($cs.TotalPhysicalMemory / 1MB)
    }
    return $script:StaticInfo
}

function Get-SystemInfo {
    $s = Get-StaticInfo
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
    $boot = $os.LastBootUpTime
    $ip = ''; $mac = ''
    $nics = @(Get-CimInstance Win32_NetworkAdapterConfiguration -Filter 'IPEnabled=TRUE' -ErrorAction SilentlyContinue |
        Sort-Object { if ($_.DefaultIPGateway) { 0 } else { 1 } })
    foreach ($n in $nics) {
        $v4 = @($n.IPAddress | Where-Object { $_ -match '^\d+\.\d+\.\d+\.\d+$' -and $_ -notlike '169.254.*' })
        if ($v4.Count -gt 0) { $ip = $v4[0]; $mac = $n.MACAddress; break }
    }
    $disks = @(Get-CimInstance Win32_LogicalDisk -Filter 'DriveType=3' -ErrorAction SilentlyContinue | ForEach-Object {
            @{ drive = $_.DeviceID; size_gb = [math]::Round($_.Size / 1GB, 1); free_gb = [math]::Round($_.FreeSpace / 1GB, 1) }
        })
    $info = @{}
    foreach ($k in $s.Keys) { $info[$k] = $s[$k] }
    $info.user = $cs.UserName
    $info.ip = $ip
    $info.mac = $mac
    $info.boot_time = if ($boot) { $boot.ToString('yyyy-MM-dd HH:mm:ss') } else { '' }
    $info.uptime_s = if ($boot) { [math]::Round(((Get-Date) - $boot).TotalSeconds) } else { $null }
    $info.disks = $disks
    return $info
}

function Get-PerfInfo {
    $os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
    $cpu = (Get-CimInstance Win32_Processor -ErrorAction SilentlyContinue | Measure-Object -Property LoadPercentage -Average).Average
    $total = [double]$os.TotalVisibleMemorySize
    $free = [double]$os.FreePhysicalMemory
    return @{
        cpu         = if ($cpu -ne $null) { [math]::Round($cpu) } else { $null }
        ram_used_mb = [math]::Round(($total - $free) / 1024)
        ram_pct     = if ($total -gt 0) { [math]::Round(100 * ($total - $free) / $total) } else { $null }
    }
}

function Get-BatteryInfo {
    $b = @(Get-CimInstance Win32_Battery -ErrorAction SilentlyContinue)
    if ($b.Count -eq 0) { return @{ present = $false } }
    $pct = [math]::Round(($b | Measure-Object -Property EstimatedChargeRemaining -Average).Average)
    $st = [int]$b[0].BatteryStatus
    $statusText = switch ($st) {
        1 { 'Pilden çalışıyor' } 2 { 'Prizde' } 3 { 'Dolu' } 4 { 'Düşük' } 5 { 'Kritik' }
        6 { 'Şarj oluyor' } 7 { 'Şarj oluyor (yüksek)' } 8 { 'Şarj oluyor (düşük)' } 9 { 'Şarj oluyor (kritik)' }
        10 { 'Tanımsız' } 11 { 'Kısmen şarjlı' } default { "Durum $st" }
    }
    $res = @{
        present    = $true
        percent    = $pct
        status     = $statusText
        charging   = ($st -ge 6 -and $st -le 9)
        plugged    = ($st -ne 1 -and $st -ne 4 -and $st -ne 5)
        runtime_min = $null
        count      = $b.Count
    }
    $rt = [long]$b[0].EstimatedRunTime
    if ($rt -gt 0 -and $rt -lt 71582788) { $res.runtime_min = $rt }

    # Ayrıntılı veriler (root\wmi, yönetici/SYSTEM gerekir)
    try {
        $stat = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryStatus -ErrorAction Stop)
        if ($stat.Count -gt 0) {
            $res.plugged = [bool]$stat[0].PowerOnline
            $res.charging = [bool]$stat[0].Charging
            $res.remaining_mwh = ($stat | Measure-Object -Property RemainingCapacity -Sum).Sum
            $res.charge_rate_mw = ($stat | Measure-Object -Property ChargeRate -Sum).Sum
            $res.discharge_rate_mw = ($stat | Measure-Object -Property DischargeRate -Sum).Sum
            $res.voltage_mv = $stat[0].Voltage
        }
    } catch {}
    try {
        $static = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryStaticData -ErrorAction Stop)
        $full = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryFullChargedCapacity -ErrorAction Stop)
        $design = ($static | Measure-Object -Property DesignedCapacity -Sum).Sum
        $fullC = ($full | Measure-Object -Property FullChargedCapacity -Sum).Sum
        $res.design_mwh = $design
        $res.full_mwh = $fullC
        if ($design -gt 0) { $res.health_pct = [math]::Round(100 * $fullC / $design) }
        if ($static.Count -gt 0) {
            $res.manufacturer = ($static[0].ManufactureName -as [string])
            $res.device = ($static[0].DeviceName -as [string])
        }
    } catch {}
    try {
        $cyc = @(Get-CimInstance -Namespace root\wmi -ClassName BatteryCycleCount -ErrorAction Stop)
        if ($cyc.Count -gt 0) { $res.cycles = ($cyc | Measure-Object -Property CycleCount -Maximum).Maximum }
    } catch {}
    if (-not $res.runtime_min -and -not $res.plugged -and $res.discharge_rate_mw -gt 0 -and $res.remaining_mwh) {
        $res.runtime_min = [math]::Round(60 * $res.remaining_mwh / $res.discharge_rate_mw)
    }
    return $res
}

function Get-ProcessList([double]$elapsed) {
    $cores = [math]::Max(1, (Get-StaticInfo).cores)
    $procs = @()
    try { $procs = @(Get-Process -IncludeUserName -ErrorAction SilentlyContinue) } catch { $procs = @(Get-Process) }
    $new = @{}
    $list = foreach ($p in $procs) {
        if ($p.Id -eq 0 -or $p.Id -eq 4) { continue }
        $cpuSec = $null
        try { $cpuSec = $p.TotalProcessorTime.TotalSeconds } catch {}
        $cpuPct = $null
        if ($cpuSec -ne $null) {
            $key = "$($p.Id)"
            $new[$key] = $cpuSec
            if ($elapsed -gt 0 -and $script:PrevCpu.ContainsKey($key)) {
                $cpuPct = [math]::Round(100 * ($cpuSec - $script:PrevCpu[$key]) / ($elapsed * $cores), 1)
                if ($cpuPct -lt 0) { $cpuPct = 0 }
            }
        }
        $start = $null
        try { if ($p.StartTime) { $start = $p.StartTime.ToString('yyyy-MM-dd HH:mm') } } catch {}
        $path = $null
        try { $path = $p.Path } catch {}
        @{
            pid    = $p.Id
            name   = $p.ProcessName
            cpu    = $cpuPct
            mem_mb = [math]::Round($p.WorkingSet64 / 1MB, 1)
            user   = ($p.UserName -as [string])
            start  = $start
            path   = $path
            session = $p.SessionId
        }
    }
    $script:PrevCpu = $new
    return @($list | Sort-Object { -$_.mem_mb } | Select-Object -First 300)
}

function Get-UltraViewerId {
    # UltraViewer kimliğini ayar dosyalarında arar (sürümden sürüme yer değişebiliyor; bulunamazsa panelden elle girilebilir).
    $dirs = @("$PF86\UltraViewer", "$PF\UltraViewer", "$env:ProgramData\UltraViewer")
    Get-ChildItem 'C:\Users' -Directory -ErrorAction SilentlyContinue | ForEach-Object {
        $dirs += (Join-Path $_.FullName 'AppData\Roaming\UltraViewer')
        $dirs += (Join-Path $_.FullName 'AppData\Local\UltraViewer')
    }
    foreach ($d in $dirs) {
        if (-not (Test-Path -LiteralPath $d)) { continue }
        $files = Get-ChildItem -LiteralPath $d -File -ErrorAction SilentlyContinue | Where-Object { $_.Extension -in '.ini', '.cfg', '.txt', '.xml', '.config' -and $_.Length -lt 200KB }
        foreach ($f in $files) {
            try {
                $txt = Get-Content -LiteralPath $f.FullName -Raw -ErrorAction Stop
                $m = [regex]::Match($txt, '(?im)^\s*(?:ID|UltraViewerID|MyID|ClientID)\s*[=:]\s*"?(\d[\d ]{5,14}\d)"?')
                if ($m.Success) { return ($m.Groups[1].Value -replace ' ', '') }
            } catch {}
        }
    }
    return ''
}

function Get-RemoteInfo {
    $tv = @{ installed = $false; running = $false; service = ''; id = ''; version = '' }
    $tvExe = Find-Exe $TvExeCandidates
    $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
    if ($tvExe -or $svc) { $tv.installed = $true }
    if ($svc) { $tv.service = [string]$svc.Status }
    $tv.running = [bool](Get-Process -Name 'TeamViewer', 'TeamViewer_Service' -ErrorAction SilentlyContinue)
    foreach ($k in 'HKLM:\SOFTWARE\TeamViewer', 'HKLM:\SOFTWARE\WOW6432Node\TeamViewer') {
        try {
            $r = Get-ItemProperty $k -ErrorAction Stop
            if ($r.ClientID) { $tv.id = [string]$r.ClientID }
            if ($r.Version) { $tv.version = [string]$r.Version }
            if ($tv.id) { break }
        } catch {}
    }

    $uv = @{ installed = $false; running = $false; service = ''; id = ''; gui = $false }
    $uvExe = Find-Exe $UvExeCandidates
    $uvSvc = Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*UltraView*' -or $_.DisplayName -like '*UltraView*' } | Select-Object -First 1
    if ($uvExe -or $uvSvc) { $uv.installed = $true }
    if ($uvSvc) { $uv.service = [string]$uvSvc.Status }
    $uv.gui = [bool](Get-Process -Name 'UltraViewer_Desktop' -ErrorAction SilentlyContinue)
    $uv.running = $uv.gui -or ($uvSvc -and $uvSvc.Status -eq 'Running')
    if (-not $script:UvId -or ((Get-Date) - $script:UvIdTime).TotalMinutes -gt 30) {
        $script:UvId = Get-UltraViewerId
        $script:UvIdTime = Get-Date
    }
    $uv.id = $script:UvId
    return @{ teamviewer = $tv; ultraviewer = $uv }
}
$script:UvId = ''
$script:UvIdTime = [datetime]::MinValue

function Invoke-ServiceKeepAlive {
    # Servisler: otomatik başlasın ve çalışsın.
    $svcs = @(Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue)
    $svcs += @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*UltraView*' -or $_.DisplayName -like '*UltraView*' })
    foreach ($s in $svcs) {
        try {
            if ($s.StartType -ne 'Automatic') { Set-Service -Name $s.Name -StartupType Automatic -ErrorAction SilentlyContinue }
            if ($s.Status -ne 'Running') {
                Write-Log "Servis başlatılıyor: $($s.Name)"
                Start-Service -Name $s.Name -ErrorAction Stop
            }
        } catch { Write-Log "Servis başlatılamadı $($s.Name): $($_.Exception.Message)" }
    }
}

function Get-TrackerState {
    $best = $null
    Get-ChildItem -LiteralPath $StateDir -Filter 'tracker_state_*.json' -ErrorAction SilentlyContinue | ForEach-Object {
        try {
            $s = Read-JsonFile $_.FullName
            if (-not $best -or [double]$s.ts -gt [double]$best.ts) { $best = $s }
        } catch {}
    }
    return $best
}

function Get-UsageBatches {
    $batches = @(); $files = @()
    $list = Get-ChildItem -LiteralPath $UsageDir -Filter 'u_*.json' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -First 60
    foreach ($f in $list) {
        try {
            $j = Read-JsonFile $f.FullName
            $batches += @{ batch = $f.BaseName; user = $j.user; days = $j.days }
            $files += $f.FullName
        } catch {
            if (((Get-Date) - $f.LastWriteTime).TotalMinutes -gt 5) { Remove-Item -LiteralPath $f.FullName -Force -ErrorAction SilentlyContinue }
        }
    }
    return @{ batches = $batches; files = $files }
}

function Get-UserResults {
    $res = @(); $files = @()
    Get-ChildItem -LiteralPath $UCmdDir -Filter 'res_*.json' -ErrorAction SilentlyContinue | ForEach-Object {
        try { $res += (Read-JsonFile $_.FullName); $files += $_.FullName } catch {}
    }
    return @{ results = $res; files = $files }
}

function Add-Result($id, [bool]$ok, [string]$output) {
    [void]$script:Results.Add(@{ id = $id; ok = $ok; output = $output })
}

function Send-ToTracker($cmd, $trackerState) {
    $fresh = $trackerState -and ((Get-Epoch) - [double]$trackerState.ts) -lt 60
    if (-not $fresh) { return $false }
    Write-JsonAtomic (Join-Path $UCmdDir ("cmd_{0}.json" -f $cmd.id)) @{ id = $cmd.id; type = $cmd.type; args = $cmd.args }
    return $true
}

function Update-Agent($cfg) {
    $tmpDir = Join-Path $Root 'update'
    New-Item -ItemType Directory -Path $tmpDir -Force | Out-Null
    $names = @('agent.ps1', 'run.ps1', 'tracker.vbs')
    foreach ($n in $names) {
        $dst = Join-Path $tmpDir $n
        Invoke-WebRequest -Uri "$($cfg.server)/agent/file/$n" -Headers @{ 'X-Agent-Token' = $cfg.token } -OutFile $dst -UseBasicParsing -TimeoutSec 60
        if ((Get-Item $dst).Length -lt 100) { throw "İndirilen dosya bozuk: $n" }
    }
    if (-not (Select-String -LiteralPath (Join-Path $tmpDir 'agent.ps1') -Pattern 'LENOVO-KONTROL-AGENT' -Quiet)) { throw 'agent.ps1 doğrulanamadı' }
    foreach ($n in $names) { Copy-Item -LiteralPath (Join-Path $tmpDir $n) -Destination (Join-Path $Root $n) -Force }
    Remove-Item -LiteralPath $tmpDir -Recurse -Force -ErrorAction SilentlyContinue
}

function Invoke-Command-Item($c, $cfg, $trackerState) {
    $a = $c.args
    try {
        switch ($c.type) {
            'refresh' { Add-Result $c.id $true 'Yenilendi' }
            { $_ -in 'start_tv', 'restart_tv' } {
                $svc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
                if ($svc) {
                    if ($c.type -eq 'restart_tv') { Restart-Service -Name 'TeamViewer' -Force -ErrorAction Stop }
                    else { Start-Service -Name 'TeamViewer' -ErrorAction Stop }
                    Add-Result $c.id $true "TeamViewer servisi: $((Get-Service TeamViewer).Status)"
                } elseif (Send-ToTracker @{ id = $c.id; type = 'start_tv'; args = @{} } $trackerState) {
                    # sonuç tracker'dan gelecek
                } else { Add-Result $c.id $false 'TeamViewer servisi yok ve açık kullanıcı oturumu yok' }
            }
            { $_ -in 'start_uv', 'restart_uv' } {
                $msgs = @()
                $uvSvc = Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*UltraView*' -or $_.DisplayName -like '*UltraView*' }
                foreach ($s in $uvSvc) {
                    if ($c.type -eq 'restart_uv') { Restart-Service -Name $s.Name -Force -ErrorAction SilentlyContinue } else { Start-Service -Name $s.Name -ErrorAction SilentlyContinue }
                    $msgs += "$($s.Name): $((Get-Service $s.Name).Status)"
                }
                if (Send-ToTracker @{ id = $c.id; type = 'start_uv'; args = @{ restart = ($c.type -eq 'restart_uv') } } $trackerState) {
                    if ($msgs) { Write-Log ($msgs -join ', ') }
                } else {
                    Add-Result $c.id ([bool]$uvSvc) ((@($msgs) + 'Açık kullanıcı oturumu yok, arayüz başlatılamadı') -join '; ')
                }
            }
            'kill' {
                if ($a.pid) {
                    Stop-Process -Id ([int]$a.pid) -Force -ErrorAction Stop
                    Add-Result $c.id $true "İşlem kapatıldı (PID $($a.pid))"
                } elseif ($a.name) {
                    $n = ([string]$a.name) -replace '\.exe$', ''
                    $ps = @(Get-Process -Name $n -ErrorAction Stop)
                    $ps | Stop-Process -Force -ErrorAction Stop
                    Add-Result $c.id $true "$($ps.Count) işlem kapatıldı ($n)"
                } else { throw 'pid ya da name gerekli' }
            }
            { $_ -in 'run', 'message', 'lock' } {
                if (-not (Send-ToTracker $c $trackerState)) {
                    if ($c.type -eq 'message' -and (Get-Command msg.exe -ErrorAction SilentlyContinue)) {
                        & msg.exe * /TIME:600 ([string]$a.text)
                        Add-Result $c.id $true 'msg.exe ile gönderildi'
                    } else { Add-Result $c.id $false 'Açık kullanıcı oturumu yok' }
                }
            }
            'restart' {
                $delay = if ($a.delay) { [int]$a.delay } else { 60 }
                & shutdown.exe /r /t $delay /c "Bilgisayar yönetici tarafından $delay saniye içinde yeniden başlatılacak."
                Add-Result $c.id $true "Yeniden başlatma $delay sn sonra"
            }
            'shutdown' {
                $delay = if ($a.delay) { [int]$a.delay } else { 60 }
                & shutdown.exe /s /t $delay /c "Bilgisayar yönetici tarafından $delay saniye içinde kapatılacak."
                Add-Result $c.id $true "Kapatma $delay sn sonra"
            }
            'cancel_shutdown' { & shutdown.exe /a; Add-Result $c.id $true 'Kapatma/yeniden başlatma iptal edildi' }
            'update' {
                Update-Agent $cfg
                Add-Result $c.id $true 'Ajan güncellendi, yeniden başlıyor'
            }
            default { Add-Result $c.id $false "Bilinmeyen komut: $($c.type)" }
        }
    } catch {
        Add-Result $c.id $false $_.Exception.Message
    }
}

function Send-Report($cfg, $body) {
    $json = $body | ConvertTo-Json -Depth 10 -Compress
    $bytes = [Text.Encoding]::UTF8.GetBytes($json)
    return Invoke-RestMethod -Uri "$($cfg.server)/agent/report" -Method Post -Body $bytes `
        -ContentType 'application/json; charset=utf-8' -Headers @{ 'X-Agent-Token' = $cfg.token } `
        -TimeoutSec 30 -UseBasicParsing
}

function Start-Service-Agent {
    $cfg = Read-Config
    if (-not $cfg.server -or -not $cfg.token) { Write-Log 'config.json eksik (server/token)'; Start-Sleep 60; return }
    $id = Get-MachineId
    Write-Log "Servis ajanı başladı ($AgentVersion) sunucu=$($cfg.server)"
    $interval = [int]$cfg.interval
    if ($interval -lt 10) { $interval = 30 }
    $lastReport = $null
    $quick = $false
    $failCount = 0

    while ($true) {
        $loopStart = Get-Date
        try {
            Invoke-ServiceKeepAlive
            $elapsed = if ($lastReport) { ($loopStart - $lastReport).TotalSeconds } else { 0 }
            $lastReport = $loopStart
            $tracker = Get-TrackerState
            $usage = Get-UsageBatches
            $ures = Get-UserResults
            $results = @($script:Results.ToArray()) + @($ures.results)

            $body = @{
                id            = $id
                hostname      = $env:COMPUTERNAME
                agent_version = $AgentVersion
                system        = Get-SystemInfo
                perf          = Get-PerfInfo
                battery       = Get-BatteryInfo
                remote        = Get-RemoteInfo
                processes     = Get-ProcessList $elapsed
                windows       = if ($tracker) { @($tracker.windows) } else { @() }
                active        = if ($tracker) { @{ app = $tracker.app; title = $tracker.title; idle_s = $tracker.idle_s; user = $tracker.user } } else { $null }
                tracker_seen  = if ($tracker) { [double]$tracker.ts } else { $null }
                usage_batches = @($usage.batches)
                results       = $results
            }
            $resp = Send-Report $cfg $body
            $failCount = 0

            # Gönderildi: kuyrukları temizle
            foreach ($f in $usage.files) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
            foreach ($f in $ures.files) { Remove-Item -LiteralPath $f -Force -ErrorAction SilentlyContinue }
            $script:Results.Clear()

            if ($resp.interval) { $interval = [int]$resp.interval }
            $quick = $false
            foreach ($c in @($resp.commands)) {
                if (-not $c) { continue }
                Write-Log "Komut: $($c.type) #$($c.id)"
                Invoke-Command-Item $c $cfg $tracker
                $quick = $true
            }
        } catch {
            $failCount++
            if ($failCount -le 3 -or ($failCount % 20) -eq 0) { Write-Log "Rapor gönderilemedi: $($_.Exception.Message)" }
        }

        if (Test-SelfChanged) { Write-Log 'Ajan güncellendi, servis yeniden başlıyor'; return }

        # Komut çalıştıysa sonucu hemen bildir; kullanıcı oturumundan sonuç bekleniyorsa kısa aralıkla dön.
        $pendingUser = @(Get-ChildItem -LiteralPath $UCmdDir -Filter '*.json' -ErrorAction SilentlyContinue).Count -gt 0
        $wait = if ($quick -or $pendingUser) { 3 } elseif ($failCount -gt 0) { [math]::Min(60, 10 * $failCount) } else { $interval }
        $spent = ((Get-Date) - $loopStart).TotalSeconds
        $sleep = [math]::Max(1, $wait - $spent)
        Start-Sleep -Seconds $sleep
    }
}

# ------------------------------------------------------------------ giriş noktası

foreach ($dir in @($UsageDir, $UCmdDir, $StateDir)) {
    if (-not (Test-Path $dir)) { try { New-Item -ItemType Directory -Path $dir -Force | Out-Null } catch {} }
}

if ($Mode -eq 'Tracker') { Start-Tracker } else { Start-Service-Agent }
