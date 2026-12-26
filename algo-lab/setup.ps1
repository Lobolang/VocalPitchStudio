<#
.SYNOPSIS
    VocalPitchStudio algo-lab Windows 一键环境初始化脚本
.DESCRIPTION
    创建 Python 虚拟环境并安装核心音频处理与评分算法依赖。
    可选参数 -Full 会同时安装 PyTorch 与 Demucs 以便执行本地 AI 人声分离。
#>
param(
    [switch]$Full
)

$ErrorActionPreference = "Stop"

Write-Host "=== VocalPitchStudio algo-lab 环境初始化 ===" -ForegroundColor Cyan

# 检查真实 Python（排除 Microsoft Store 空壳）
$pythonCmd = Get-Command python -ErrorAction SilentlyContinue
if (-not $pythonCmd -or $pythonCmd.Source -like "*WindowsApps*") {
    Write-Host "[错误] 未检测到可用的 Python 3.10+ 环境。" -ForegroundColor Red
    Write-Host "请先安装 Python 3.11: winget install Python.Python.3.11" -ForegroundColor Yellow
    Write-Host "安装完成后重新打开终端再运行本脚本。" -ForegroundColor Yellow
    exit 1
}

$pyVer = & python --version
Write-Host "检测到 Python: $pyVer" -ForegroundColor Green

$venvPath = Join-Path $PSScriptRoot ".venv"
if (-not (Test-Path $venvPath)) {
    Write-Host "正在创建虚拟环境: $venvPath" -ForegroundColor Cyan
    & python -m venv $venvPath
}

$venvPython = Join-Path $venvPath "Scripts\python.exe"
& $venvPython -m pip install --upgrade pip

Write-Host "正在安装核心 DSP 与评分依赖 (numpy, scipy, soundfile)..." -ForegroundColor Cyan
& $venvPython -m pip install numpy scipy soundfile

if ($Full) {
    Write-Host "正在安装完整 AI 人声分离依赖 (librosa, torch, torchaudio, demucs)..." -ForegroundColor Cyan
    & $venvPython -m pip install librosa torch torchaudio demucs
} else {
    Write-Host "提示: 如需开启 Demucs AI 人声分离，可运行 .\setup.ps1 -Full" -ForegroundColor Yellow
}

Write-Host "`n安装完成! 运行以下指令体验端到端合成测试与 HTML 唱功报告:" -ForegroundColor Green
Write-Host "  .\.venv\Scripts\python.exe -m vocal_lab.cli demo-synthetic --out .\demo_output" -ForegroundColor White
