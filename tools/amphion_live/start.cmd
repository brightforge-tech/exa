@echo off
setlocal
set "PYTHONUTF8=1"
set "RUNTIME=%LOCALAPPDATA%\BrightForge\AmphionLive"
set "HF_HOME=%RUNTIME%\hf"
if not exist "%RUNTIME%\.venv\Scripts\python.exe" (
  echo AmphionLive is missing. See the setup instructions in README.md.
  exit /b 1
)
if "%~1"=="" (
  "%RUNTIME%\.venv\Scripts\python.exe" -B -u "%~dp0windows_voice.py" --interactive --speak
  if errorlevel 1 (
    pause
    exit /b 1
  )
) else (
  "%RUNTIME%\.venv\Scripts\python.exe" -B -u "%~dp0windows_voice.py" %*
)
