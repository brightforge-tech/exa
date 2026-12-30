@echo off
rem Start the WanGP bridge for Exa. Run from anywhere; closes the GPU
rem session when this window is closed.
set "ROOT=%~dp0..\.."
set "WANGP_PY=C:\windows-source\Wan2GP\env_venv\Scripts\python.exe"
rem Settings for this PC only (not in git), e.g. set "WANGP_LLM_URL=..."
if exist "%~dp0bridge.local.bat" call "%~dp0bridge.local.bat"
if not exist "%WANGP_PY%" (
  echo WanGP venv not found at %WANGP_PY%
  pause
  exit /b 1
)
"%WANGP_PY%" "%ROOT%\tools\wangp_bridge\bridge.py" --host 0.0.0.0 --port 7870
pause
