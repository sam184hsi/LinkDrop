# LinkDrop

[简体中文](README.md) | **English**

A cross-platform peer-to-peer file and rich clipboard sync app built with **Flutter**, designed for **Tailscale** virtual LANs and local networks across **Android, Linux, Windows, macOS, and iOS**.

## Key Features

- **Rich Cross-Device Clipboard (Text + Screenshots/Images + Copied Files ≤ 500 MB)**
  - Native desktop clipboard engine with zero extra runtime packages: **Linux X11 (GTK3/GdkPixbuf via Python `ctypes`)**, **Linux Wayland (`wl-clipboard`)**, **Windows (PowerShell WinForms)**, and **macOS (`osascript` / `pbcopy`)**. Supports `Ctrl+C`, website copy buttons, screenshots, and file copies from file managers.
  - Incoming PC screenshots on Android are saved directly to `Pictures/LinkDrop` via `MediaStore` (instantly surfaced in chat apps) and shown in a custom full-width floating notification pill with **Share**, **Save Permanently**, and **Delete** buttons.
- **Metadata-Only File Offer Confirmation (Zero Wasted Bandwidth)**
  - When copying or sending a file from desktop to Android, LinkDrop sends a lightweight metadata offer first (`POST /api/v1/files/offer`) and displays an **Accept / Decline** notification bar card. File bytes are streamed only after you tap Accept (configurable in Settings).
- **Smart Temporary Screenshot Lifecycle & Timed Mute**
  - **Delete After Share**: automatically cleans up temporary screenshots after you actually complete sharing (cancelling the share sheet does not delete).
  - **Rolling Retention Cap**: keeps the latest N temporary screenshots (default `10`, configurable `5 / 10 / 20 / 50 / Unlimited`). Tapping **Save** permanently exempts a photo from both the cap and delete-after-share.
  - **Timed Screenshot Mute**: pause incoming screenshots for `10m / 30m / 60m / 24h` right from the notification's delete menu, with one-tap resume inside the app.
- **Android System Integration (No Root Required)**
  - **Share Menu (`ACTION_SEND` / `ACTION_SEND_MULTIPLE` / `ACTION_VIEW`)**: share photos, videos, or documents from Gallery/WeChat/Files directly to paired computers.
  - **Text Selection Menu (`ACTION_PROCESS_TEXT`)**: select text in any app and tap **"推给电脑" (Push to PC)** to send it straight to your computer without leaving the current app.
  - **Quick Settings Tile & Persistent Notification**: one-tap 0.2s clipboard push from anywhere on Android 10–15+.
  - **SAF Persistent Storage**: choose any user folder (e.g. `Download`) via `ACTION_OPEN_DOCUMENT_TREE` on Android 11–15+.
- **Three-Layer Echo / Loop Prevention**
  - In-app copy actions never re-broadcast, Linux GTK3 writes use an explicit X11 sync + `READY` handshake with generation epochs, and origin-device tracking ensures received text, images, and files are never bounced back to their sender during auto-sync.
- **Tailscale-Native Discovery & Hub Auto-Relay (Phone ↔ Phone Across NAT / Isolated Wi-Fi)**
  - Desktop clients can import peers directly from `tailscale status --json`; automatically filters virtual VPN/TUN interfaces (such as Clash `tun0` / `172.19.0.1`) to avoid self-looping; supports one-click `linkdrop://pair?...` pairing.
  - Includes a zero-dependency Relay Hub ([`server/linkdrop_hub.js`](server/linkdrop_hub.js), Node.js 16+, ~12 MB RAM, bindable strictly to your Tailscale IP) for automatic peer discovery and fallback relay of clipboard, photos/motion photos, and files whenever direct TCP isn't possible (e.g. outbound-only Clash Meta Tailscale, AP-isolated campus Wi-Fi, or 4G/5G).
- **Streaming Dart Core + Standalone CLI / Local Web Console**
  - Large files (no hard size limit via the Transfer tab or Share menu) stream in chunks without buffering in memory. Includes a headless/local web console at `bin/linkdrop_server.dart`.

## Quick Start

