@echo off
setlocal EnableExtensions
cd /d "%~dp0"

echo ========================================================
echo   VocalPitchStudio - Local Seed-VC RTX GPU Server
echo ========================================================
echo.

where git >nul 2>&1
if errorlevel 1 goto :no_git

where python >nul 2>&1
if errorlevel 1 goto :no_python

if exist "seed-vc-repo\inference.py" goto :check_venv
echo [1/4] Cloning open-source Plachtaa/seed-vc repository...
git clone --depth 1 https://github.com/Plachtaa/seed-vc.git seed-vc-repo
if errorlevel 1 goto :fail_clone

:check_venv
echo [1/4] seed-vc-repo ready.
if exist ".venv\Scripts\python.exe" goto :start_server

echo [2/4] Creating Python virtual environment...
python -m venv .venv
if errorlevel 1 goto :fail_venv

echo [3/4] Installing PyTorch CUDA + Seed-VC dependencies - first time takes 3-5 min...
".venv\Scripts\python.exe" -m pip install --upgrade pip
".venv\Scripts\pip.exe" install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu124
if errorlevel 1 goto :fail_pip

".venv\Scripts\pip.exe" install -r requirements-clean.txt
if errorlevel 1 goto :fail_pip

:start_server
echo [4/4] Starting Seed-VC local server on port 7865...
echo       Allow Windows Firewall if prompted!
echo.
".venv\Scripts\python.exe" server.py
if errorlevel 1 goto :fail_run
goto :end

:no_git
echo [ERROR] git not found in PATH.
goto :end

:no_python
echo [ERROR] python not found in PATH.
goto :end

:fail_clone
echo [ERROR] git clone failed. Check network/proxy and retry.
goto :end

:fail_venv
echo [ERROR] Failed to create .venv.
goto :end

:fail_pip
echo [ERROR] Failed to install Python dependencies.
goto :end

:fail_run
echo [ERROR] server.py exited with an error.

:end
echo.
pause
