# Lenovo Kontrol ajanını kaldırır (TeamViewer ve UltraViewer'a dokunmaz).
$me = [Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()
if (-not $me.IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)) {
    Write-Host 'Yönetici olarak çalıştırın (KALDIR.bat).' -ForegroundColor Red
    exit 1
}
foreach ($t in 'LenovoControl Agent', 'LenovoControl Tracker') {
    Stop-ScheduledTask -TaskName $t -ErrorAction SilentlyContinue
    Unregister-ScheduledTask -TaskName $t -Confirm:$false -ErrorAction SilentlyContinue
}
Get-CimInstance Win32_Process -ErrorAction SilentlyContinue |
    Where-Object { $_.Name -in 'powershell.exe', 'wscript.exe' -and $_.CommandLine -like '*LenovoControl*' } |
    ForEach-Object { Stop-Process -Id $_.ProcessId -Force -ErrorAction SilentlyContinue }
Start-Sleep -Seconds 2
Remove-Item -LiteralPath (Join-Path $env:ProgramData 'LenovoControl') -Recurse -Force -ErrorAction SilentlyContinue
Write-Host 'Lenovo Kontrol ajanı kaldırıldı.' -ForegroundColor Green
