@echo off
:: Lenovo Kontrol kaldirma - sag tik > "Yonetici olarak calistir"
net session >nul 2>&1
if %errorlevel% neq 0 (
    powershell -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
:: --- logo ---
echo.
<nul set /p =[96m
echo   #   #  ###  #   # ##### ####   ###  #
echo   #  #  #   # ##  #   #   #   # #   # #
echo   ###   #   # # # #   #   ####  #   # #
echo   #  #  #   # #  ##   #   #  #  #   # #
echo   #   #  ###  #   #   #   #   #  ###  #####
echo [0m[90m  -----------------------------------------[0m
echo   Lenovo Kontrol - ajan kaldirma
echo.
:: --- logo sonu ---
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0uninstall.ps1"
pause
