# LinkDrop

**简体中文** | [English](README.en.md)

基于 **Tailscale 虚拟局域网 / 本地局域网** 的 Flutter 全端跨设备互联工具（Android / Linux / Windows / macOS / iOS）。

## 核心特性

- **富媒体跨端剪贴板（文字 + 截图/图片 + 复制的文件 ≤ 500 MB）**：
  - 电脑端内置免依赖原生剪贴板引擎（Linux X11 GTK3 / Wayland、Windows PowerShell WinForms、macOS osascript），支持网页复制按钮、文本框 `Ctrl+C`、截图自动推送以及文件管理器复制文件自动同步。
  - 手机端收到电脑截图后自动入系统相册（`Pictures/LinkDrop`，微信点 `+` 秒弹「你可能要发送的图片」），并弹出自定义全宽悬浮卡片，右侧提供 **分享箭头 / 永久保存 / 删除** 三个快捷按钮。
- **文件接收先询问、后下载（零误传流量）**：
  - 电脑复制或发来文件时先发送轻量元数据通知（`POST /api/v1/files/offer`），手机通知栏弹出 **接收 / 忽略** 快捷卡片，点击「接收」后才开始流式拉取（可在设置中切换）。
- **临时截图智能清理与免打扰**：
  - 支持 **「分享后自动删除」**（仅在真正选定分享目标后清理，取消分享不误删）与 **「临时截图保留上限」**（默认保留最近 10 张，可调 `5 / 10 / 20 / 50 / 不限`）；点击「保存」即可永久保留到本地相册，不受上限与分享删除影响。
  - 弹窗「删除」菜单支持 **截图免打扰**（未来 `10 分钟 / 30 分钟 / 60 分钟 / 一天` 内暂停接收电脑截图），在软件内可随时一键取消限制。
- **安卓系统深度集成（免 Root）**：
  - **系统分享菜单**：在相册、微信文件里点 **「分享 → LinkDrop」** 秒发到电脑。
  - **任意应用选字直推（`ACTION_PROCESS_TEXT`）**：在浏览器、备忘录等任意应用长按选中文字，点浮窗菜单的 **「推给电脑」** 0.2 秒直发电脑，无需切换应用。
  - **快捷磁贴 + 常驻通知一键推送**：支持下拉控制中心磁贴 / 点击常驻通知反向推送手机剪贴板，切回前台自动补推。
  - **SAF 目录持久化保存**：通过系统目录选择器（`ACTION_OPEN_DOCUMENT_TREE`）直接写入 `Download` 等自定义目录，适配 Android 11–15+。
- **三层防回环保护**：
  - 软件内点击复制不触发再广播；Linux GTK3 写入采用 X11 同步 + `READY` 握手与代数锁；按来源设备追踪文本/图片/文件，自动同步绝不将收到的内容反弹回原发送设备。
- **按设备精细权限控制 & 暖灰毛玻璃全端 UI**：
  - 为每台设备独立配置「允许收文件 / 发出剪贴板 / 接收剪贴板」，桌面端采用毛玻璃侧边栏，移动端采用底部悬浮胶囊导航。
- **Tailscale 原生友好 & Hub 自动中转（跨网 / 双手机互传）**：
  - 桌面端支持一键读取本机 `tailscale status --json` 导入设备；自动过滤 `tun0`/`172.19.0.1` 等 VPN 虚拟网卡地址防止自环；支持 `linkdrop://pair?...` 一键双向配对与 Token 校验。
  - 内置 **Hub 自动中转模式**：提供零依赖轻量中转服务端 [`server/linkdrop_hub.js`](server/linkdrop_hub.js)（Node.js 16+，约 12 MB 内存，仅监听 Tailscale 网卡）；在校园网 AP 隔离、4G/5G 或双手机运行 Clash Meta 出站 Tailscale 时自动发现设备并中转剪贴板、原图/动态照片与文件，直连可用时仍优先直连。
  - 通过「传输」页或系统分享发送大文件不限大小、流式分块读写不爆内存；同时提供独立命令行 + 本地 Web 控制台 `bin/linkdrop_server.dart`。

## 快速开始

### 1. 电脑端接收与发送（内置 Web 控制台 + 双向系统剪贴板）
```bash
# 首次运行自动生成高强度随机口令并保存在 ~/.linkdrop_cli_token（0600 权限）
dart run bin/linkdrop_server.dart --port 53320
# 如仅希望监听 Tailscale 网卡，可加 --bind tailscale
```
启动后会同时：
- 打印本机 `linkdrop://pair?...` 配对链接（手机端粘贴添加后自动触发**双向配对**，手机立即出现在电脑端）；
- 在本机开启受 `Host` / `Origin` / `Sec-Fetch-Site` + 一次性会话 `X-Console-Token` 保护的可视化控制台 **`http://127.0.0.1:53320/`**，可直接拖拽文件发往手机、收发剪贴板；
- 自动对接系统剪贴板（Linux / Windows / macOS）：手机推过来的文本直接 `Ctrl+V` 即可粘贴，电脑 `Ctrl+C` 自动推送到手机。

### 1.5 可选：自建 24 小时中转 Hub（解决双手机 / 校园网隔离 / 5G 互传）
```bash
# 在任意已加入 Tailscale 的 Linux 服务器上运行（仅绑定 Tailscale IP，零公网暴露）
node server/linkdrop_hub.js \
  --bind <你的 Tailscale IP> \
  --port 53320 \
  --name my-hub \
  --token-file /etc/linkdrop-hub/token
```
启动后会打印一条 `linkdrop://hub?...` 链接，在各台设备的 **设置 → 中转 Hub**（或「设备 → 添加」）粘贴即可自动发现同 Hub 下的全部设备并在直连不可达时自动中转；同时 Hub 内置移动端网页版（PWA，`http://<Hub IP>:53320/`）和免 JSON 转义的快捷接口（`/api/v1/quick/file`、`/api/v1/quick/text`），iPhone 可直接在 Safari「添加到主屏幕」并通过「快捷指令」接入系统分享菜单，免签名永久使用。

### 2. 构建 Android APK
```bash
flutter pub get
flutter build apk --release
# 产物位置：build/app/outputs/flutter-apk/app-release.apk
```
> 正式自签名发布：在 `android/key.properties`（已被 `.gitignore` 忽略）中填写 `storeFile`、`storePassword`、`keyAlias`、`keyPassword` 后，release 构建会自动使用你的正式签名密钥；未提供该文件时自动回退 debug 签名以便开箱编译。

### 3. 构建 Linux 桌面端（Ubuntu/Debian）
```bash
sudo apt install -y clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev
flutter build linux --release
```

### 4. 构建 Windows 桌面端
```powershell
flutter pub get
flutter build windows --release
```

### 5. 全平台自动构建（GitHub Actions）
已内置 [`.github/workflows/build.yml`](.github/workflows/build.yml)：
- 每次推送到 `main`：自动运行静态检查与单元测试，并构建 **Android APK / Linux / Windows**；
- 手动触发（`workflow_dispatch`）或推送版本 tag（`v*`）：额外构建 **macOS / iOS（未签名）**。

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

## 安全说明 & 开源协议
- **传输加密**：LinkDrop 协议本身为明文 HTTP，设计用于 **Tailscale（WireGuard 端到端加密）** 等可信私有虚拟内网；请勿在不受信任的公共 Wi-Fi 上裸跑非 Tailscale 地址。
- **开源协议**：本项目基于 [MIT License](LICENSE) 开源。