### 1. Desktop CLI + Local Web Console (Optional Alternative to GUI)
```bash
# Automatically generates a random high-entropy token saved to ~/.linkdrop_cli_token (chmod 600)
dart run bin/linkdrop_server.dart --port 53320
# To bind strictly to your Tailscale interface, pass --bind tailscale
```
Once started, it:
- Prints a `linkdrop://pair?...` pairing URI (pasting it on your phone triggers automatic **bidirectional pairing**);
- Serves a local-only Web Console at **`http://127.0.0.1:53320/`** protected by strict `Host` / `Origin` / `Sec-Fetch-Site` validation and a per-session `X-Console-Token` against CSRF and DNS rebinding;
- Hooks directly into your OS clipboard (Linux / Windows / macOS) for bidirectional text, screenshot, and file sync.

### 1.5 Optional: 24/7 Self-Hosted Relay Hub (Phone ↔ Phone / Isolated Wi-Fi / 5G)
```bash
# Run on any Tailscale-connected Linux VPS (bind strictly to your Tailscale IP)
node server/linkdrop_hub.js \
  --bind <your-tailscale-ip> \
  --port 53320 \
  --name my-hub \
  --token-file /etc/linkdrop-hub/token
```
Paste the printed `linkdrop://hub?...` URI into **Settings → Relay Hub** (or **Devices → Add**) on each device for instant peer discovery and automatic fallback relay. The Hub also serves a built-in mobile Web PWA (`http://<hub-ip>:53320/`) and Shortcuts-friendly endpoints (`/api/v1/quick/file`, `/api/v1/quick/text`), so iPhone/iPad can use LinkDrop via Safari "Add to Home Screen" and iOS Shortcuts Share Sheet with zero sideloading or 7-day re-signing.

### 2. Build Android APK
```bash
flutter pub get
flutter build apk --release
# Output: build/app/outputs/flutter-apk/app-release.apk
```
> Formal release signing: create `android/key.properties` (git-ignored) with `storeFile`, `storePassword`, `keyAlias`, and `keyPassword`. Release builds automatically use it when present and fall back to debug signing otherwise.

### 3. Build Linux Desktop (Ubuntu / Debian)
```bash
sudo apt install -y clang cmake ninja-build pkg-config libgtk-3-dev liblzma-dev
flutter build linux --release
```

### 4. Build Windows Desktop
```powershell
flutter pub get
flutter build windows --release
```

### 5. Automated CI Builds (GitHub Actions)
[`.github/workflows/build.yml`](.github/workflows/build.yml) runs analysis, unit tests, and release builds automatically:
- **Every push to `main`**: Analyze & Test + **Android APK / Linux / Windows** artifacts.
- **Manual dispatch (`workflow_dispatch`) or version tags (`v*`)**: additionally builds **macOS** and **iOS (unsigned)**.

## Platform Notes

- **Linux / Windows / macOS**: Full background clipboard monitoring and native desktop UI. *(On macOS, disable App Sandbox in `macos/Runner/Release.entitlements` for personal non-App-Store distribution if using `osascript` / `tailscale` CLI.)*
- **Android**: Uses a foreground data-sync service to stay reachable in the background. Because Android 10+ restricts background clipboard reads, phone → PC sync works via **Text Selection (`ACTION_PROCESS_TEXT`)**, **Quick Settings Tile / Notification tap**, or **automatically upon returning to LinkDrop**.
- **iOS / iPadOS**: Works in the foreground for file transfers and text clipboard sync; iOS suspends background sockets after ~30 seconds and requires Xcode signing for physical devices.

## Port & Firewall

Default listening port is **`TCP 53320`** (configurable in Settings):

- **Windows (allow Tailscale CGNAT subnet only)**:
  ```powershell
  New-NetFirewallRule -DisplayName "Allow LinkDrop on Tailscale" -Direction Inbound -Protocol TCP -LocalPort 53320 -RemoteAddress 100.64.0.0/10 -Action Allow
  ```
- **Ubuntu UFW**:
  ```bash
  sudo ufw allow in on tailscale0 to any port 53320 proto tcp
  ```

## Security & License

- **Transport Security**: LinkDrop speaks plain HTTP and is intended for **Tailscale** (WireGuard end-to-end encrypted) or trusted private networks. Avoid sending sensitive data over untrusted public Wi-Fi outside Tailscale.
- **License**: Released under the [MIT License](LICENSE).
