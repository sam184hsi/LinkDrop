# LinkDrop

基于 **Tailscale 虚拟局域网 / 本地局域网** 的 Flutter 全端跨设备互联工具（Android / iOS / Windows / macOS / Linux）。

## 核心特性

- **富媒体跨端剪贴板（文字 + 截图/图片 + 复制的文件 ≤50MB）**：
  - 电脑端内置跨平台原生剪贴板引擎（Linux GTK3 / Wayland、Windows PowerShell WinForms、macOS osascript），支持网页复制、文本框 `Ctrl+C`、截图自动推送以及文件管理器复制文件自动同步。
  - 手机端收到电脑截图后自动入系统相册（`Pictures/LinkDrop`，微信点 `+` 秒弹「你可能要发送的图片」），并弹出自定义全宽悬浮卡片，右侧提供 **分享箭头 / 永久保存 / 删除** 三个快捷按钮。
- **临时截图智能清理**：支持 **「分享后自动删除」**（仅在真正选定分享目标后清理，取消不误删）与 **「临时截图保留上限」**（默认保留最近 10 张，可调 5/10/20/50/不限）；点击「保存」即可永久保留到本地相册，不受上限和分享删除影响。
- **安卓系统「分享菜单」+ 快捷磁贴**：在相册、微信文件里点 **「分享 → LinkDrop」** 秒发到电脑；支持控制中心磁贴 / 常驻通知一键反向推送手机剪贴板。
- **Android SAF 目录持久化保存（免 Root）**：通过系统目录选择器（`ACTION_OPEN_DOCUMENT_TREE`）将接收文件直接写入 `Download` 等自定义目录，完全适配 Android 11–15+。
- **按设备精细权限控制 & 暖灰毛玻璃全端 UI**：为每台设备独立配置「允许收文件 / 发出剪贴板 / 接收剪贴板」，桌面端自带毛玻璃侧边栏，移动端采用底部悬浮胶囊导航。
- **Tailscale 原生友好**：桌面端支持一键读取本机 `tailscale status --json` 导入设备列表；跨端支持 `linkdrop://pair?...` 一键双向配对与 Token 校验。
- **纯 Dart 流式传输内核**：大文件/视频流式分块读写，不爆内存；同时提供独立命令行 + 本地 Web 控制台 `bin/linkdrop_server.dart`。

## 快速开始

### 1. 电脑端接收与发送（内置 Web 控制台 + 双向系统剪贴板）
```bash
dart run bin/linkdrop_server.dart --port 53320 --token mylinkdrop
```
启动后会同时：
- 打印本机 `linkdrop://pair?...` 配对链接（手机端粘贴添加后自动触发**双向配对**，手机立即出现在电脑端）；
- 在本机开启可视化控制台 **`http://127.0.0.1:53320/`**，可直接拖拽文件发往手机、收发剪贴板；
- 自动对接系统剪贴板（Linux / Windows / macOS）：手机推过来的文本直接 `Ctrl+V` 即可粘贴，电脑 `Ctrl+C` 自动推送到手机。

### 2. 构建 Android APK
```bash
flutter pub get
flutter build apk --release
# 产物位置：build/app/outputs/flutter-apk/app-release.apk
```

### 3. 构建 Linux 桌面端（Ubuntu/Debian）
```bash
sudo apt install -y clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev
flutter build linux --release
```

### 4. 全平台自动构建（GitHub Actions）
已内置 `.github/workflows/build.yml`，推送到 GitHub 后自动构建 **Android APK / Linux / Windows / macOS / iOS**。

## 端口与防火墙说明
默认监听 **`TCP 53320`**（可在设置中修改）：
- **Windows（仅对 Tailscale 网段放行）**：
  ```powershell
  New-NetFirewallRule -DisplayName "Allow LinkDrop on Tailscale" -Direction Inbound -Protocol TCP -LocalPort 53320 -RemoteAddress 100.64.0.0/10 -Action Allow
  ```
- **Ubuntu UFW**：
  ```bash
  sudo ufw allow in on tailscale0 to any port 53320 proto tcp
  ```
