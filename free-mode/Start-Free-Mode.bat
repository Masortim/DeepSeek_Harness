@echo off
rem =========================================================================
rem  DeepSeek Harness - FREE MODE launcher (no API keys, no credits, no quotas)
rem  Sets up a local Ollama model (first run downloads it, later runs are
rem  instant) and starts the app with the local model as the default.
rem  Details: free-mode\README.md
rem =========================================================================
setlocal
title DeepSeek Harness - Free Mode

set "SETUP=%~dp0free-mode\setup.ps1"
if not exist "%SETUP%" set "SETUP=%~dp0setup.ps1"
if not exist "%SETUP%" (
    echo [ERROR] setup.ps1 not found next to this file.
    echo Place Start-Free-Mode.bat in the unpacked portable folder and run it again.
    pause
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%SETUP%" -Launch
set "RC=%ERRORLEVEL%"

if not "%RC%"=="0" (
    echo.
    echo [ERROR] Free-mode setup failed (exit code %RC%). See messages above.
    echo If Ollama/model download failed, check your internet connection and retry,
    echo or run manually: powershell -ExecutionPolicy Bypass -File free-mode\setup.ps1 -Full
    pause
    exit /b %RC%
)

exit /b 0
