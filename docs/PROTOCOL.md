# LinkDrop Protocol v1

LinkDrop is a peer-to-peer cross-device sharing app designed to run directly over Tailscale (`100.x.y.z`) or local LAN IPs. Every device runs an embedded HTTP + WebSocket server (default port `53320`).

## Authentication

Protected endpoints require the header:

```
X-LinkDrop-Token: <shared_token>
```

Each device generates its own random token on first launch (editable in Settings) and shares a pairing URI:

```
linkdrop://pair?name=<url-encoded>&host=<ip>&port=53320&token=<token>&platform=<android|ios|windows|macos|linux>&id=<deviceId>
```

## Endpoints

### 1. `GET /api/v1/info`
Health check, latency probe, and basic capability discovery.

Response (`200 OK`):
```json
{
  "deviceId": "dev-...",
  "deviceName": "My Linux PC",
  "platform": "linux",
  "version": "1.0.0",
  "port": 53320,
  "acceptingFiles": true,
  "acceptingClipboard": true
}
```

### 2. `POST /api/v1/files/upload`
Streams raw file bytes directly in the HTTP request body (constant memory usage, suitable for multi-GB videos).

Required headers:
- `X-LinkDrop-Token`: receiver token
- `X-LinkDrop-Sender-Id`: sender `deviceId`
- `X-LinkDrop-Sender-Name`: URI-encoded sender device name
- `X-LinkDrop-File-Name`: URI-encoded original filename
- `X-LinkDrop-File-Size`: byte length (integer string)
- `X-LinkDrop-Mime-Type`: MIME type (e.g. `image/jpeg`, `application/octet-stream`)

Response (`200 OK`):
```json
{
  "ok": true,
  "fileName": "photo.jpg",
  "savedPath": "/home/user/Downloads/LinkDrop/photo.jpg",
  "bytesReceived": 1048576,
  "sha256": "..."
}
```

Error codes:
- `401 Unauthorized`: missing or invalid `X-LinkDrop-Token`
- `403 Forbidden`: receiver disabled file reception globally or for this sender

### 3. `POST /api/v1/clipboard`
Pushes a clipboard update to the receiver.

Headers:
- `X-LinkDrop-Token`: receiver token

Body:
```json
{
  "id": "clip-1734864000000",
  "originDeviceId": "dev-sender",
  "originDeviceName": "My Phone",
  "contentType": "text/plain",
  "text": "Hello from Android",
  "sha256": "...",
  "timestampMs": 1734864000000
}
```

Loop prevention:
- Receiver checks `originDeviceId != selfDeviceId` and deduplicates against recent `sha256` hashes before applying to the system clipboard.
- Permission gate: if global receive-clipboard or per-device `receiveClipboard` is off, returns `403 Forbidden`.

### 4. `GET /api/v1/ws`
Optional WebSocket channel (`?token=<token>&senderId=<id>`) for real-time event notifications and future live bidirectional streaming.
