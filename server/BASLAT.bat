@echo off
:: Sunucuyu bu pencerede elle baslatir (kalici kurulum icin KUR-SUNUCU.bat kullanin).
cd /d "%~dp0"
where py >nul 2>&1 && (py -3 -X utf8 server.py & goto :end)
where python >nul 2>&1 && (python -X utf8 server.py & goto :end)
echo Python bulunamadi. https://www.python.org/downloads/ adresinden kurun ("Add python.exe to PATH" secili olsun).
:end
pause
