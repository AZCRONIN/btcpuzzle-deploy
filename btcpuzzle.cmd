@echo off
setlocal
powershell.exe -NoLogo -NoProfile -ExecutionPolicy Bypass -File "%~dp0btcpuzzle-launcher.ps1" %*
set "RC=%ERRORLEVEL%"
if not "%RC%"=="0" (
  echo.
  echo btcpuzzle launcher exited with code %RC%.
  pause
)
exit /b %RC%
