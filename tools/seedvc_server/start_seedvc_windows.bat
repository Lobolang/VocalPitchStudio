@echo off
chcp 65001 >nul
cd /d "%~dp0"

echo ========================================================
echo  VocalPitchStudio - 免费开源 Seed-VC 本地 RTX GPU 启动器
echo ========================================================

if not exist "seed-vc-repo\inference.py" (
    echo [1/3] 首次运行：正在克隆开源 Seed-VC 仓库...
    git clone --depth 1 https://github.com/Plachtaa/seed-vc.git seed-vc-repo
)

if not exist ".venv\Scripts\python.exe" (
    echo [2/3] 首次运行：正在创建 Python 独立虚拟环境并安装依赖...
    python -m venv .venv
    .venv\Scripts\python.exe -m pip install --upgrade pip
    .venv\Scripts\pip.exe install torch torchvision torchaudio --index-url https://download.pytorch.org/whl/cu124
    .venv\Scripts\pip.exe install -r seed-vc-repo\requirements.txt
    .venv\Scripts\pip.exe install fastapi uvicorn python-multipart
)

echo [3/3] 启动本地歌声转换服务 (端口 7865)...
.venv\Scripts\python.exe server.py
pause
