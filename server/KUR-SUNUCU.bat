@echo off
:: Lenovo Kontrol sunucusunu bu bilgisayara kalici kurar - sag tik > "Yonetici olarak calistir"
net session >nul 2>&1
if %errorlevel% neq 0 (
    echo Yonetici izni isteniyor...
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0kur-sunucu.ps1"
pause
