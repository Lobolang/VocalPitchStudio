@echo off
setlocal EnableExtensions
cd /d "%~dp0"

echo ========================================================
echo   VocalPitchStudio - Local Seed-VC RTX GPU Server
echo ========================================================
echo.

where git >nul 2>&1
if errorlevel 1 (
    echo [ERROR] git not found in PATH.
    goto :fail
)

where python >nul 2>&1
if errorlevel 1 (
    echo [ERROR] python not found in PATH.
    goto :fail
)

if not exist "seed-vc-repo\inference.py" (
    echo [1/4] Cloning open-source Plachtaa/seed-vc repository...
    git clone --depth 1 https://github.com/Plachtaa/seed-vc.git seed-vc-repo
    if errorlevel 1 (
        echo [ERROR] git clone failed. Check network/proxy and retry.
        goto :fail
    )
) else (
    echo [1/4] seed-vc-repo already exists, skipping clone.
)

if not exist ".venv\Scripts\python.exe" (
    echo [2/4] Creating Python virtual environment...
    python -m venv .venv
    if errorlevel 1 (
        echo [ERROR] Failed to create .venv.
        goto :fail
    )
    echo [3/4] Installing PyTorch CUDA + Seed-VC dependencies (first time only, ~3-5 min)...
    ".venv\Scripts\python.exe" -m pip install --upgrade pip
    ".venv\Scripts\pip.exe" install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu124
    if errorlevel 1 (
        echo [ERROR] Failed to install PyTorch CUDA.
        goto :fail
    )
    ".venv\Scripts\pip.exe" install -r seed-vc-repo\requirements.txt
    if errorlevel 1 (
        echo [ERROR] Failed to install seed-vc requirements.
        goto :fail
    )
    ".venv\Scripts\pip.exe" install fastapi uvicorn python-multipart
    if errorlevel 1 (
        echo [ERROR] Failed to install FastAPI/Uvicorn.
        goto :fail
    )
) else (
    echo [2/4] Virtual environment already ready.
)

echo [4/4] Starting Seed-VC local server on port 7865...
echo       Allow Windows Firewall if prompted!
echo.
".venv\Scripts\python.exe" server.py
if errorlevel 1 goto :fail
goto :end

:fail
echo.
echo [FAILED] Startup stopped with an error above.
echo.

:end
pause
