# Windows 零 Mac 将 VocalPitchStudio 装进 iPhone 完整教程（方案 B）

本教程无需购买 Mac，也无需花钱买苹果开发者账号，使用 **GitHub Actions 云端 Mac 免费编译 `.ipa` + Windows Sideloadly 签名安装**，全程约 10 分钟。

---

## 第一步：把本项目推到你的 GitHub 仓库（触发云端自动编译 `.ipa`）

1. 在浏览器打开 <https://github.com/new> 新建一个空仓库（例如命名 `VocalPitchStudio`，选 **Public** 免费额度无限，或 Private 也可）。
   > 创建时不要勾选 Add a README / .gitignore（保持空仓库）。
2. 在本机 PowerShell 中推送代码（把 `<你的仓库地址>` 换成刚才新建仓库的 HTTPS 地址，例如 `https://github.com/Lobolang/VocalPitchStudio.git`）：
   ```powershell
   cd C:\Users\Lobo\.t3\projects\project\VocalPitchStudio
   git remote add origin <你的仓库地址>
   git push -u origin main
   ```
   （首次推送会弹出 Git Credential Manager 登录窗口，在浏览器点授权即可。）

---

## 第二步：下载云端编译好的 `VocalPitchStudio-unsigned.ipa`

1. 打开你的 GitHub 仓库页面，点击顶部 **Actions** 标签。
2. 点进正在运行的 **Build iOS IPA (Unsigned for Sideloadly / AltStore)** 任务，等待约 3~5 分钟直到变绿 ✅（云端会自动跑完 XCTest 单元测试并打好真机 `.ipa`）。
3. 滑到页面最底部的 **Artifacts** 区域，点击 **`VocalPitchStudio-iOS-IPA`** 下载压缩包并解压，得到 **`VocalPitchStudio-unsigned.ipa`**。

---

## 第三步：在 Windows 上用 Sideloadly 装入你的 iPhone

1. 下载并安装 Windows 必备工具：
   - **iTunes (非微软商店版)** 或 Apple 官方驱动（若电脑已能识别 iPhone 可跳过）；
   - **Sideloadly (Windows 64-bit)**：官网 <https://sideloadly.io/>。
2. 用数据线将 iPhone 连到这台 Windows 电脑，并在手机弹窗点 **“信任此电脑”**。
3. 打开 **Sideloadly**：
   - 确认 `iDevice` 一栏显示出了你的 iPhone；
   - 把刚解压的 **`VocalPitchStudio-unsigned.ipa`** 拖进左侧 IPA 图标框；
   - 在 `Apple ID` 输入你自己的普通免费 Apple ID 邮箱；
   - 点击 **Start**（按提示输入 Apple ID 密码与手机上的 6 位双重验证码，Sideloadly 会自动向苹果申请 7 天个人签名并安装到手机）。

---

## 第四步：在 iPhone 上信任应用并开启使用

安装完成后桌面上会出现 **声乐音高评测** 图标，首次打开前需在 iPhone 上做两项系统设置：
1. **开启开发者模式**：`设置 → 隐私与安全性 → 开发者模式 → 开启`（会提示重启一次手机）。
2. **信任个人证书**：`设置 → 通用 → VPN与设备管理 → 开发者 App → 点击你的 Apple ID → 信任`。

完成后点击桌面图标打开 App，允许麦克风权限即可开始使用！

> **7 天续签提示**：免费 Apple ID 自签证书有效期为 7 天。如果勾选了 Sideloadly 的 **Wi-Fi 自动续签**，只要手机和电脑在同一个 Wi-Fi 下，Sideloadly 会在后台自动帮你续签，不用每次插线。
