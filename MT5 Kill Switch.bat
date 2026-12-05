@echo off
setlocal
title MT5 Kill Switch

fltmc >nul 2>&1
if errorlevel 1 (
    echo Requesting administrator privileges...
    powershell.exe -NoProfile -Command "Start-Process -FilePath '%~f0' -Verb RunAs"
    exit /b
)

powershell.exe -NoProfile -ExecutionPolicy Bypass -STA -File "%~dp0data\MT5 Kill Switch.ps1"
if errorlevel 1 (
    echo.
    echo MT5 Kill Switch closed with an error.
    pause
)
endlocal
