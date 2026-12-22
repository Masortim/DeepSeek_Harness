@echo off
rem =========================================================================
rem  DeepSeek Harness - FREE MODE launcher (no API keys, no credits, no quotas)
rem  Sets up a local Ollama model (first run downloads it, later runs are
rem  instant) and starts the app with the local model as the default.
rem  Full log of every run: free-mode\last-run.log
rem  Details: free-mode\README.md
rem =========================================================================
setlocal
chcp 65001 >nul
title DeepSeek Harness - Free Mode

rem Locate setup.ps1: next to free-mode\ (archive root) or next to this file.
set "SETUP=%~dp0free-mode\setup.ps1"
set "LOG=%~dp0free-mode\last-run.log"
if not exist "%SETUP%" (
    set "SETUP=%~dp0setup.ps1"
    set "LOG=%~dp0last-run.log"
)
if not exist "%SETUP%" (
    echo [ERROR] setup.ps1 not found next to this file.
    echo Place Start-Free-Mode.bat in the unpacked portable folder and run it again.
    echo Log: %LOG%
    echo.
    pause
    exit /b 1
)

echo Running free-mode setup... First run may take 10-30 minutes ^(model download^).
echo Full log is written to: %LOG%
echo.

powershell -NoProfile -ExecutionPolicy Bypass -File "%SETUP%" -Launch 2>>"%LOG%"
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo [ERROR] Free-mode setup failed ^(exit code %RC%^).
    echo See the console output above and the log file:
    echo   %LOG%
    echo If Ollama or the model download failed, check your internet connection
    echo and retry, or run manually:
    echo   powershell -ExecutionPolicy Bypass -File free-mode\setup.ps1 -Full
    echo.
    pause
    exit /b %RC%
)

echo Setup finished - the application window should have opened.
echo If something looks wrong, send the log file: %LOG%
echo.
pause
exit /b 0
