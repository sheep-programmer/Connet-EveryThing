@echo off
setlocal
cd /d "%~dp0"
set "runner=py -3"
where py >nul 2>nul || set "runner=python"
if exist ".venv\Scripts\python.exe" set "runner=.venv\Scripts\python.exe"
if "%~1"=="" (
  if not exist "%LOCALAPPDATA%\CET\Transfers" mkdir "%LOCALAPPDATA%\CET\Transfers"
  %runner% -I -B cet_studio.py --workspace "%LOCALAPPDATA%\CET\Transfers" --docker --minutes 60 --open-browser
) else (
  %runner% -I -B cet_studio.py %*
)
if errorlevel 1 pause
