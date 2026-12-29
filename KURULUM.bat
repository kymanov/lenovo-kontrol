@echo off
:: Lenovo Kontrol kurulum penceresini acar (yonetici izni ister).
if not exist "%~dp0kurulum.ps1" goto :zip
if not exist "%~dp0server\kur-sunucu.ps1" goto :zip
start "" powershell -NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File "%~dp0kurulum.ps1"
exit /b

:zip
echo.
echo   Dosyalar eksik. ZIP dosyasini once bir klasore cikarin
echo   (sag tik, Tumunu ayikla), sonra o klasordeki KURULUM.bat dosyasini acin.
echo.
pause
