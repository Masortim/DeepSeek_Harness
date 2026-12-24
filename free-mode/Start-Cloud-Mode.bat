@echo off
rem =========================================================================
rem  DeepSeek Harness - OLLAMA CLOUD launcher (large models, no GPU needed)
rem  PAID: requests go to ollama.com and are billed to your Ollama account.
rem  No model download. Back to the free local model: Start-Free-Mode.bat
rem  The script asks for a model, e.g. minimax-m3.1-flash:cloud (Enter = last).
rem  Without the question:  Start-Cloud-Mode.bat minimax-m3.1-flash:cloud
rem  Full log of every run: free-mode\last-run.log
rem  Details: free-mode\README.md
rem =========================================================================
setlocal
chcp 65001 >nul
title DeepSeek Harness - Ollama Cloud

rem Locate setup.ps1: next to free-mode\ (archive root) or next to this file.
set "SETUP=%~dp0free-mode\setup.ps1"
if not exist "%SETUP%" set "SETUP=%~dp0setup.ps1"
if not exist "%SETUP%" (
    echo [ERROR] setup.ps1 not found next to this file.
    echo Place Start-Cloud-Mode.bat in the unpacked portable folder and run it again.
    echo.
    pause
    exit /b 1
)

echo Connecting to Ollama Cloud. This mode is PAID: https://ollama.com/pricing
echo On the first run a browser page opens - sign in to your Ollama account there.
echo.

if "%~1"=="" (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%SETUP%" -Cloud -Launch
) else (
    powershell -NoProfile -ExecutionPolicy Bypass -File "%SETUP%" -Cloud -CloudModel "%~1" -Launch
)
set "RC=%ERRORLEVEL%"

echo.
if not "%RC%"=="0" (
    echo [ERROR] Cloud setup failed ^(exit code %RC%^). See the message above.
    echo The free local mode still works: Start-Free-Mode.bat
    echo.
    pause
    exit /b %RC%
)

echo Setup finished - the application window should have opened.
echo.
pause
exit /b 0
