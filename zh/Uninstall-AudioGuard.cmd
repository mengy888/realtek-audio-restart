@echo off
setlocal
if /i "%~1"=="--elevated" goto run
net session >nul 2>&1
if errorlevel 1 (
    powershell -NoProfile -Command "Start-Process -Verb RunAs -FilePath '%~f0' -ArgumentList '--elevated'"
    exit /b
)
:run
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0AudioGuard.ps1" -Uninstall
echo.
pause
