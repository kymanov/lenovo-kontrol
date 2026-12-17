# Lenovo Kontrol başlatıcısı: agent.ps1'i sürekli çalışır tutar (çökerse ya da güncellenirse yeniden başlatır).
param([ValidateSet('Service', 'Tracker')][string]$Mode = 'Service')

$name = if ($Mode -eq 'Service') { 'Global\LenovoControl_Service' } else { 'Local\LenovoControl_Tracker' }
$mutex = New-Object System.Threading.Mutex($false, $name)
try {
    if (-not $mutex.WaitOne(0)) { exit 0 }   # zaten çalışıyor
} catch [System.Threading.AbandonedMutexException] { }

$agent = Join-Path $PSScriptRoot 'agent.ps1'
while ($true) {
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File $agent -Mode $Mode
    Start-Sleep -Seconds 10
}
