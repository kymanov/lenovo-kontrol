@echo off
title ThinkPad Test Araci
net session >nul 2>&1
if errorlevel 1 (
    echo Yonetici izni isteniyor...
    powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)
:: --- logo ---
echo.
<nul set /p =[91m
echo   ##### #   # ##### #   # #   # ####   ###  ####      ##### #####  #### #####
echo     #   #   #   #   ##  # #  #  #   # #   # #   #       #   #     #       #
echo     #   #####   #   # # # ###   ####  ##### #   #       #   ####   ###    #
echo     #   #   #   #   #  ## #  #  #     #   # #   #       #   #         #   #
echo     #   #   # ##### #   # #   # #     #   # ####        #   ##### ####    #
echo [0m[90m  ---------------------------------------------------------------------------[0m
echo   ThinkPad Test Araci
echo.
:: --- logo sonu ---
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0thinkpad-test.ps1" %*
echo.
pause
