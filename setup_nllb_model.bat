@echo off
setlocal
cd /d "%~dp0"

set "PYTHON=%LOCALAPPDATA%\Programs\Python\Python311\python.exe"
if not exist "%PYTHON%" set "PYTHON=python"

echo ============================================================
echo AutoTranslateLocal v3.0 - NLLB model setup
echo The first setup downloads a model of about 5.5 GB.
echo ============================================================
"%PYTHON%" "%~dp0setup_nllb_model.py"
if errorlevel 1 (
  echo.
  echo Model setup failed. Read the error above.
  pause
  exit /b 1
)
echo.
pause
