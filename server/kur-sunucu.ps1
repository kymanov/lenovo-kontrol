﻿# Lenovo Kontrol sunucusunu Windows ana bilgisayara kalıcı olarak kurar (KUR-SUNUCU.bat ile çalıştırın).
#  - Dosyaları kullanıcıların değiştiremeyeceği  C:\Program Files\LenovoKontrol  klasörüne kopyalar
#  - Şifre/anahtar/veritabanını yalnızca yöneticilerin okuyabildiği  ...\data  klasöründe tutar
#  - Sunucuyu düşük yetkili LOCAL SERVICE hesabıyla, bilgisayar açılınca başlatır
#  - Güvenlik duvarında portu yalnızca yerel ağa ve Özel/Etki alanı ağlarına açar
# Yeniden çalıştırmak güvenlidir (güncelleme için de kullanılır; şifre ve veriler korunur).
param([int]$Port = 8765)
$ErrorActionPreference = 'Stop'
function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Say 'Yönetici olarak çalıştırın (KUR-SUNUCU.bat > sağ tık > Yönetici olarak çalıştır).' Red; exit 1
}
$src = Split-Path -Parent $PSScriptRoot          # proje kökü (server ve agent klasörleri burada)
$dest = Join-Path $env:ProgramFiles 'LenovoKontrol'
$data = Join-Path $dest 'data'

