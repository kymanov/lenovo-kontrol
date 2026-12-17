# Lenovo Kontrol sunucusunu Windows ana bilgisayara kalıcı olarak kurar (KUR-SUNUCU.bat ile çalıştırın).
#  - Güvenlik duvarında 8765 portunu yerel ağa açar
#  - Bilgisayar açılınca sunucuyu arka planda başlatan zamanlanmış görev oluşturur
#  - Sunucuyu başlatır ve panel adresini/şifresini gösterir
param([int]$Port = 8765)
$ErrorActionPreference = 'Stop'
function Say($m, $c = 'Gray') { Write-Host $m -ForegroundColor $c }

$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Say 'Yönetici olarak çalıştırın (KUR-SUNUCU.bat > sağ tık > Yönetici olarak çalıştır).' Red; exit 1
}
$dir = $PSScriptRoot
$server = Join-Path $dir 'server.py'

# --- Python bul
$python = $null
$probe = 'import sys; print(sys.executable)'
foreach ($try in @(@('py', '-3', '-c', $probe), @('python', '-c', $probe), @('python3', '-c', $probe))) {
    if (-not (Get-Command $try[0] -ErrorAction SilentlyContinue)) { continue }
    try {
        $ErrorActionPreference = 'Continue'
        $out = & $try[0] $try[1..($try.Count - 1)] 2>$null | Select-Object -First 1
    } catch { $out = $null } finally { $ErrorActionPreference = 'Stop' }
    # Microsoft Store'un sahte "python" kısayolu (WindowsApps) SYSTEM hesabıyla çalışmaz, onu atla.
    if ($out -and (Test-Path $out.Trim()) -and $out -notlike '*\WindowsApps\*') { $python = $out.Trim(); break }
}
if (-not $python) {
    Say 'Python bulunamadı.' Red
    Say 'Kurmak için: https://www.python.org/downloads/  (kurulumda "Add python.exe to PATH" ve "Install for all users" seçin)' Yellow
    Say 'ya da komut satırında:  winget install Python.Python.3.12' Yellow
    exit 1
}
$ver = & $python -c "import sys; print('%d.%d' % sys.version_info[:2])"
Say "Python: $python ($ver)" Green

# --- güvenlik duvarı (yalnızca yerel ağ)
Get-NetFirewallRule -DisplayName 'Lenovo Kontrol Sunucu' -ErrorAction SilentlyContinue | Remove-NetFirewallRule
New-NetFirewallRule -DisplayName 'Lenovo Kontrol Sunucu' -Direction Inbound -Action Allow -Protocol TCP -LocalPort $Port `
    -RemoteAddress LocalSubnet -Profile Any | Out-Null
Say "Güvenlik duvarı: $Port portu yerel ağa açıldı." Green

# --- zamanlanmış görev (bilgisayar açılınca, kimse oturum açmasa da çalışır)
$task = 'LenovoKontrol Sunucu'
Stop-ScheduledTask -TaskName $task -ErrorAction SilentlyContinue
$log = Join-Path $dir 'server.log'
$action = New-ScheduledTaskAction -Execute 'cmd.exe' -WorkingDirectory $dir `
    -Argument "/c `"`"$python`" -X utf8 -u `"$server`" --port $Port >> `"$log`" 2>&1`""
$trigger = New-ScheduledTaskTrigger -AtStartup
$principal = New-ScheduledTaskPrincipal -UserId 'SYSTEM' -LogonType ServiceAccount -RunLevel Highest
$settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -StartWhenAvailable `
    -ExecutionTimeLimit (New-TimeSpan -Seconds 0) -RestartCount 999 -RestartInterval (New-TimeSpan -Minutes 1)
Register-ScheduledTask -TaskName $task -Action $action -Trigger $trigger -Principal $principal -Settings $settings `
    -Description 'Lenovo Kontrol paneli ve sunucusu' -Force | Out-Null
Start-ScheduledTask -TaskName $task
Say 'Sunucu görevi oluşturuldu ve başlatıldı (bilgisayar her açıldığında kendiliğinden başlar).' Green

# --- bilgileri göster
$cfgPath = Join-Path $dir 'config.json'
for ($i = 0; $i -lt 20 -and -not (Test-Path $cfgPath); $i++) { Start-Sleep -Milliseconds 500 }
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
    Say "(Şifreyi değiştirmek için $cfgPath dosyasını düzenleyip bilgisayarı yeniden başlatın ya da görevi yeniden başlatın.)"
} else {
    Say "Sunucu başlamadı gibi görünüyor. Hata için şu dosyaya bakın: $log" Red
}
Say ''
Say 'Bu bilgisayara modemden sabit IP verin; Lenovo bilgisayarlar bu adrese bağlanır.' Yellow
