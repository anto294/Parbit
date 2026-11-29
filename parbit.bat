@echo off
rem parbit.bat - Windows launcher for parbit.ps1 (double-click = interactive menu)
rem Usage: parbit.bat [options] [command] [args]   (parbit.bat help)
setlocal
chcp 65001 >nul
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0parbit.ps1" %*
set "rc=%ERRORLEVEL%"
endlocal & exit /b %rc%
