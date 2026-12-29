# Lenovo Kontrol ajan kurulumu (yönetici olarak çalıştırın; en kolayı KUR.bat).
#   install.ps1 [-Server http://192.168.1.115:8765] [-Token XXX] [-TeamViewerPassword "parola"]
# Server ve Token verilmezse aynı klasördeki config.json kullanılır (panelden indirilen pakette hazır gelir).
param(
    [string]$Server,
    [string]$Token,
    [string]$TeamViewerPassword,
    [switch]$SecretsFromEnv      # kurulum penceresi: anahtar ve parola komut satırında görünmesin diye ortam değişkeniyle gelir
)
$ErrorActionPreference = 'Stop'
if ($SecretsFromEnv) {
    $Token = $env:LK_AGENT_TOKEN
    $TeamViewerPassword = $env:LK_TV_PASSWORD
    Remove-Item Env:LK_AGENT_TOKEN -ErrorAction SilentlyContinue
    Remove-Item Env:LK_TV_PASSWORD -ErrorAction SilentlyContinue
}

function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Say 'Bu betik yönetici olarak çalıştırılmalı (KUR.bat > sağ tık > Yönetici olarak çalıştır).' Red
    exit 1
}

$src = $PSScriptRoot
$Root = Join-Path $env:ProgramData 'LenovoControl'

# --- ayarlar
$cfg = @{ server = ''; token = ''; interval = 30; idle_limit = 120; keep_alive = $true }
$srcCfg = Join-Path $src 'config.json'
if (Test-Path $srcCfg) {
    $j = Get-Content $srcCfg -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($p in $j.PSObject.Properties) { $cfg[$p.Name] = $p.Value }
}
if ($Server) { $cfg.server = $Server }
if ($Token) { $cfg.token = $Token }
if (-not $cfg.server) { $cfg.server = Read-Host 'Sunucu adresi (ör. http://192.168.1.115:8765)' }
if (-not $cfg.token) { $cfg.token = Read-Host 'Ajan anahtarı (agent_token)' }
$cfg.server = ([string]$cfg.server).TrimEnd('/')

Say "Sunucu: $($cfg.server)" Cyan
try {
    $null = Invoke-RestMethod -Uri "$($cfg.server)/agent/ping" -TimeoutSec 8 -UseBasicParsing
    Say 'Sunucuya erişildi.' Green
} catch {
    Say "UYARI: Sunucuya şu an erişilemiyor ($($_.Exception.Message)). Kurulum sürüyor; sunucu açılınca ajan bağlanır." Yellow
}

# --- eski görevleri durdur
foreach ($t in 'LenovoControl Agent', 'LenovoControl Tracker') {
    try { Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue } catch {}
}
Get-CimInstance Win32_Process -Filter "Name='powershell.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like '*LenovoControl*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# --- dosyalar
New-Item -ItemType Directory -Path $Root -Force | Out-Null
foreach ($f in 'agent.ps1', 'run.ps1', 'tracker.vbs', 'uninstall.ps1') {
    Copy-Item -LiteralPath (Join-Path $src $f) -Destination (Join-Path $Root $f) -Force
}
$cfgJson = $cfg | ConvertTo-Json
[IO.File]::WriteAllText((Join-Path $Root 'config.json'), $cfgJson, (New-Object Text.UTF8Encoding($false)))
foreach ($d in 'usage', 'ucmd', 'state') { New-Item -ItemType Directory -Path (Join-Path $Root $d) -Force | Out-Null }

# --- izinler (SID kullanılır, Türkçe Windows'ta grup adları farklıdır)
#   klasör: SYSTEM + Yöneticiler tam, Kullanıcılar okuma (betikleri değiştiremesinler)
#   usage, ucmd, state: Kullanıcılar yazabilir (izleyici kullanıcı adına çalışır)
#   config.json: sadece SYSTEM + Yöneticiler (ajan anahtarı içerir)
& icacls.exe $Root /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' | Out-Null
foreach ($d in 'usage', 'ucmd', 'state') { & icacls.exe (Join-Path $Root $d) /grant '*S-1-5-32-545:(OI)(CI)M' | Out-Null }
& icacls.exe (Join-Path $Root 'config.json') /inheritance:r /grant:r '*S-1-5-18:F' '*S-1-5-32-544:F' | Out-Null
Say "Dosyalar kopyalandı: $Root" Green

