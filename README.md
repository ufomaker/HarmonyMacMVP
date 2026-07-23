# HarmonyMacMVP

> 在 macOS 上镜像并控制 Android / HarmonyOS 手机的开源多屏协同原型。
>
> An open-source macOS phone-mirroring prototype for Android and HarmonyOS.

[![Build](https://github.com/ufomaker/HarmonyMacMVP/actions/workflows/build.yml/badge.svg)](https://github.com/ufomaker/HarmonyMacMVP/actions/workflows/build.yml)
[![License: MIT](https://img.shields.io/badge/License-MIT-blue.svg)](LICENSE)
[![macOS 13+](https://img.shields.io/badge/macOS-13%2B-black)](https://www.apple.com/macos/)

HarmonyMacMVP 的目标是在 Mac 上提供接近“手机镜像 / 多屏协同”的核心体验：实时画面、鼠标触控映射、Mac 键盘输入、系统导航、窗口置顶和文件拖放。项目包含标准 Android 通道以及独立的 HarmonyOS 手机端。

> [!IMPORTANT]
> 这是一个 MVP，使用 ADB/HDC 等开发调试能力。Android 与 HarmonyOS 的系统接口、授权方式和厂商 ROM 行为存在差异，使用前请阅读[安全说明](SECURITY.md)与[当前限制](#当前限制)。

## 功能

### Android

- 自动发现已授权的标准 ADB 设备。
- 支持 USB 和同一局域网的 ADB TCP / Wireless Debugging。
- 内置 scrcpy 4.0 server，通过 SurfaceCapture + MediaCodec 输出硬件 H.264。
- 根据视频会话真实宽高自动调整 Mac 窗口比例，消除固定比例导致的黑边。
- 尝试读取 Android 系统或厂商圆角参数，并随窗口尺寸缩放。
- 鼠标点击、拖动和滚轮映射为触摸操作。
- 支持 Backspace、Forward Delete、Enter、Tab、方向键和 ESC 返回。
- 支持 Command-A/C/V/X/Z；Command-V 可直接发送 Mac 剪贴板中的中英文文本。
- 通过轻量 Android 输入桥向当前输入框提交 Unicode 文本，并在退出时恢复原输入法。
- Finder 文件拖入镜像窗口后保存到手机的 `Download/HarmonyMac/`。
- 链路波动后自动重连，ADB 控制使用持续 shell 以降低输入延迟。

### HarmonyOS

- ArkTS + HarmonyOS NDK 手机端。
- `OH_AVScreenCapture` 屏幕采集与 `OH_VideoEncoder` H.264 硬件编码。
- 局域网视频、控制和文件传输协议。
- 支持 HDC USB / TCP 键鼠控制。
- 使用 `dataTransfer` 连续任务维持后台视频传输。
- 手机通过系统文件选择器发送文件到 Mac。

### macOS 界面

- SwiftUI + AppKit。
- 无标题栏、无红黄绿按钮、透明外围背景。
- 镜像内容覆盖完整窗口安全区。
- 鼠标移到窗口顶部中央感应区时，才显示返回、主页、多任务和置顶工具条；浏览普通画面时保持隐藏。
- 支持拖动和按手机比例缩放窗口。

## 架构

```mermaid
flowchart LR
    subgraph Android
        A1[SurfaceCapture] --> A2[MediaCodec H.264]
        A2 --> A3[scrcpy media socket]
        A4[ADB shell] --> A5[Input / KeyEvent]
        A6[Input bridge] --> A7[InputConnection]
    end

    subgraph HarmonyOS
        H1[OH_AVScreenCapture] --> H2[OH_VideoEncoder]
        H2 --> H3[TCP :39876]
        H4[HDC / Accessibility] --> H5[Touch and keyboard]
    end

    subgraph macOS
        M1[Device detection]
        M2[H.264 demux]
        M3[AVSampleBufferDisplayLayer]
        M4[SwiftUI mirror window]
        M5[Keyboard / Pointer / Files]
        M2 --> M3 --> M4
    end

    A3 --> M2
    M5 --> A4
    M5 --> A6
    H3 --> M2
    M5 --> H4
```

## 环境要求

### Mac

- macOS 13 或更高版本
- Xcode Command Line Tools / Swift 5.9+
- Android SDK Platform Tools（使用 Android 时）
- DevEco Studio 与 HarmonyOS SDK（构建 HarmonyOS 手机端或使用 HDC 时）

### Android 手机

- Android 6.0 或更高版本
- 已开启开发者选项与 USB 调试，或已完成 Wireless Debugging 配对

### HarmonyOS 手机

- 当前工程面向 HarmonyOS 5/6 Stage 模型
- 安装 HAP 时需要自行配置与设备匹配的调试签名

## 快速开始：Android

### 1. 准备 ADB

确认 Mac 能看到真机：

```bash
adb devices -l
```

首次 USB 连接时，需要在手机上确认调试授权。

Android 11 及以上也可使用系统无线调试：

```bash
adb pair PHONE_IP:PAIR_PORT
adb connect PHONE_IP:ADB_PORT
```

### 2. 构建输入桥

```bash
cd android-companion
chmod +x gradlew
./gradlew :app:assembleDebug
```

### 3. 构建 Mac 应用

```bash
cd ../mac
./scripts/build_app.sh
open "dist/Harmony Mac协同.app"
```

应用会优先发现 Android ADB 设备，启动 scrcpy H.264 通道并自动适配视频比例。首次提交中文时，Mac 客户端会安装并临时启用仓库中的 Android 输入桥。

> macOS 第一次运行本地构建应用时，可能需要在“系统设置 → 隐私与安全性”中允许打开。

## 快速开始：HarmonyOS

### 1. 构建手机端

使用 DevEco Studio 打开 `phone/`，配置自动调试签名后运行；也可以执行：

```bash
cd phone
./build_hap.sh
```

未配置签名时会生成 unsigned HAP。签名材料和签名产物已被 `.gitignore` 排除。

### 2. 启动手机端

1. 打开“Harmony Mac协同”。
2. 点击“开始屏幕协同”并允许系统录屏。
3. 确保手机与 Mac 位于同一局域网。

### 3. 配置手机地址并启动 Mac 客户端

```bash
defaults write com.aplier.harmonymacmvp.mac phoneHost "PHONE_IP"
cd mac
./scripts/build_app.sh
open "dist/Harmony Mac协同.app"
```

也可直接运行可执行文件并使用环境变量：

```bash
HARMONY_PHONE_HOST="PHONE_IP" \
  "mac/dist/Harmony Mac协同.app/Contents/MacOS/HarmonyMacMVP"
```

HarmonyOS 视频与文件传输使用 TCP `39876`。HDC 无线控制默认使用 `8710`，USB 在线时客户端会尝试初始化该 TCP 调试端口。

## 键盘映射

| Mac 输入 | 手机操作 |
|---|---|
| ESC | 返回 |
| Backspace | 删除前一个字符 |
| Forward Delete | 向前删除 |
| Enter / Tab / 方向键 | 对应 Android / HarmonyOS 按键 |
| Command-V | 发送 Mac 文本剪贴板 |
| Command-A | 全选 |
| Command-C | 复制 |
| Command-X | 剪切 |
| Command-Z | 撤销 |

## 文件传输

- Mac → Android：将 Finder 文件拖入镜像窗口，保存到 `Download/HarmonyMac/`。
- Mac → HarmonyOS：保存到应用沙箱 `files/inbox/`。
- HarmonyOS → Mac：手机端选择文件后，保存到 `~/Downloads/HarmonyMacMVP/`。

## 项目结构

```text
.
├── mac/                 # SwiftUI/AppKit macOS 客户端
├── android-companion/   # Android Unicode 输入桥
├── phone/               # ArkTS + C++ HarmonyOS 手机端
├── third_party/         # scrcpy server 与对应许可证
├── docs/                # 设计与性能记录
└── .github/workflows/   # GitHub Actions 构建检查
```

## 性能

旧版逐帧执行 `adb exec-out screencap -p` 的测试结果约为 1.49 FPS。当前 Android 链路采用 scrcpy 持续硬件 H.264 通道，在开发真机的相机动态预览中约为 27–30 FPS；测试方法和资源占用见 [`docs/PERFORMANCE.md`](docs/PERFORMANCE.md)。

## 当前限制

- HarmonyOS 局域网协议当前未加入 TLS 和应用层配对码。
- Android 与 HarmonyOS 控制依赖开发调试授权。
- 银行、支付、密码、DRM 等受保护页面可能由系统隐藏。
- 不同厂商可能限制屏幕采集、后台运行、无线调试或输入法切换。
- HarmonyOS 横屏坐标映射仍需继续完善。
- 当前只传输画面，不包含手机音频。

## 构建检查

```bash
# macOS
cd mac
swift build -c release

# Android companion
cd ../android-companion
./gradlew :app:assembleDebug
```

GitHub Actions 会构建 macOS 客户端和 Android 输入桥。HarmonyOS 构建需要 DevEco Studio/HarmonyOS SDK 及设备相关签名，因此不在公共 CI 中生成签名 HAP。

## 第三方组件

项目分发官方 scrcpy 4.0 server 二进制，用于 Android 屏幕采集与硬件编码。它遵循 Apache License 2.0，详见 [`THIRD_PARTY_NOTICES.md`](THIRD_PARTY_NOTICES.md) 和 [`third_party/SCRCPY-LICENSE`](third_party/SCRCPY-LICENSE)。

## 参与贡献

请阅读 [`CONTRIBUTING.md`](CONTRIBUTING.md)。提交问题时请附上 macOS 版本、手机型号、Android/HarmonyOS 版本、连接方式以及经过隐私处理的日志。

## License

项目原创代码采用 [MIT License](LICENSE)。第三方组件保留其各自许可证。
