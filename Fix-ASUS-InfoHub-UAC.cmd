@echo off
setlocal EnableExtensions
title ASUS_InfoHub - UAC fixer

net session >nul 2>&1
if %errorlevel% equ 0 goto run

echo.
echo   Requesting administrator rights (one time only).
echo   Please click "Yes" in the UAC dialog.
echo.
powershell -NoProfile -ExecutionPolicy Bypass -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
exit /b

:run
cd /d "%~dp0"
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0Fix-ASUS_InfoHub-NoUAC.ps1"
echo.
pause