# --- zamanlanmış görevler
$ps = Join-Path $env:SystemRoot 'System32\WindowsPowerShell\v1.0\powershell.exe'
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1) `
    -MultipleInstances IgnoreNew

$svcAction = New-ScheduledTaskAction -Execute $ps -Argument "-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File `"$Root\run.ps1`" -Mode Service"
$svcTriggers = @(New-ScheduledTaskTrigger -AtStartup)
try {
    # Yedek tetikleyici: bir şekilde durursa 5 dakikada bir tekrar dener (zaten çalışıyorsa bir şey yapmaz).
    $svcTriggers += New-ScheduledTaskTrigger -Once -At (Get-Date).AddMinutes(1) -RepetitionInterval (New-TimeSpan -Minutes 5)
} catch {}
$svcPrincipal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
Register-ScheduledTask -TaskName 'LenovoControl Agent' -Action $svcAction -Trigger $svcTriggers -Principal $svcPrincipal `
    -Settings $settings -Description 'Lenovo Kontrol: sistem/batarya/işlem raporu, TeamViewer/UltraViewer gözetimi' -Force | Out-Null

$trkAction = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\wscript.exe') -Argument "`"$Root\tracker.vbs`""
$trkTrigger = New-ScheduledTaskTrigger -AtLogOn
# Grup adı dile göre değişir (Users / Kullanıcılar), SID'den çözülür.
$usersGroup = (New-Object Security.Principal.SecurityIdentifier 'S-1-5-32-545').Translate([Security.Principal.NTAccount]).Value
$trkPrincipal = New-ScheduledTaskPrincipal -GroupId $usersGroup -RunLevel Limited
Register-ScheduledTask -TaskName 'LenovoControl Tracker' -Action $trkAction -Trigger $trkTrigger -Principal $trkPrincipal `
    -Settings $settings -Description 'Lenovo Kontrol: program kullanım süresi ölçümü' -Force | Out-Null
Say 'Zamanlanmış görevler oluşturuldu.' Green

# --- TeamViewer
$tvExe = @("$env:ProgramFiles\TeamViewer\TeamViewer.exe", "${env:ProgramFiles(x86)}\TeamViewer\TeamViewer.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
$tvSvc = Get-Service -Name 'TeamViewer' -ErrorAction SilentlyContinue
if ($tvSvc) {
    try {
        Set-Service -Name 'TeamViewer' -StartupType Automatic
        if ($tvSvc.Status -ne 'Running') { Start-Service -Name 'TeamViewer' }
        Say 'TeamViewer servisi: otomatik başlatma açık.' Green
    } catch { Say "TeamViewer servisi ayarlanamadı: $($_.Exception.Message)" Yellow }
} elseif ($tvExe) {
    Say 'TeamViewer var ama servisi yok (kurulu değil, taşınabilir sürüm olabilir). Tam sürümü kurmanız önerilir.' Yellow
} else {
    Say 'TeamViewer bulunamadı. Kurmak için: https://www.teamviewer.com' Yellow
}
if ($tvExe -and $TeamViewerPassword) {
    try {
        $p = Start-Process -FilePath $tvExe -ArgumentList @('passwd', $TeamViewerPassword) -Wait -PassThru -WindowStyle Hidden
        Say "TeamViewer parola komutu çalıştı (çıkış kodu $($p.ExitCode)). Parolanın ayarlandığını TeamViewer'dan kontrol edin." Yellow
    } catch { Say "TeamViewer parolası ayarlanamadı: $($_.Exception.Message). Elle ayarlayın (README)." Yellow }
}

# --- UltraViewer
$uvExe = @("${env:ProgramFiles(x86)}\UltraViewer\UltraViewer_Desktop.exe", "$env:ProgramFiles\UltraViewer\UltraViewer_Desktop.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
$uvSvc = @(Get-Service -ErrorAction SilentlyContinue | Where-Object { $_.Name -like '*UltraView*' -or $_.DisplayName -like '*UltraView*' })
foreach ($s in $uvSvc) {
    try {
        Set-Service -Name $s.Name -StartupType Automatic
        if ($s.Status -ne 'Running') { Start-Service -Name $s.Name -ErrorAction SilentlyContinue }
        Say "UltraViewer servisi ($($s.Name)): otomatik başlatma açık." Green
    } catch { Say "UltraViewer servisi ayarlanamadı: $($_.Exception.Message)" Yellow }
}
if ($uvExe) {
    New-ItemProperty -Path 'HKLM:\SOFTWARE\Microsoft\Windows\CurrentVersion\Run' -Name 'UltraViewer' -Value "`"$uvExe`"" -PropertyType String -Force | Out-Null
    Say 'UltraViewer oturum açılışında başlayacak.' Green
} else {
    Say 'UltraViewer bulunamadı. Kurmak için: https://www.ultraviewer.net' Yellow
}

# --- başlat
Start-ScheduledTask -TaskName 'LenovoControl Agent'
try { Start-ScheduledTask -TaskName 'LenovoControl Tracker' } catch {}
Say ''
Say 'Kurulum tamam. Bilgisayar 1 dakika içinde panelde görünmeli.' Green
Say 'Program kullanım ölçümünün başlaması için oturumu kapatıp açın ya da bilgisayarı yeniden başlatın.' Cyan
