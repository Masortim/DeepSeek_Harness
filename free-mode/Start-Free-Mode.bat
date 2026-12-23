@echo off
rem =========================================================================
rem  DeepSeek Harness - FREE MODE launcher (no API keys, no credits, no quotas)
rem  Checks this PC (RAM, GPU, CPU, disk), downloads the local Ollama model
rem  that suits it (first run only, later runs are quick) and starts the app with the local model as the default.
rem  Full log of every run: free-mode\last-run.log
rem  Details: free-mode\README.md
rem =========================================================================
setlocal
chcp 65001 >nul
title DeepSeek Harness - Free Mode

rem Locate setup.ps1: next to free-mode\ (archive root) or next to this file.
set "SETUP=%~dp0free-mode\setup.ps1"
if not exist "%SETUP%" set "SETUP=%~dp0setup.ps1"
if not exist "%SETUP%" (
    echo [ERROR] setup.ps1 not found next to this file.
    echo Place Start-Free-Mode.bat in the unpacked portable folder and run it again.
    echo.
    pause
    exit /b 1
)

echo Choosing the best local model for this PC...
echo First run may take 10-30 minutes (model download and speed test).
echo The full run log is written to: free-mode\last-run.log
echo.

rem No output redirection here on purpose: setup.ps1 starts a transcript of
rem its own last-run.log, and an open cmd handle would block it.
powershell -NoProfile -ExecutionPolicy Bypass -File "%SETUP%" -Launch
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo [ERROR] Free-mode setup failed ^(exit code %RC%^).
    echo See the console output above and the log file:
    echo   %~dp0free-mode\last-run.log
    echo If Ollama or the model download failed, check your internet connection
    echo and retry, or run manually:
    echo   powershell -ExecutionPolicy Bypass -File free-mode\setup.ps1 -Full
    echo.
    pause
    exit /b %RC%
)

echo Setup finished - the application window should have opened.
echo If something looks wrong, open the log: %~dp0free-mode\last-run.log
echo.
pause
exit /b 0
