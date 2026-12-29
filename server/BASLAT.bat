@echo off
:: Sunucuyu bu pencerede elle baslatir (kalici kurulum icin KUR-SUNUCU.bat kullanin).
:: Python yoksa python.org'dan indirip kurar (yonetici izni ister). Python 3.7 ve sonrasi her surum olur.
cd /d "%~dp0"
:: --- logo ---
echo.
<nul set /p =[96m
echo   #   #  ###  #   # ##### ####   ###  #
echo   #  #  #   # ##  #   #   #   # #   # #
echo   ###   #   # # # #   #   ####  #   # #
echo   #  #  #   # #  ##   #   #  #  #   # #
echo   #   #  ###  #   #   #   #   #  ###  #####
echo [0m[90m  -----------------------------------------[0m
echo   Lenovo Kontrol - sunucu (elle baslatma)
echo.
:: --- logo sonu ---
call :bul
if not defined PY (
    echo Python bulunamadi, indirilip kurulacak...
    powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0python-kur.ps1" -Kur
    call :bul
)
if not defined PY (
    echo Python kurulamadi. https://www.python.org/downloads/ adresinden elle kurun.
    goto :son
)
echo Python: %PY%
"%PY%" -X utf8 server.py
:son
pause
exit /b

:bul
set "PY="
for /f "usebackq delims=" %%P in (`powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0python-kur.ps1" -Bul`) do set "PY=%%P"
exit /b
