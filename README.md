# VocalPitchStudio — iPhone 离线音高识别 & 魅 KTV 式多维唱功分析 App

> **全套纯端侧离线架构**：支持实时歌唱音高识别、导入本地歌曲离线去伴奏并提取原唱音高轨、导入 `.lrc` 歌词同步滚动，以及 6 维唱功雷达图与逐句复盘。

---

## 目录结构

```text
VocalPitchStudio/
├── algo-lab/                     # Phase 1: Python 算法验证沙盒 & CoreML 模型导出工具（Windows / macOS 可跑）
│   ├── setup.ps1                 # Windows 一键初始化脚本
│   ├── requirements.txt
│   ├── vocal_lab/                # MPM 音高追踪、LRC 解析、Demucs/DSP 人声分离、6 维评分引擎、HTML 可视化报告
│   ├── coreml_export/            # PyTorch -> CoreML FP16 (.mlpackage) 转换脚本
│   └── tests/test_pipeline.py    # 端到端合成测试套件
│
└── ios-app/                      # Phase 2: 原生 iOS SwiftUI 完整工程（iOS 17.0+，零第三方 Swift 依赖）
    ├── project.yml               # XcodeGen 配置（Mac 一键生成 .xcodeproj）
    ├── Resources/Info.plist      # 麦克风权限与 .lrc 文件导入声明
    ├── Sources/
    │   ├── App/                  # 应用入口与 3 Tab 导航（练声仪 / 曲库K歌 / 历史报告）
    │   ├── Models/               # 与 Python 1:1 字段对齐的数据模型
    │   ├── Services/             # vDSP 实时音高、AVAudioEngine 防串音引擎、CoreML/DSP 双模式分离、6 维评分、LRC 解析
    │   └── Views/                # 实时音高仪表盘、60/120fps 音高卷帘、LRC 同步、魅 KTV 6 维雷达图与逐句回放
    └── Tests/                    # XCTest 单元测试
```

---

## 快速开始 1：在当前 Windows 电脑实测算法与评分报告 (`algo-lab`)

### 1) 初始化环境
若本机尚未安装 Python 3.11，先在 PowerShell 执行：
```powershell
winget install Python.Python.3.11
```
重新打开终端后进入 `algo-lab/`：
```powershell
cd VocalPitchStudio\algo-lab
.\setup.ps1          # 安装核心 DSP 与评分依赖（轻量秒装）
# 或 .\setup.ps1 -Full  # 额外安装 PyTorch + Demucs 以启用 AI 人声分离
```

### 2) 零素材一键跑通端到端演示（生成可视化 HTML 报告）
```powershell
.\.venv\Scripts\python.exe -m vocal_lab.cli demo-synthetic --out .\demo_output --dsp-only
```
运行后双击打开 `demo_output\report.html`，即可看到 **6 维能力雷达图 + 双轨音高曲线对比 + 逐句评分诊断**。

### 3) 用你自己的歌曲与清唱录音实测
```powershell
# 第一步：导入歌曲 -> 过滤背景音乐 -> 提取参考音高轨（可选附带 .lrc 歌词）
.\.venv\Scripts\python.exe -m vocal_lab.cli analyze-song --song "D:\Music\song.wav" --lrc "D:\Music\song.lrc" --out .\my_song

# 第二步：将你的清唱干声与参考轨对比，输出魅 KTV 风格 6 维唱功报告
.\.venv\Scripts\python.exe -m vocal_lab.cli score --reference .\my_song\reference_analysis.json --user-vocal "D:\Music\my_take.wav" --out .\my_report
```

### 4) 运行自动化单元测试
```powershell
.\.venv\Scripts\python.exe -m unittest discover -s tests -v
```

---

## 快速开始 2：在 Mac / Xcode 编译并安装到 iPhone 真机 (`ios-app`)

### 1) 一键生成 Xcode 工程
将整个 `VocalPitchStudio` 目录拷贝到 Mac 后，安装 XcodeGen（如未安装）并生成工程：
```bash
brew install xcodegen
cd VocalPitchStudio/ios-app
xcodegen generate
open VocalPitchStudio.xcodeproj
```

### 2) 真机签名运行
1. 在 Xcode 中选中 `VocalPitchStudio` Target → **Signing & Capabilities** → 选择你的 Apple ID 个人团队（免费 Apple ID 即可直接装到自己 iPhone 真机）。
2. 连接你的 iPhone，点击 **Run (⌘R)** 即可体验全部功能：
   - **练声仪**：直接打开麦克风实时显示音名、Hz、音分指针、实时音高线与音域记录。
   - **曲库 K 歌**：点右上角 `+` 从「文件 / iCloud」导入任意歌曲，自动本地离线分离伴奏与提取音高条；支持点「导入 LRC」绑定 `.lrc` 歌词；进入跟唱台支持原伴唱切换、±6 半音升降调、0.75x–1.25x 变速、耳机高保真 / 外放 AEC 防串音切换与实时单句 Combo。
   - **唱功报告**：唱完自动结算 SSS~C 综合评级、动画 6 维雷达图、颤音/滑音检出徽章，点击任意乐句可直接回听该句干声。

### 3) （进阶）升级为专业级 CoreML AI 人声分离模型
项目默认内置 **零模型 DSP 频域人声分离降级模式**，让你无需等待大模型即可在 Xcode 立刻编译跑通全流程。
当你准备好接入专业级 AI 去伴奏与 F0 神经网络模型时：
1. 在 macOS（推荐 Python 3.11 + `pip install torch coremltools`）运行：
   ```bash
   python algo-lab/coreml_export/export_separator_coreml.py --weights <你的2-stem权重.pt> --out ios-app/Resources/Models/VocalSeparator_MDX.mlpackage
   python algo-lab/coreml_export/export_f0_coreml.py --weights <你的F0权重.pt> --out ios-app/Resources/Models/PitchExtractor_SwiftF0.mlpackage
   ```
2. 重新执行 `xcodegen generate`（或直接把 `.mlpackage` 拖入 Xcode 工程），App 会自动检测到模型并切换到 **Apple Neural Engine (ANE) FP16 分块流式推理**，曲库徽章将自动显示 `CoreML AI 分离`。