# --- Python: yalnızca "tüm kullanıcılar için" (Program Files altına) kurulmuş olanı kabul et.
#     Kullanıcı klasöründeki bir Python'u servis hesabıyla çalıştırmak, o kullanıcının yetki yükseltmesine kapı açar.
$python = $null
$probe = 'import sys; print(sys.executable)'
$protected = @($env:ProgramFiles, ${env:ProgramFiles(x86)}) | Where-Object { $_ }
foreach ($try in @(@('py', '-3', '-c', $probe), @('python', '-c', $probe), @('python3', '-c', $probe))) {
    if (-not (Get-Command $try[0] -ErrorAction SilentlyContinue)) { continue }
    try {
        $ErrorActionPreference = 'Continue'
        $out = & $try[0] $try[1..($try.Count - 1)] 2>$null | Select-Object -First 1
    } catch { $out = $null } finally { $ErrorActionPreference = 'Stop' }
    if (-not $out) { continue }
    $out = $out.Trim()
    if ((Test-Path $out) -and ($protected | Where-Object { $out.StartsWith($_ + '\', [StringComparison]::OrdinalIgnoreCase) })) { $python = $out; break }
}
if (-not $python) {
    $pf = Get-ChildItem -Path $protected -Filter 'Python3*' -Directory -ErrorAction SilentlyContinue |
        ForEach-Object { Join-Path $_.FullName 'python.exe' } | Where-Object { Test-Path $_ } | Sort-Object -Descending | Select-Object -First 1
    if ($pf) { $python = $pf }
}
if (-not $python) {
    Say 'Program Files altında kurulu bir Python bulunamadı.' Red
    Say 'Python''u "tüm kullanıcılar için" kurun:' Yellow
    Say '  - python.org kurulumunda "Customize installation" > "Install Python for all users" seçin, ya da' Yellow
    Say '  - komut satırında:  winget install Python.Python.3.12 --scope machine' Yellow
    exit 1
}
Say "Python: $python ($(& $python -c "import sys; print('%d.%d' % sys.version_info[:2])"))" Green

# --- eski görevi durdur
$task = 'LenovoKontrol Sunucu'
if (Get-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue) {
    Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
    Start-Sleep -Seconds 2
}
Get-CimInstance Win32_Process -Filter "Name='python.exe'" -ErrorAction SilentlyContinue |
    Where-Object { $_.CommandLine -like "*$dest*server.py*" } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }

# --- dosyaları korumalı klasöre kopyala
foreach ($d in @($dest, (Join-Path $dest 'server\static'), (Join-Path $dest 'agent'), $data)) { New-Item -ItemType Directory -Path $d -Force | Out-Null }
Copy-Item -LiteralPath (Join-Path $src 'server\server.py') -Destination (Join-Path $dest 'server') -Force
Copy-Item -LiteralPath (Join-Path $src 'server\static\index.html') -Destination (Join-Path $dest 'server\static') -Force
Get-ChildItem -LiteralPath (Join-Path $src 'agent') -File | Copy-Item -Destination (Join-Path $dest 'agent') -Force

# Proje klasöründe (BASLAT.bat ile elle çalıştırmadan) kalan şifre/veritabanı varsa korumalı klasöre TAŞI:
# şifre ve geçmiş korunur, herkesin okuyabildiği yerde kopya kalmaz.
$migrate = @('config.json', 'lenovo_control.db', 'lenovo_control.db-wal', 'lenovo_control.db-shm', 'server.log')
if (-not (Test-Path (Join-Path $data 'config.json'))) {
    foreach ($f in $migrate) {
        $old = Join-Path $src "server\$f"
        if (-not (Test-Path -LiteralPath $old)) { continue }
        try {
            Move-Item -LiteralPath $old -Destination (Join-Path $data $f) -Force
        } catch {
            Say "UYARI: $old taşınamadı ($($_.Exception.Message)). BASLAT.bat penceresi açıksa kapatıp betiği yeniden çalıştırın." Yellow
        }
    }
} else {
    foreach ($f in $migrate) {
        $old = Join-Path $src "server\$f"
        if (Test-Path -LiteralPath $old) {
            Say "UYARI: $old hâlâ proje klasöründe ve herkes okuyabilir. Kurulu sunucu bunu kullanmıyor; silebilirsiniz." Yellow
        }
    }
}

# --- izinler (SID: dil bağımsız)
#   S-1-5-18 SYSTEM, S-1-5-32-544 Yöneticiler, S-1-5-32-545 Kullanıcılar, S-1-5-19 LOCAL SERVICE
#   program dosyaları: yöneticiler yazar, herkes okur/çalıştırır
#   data: yalnızca SYSTEM, yöneticiler ve sunucu hesabı (şifre ve ajan anahtarı burada)
& icacls.exe $dest /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-32-545:(OI)(CI)RX' '*S-1-5-19:(OI)(CI)RX' | Out-Null
& icacls.exe $data /inheritance:r /grant:r '*S-1-5-18:(OI)(CI)F' '*S-1-5-32-544:(OI)(CI)F' '*S-1-5-19:(OI)(CI)M' | Out-Null
Say "Dosyalar kopyalandı: $dest" Green

# --- güvenlik duvarı: yalnızca yerel alt ağ, yalnızca Özel ve Etki alanı ağları
Get-NetFirewallRule -DisplayName 'Lenovo Kontrol Sunucu' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'Lenovo Kontrol Sunucu' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port `
    -RemoteAddress LocalSubnet -Profile Private, Domain -Program $python | Out-Null
Say "Güvenlik duvarı: $Port portu yerel ağa açıldı (Özel/Etki alanı ağlarında)." Green
$public = @(Get-NetConnectionProfile -ErrorAction SilentlyContinue | Where-Object { $_.NetworkCategory -eq 'Public' })
foreach ($n in $public) {
    Say "UYARI: '$($n.Name)' ağı 'Genel' olarak işaretli; Lenovo'lar bu ağdan bağlanamaz." Yellow
    Say "  İş yeri ağınızsa Ayarlar > Ağ ve İnternet > (bağlantı) > Ağ profili: 'Özel' yapın," Yellow
    Say "  ya da:  Set-NetConnectionProfile -InterfaceIndex $($n.InterfaceIndex) -NetworkCategory Private" Yellow
}

# --- zamanlanmış görev: LOCAL SERVICE (SYSTEM değil), bilgisayar açılınca
$server = Join-Path $dest 'server\server.py'
$log = Join-Path $data 'server.log'
$action = New-ScheduledTaskAction -Execute (Join-Path $env:SystemRoot 'System32\cmd.exe') -WorkingDirectory (Join-Path $dest 'server') `
    -Argument "/c `"`"$python`" -I -X utf8 -u `"$server`" --port $Port --data `"$data`" >> `"$log`" 2>&1`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'NT AUTHORITY\LOCAL SERVICE' -LogonType ServiceAccount
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'Lenovo Kontrol paneli ve sunucusu' -Force | Out-Null
Start-ScheduledTask -TaskName $task
Say 'Sunucu başlatıldı (bilgisayar her açıldığında kendiliğinden başlar).' Green

# --- bilgileri göster
$cfgPath = Join-Path $data 'config.json'
for ($i = 0; $i -lt 30 -and -not (Test-Path $cfgPath); $i++) { Start-Sleep -Milliseconds 500 }
Start-Sleep -Seconds 1
$ips = @(Get-NetIPAddress -AddressFamily IPv4 -ErrorAction SilentlyContinue |
    Where-Object { $_.IPAddress -notlike '127.*' -and $_.IPAddress -notlike '169.254.*' -and $_.PrefixOrigin -ne 'WellKnown' } |
    Select-Object -ExpandProperty IPAddress)
Say ''
if (Test-Path $cfgPath) {
    $cfg = Get-Content $cfgPath -Raw -Encoding UTF8 | ConvertFrom-Json
    foreach ($ip in $ips) { Say "Panel adresi : http://${ip}:$Port/" Cyan }
    Say "Kullanıcı    : $($cfg.admin_user)" Cyan
    Say "Şifre        : $($cfg.admin_password)" Cyan
    Say "(Şifreyi değiştirmek için $cfgPath dosyasını yönetici olarak düzenleyip bu betiği yeniden çalıştırın.)"
} else {
    Say "Sunucu başlamadı gibi görünüyor. Hata için: $log" Red
}
Say ''
Say 'Bu bilgisayara modemden sabit IP verin; Lenovo bilgisayarlar bu adrese bağlanır.' Yellow
