#!/usr/bin/env node
'use strict';

/**
 * LinkDrop Standalone Relay Hub + Mobile Web PWA + iOS Shortcuts API
 * (Zero external dependencies, Node.js 16+).
 *
 * Bridges LinkDrop mobile, web/PWA (iPhone/iPad), and desktop peers that cannot
 * accept inbound TCP connections (e.g. Clash Meta outbound-only Tailscale,
 * AP-isolated campus Wi-Fi, CGNAT, or cellular networks).
 *
 * Usage:
 *   node server/linkdrop_hub.js \
 *     --bind 100.x.y.z \
 *     --port 53320 \
 *     --name my-hub \
 *     --token-file /etc/linkdrop-hub/token \
 *     --max-file-mb 512 \
 *     --max-spool-mb 2048
 */

const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const os = require('os');
const path = require('path');

const WS_GUID = '258EAFA5-E914-47DA-95CA-C5AB0DC85B11';
const RELAY_TTL_MS = 15 * 60 * 1000; // 15 minutes
const POST_DOWNLOAD_CLEANUP_MS = 90 * 1000; // 90 seconds
const BROADCAST_POST_DOWNLOAD_MS = 3 * 60 * 1000; // 3 minutes for multi-target
const MAX_WS_MESSAGE_BYTES = 1024 * 1024; // 1 MB
const MAX_JSON_BODY_BYTES = 1024 * 1024; // 1 MB
const MAX_INBOX_CLIPS = 20;

function parseArgs(argv) {
  const opts = {
    bind: '127.0.0.1',
    port: 53320,
    name: os.hostname() || 'LinkDrop Hub',
    token: process.env.LINKDROP_HUB_TOKEN || '',
    tokenFile: process.env.LINKDROP_HUB_TOKEN_FILE || '',
    spoolDir: path.join(os.tmpdir(), 'linkdrop-hub-spool'),
    maxFileMb: 512,
    maxSpoolMb: 2048,
  };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    const next = () => (i + 1 < argv.length ? argv[++i] : '');
    if (a === '--bind') opts.bind = next().trim() || opts.bind;
    else if (a === '--port') {
      const parsed = parseInt(next(), 10);
      if (Number.isInteger(parsed) && parsed >= 0 && parsed <= 65535) {
        opts.port = parsed;
      }
    }
    else if (a === '--name') opts.name = next().trim() || opts.name;
    else if (a === '--token') opts.token = next().trim();
    else if (a === '--token-file') opts.tokenFile = next().trim();
    else if (a === '--spool-dir') opts.spoolDir = next().trim() || opts.spoolDir;
    else if (a === '--max-file-mb') opts.maxFileMb = parseInt(next(), 10) || opts.maxFileMb;
    else if (a === '--max-spool-mb') opts.maxSpoolMb = parseInt(next(), 10) || opts.maxSpoolMb;
  }
  return opts;
}

function generateSecureToken(length = 24) {
  const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
  const bytes = crypto.randomBytes(length * 2);
  let out = '';
  for (let i = 0; i < bytes.length && out.length < length; i++) {
    out += chars[bytes[i] % chars.length];
  }
  return out;
}

function loadOrCreateToken(opts) {
  if (opts.token) return opts.token;
  if (opts.tokenFile) {
    try {
      if (fs.existsSync(opts.tokenFile)) {
        const existing = fs.readFileSync(opts.tokenFile, 'utf8').trim();
        if (existing) return existing;
      }
    } catch (_) {}
    const created = generateSecureToken(24);
    try {
      fs.mkdirSync(path.dirname(opts.tokenFile), { recursive: true });
      fs.writeFileSync(opts.tokenFile, `${created}\n`, { mode: 0o600 });
      fs.chmodSync(opts.tokenFile, 0o600);
    } catch (err) {
      console.error(`[warn] failed to persist token file: ${err.message}`);
    }
    return created;
  }
  return generateSecureToken(24);
}

function constantTimeEquals(a, b) {
  const ba = Buffer.from(String(a || ''), 'utf8');
  const bb = Buffer.from(String(b || ''), 'utf8');
  if (ba.length !== bb.length) {
    crypto.timingSafeEqual(Buffer.alloc(32), Buffer.alloc(32));
    return false;
  }
  if (ba.length === 0) return true;
  return crypto.timingSafeEqual(ba, bb);
}

function safeDecodeComponent(raw) {
  if (!raw) return '';
  try {
    return decodeURIComponent(String(raw));
  } catch (_) {
    return String(raw);
  }
}

function sanitizeFileName(raw) {
  const decoded = safeDecodeComponent(raw);
  let base = path.basename(decoded.replace(/\\/g, '/')).trim();
  base = base.replace(/[\x00-\x1f<>:"/\\|?*]/g, '_');
  if (!base || base === '.' || base === '..') {
    base = `linkdrop_${Date.now()}.bin`;
  }
  return base;
}

function guessExtFromMime(mime) {
  const m = String(mime || '').toLowerCase().split(';')[0].trim();
  if (m === 'image/jpeg' || m === 'image/jpg') return '.jpg';
  if (m === 'image/png') return '.png';
  if (m === 'image/webp') return '.webp';
  if (m === 'image/heic' || m === 'image/heif') return '.heic';
  if (m === 'image/gif') return '.gif';
  if (m === 'video/mp4') return '.mp4';
  if (m === 'video/quicktime') return '.mov';
  if (m === 'application/pdf') return '.pdf';
  if (m === 'application/zip') return '.zip';
  if (m === 'text/plain') return '.txt';
  return '';
}

function detectMagicFileType(headBuf) {
  if (!headBuf || headBuf.length < 4) return null;
  if (headBuf[0] === 0xff && headBuf[1] === 0xd8 && headBuf[2] === 0xff) {
    return { ext: '.jpg', mime: 'image/jpeg' };
  }
  if (
    headBuf[0] === 0x89 &&
    headBuf[1] === 0x50 &&
    headBuf[2] === 0x4e &&
    headBuf[3] === 0x47
  ) {
    return { ext: '.png', mime: 'image/png' };
  }
  if (
    headBuf[0] === 0x25 &&
    headBuf[1] === 0x50 &&
    headBuf[2] === 0x44 &&
    headBuf[3] === 0x46
  ) {
    return { ext: '.pdf', mime: 'application/pdf' };
  }
  if (
    headBuf.length >= 12 &&
    headBuf.subarray(0, 4).toString('ascii') === 'RIFF' &&
    headBuf.subarray(8, 12).toString('ascii') === 'WEBP'
  ) {
    return { ext: '.webp', mime: 'image/webp' };
  }
  if (
    headBuf.length >= 12 &&
    headBuf.subarray(4, 8).toString('ascii') === 'ftyp'
  ) {
    const brand = headBuf.subarray(8, 12).toString('ascii').toLowerCase();
    if (brand.startsWith('heic') || brand.startsWith('heix') || brand.startsWith('mif1')) {
      return { ext: '.heic', mime: 'image/heic' };
    }
    if (brand === 'qt  ') {
      return { ext: '.mov', mime: 'video/quicktime' };
    }
    return { ext: '.mp4', mime: 'video/mp4' };
  }
  if (headBuf[0] === 0x50 && headBuf[1] === 0x4b && headBuf[2] === 0x03 && headBuf[3] === 0x04) {
    return { ext: '.zip', mime: 'application/zip' };
  }
  return null;
}

function encodeWsFrame(opcode, payloadBuf) {
  const payload = Buffer.isBuffer(payloadBuf)
    ? payloadBuf
    : Buffer.from(String(payloadBuf || ''), 'utf8');
  const len = payload.length;
  let header;
  if (len < 126) {
    header = Buffer.alloc(2);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = len;
  } else if (len < 65536) {
    header = Buffer.alloc(4);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 126;
    header.writeUInt16BE(len, 2);
  } else {
    header = Buffer.alloc(10);
    header[0] = 0x80 | (opcode & 0x0f);
    header[1] = 127;
    header.writeBigUInt64BE(BigInt(len), 2);
  }
  return Buffer.concat([header, payload]);
}

class WsClient {
  constructor(socket, { id, name, platform, onMessage, onClose }) {
    this.socket = socket;
    this.id = id;
    this.name = name || id;
    this.platform = platform || 'unknown';
    this.connectedAtMs = Date.now();
    this.lastActivityMs = Date.now();
    this.closed = false;
    this._buf = Buffer.alloc(0);
    this._fragChunks = [];
    this._fragOpcode = 0;
    this._onMessage = onMessage;
    this._onClose = onClose;

    socket.setNoDelay(true);
    socket.on('data', (chunk) => this._onData(chunk));
    socket.on('error', () => this.close());
    socket.on('close', () => this._handleClosed());
    socket.on('end', () => this.close());
  }

  sendJson(obj) {
    return this.sendText(JSON.stringify(obj));
  }

  sendText(text) {
    if (this.closed || this.socket.destroyed) return false;
    try {
      this.socket.write(encodeWsFrame(0x1, Buffer.from(text, 'utf8')));
      return true;
    } catch (_) {
      this.close();
      return false;
    }
  }

  sendPing(payload = Buffer.alloc(0)) {
    if (this.closed || this.socket.destroyed) return false;
    try {
      this.socket.write(encodeWsFrame(0x9, payload));
      return true;
    } catch (_) {
      this.close();
      return false;
    }
  }

  sendPong(payload = Buffer.alloc(0)) {
    if (this.closed || this.socket.destroyed) return false;
    try {
      this.socket.write(encodeWsFrame(0xa, payload));
      return true;
    } catch (_) {
      this.close();
      return false;
    }
  }

  close() {
    if (this.closed) return;
    this.closed = true;
    try {
      if (!this.socket.destroyed) {
        this.socket.write(encodeWsFrame(0x8, Buffer.alloc(0)));
        this.socket.end();
      }
    } catch (_) {}
    try {
      this.socket.destroy();
    } catch (_) {}
    this._handleClosed();
  }

  _handleClosed() {
    if (!this._closeFired) {
      this._closeFired = true;
      this.closed = true;
      if (this._onClose) this._onClose(this);
    }
  }

  _onData(chunk) {
    this.lastActivityMs = Date.now();
    this._buf = this._buf.length === 0 ? chunk : Buffer.concat([this._buf, chunk]);
    if (this._buf.length > MAX_WS_MESSAGE_BYTES * 2) {
      this.close();
      return;
    }

    while (this._buf.length >= 2) {
      const b0 = this._buf[0];
      const b1 = this._buf[1];
      const fin = (b0 & 0x80) !== 0;
      const opcode = b0 & 0x0f;
      const masked = (b1 & 0x80) !== 0;
      let payloadLen = b1 & 0x7f;
      let offset = 2;

      if (payloadLen === 126) {
        if (this._buf.length < 4) return;
        payloadLen = this._buf.readUInt16BE(2);
        offset = 4;
      } else if (payloadLen === 127) {
        if (this._buf.length < 10) return;
        const bigLen = this._buf.readBigUInt64BE(2);
        if (bigLen > BigInt(MAX_WS_MESSAGE_BYTES)) {
          this.close();
          return;
        }
        payloadLen = Number(bigLen);
        offset = 10;
      }

      if (payloadLen > MAX_WS_MESSAGE_BYTES) {
        this.close();
        return;
      }

      const maskLen = masked ? 4 : 0;
      if (this._buf.length < offset + maskLen + payloadLen) return;

      let maskKey = null;
      if (masked) {
        maskKey = this._buf.subarray(offset, offset + 4);
        offset += 4;
      }

      const rawPayload = Buffer.from(this._buf.subarray(offset, offset + payloadLen));
      this._buf = this._buf.subarray(offset + payloadLen);

      if (maskKey) {
        for (let i = 0; i < rawPayload.length; i++) {
          rawPayload[i] ^= maskKey[i & 3];
        }
      }

      if (opcode === 0x8) {
        this.close();
        return;
      }
      if (opcode === 0x9) {
        this.sendPong(rawPayload);
        continue;
      }
      if (opcode === 0xa) {
        continue;
      }

      if (opcode === 0x1 || opcode === 0x2) {
        if (fin) {
          if (opcode === 0x1 && this._onMessage) {
            this._onMessage(this, rawPayload.toString('utf8'));
          }
        } else {
          this._fragOpcode = opcode;
          this._fragChunks = [rawPayload];
        }
      } else if (opcode === 0x0 && this._fragOpcode !== 0) {
        this._fragChunks.push(rawPayload);
        const total = this._fragChunks.reduce((acc, b) => acc + b.length, 0);
        if (total > MAX_WS_MESSAGE_BYTES) {
          this.close();
          return;
        }
        if (fin) {
          const full = Buffer.concat(this._fragChunks);
          const op = this._fragOpcode;
          this._fragChunks = [];
          this._fragOpcode = 0;
          if (op === 0x1 && this._onMessage) {
            this._onMessage(this, full.toString('utf8'));
          }
        }
      }
    }
  }
}

const PWA_ICON_SVG = `<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 1024 1024">
  <defs>
    <linearGradient id="bg2" x1="0" y1="0" x2="0" y2="1">
      <stop offset="0%" stop-color="#232732"/>
      <stop offset="50%" stop-color="#171A21"/>
      <stop offset="100%" stop-color="#101218"/>
    </linearGradient>
    <radialGradient id="sheen2" cx="50%" cy="0%" r="74%">
      <stop offset="0%" stop-color="#FFFFFF" stop-opacity="0.11"/>
      <stop offset="100%" stop-color="#FFFFFF" stop-opacity="0"/>
    </radialGradient>
    <linearGradient id="silver2" gradientUnits="userSpaceOnUse" x1="240" y1="280" x2="780" y2="540">
      <stop offset="0%" stop-color="#FFFFFF"/>
      <stop offset="100%" stop-color="#C8D2E1"/>
    </linearGradient>
    <linearGradient id="iceblue2" gradientUnits="userSpaceOnUse" x1="780" y1="740" x2="240" y2="480">
      <stop offset="0%" stop-color="#79B8FF"/>
      <stop offset="100%" stop-color="#3574F7"/>
    </linearGradient>
  </defs>
  <rect width="1024" height="1024" fill="url(#bg2)"/>
  <rect width="1024" height="1024" fill="url(#sheen2)"/>
  <rect x="136" y="136" width="752" height="752" rx="188" fill="none" stroke="#FFFFFF" stroke-opacity="0.06" stroke-width="4"/>
  <g transform="rotate(-45 512 512)" fill="none" stroke-width="68" stroke-linecap="round" stroke-linejoin="round">
    <path d="M 272 414 L 716 414" stroke="url(#silver2)"/>
    <path d="M 606 304 L 728 414 L 606 524" stroke="url(#silver2)"/>
    <path d="M 752 610 L 308 610" stroke="url(#iceblue2)"/>
    <path d="M 418 500 L 296 610 L 418 720" stroke="url(#iceblue2)"/>
  </g>
</svg>`;

function buildManifestJson(hubName) {
  return JSON.stringify({
    name: `LinkDrop · ${hubName}`,
    short_name: 'LinkDrop',
    description: 'Tailscale cross-device clipboard, photo & file transfer',
    start_url: '/',
    scope: '/',
    display: 'standalone',
    background_color: '#101218',
    theme_color: '#171A21',
    icons: [
      {
        src: '/icon.svg',
        sizes: 'any',
        type: 'image/svg+xml',
        purpose: 'any maskable',
      },
    ],
  });
}

function buildPwaHtml(hubName) {
  const safeHubName = String(hubName || 'LinkDrop Hub')
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
  return `<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width,initial-scale=1,maximum-scale=1,user-scalable=no,viewport-fit=cover" />
<meta name="apple-mobile-web-app-capable" content="yes" />
<meta name="apple-mobile-web-app-status-bar-style" content="black-translucent" />
<meta name="apple-mobile-web-app-title" content="LinkDrop" />
<meta name="theme-color" content="#F3F4F6" media="(prefers-color-scheme: light)" />
<meta name="theme-color" content="#111215" media="(prefers-color-scheme: dark)" />
<link rel="manifest" href="/manifest.webmanifest" />
<link rel="icon" type="image/svg+xml" href="/icon.svg" />
<link rel="apple-touch-icon" href="/icon.svg" />
<title>LinkDrop · ${safeHubName}</title>
<style>
:root {
  --bg: #F2F3F5;
  --surface: rgba(255, 255, 255, 0.86);
  --surface-subtle: rgba(17, 24, 39, 0.045);
  --border: rgba(17, 24, 39, 0.08);
  --text: #141519;
  --text-2: #5C606C;
  --text-3: #8D92A0;
  --accent: #2563EB;
  --accent-soft: rgba(37, 99, 235, 0.12);
  --online: #16A34A;
  --online-soft: rgba(22, 163, 74, 0.12);
  --danger: #DC2626;
  --danger-soft: rgba(220, 38, 38, 0.11);
  --shadow: 0 8px 24px rgba(15, 23, 42, 0.06);
}
@media (prefers-color-scheme: dark) {
  :root {
    --bg: #111215;
    --surface: rgba(27, 29, 35, 0.88);
    --surface-subtle: rgba(255, 255, 255, 0.06);
    --border: rgba(255, 255, 255, 0.09);
    --text: #F4F5F7;
    --text-2: #A2A8B5;
    --text-3: #707685;
    --accent: #4F8BFF;
    --accent-soft: rgba(79, 139, 255, 0.16);
    --online: #22C55E;
    --online-soft: rgba(34, 197, 94, 0.16);
    --danger: #F87171;
    --danger-soft: rgba(248, 113, 113, 0.16);
    --shadow: 0 10px 28px rgba(0, 0, 0, 0.34);
  }
}
* { box-sizing: border-box; -webkit-tap-highlight-color: transparent; }
html, body {
  margin: 0; padding: 0;
  background: var(--bg); color: var(--text);
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "PingFang SC", "Segoe UI", sans-serif;
  -webkit-font-smoothing: antialiased;
}
body {
  padding-top: max(14px, env(safe-area-inset-top));
  padding-bottom: calc(92px + env(safe-area-inset-bottom));
}
.wrap { max-width: 560px; margin: 0 auto; padding: 0 16px; }
.topbar {
  display: flex; align-items: center; justify-content: space-between;
  padding: 6px 2px 14px;
}
.brand { display: flex; align-items: center; gap: 10px; }
.brand-icon {
  width: 34px; height: 34px; border-radius: 10px;
  overflow: hidden; background: #171A21;
  display: grid; place-items: center;
  box-shadow: 0 4px 12px rgba(0, 0, 0, 0.28);
  border: 1px solid rgba(255, 255, 255, 0.10);
}
.brand-icon img { width: 100%; height: 100%; display: block; }
.brand h1 { margin: 0; font-size: 18px; font-weight: 700; letter-spacing: -0.2px; }
.brand small { display: block; font-size: 11.5px; color: var(--text-2); margin-top: 1px; }
.pill {
  display: inline-flex; align-items: center; gap: 6px;
  padding: 5px 10px; border-radius: 999px; font-size: 12px; font-weight: 600;
  background: var(--surface); border: 1px solid var(--border); color: var(--text-2);
}
.dot { width: 7px; height: 7px; border-radius: 50%; background: var(--text-3); }
.dot.on { background: var(--online); box-shadow: 0 0 0 3px var(--online-soft); }
.card {
  background: var(--surface); border: 1px solid var(--border);
  border-radius: 20px; padding: 15px; margin-bottom: 14px;
  box-shadow: var(--shadow);
  backdrop-filter: blur(18px); -webkit-backdrop-filter: blur(18px);
}
.sec-title {
  display: flex; align-items: center; justify-content: space-between;
  font-size: 12.5px; font-weight: 700; color: var(--text-2);
  margin: 16px 4px 8px; letter-spacing: 0.2px;
}
.btn {
  appearance: none; border: 1px solid transparent; border-radius: 13px;
  padding: 11px 14px; font-size: 14px; font-weight: 600; cursor: pointer;
  display: inline-flex; align-items: center; justify-content: center; gap: 7px;
  background: var(--accent); color: #fff; transition: transform 0.08s ease, opacity 0.15s;
}
.btn:active { transform: scale(0.97); opacity: 0.88; }
.btn.secondary {
  background: var(--surface-subtle); color: var(--text); border-color: var(--border);
}
.btn.danger { background: var(--danger-soft); color: var(--danger); }
.btn.sm { padding: 7px 11px; font-size: 12.5px; border-radius: 10px; }
.btn:disabled { opacity: 0.45; cursor: not-allowed; }
.row { display: flex; gap: 10px; align-items: center; }
.row > .grow { flex: 1; min-width: 0; }
.input, textarea {
  width: 100%; padding: 11px 13px; border-radius: 13px;
  border: 1px solid var(--border); background: var(--surface-subtle);
  color: var(--text); font-size: 14.5px; font-family: inherit; outline: none;
}
.input:focus, textarea:focus { border-color: var(--accent); }
textarea { resize: vertical; min-height: 76px; }
.peer-chips { display: flex; flex-wrap: wrap; gap: 8px; }
.peer-chip {
  padding: 8px 12px; border-radius: 12px; font-size: 13px; font-weight: 600;
  background: var(--surface-subtle); color: var(--text); border: 1px solid var(--border);
  display: inline-flex; align-items: center; gap: 6px; cursor: pointer;
}
.peer-chip.active {
  background: var(--accent-soft); color: var(--accent); border-color: var(--accent);
}
.grid2 { display: grid; grid-template-columns: 1fr 1fr; gap: 10px; }
.action-tile {
  padding: 15px 13px; border-radius: 16px; border: 1px solid var(--border);
  background: var(--surface-subtle); text-align: left; cursor: pointer;
  color: var(--text); transition: transform 0.08s ease;
}
.action-tile.primary {
  background: linear-gradient(135deg, #2F6BFF, #1D4ED8);
  color: #fff; border-color: transparent;
}
.action-tile:active { transform: scale(0.98); }
.action-tile .t { font-size: 14.5px; font-weight: 700; display: block; margin-top: 6px; }
.action-tile .s { font-size: 11.5px; opacity: 0.78; display: block; margin-top: 2px; }
.item {
  padding: 12px 0; border-bottom: 1px solid var(--border);
}
.item:last-child { border-bottom: none; padding-bottom: 2px; }
.item:first-child { padding-top: 2px; }
.item-head { display: flex; align-items: center; justify-content: space-between; gap: 8px; }
.item-title {
  font-size: 14px; font-weight: 600; color: var(--text);
  overflow: hidden; text-overflow: ellipsis; white-space: nowrap;
}
.item-sub { font-size: 12px; color: var(--text-2); margin-top: 2px; }
.clip-box {
  margin-top: 7px; padding: 9px 11px; border-radius: 11px;
  background: var(--surface-subtle); font-size: 13.5px; line-height: 1.45;
  white-space: pre-wrap; word-break: break-word; max-height: 140px; overflow: auto;
}
.img-preview {
  width: 100%; max-height: 240px; object-fit: contain; border-radius: 12px;
  margin-top: 8px; background: var(--surface-subtle);
}
.progress-wrap { margin-top: 8px; }
.progress-bar {
  height: 5px; border-radius: 999px; background: var(--surface-subtle); overflow: hidden;
}
.progress-fill {
  height: 100%; background: var(--accent); width: 0%; transition: width 0.1s linear;
}
.progress-meta {
  display: flex; justify-content: space-between; margin-top: 5px;
  font-size: 11.5px; font-family: ui-monospace, SFMono-Regular, Menlo, monospace;
  color: var(--text-2);
}
.speed { color: var(--accent); font-weight: 700; }
.nav {
  position: fixed; left: 50%; transform: translateX(-50%);
  bottom: max(14px, env(safe-area-inset-bottom));
  display: flex; gap: 4px; padding: 5px; border-radius: 999px;
  background: var(--surface); border: 1px solid var(--border);
  box-shadow: 0 12px 32px rgba(0,0,0,0.18);
  backdrop-filter: blur(22px); -webkit-backdrop-filter: blur(22px);
  z-index: 30;
}
.nav button {
  border: none; background: transparent; color: var(--text-2);
  padding: 9px 18px; border-radius: 999px; font-size: 13.5px; font-weight: 600;
  cursor: pointer;
}
.nav button.active { background: var(--accent); color: #fff; }
.toast {
  position: fixed; left: 50%; top: max(18px, env(safe-area-inset-top));
  transform: translate(-50%, -120%); opacity: 0;
  background: rgba(20, 22, 27, 0.92); color: #fff;
  padding: 10px 16px; border-radius: 999px; font-size: 13px; font-weight: 600;
  box-shadow: 0 10px 24px rgba(0,0,0,0.28); transition: all 0.22s ease;
  z-index: 50; max-width: 90vw; white-space: nowrap; overflow: hidden; text-overflow: ellipsis;
}
.toast.show { transform: translate(-50%, 0); opacity: 1; }
.hidden { display: none !important; }
.mono { font-family: ui-monospace, SFMono-Regular, Menlo, monospace; font-size: 12px; word-break: break-all; }
.empty { text-align: center; padding: 24px 10px; color: var(--text-2); font-size: 13px; }
</style>
</head>
<body>
<div id="toast" class="toast"></div>
<div class="wrap">
  <div class="topbar">
    <div class="brand">
      <div class="brand-icon"><img src="/icon.svg" alt="LinkDrop" /></div>
      <div>
        <h1>LinkDrop</h1>
        <small id="hubSubtitle">${safeHubName} · Tailscale Hub</small>
      </div>
    </div>
    <div class="pill" id="connPill"><span class="dot" id="connDot"></span><span id="connText">未登录</span></div>
  </div>

  <!-- Login Card -->
  <div id="authCard" class="card">
    <div style="font-size:15.5px;font-weight:700;margin-bottom:6px">连接私有中转 Hub</div>
    <div style="font-size:12.5px;color:var(--text-2);margin-bottom:14px;line-height:1.45">
      输入 Hub 口令后即可自动发现同网的电脑和安卓手机。建议在 Safari 点底部分享 → <b>添加到主屏幕</b>，免签名永久使用。
    </div>
    <div style="margin-bottom:10px">
      <input id="loginName" class="input" placeholder="本机名称（如 iPhone）" />
    </div>
    <div style="margin-bottom:12px">
      <input id="loginToken" class="input mono" type="password" placeholder="输入 Hub 口令（或粘贴 linkdrop://hub?...）" />
    </div>
    <button id="loginBtn" class="btn" style="width:100%">登录并连接</button>
  </div>

  <!-- Main App -->
  <div id="mainApp" class="hidden">
    <!-- Tab: Transfer -->
    <div id="tabTransfer">
      <div class="sec-title">
        <span>目标设备</span>
        <span id="onlineCountText" style="font-weight:500">0 台在线</span>
      </div>
      <div class="card">
        <div id="peerChips" class="peer-chips">
          <span class="item-sub">正在等待其他设备上线...</span>
        </div>
      </div>

      <div class="grid2" style="margin-bottom:14px">
        <button class="action-tile primary" id="pickPhotoBtn">
          <span style="font-size:20px">🖼️</span>
          <span class="t">发送照片 / 视频</span>
          <span class="s">原图直传，支持多选</span>
        </button>
        <button class="action-tile" id="pickFileBtn">
          <span style="font-size:20px">📁</span>
          <span class="t">发送文件</span>
          <span class="s">文档、PDF、压缩包</span>
        </button>
      </div>
      <input id="photoInput" type="file" accept="image/*,video/*" multiple class="hidden" />
      <input id="fileInput" type="file" multiple class="hidden" />

      <div class="sec-title">
        <span>接收与传输队列</span>
        <button class="btn sm secondary" id="refreshInboxBtn">刷新</button>
      </div>
      <div id="transferList" class="card">
        <div class="empty">暂无文件记录<br/>电脑或小米手机发来的照片/文件会自动出现在这里</div>
      </div>
    </div>

    <!-- Tab: Clipboard -->
    <div id="tabClip" class="hidden">
      <div class="card">
        <div class="row" style="margin-bottom:10px">
          <button class="btn grow" id="quickReadClipBtn">📋 一键读取并推送剪贴板</button>
        </div>
        <textarea id="clipInput" placeholder="或在这里粘贴 / 输入文字，点下方发送给已选设备（默认全部在线设备）"></textarea>
        <div class="row" style="margin-top:10px">
          <button class="btn grow" id="sendTextBtn">推送文字</button>
          <button class="btn secondary" id="clearTextBtn">清空</button>
        </div>
      </div>

      <div class="sec-title">
        <span>剪贴板历史（点一下即可复制）</span>
        <span id="clipCountText">0</span>
      </div>
      <div id="clipList" class="card">
        <div class="empty">暂无剪贴板记录<br/>电脑复制文字后会自动推送到这里</div>
      </div>
    </div>

    <!-- Tab: Shortcuts & Settings -->
    <div id="tabSetup" class="hidden">
      <div class="card">
        <div style="font-size:15px;font-weight:700;margin-bottom:8px">⚡ iPhone 快捷指令（接入系统分享菜单）</div>
        <div style="font-size:12.5px;color:var(--text-2);line-height:1.55;margin-bottom:12px">
          在 iPhone 自带 <b>「快捷指令」</b> 新建一条指令，打开 <b>「在共享表单中显示」</b>，只需添加 1 个 <b>「获取 URL 内容」</b> 动作即可从相册 / 微信直接分享秒发到电脑和小米手机：
        </div>
        <div class="sec-title" style="margin:8px 0 4px">1. 分享照片 / 文件接口（POST 原始文件）</div>
        <div class="clip-box mono" id="scFileUrl"></div>
        <button class="btn sm secondary" style="margin-top:6px" id="copyScFileBtn">复制文件接口 URL</button>

        <div class="sec-title" style="margin:14px 0 4px">2. 推送剪贴板文字接口（POST 纯文本）</div>
        <div class="clip-box mono" id="scTextUrl"></div>
        <button class="btn sm secondary" style="margin-top:6px" id="copyScTextBtn">复制文本接口 URL</button>

        <div style="font-size:12px;color:var(--text-2);line-height:1.55;margin-top:12px">
          配置要点：方法选 <b>POST</b> → 请求体选 <b>文件</b>（传入“快捷指令输入”或“剪贴板”）；如需指定发给某台设备，把 <code>target=*</code> 改成对方设备名关键字即可。
        </div>
      </div>

      <div class="card">
        <div style="font-size:15px;font-weight:700;margin-bottom:10px">本机身份</div>
        <div class="row" style="margin-bottom:10px">
          <input id="editDeviceName" class="input grow" />
          <button class="btn sm" id="saveNameBtn">保存</button>
        </div>
        <div class="item-sub mono" id="selfIdLabel" style="margin-bottom:12px"></div>
        <button class="btn danger sm" id="logoutBtn">退出登录 / 更换口令</button>
      </div>
    </div>
  </div>
</div>

<div id="bottomNav" class="nav hidden">
  <button data-tab="transfer" class="active">传输</button>
  <button data-tab="clip">剪贴板</button>
  <button data-tab="setup">快捷指令</button>
</div>

<script>
(() => {
  const $ = (id) => document.getElementById(id);
  const LS_TOKEN = 'ld_hub_token';
  const LS_ID = 'ld_web_device_id';
  const LS_NAME = 'ld_web_device_name';

  function detectDefaultName() {
    const ua = navigator.userAgent || '';
    if (/iPhone/i.test(ua)) return 'iPhone';
    if (/iPad/i.test(ua)) return 'iPad';
    if (/Macintosh/i.test(ua)) return 'Mac Web';
    if (/Android/i.test(ua)) return 'Android Web';
    return 'Web Browser';
  }
  function detectPlatform() {
    const ua = navigator.userAgent || '';
    if (/iPhone|iPad|iPod/i.test(ua)) return 'ios';
    if (/Android/i.test(ua)) return 'android';
    if (/Mac/i.test(ua)) return 'macos';
    if (/Win/i.test(ua)) return 'windows';
    return 'linux';
  }
  function randId() {
    const arr = new Uint8Array(6);
    crypto.getRandomValues(arr);
    return 'web-' + Array.from(arr, b => b.toString(16).padStart(2, '0')).join('');
  }
  function formatBytes(n) {
    if (!n || n < 0) return '0 B';
    if (n < 1024) return n + ' B';
    if (n < 1048576) return (n / 1024).toFixed(1) + ' KB';
    if (n < 1073741824) return (n / 1048576).toFixed(1) + ' MB';
    return (n / 1073741824).toFixed(2) + ' GB';
  }
  function formatSpeed(bps) {
    if (!bps || bps <= 0) return '';
    return formatBytes(bps) + '/s';
  }
  function formatEta(remBytes, bps) {
    if (!remBytes || remBytes <= 0 || !bps || bps <= 0) return '';
    const s = Math.ceil(remBytes / bps);
    if (s <= 1) return '< 1s';
    if (s < 60) return s + 's';
    return Math.floor(s / 60) + 'm ' + (s % 60) + 's';
  }
  function escapeHtml(str) {
    return String(str || '').replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
  }
  function isImageName(name, mime) {
    if ((mime || '').toLowerCase().startsWith('image/')) return true;
    return /\\.(jpg|jpeg|png|webp|gif|heic|heif|bmp)$/i.test(name || '');
  }

  let toastTimer = null;
  function showToast(msg) {
    const el = $('toast');
    el.textContent = msg;
    el.classList.add('show');
    clearTimeout(toastTimer);
    toastTimer = setTimeout(() => el.classList.remove('show'), 2600);
  }

  const state = {
    token: localStorage.getItem(LS_TOKEN) || '',
    deviceId: localStorage.getItem(LS_ID) || randId(),
    deviceName: localStorage.getItem(LS_NAME) || detectDefaultName(),
    platform: detectPlatform(),
    peers: [],
    selectedTargetId: '*',
    transfers: [],
    clips: [],
    ws: null,
    wsConnected: false,
    reconnectTimer: null,
    pingTimer: null,
    backoff: 1500,
    activeTab: 'transfer',
  };
  localStorage.setItem(LS_ID, state.deviceId);
  localStorage.setItem(LS_NAME, state.deviceName);

  // Support one-tap login via ?token=... or #token=... and strip from address bar.
  try {
    const u = new URL(location.href);
    const hashParams = new URLSearchParams((location.hash || '').replace(/^#/, ''));
    const incomingToken = u.searchParams.get('token') || hashParams.get('token');
    if (incomingToken) {
      state.token = incomingToken.trim();
      localStorage.setItem(LS_TOKEN, state.token);
      history.replaceState(null, '', '/');
    }
  } catch (_) {}

  $('loginName').value = state.deviceName;
  $('editDeviceName').value = state.deviceName;
  $('selfIdLabel').textContent = 'Device ID: ' + state.deviceId;

  function setConnStatus(connected, label) {
    state.wsConnected = connected;
    $('connDot').className = 'dot' + (connected ? ' on' : '');
    $('connText').textContent = label;
  }

  function updateShortcutUrls() {
    const origin = location.origin;
    const tok = encodeURIComponent(state.token);
    const sender = encodeURIComponent(state.deviceName);
    $('scFileUrl').textContent = origin + '/api/v1/quick/file?target=*&sender=' + sender + '&token=' + tok;
    $('scTextUrl').textContent = origin + '/api/v1/quick/text?target=*&sender=' + sender + '&token=' + tok;
  }

  function renderPeers() {
    const others = state.peers.filter(p => p.id !== state.deviceId);
    $('onlineCountText').textContent = others.length + ' 台在线';
    if (state.selectedTargetId !== '*' && !others.some(p => p.id === state.selectedTargetId)) {
      state.selectedTargetId = others.length === 1 ? others[0].id : '*';
    }
    const container = $('peerChips');
    if (others.length === 0) {
      container.innerHTML = '<span class="item-sub">当前暂无其他在线设备，请确认电脑或手机已连上 Hub</span>';
      return;
    }
    const items = [
      { id: '*', name: '全部在线设备 (' + others.length + ')', icon: '✨' },
      ...others.map(p => ({
        id: p.id,
        name: p.name,
        icon: p.platform === 'android' ? '📱' : (p.platform === 'ios' ? '🍏' : '💻'),
      })),
    ];
    container.innerHTML = items.map(it =>
      '<button class="peer-chip' + (state.selectedTargetId === it.id ? ' active' : '') +
      '" data-id="' + escapeHtml(it.id) + '">' + it.icon + ' ' + escapeHtml(it.name) + '</button>'
    ).join('');
    container.querySelectorAll('.peer-chip').forEach(btn => {
      btn.onclick = () => {
        state.selectedTargetId = btn.dataset.id;
        renderPeers();
      };
    });
  }

  function renderTransfers() {
    const el = $('transferList');
    if (state.transfers.length === 0) {
      el.innerHTML = '<div class="empty">暂无文件记录<br/>电脑或小米手机发来的照片/文件会自动出现在这里</div>';
      return;
    }
    el.innerHTML = state.transfers.map(t => {
      const isRx = t.direction === 'rx';
      const dlUrl = t.offerId
        ? '/api/v1/relay/download/' + encodeURIComponent(t.offerId) + '?token=' + encodeURIComponent(state.token)
        : '';
      const dlAttachUrl = dlUrl ? dlUrl + '&download=1' : '';
      const isImg = isRx && isImageName(t.fileName, t.mimeType);
      const speedSuffix = t.status === 'done' && t.avgSpeed ? ' · 均速 ' + formatSpeed(t.avgSpeed) : '';
      const statusBadge = t.status === 'sending'
        ? '<span class="pill" style="color:var(--accent)">' + Math.round((t.progress || 0) * 100) + '%</span>'
        : (t.status === 'failed'
          ? '<span class="pill" style="color:var(--danger)">失败</span>'
          : '<span class="pill" style="color:var(--online)">' + (isRx ? '可下载' : '已发送') + '</span>');

      let extra = '';
      if (t.status === 'sending') {
        const pct = Math.min(100, Math.round((t.progress || 0) * 100));
        const eta = formatEta((t.fileSize || 0) - (t.sentBytes || 0), t.speedBps);
        extra = '<div class="progress-wrap">' +
          '<div class="progress-bar"><div class="progress-fill" style="width:' + pct + '%"></div></div>' +
          '<div class="progress-meta"><span>' + formatBytes(t.sentBytes) + ' / ' + formatBytes(t.fileSize) + '</span>' +
          '<span><span class="speed">' + (formatSpeed(t.speedBps) || '计算中...') + '</span>' + (eta ? ' · 剩余 ' + eta : '') + '</span></div></div>';
      } else if (t.status === 'failed' && t.error) {
        extra = '<div class="item-sub" style="color:var(--danger);margin-top:5px">' + escapeHtml(t.error) + '</div>';
      } else if (isRx && dlUrl) {
        extra = (isImg ? '<img class="img-preview" loading="lazy" src="' + dlUrl + '" alt="" />' : '') +
          '<div class="row" style="margin-top:8px">' +
          '<a class="btn sm" style="text-decoration:none" href="' + dlAttachUrl + '" download="' + escapeHtml(t.fileName) + '">' + (isImg ? '保存原图' : '下载文件') + '</a>' +
          (isImg ? '<a class="btn sm secondary" style="text-decoration:none" target="_blank" href="' + dlUrl + '">查看大图</a>' : '') +
          '</div>';
      }

      return '<div class="item">' +
        '<div class="item-head"><div class="grow"><div class="item-title">' + escapeHtml(t.fileName) + '</div>' +
        '<div class="item-sub">' + (isRx ? '来自 ' : '发往 ') + escapeHtml(t.peerName) + ' · ' + formatBytes(t.fileSize) + speedSuffix + '</div></div>' +
        statusBadge + '</div>' + extra + '</div>';
    }).join('');
  }

  function renderClips() {
    $('clipCountText').textContent = String(state.clips.length);
    const el = $('clipList');
    if (state.clips.length === 0) {
      el.innerHTML = '<div class="empty">暂无剪贴板记录<br/>电脑复制文字后会自动推送到这里</div>';
      return;
    }
    el.innerHTML = state.clips.map((c, idx) =>
      '<div class="item">' +
      '<div class="item-head"><div class="grow"><div class="item-title">' + (c.isIncoming ? '来自 ' + escapeHtml(c.originDeviceName || '设备') : '本机发出') + '</div>' +
      '<div class="item-sub">' + new Date(c.timestampMs || Date.now()).toLocaleTimeString() + '</div></div>' +
      '<button class="btn sm secondary" data-copy-idx="' + idx + '">复制</button></div>' +
      '<div class="clip-box">' + escapeHtml(c.text) + '</div></div>'
    ).join('');
    el.querySelectorAll('[data-copy-idx]').forEach(btn => {
      btn.onclick = () => copyToClipboard(state.clips[Number(btn.dataset.copyIdx)].text);
    });
  }

  async function copyToClipboard(text) {
    try {
      if (navigator.clipboard && navigator.clipboard.writeText) {
        await navigator.clipboard.writeText(text);
        showToast('已复制到 iPhone 剪贴板');
        return;
      }
    } catch (_) {}
    const ta = document.createElement('textarea');
    ta.value = text;
    ta.style.position = 'fixed'; ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.focus(); ta.select();
    try {
      document.execCommand('copy');
      showToast('已复制到剪贴板');
    } catch (_) {
      showToast('请长按文本框手动复制');
    }
    ta.remove();
  }

  function addClip(entry, isIncoming) {
    if (!entry || !entry.text) return;
    state.clips = state.clips.filter(c => c.text !== entry.text);
    state.clips.unshift({ ...entry, isIncoming });
    if (state.clips.length > 30) state.clips.length = 30;
    renderClips();
  }

  function addIncomingOffer(offer) {
    if (!offer || !offer.offerId) return;
    if (state.transfers.some(t => t.offerId === offer.offerId)) return;
    state.transfers.unshift({
      id: offer.offerId,
      offerId: offer.offerId,
      direction: 'rx',
      fileName: offer.fileName || 'file.bin',
      fileSize: offer.fileSize || 0,
      mimeType: offer.mimeType || 'application/octet-stream',
      peerName: offer.senderName || '对方设备',
      status: 'done',
      createdAtMs: offer.timestampMs || Date.now(),
    });
    if (state.transfers.length > 40) state.transfers.length = 40;
    renderTransfers();
  }

  async function fetchInbox() {
    if (!state.token) return;
    try {
      const r = await fetch('/api/v1/hub/inbox', {
        headers: { 'X-LinkDrop-Token': state.token },
      });
      if (!r.ok) return;
      const data = await r.json();
      if (Array.isArray(data.clips)) {
        for (const c of [...data.clips].reverse()) {
          addClip(c, c.originDeviceId !== state.deviceId);
        }
      }
      if (Array.isArray(data.files)) {
        for (const f of [...data.files].reverse()) {
          if (f.senderId !== state.deviceId) addIncomingOffer(f);
        }
      }
    } catch (_) {}
  }

  function connectWs() {
    if (!state.token) return;
    clearTimeout(state.reconnectTimer);
    if (state.ws) {
      try { state.ws.close(); } catch (_) {}
      state.ws = null;
    }
    setConnStatus(false, '连接中...');
    const proto = location.protocol === 'https:' ? 'wss:' : 'ws:';
    const wsUrl = proto + '//' + location.host + '/api/v1/ws?deviceId=' +
      encodeURIComponent(state.deviceId) + '&deviceName=' +
      encodeURIComponent(state.deviceName) + '&platform=' +
      encodeURIComponent(state.platform) + '&token=' +
      encodeURIComponent(state.token);

    const ws = new WebSocket(wsUrl);
    state.ws = ws;

    ws.onopen = () => {
      state.backoff = 1500;
      setConnStatus(true, '已连接');
      fetchInbox();
      clearInterval(state.pingTimer);
      state.pingTimer = setInterval(() => {
        if (ws.readyState === WebSocket.OPEN) {
          ws.send(JSON.stringify({ type: 'ping' }));
        }
      }, 25000);
    };

    ws.onmessage = (ev) => {
      try {
        const msg = JSON.parse(ev.data);
        if (msg.type === 'hub_peers' && Array.isArray(msg.peers)) {
          state.peers = msg.peers;
          renderPeers();
        } else if (msg.type === 'clipboard' && msg.payload) {
          if (msg.payload.originDeviceId !== state.deviceId) {
            addClip(msg.payload, true);
            showToast('收到来自 ' + (msg.payload.originDeviceName || '设备') + ' 的剪贴板');
          }
        } else if ((msg.type === 'file_offer' || msg.type === 'image_push') && msg.payload) {
          if (msg.payload.senderId !== state.deviceId) {
            addIncomingOffer(msg.payload);
            showToast('收到文件：' + (msg.payload.fileName || '新文件'));
          }
        }
      } catch (_) {}
    };

    ws.onclose = () => {
      clearInterval(state.pingTimer);
      if (state.ws === ws) {
        setConnStatus(false, '重连中...');
        state.reconnectTimer = setTimeout(connectWs, state.backoff);
        state.backoff = Math.min(8000, state.backoff * 1.6);
      }
    };
  }

  async function verifyAndLogin(rawInput, rawName) {
    let tok = (rawInput || '').trim();
    if (tok.startsWith('linkdrop://hub')) {
      try {
        const parsed = new URL(tok);
        tok = (parsed.searchParams.get('token') || '').trim();
      } catch (_) {}
    }
    if (!tok) {
      showToast('请输入 Hub 口令');
      return;
    }
    const name = (rawName || '').trim() || detectDefaultName();
    $('loginBtn').disabled = true;
    try {
      const r = await fetch('/api/v1/hub/peers', {
        headers: { 'X-LinkDrop-Token': tok },
      });
      if (r.status === 401) {
        showToast('Hub 口令不正确');
        return;
      }
      if (!r.ok) {
        showToast('连接失败：HTTP ' + r.status);
        return;
      }
      const data = await r.json();
      state.token = tok;
      state.deviceName = name;
      state.peers = Array.isArray(data.peers) ? data.peers : [];
      localStorage.setItem(LS_TOKEN, state.token);
      localStorage.setItem(LS_NAME, state.deviceName);
      $('editDeviceName').value = state.deviceName;
      $('authCard').classList.add('hidden');
      $('mainApp').classList.remove('hidden');
      $('bottomNav').classList.remove('hidden');
      updateShortcutUrls();
      renderPeers();
      renderTransfers();
      renderClips();
      connectWs();
      showToast('已连接到 ' + (data.hubName || 'Hub'));
    } catch (e) {
      showToast('无法连接 Hub：' + e.message);
    } finally {
      $('loginBtn').disabled = false;
    }
  }

  async function sendText(text) {
    const trimmed = String(text || '');
    if (!trimmed) {
      showToast('文本为空');
      return;
    }
    const entry = {
      id: 'clip-' + Date.now(),
      originDeviceId: state.deviceId,
      originDeviceName: state.deviceName,
      contentType: 'text/plain',
      text: trimmed,
      sha256: String(Date.now()),
      timestampMs: Date.now(),
      targetDeviceId: state.selectedTargetId || '*',
    };
    try {
      const r = await fetch('/api/v1/relay/clipboard', {
        method: 'POST',
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'X-LinkDrop-Token': state.token,
          'X-LinkDrop-Target-Id': state.selectedTargetId || '*',
        },
        body: JSON.stringify(entry),
      });
      const data = await r.json().catch(() => ({}));
      if (r.ok) {
        addClip(entry, false);
        showToast(state.selectedTargetId === '*'
          ? '已推给 ' + (data.deliveredCount || 0) + ' 台在线设备'
          : '剪贴板已发送');
      } else {
        showToast(data.error || ('发送失败 HTTP ' + r.status));
      }
    } catch (e) {
      showToast('发送失败：' + e.message);
    }
  }

  function uploadSingleFile(file) {
    return new Promise((resolve) => {
      const targetId = state.selectedTargetId || '*';
      const targetName = targetId === '*'
        ? '全部在线设备'
        : ((state.peers.find(p => p.id === targetId) || {}).name || targetId);
      const tx = {
        id: 'tx-' + Date.now() + '-' + Math.random().toString(16).slice(2, 6),
        direction: 'tx',
        fileName: file.name || ('upload_' + Date.now()),
        fileSize: file.size || 0,
        mimeType: file.type || 'application/octet-stream',
        peerName: targetName,
        status: 'sending',
        sentBytes: 0,
        progress: 0,
        speedBps: 0,
        createdAtMs: Date.now(),
      };
      state.transfers.unshift(tx);
      if (state.transfers.length > 40) state.transfers.length = 40;
      renderTransfers();

      const startedAt = Date.now();
      let lastMs = startedAt;
      let lastBytes = 0;

      const xhr = new XMLHttpRequest();
      xhr.open('POST', '/api/v1/relay/upload', true);
      xhr.setRequestHeader('Content-Type', 'application/octet-stream');
      xhr.setRequestHeader('X-LinkDrop-Token', state.token);
      xhr.setRequestHeader('X-LinkDrop-Target-Id', targetId);
      xhr.setRequestHeader('X-LinkDrop-Sender-Id', state.deviceId);
      xhr.setRequestHeader('X-LinkDrop-Sender-Name', encodeURIComponent(state.deviceName));
      xhr.setRequestHeader('X-LinkDrop-File-Name', encodeURIComponent(tx.fileName));
      xhr.setRequestHeader('X-LinkDrop-File-Size', String(tx.fileSize));
      xhr.setRequestHeader('X-LinkDrop-Mime-Type', tx.mimeType);
      xhr.setRequestHeader('X-LinkDrop-Clip-Kind', 'file');

      xhr.upload.onprogress = (ev) => {
        if (!ev.lengthComputable) return;
        const now = Date.now();
        const dt = now - lastMs;
        tx.sentBytes = ev.loaded;
        tx.progress = ev.total > 0 ? ev.loaded / ev.total : 0;
        if (dt >= 150) {
          const inst = (ev.loaded - lastBytes) * 1000 / dt;
          tx.speedBps = tx.speedBps > 0 ? (tx.speedBps * 0.65 + inst * 0.35) : inst;
          lastMs = now;
          lastBytes = ev.loaded;
          renderTransfers();
        }
      };

      xhr.onload = () => {
        const elapsed = Math.max(1, Date.now() - startedAt);
        if (xhr.status >= 200 && xhr.status < 300) {
          tx.status = 'done';
          tx.progress = 1;
          tx.sentBytes = tx.fileSize;
          tx.avgSpeed = tx.fileSize * 1000 / elapsed;
          showToast('已发送 ' + tx.fileName);
        } else {
          let err = 'HTTP ' + xhr.status;
          try { err = JSON.parse(xhr.responseText).error || err; } catch (_) {}
          tx.status = 'failed';
          tx.error = err;
          showToast('发送失败：' + err);
        }
        renderTransfers();
        resolve();
      };

      xhr.onerror = () => {
        tx.status = 'failed';
        tx.error = '网络中断';
        renderTransfers();
        showToast('上传失败：网络中断');
        resolve();
      };

      xhr.send(file);
    });
  }

  async function handlePickedFiles(fileList) {
    const files = Array.from(fileList || []);
    if (!files.length) return;
    for (const f of files) {
      await uploadSingleFile(f);
    }
  }

  // Events
  $('loginBtn').onclick = () => verifyAndLogin($('loginToken').value, $('loginName').value);
  $('loginToken').onkeydown = (e) => { if (e.key === 'Enter') $('loginBtn').click(); };
  $('pickPhotoBtn').onclick = () => $('photoInput').click();
  $('pickFileBtn').onclick = () => $('fileInput').click();
  $('photoInput').onchange = (e) => { handlePickedFiles(e.target.files); e.target.value = ''; };
  $('fileInput').onchange = (e) => { handlePickedFiles(e.target.files); e.target.value = ''; };
  $('refreshInboxBtn').onclick = () => { fetchInbox(); showToast('已刷新'); };

  $('quickReadClipBtn').onclick = async () => {
    try {
      const txt = await navigator.clipboard.readText();
      if (!txt) { showToast('剪贴板为空'); return; }
      $('clipInput').value = txt;
      await sendText(txt);
    } catch (_) {
      $('clipInput').focus();
      showToast('Safari 需在下方输入框粘贴后点推送');
    }
  };
  $('sendTextBtn').onclick = () => sendText($('clipInput').value);
  $('clearTextBtn').onclick = () => { $('clipInput').value = ''; };
  $('copyScFileBtn').onclick = () => copyToClipboard($('scFileUrl').textContent);
  $('copyScTextBtn').onclick = () => copyToClipboard($('scTextUrl').textContent);

  $('saveNameBtn').onclick = () => {
    const next = $('editDeviceName').value.trim();
    if (!next) return;
    state.deviceName = next;
    localStorage.setItem(LS_NAME, next);
    updateShortcutUrls();
    connectWs();
    showToast('名称已更新为 ' + next);
  };
  $('logoutBtn').onclick = () => {
    localStorage.removeItem(LS_TOKEN);
    state.token = '';
    if (state.ws) try { state.ws.close(); } catch (_) {}
    $('mainApp').classList.add('hidden');
    $('bottomNav').classList.add('hidden');
    $('authCard').classList.remove('hidden');
    setConnStatus(false, '未登录');
  };

  $('bottomNav').querySelectorAll('button').forEach(btn => {
    btn.onclick = () => {
      const tab = btn.dataset.tab;
      state.activeTab = tab;
      $('bottomNav').querySelectorAll('button').forEach(b => b.classList.toggle('active', b === btn));
      $('tabTransfer').classList.toggle('hidden', tab !== 'transfer');
      $('tabClip').classList.toggle('hidden', tab !== 'clip');
      $('tabSetup').classList.toggle('hidden', tab !== 'setup');
    };
  });

  document.addEventListener('visibilitychange', () => {
    if (document.visibilityState === 'visible' && state.token) {
      if (!state.ws || state.ws.readyState !== WebSocket.OPEN) {
        connectWs();
      } else {
        fetchInbox();
      }
    }
  });

  if (state.token) {
    verifyAndLogin(state.token, state.deviceName);
  }
})();
</script>
</body>
</html>`;
}

function createHubServer(rawOpts) {
  const opts = {
    bind: '127.0.0.1',
    port: 53320,
    name: os.hostname() || 'LinkDrop Hub',
    token: '',
    tokenFile: '',
    spoolDir: path.join(os.tmpdir(), 'linkdrop-hub-spool'),
    maxFileMb: 512,
    maxSpoolMb: 2048,
    quiet: false,
    ...rawOpts,
  };
  const token = loadOrCreateToken(opts);
  const hubId = `hub-${crypto.createHash('sha256').update(opts.name).digest('hex').slice(0, 10)}`;
  const maxFileBytes = opts.maxFileMb * 1024 * 1024;
  const maxSpoolBytes = opts.maxSpoolMb * 1024 * 1024;
  const pwaHtml = buildPwaHtml(opts.name);
  const manifestJson = buildManifestJson(opts.name);
  const log = (...args) => {
    if (!opts.quiet) console.log(...args);
  };

  fs.mkdirSync(opts.spoolDir, { recursive: true });
  try {
    for (const f of fs.readdirSync(opts.spoolDir)) {
      if (f.startsWith('relay-') && f.endsWith('.bin')) {
        try {
          fs.unlinkSync(path.join(opts.spoolDir, f));
        } catch (_) {}
      }
    }
  } catch (_) {}

  /** @type {Map<string, WsClient>} */
  const clients = new Map();
  /** @type {Map<string, {offerId: string, filePath: string, fileName: string, mimeType: string, fileSize: number, clipKind: string, senderId: string, senderName: string, targetId: string, createdAtMs: number, timer?: NodeJS.Timeout}>} */
  const relayFiles = new Map();
  /** @type {Array<{id: string, originDeviceId: string, originDeviceName: string, contentType: string, text: string, sha256: string, timestampMs: number, createdAtMs: number}>} */
  const inboxClips = [];

  function getTotalSpoolBytes() {
    let total = 0;
    for (const e of relayFiles.values()) total += e.fileSize;
    return total;
  }

  function removeRelayFile(id) {
    const entry = relayFiles.get(id);
    if (!entry) return;
    if (entry.timer) clearTimeout(entry.timer);
    relayFiles.delete(id);
    fs.unlink(entry.filePath, () => {});
  }

  function scheduleRelayCleanup(id, delayMs) {
    const entry = relayFiles.get(id);
    if (!entry) return;
    if (entry.timer) clearTimeout(entry.timer);
    entry.timer = setTimeout(() => removeRelayFile(id), delayMs);
    if (entry.timer.unref) entry.timer.unref();
  }

  function purgeExpired() {
    const now = Date.now();
    for (const [id, entry] of relayFiles.entries()) {
      if (now - entry.createdAtMs > RELAY_TTL_MS) {
        removeRelayFile(id);
      }
    }
    while (inboxClips.length > 0 && now - inboxClips[inboxClips.length - 1].createdAtMs > RELAY_TTL_MS) {
      inboxClips.pop();
    }
  }

  function recordInboxClip(payload) {
    if (!payload || !payload.text) return;
    const now = Date.now();
    const idx = inboxClips.findIndex((c) => c.text === payload.text);
    if (idx >= 0) inboxClips.splice(idx, 1);
    inboxClips.unshift({
      id: String(payload.id || `clip-${now}`),
      originDeviceId: String(payload.originDeviceId || ''),
      originDeviceName: String(payload.originDeviceName || 'Device'),
      contentType: String(payload.contentType || 'text/plain'),
      text: String(payload.text),
      sha256: String(
        payload.sha256 ||
          crypto.createHash('sha256').update(String(payload.text)).digest('hex')
      ),
      timestampMs: Number(payload.timestampMs) || now,
      createdAtMs: now,
    });
    if (inboxClips.length > MAX_INBOX_CLIPS) {
      inboxClips.length = MAX_INBOX_CLIPS;
    }
  }

  function getPeersSnapshot() {
    const list = [];
    for (const c of clients.values()) {
      list.push({
        id: c.id,
        name: c.name,
        platform: c.platform,
        online: true,
      });
    }
    return list;
  }

  function resolveTargets(targetSpec, excludeId) {
    const spec = String(targetSpec || '').trim();
    if (!spec || spec === '*' || spec.toLowerCase() === 'all') {
      const out = [];
      for (const [id, c] of clients.entries()) {
        if (id !== excludeId) out.push(c);
      }
      return { isBroadcast: true, list: out };
    }
    const exact = clients.get(spec);
    if (exact && exact.id !== excludeId) {
      return { isBroadcast: false, list: [exact] };
    }
    // Allow friendly partial name or platform match (for iOS Shortcuts, e.g. ?target=linux or ?target=xiaomi)
    const lower = spec.toLowerCase();
    const matched = [];
    for (const [id, c] of clients.entries()) {
      if (id === excludeId) continue;
      if (
        c.name.toLowerCase().includes(lower) ||
        c.platform.toLowerCase() === lower
      ) {
        matched.push(c);
      }
    }
    return { isBroadcast: false, list: matched };
  }

  function broadcastHubPeers() {
    const event = JSON.stringify({
      type: 'hub_peers',
      peers: getPeersSnapshot(),
    });
    for (const c of clients.values()) {
      c.sendText(event);
    }
  }

  function parseRequestUrl(req) {
    const rawUrl = typeof req.url === 'string' ? req.url : '/';
    // Reject protocol-relative (`//...`) or non-origin-form request targets
    // and never interpolate untrusted Host headers into the URL base, so
    // malformed requests cleanly get HTTP 400 instead of crashing the Hub.
    if (!rawUrl.startsWith('/') || rawUrl.startsWith('//')) {
      return null;
    }
    try {
      return new URL(rawUrl, 'http://localhost');
    } catch (_) {
      return null;
    }
  }

  function isAuthorized(req, urlObj) {
    if (!token) return true;
    const provided =
      String(req.headers['x-linkdrop-token'] || '').trim() ||
      String(urlObj.searchParams.get('token') || '').trim();
    return constantTimeEquals(provided, token);
  }

  function sendJson(res, statusCode, obj) {
    const body = JSON.stringify(obj);
    res.writeHead(statusCode, {
      'content-type': 'application/json; charset=utf-8',
      'content-length': Buffer.byteLength(body),
      'x-content-type-options': 'nosniff',
    });
    res.end(body);
  }

  function readTextBody(req, maxBytes = MAX_JSON_BODY_BYTES) {
    return new Promise((resolve, reject) => {
      const chunks = [];
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > maxBytes) {
          reject(new Error('Body too large'));
          req.destroy();
          return;
        }
        chunks.push(chunk);
      });
      req.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
      req.on('error', reject);
    });
  }

  function handleStreamRelayUpload(req, res, optsUpload) {
    purgeExpired();
    const {
      targetSpec,
      senderId,
      senderName,
      rawFileName,
      rawMimeType,
      clipKind,
      allowEmptyTarget,
    } = optsUpload;

    const resolved = resolveTargets(targetSpec, senderId);
    if (!resolved.isBroadcast && resolved.list.length === 0 && !allowEmptyTarget) {
      req.resume();
      return sendJson(res, 404, {
        ok: false,
        error: '目标设备当前未连接到中转 Hub',
      });
    }

    const declaredSize =
      parseInt(String(req.headers['x-linkdrop-file-size'] || ''), 10) ||
      parseInt(String(req.headers['content-length'] || ''), 10) ||
      0;
    if (declaredSize > maxFileBytes) {
      req.resume();
      return sendJson(res, 413, {
        ok: false,
        error: `文件超过中转上限 (${opts.maxFileMb} MB)`,
      });
    }
    if (getTotalSpoolBytes() + declaredSize > maxSpoolBytes) {
      req.resume();
      return sendJson(res, 507, {
        ok: false,
        error: '中转缓存空间已满，请稍后再试',
      });
    }

    const relayId = `relay-${Date.now()}-${crypto.randomBytes(6).toString('hex')}`;
    const filePath = path.join(opts.spoolDir, `${relayId}.bin`);
    const out = fs.createWriteStream(filePath);
    let bytesReceived = 0;
    let aborted = false;
    let headBuf = Buffer.alloc(0);

    const abortUpload = (statusCode, errMsg) => {
      if (aborted) return;
      aborted = true;
      out.destroy();
      fs.unlink(filePath, () => {});
      if (!res.headersSent) {
        sendJson(res, statusCode, { ok: false, error: errMsg });
      }
    };

    req.on('data', (chunk) => {
      if (aborted) return;
      if (headBuf.length < 32) {
        headBuf = Buffer.concat([headBuf, chunk.subarray(0, 32 - headBuf.length)]);
      }
      bytesReceived += chunk.length;
      if (bytesReceived > maxFileBytes) {
        req.pause();
        abortUpload(413, `文件超过中转上限 (${opts.maxFileMb} MB)`);
        return;
      }
      if (!out.write(chunk)) {
        req.pause();
        out.once('drain', () => {
          if (!aborted) req.resume();
        });
      }
    });

    req.on('aborted', () => abortUpload(499, 'Upload aborted'));
    req.on('error', (err) => abortUpload(500, err.message));
    out.on('error', (err) => abortUpload(500, err.message));

    req.on('end', () => {
      if (aborted) return;
      out.end(() => {
        if (aborted) return;
        const magic = detectMagicFileType(headBuf);
        let mimeType = String(rawMimeType || '').split(';')[0].trim().toLowerCase();
        if (
          !mimeType ||
          mimeType === 'application/octet-stream' ||
          mimeType === 'application/x-www-form-urlencoded'
        ) {
          mimeType = (magic && magic.mime) || 'application/octet-stream';
        }
        let fileName = rawFileName ? sanitizeFileName(rawFileName) : '';
        if (!fileName) {
          const ext = guessExtFromMime(mimeType) || (magic && magic.ext) || '.bin';
          fileName = `iphone_${Date.now()}${ext}`;
        } else if (!path.extname(fileName)) {
          const ext = guessExtFromMime(mimeType) || (magic && magic.ext) || '';
          if (ext) fileName += ext;
        }

        const nowMs = Date.now();
        relayFiles.set(relayId, {
          offerId: relayId,
          filePath,
          fileName,
          mimeType,
          fileSize: bytesReceived,
          clipKind,
          senderId,
          senderName,
          targetId: resolved.isBroadcast ? '*' : String(targetSpec || ''),
          createdAtMs: nowMs,
        });
        scheduleRelayCleanup(relayId, RELAY_TTL_MS);

        const offer = {
          offerId: relayId,
          senderId,
          senderName,
          senderHost: '',
          senderPort: 0,
          senderToken: '',
          fileName,
          fileSize: bytesReceived,
          mimeType,
          clipKind,
          timestampMs: nowMs,
        };
        const eventType =
          clipKind === 'clipboard_image' ? 'image_push' : 'file_offer';
        const latestTargets = resolveTargets(targetSpec, senderId);
        let deliveredCount = 0;
        for (const t of latestTargets.list) {
          if (t.sendJson({ type: eventType, payload: offer })) {
            deliveredCount++;
          }
        }
        if (deliveredCount === 0 && !latestTargets.isBroadcast && !allowEmptyTarget) {
          removeRelayFile(relayId);
          return sendJson(res, 404, {
            ok: false,
            error: '目标设备已断开中转 Hub',
          });
        }
        return sendJson(res, 200, {
          ok: true,
          relayId,
          fileName,
          bytesReceived,
          delivered: deliveredCount > 0,
          deliveredCount,
        });
      });
    });
  }

  const server = http.createServer(async (req, res) => {
    try {
      const urlObj = parseRequestUrl(req);
      if (!urlObj) {
        return sendJson(res, 400, { ok: false, error: 'Malformed request URL' });
      }
      const pathname = urlObj.pathname;

      // 1. Mobile Web / iPhone PWA static routes (no secrets exposed until token login)
      if (req.method === 'GET' && (pathname === '/' || pathname === '/index.html')) {
        res.writeHead(200, {
          'content-type': 'text/html; charset=utf-8',
          'content-length': Buffer.byteLength(pwaHtml),
          'cache-control': 'no-cache',
          'referrer-policy': 'no-referrer',
          'x-content-type-options': 'nosniff',
        });
        res.end(pwaHtml);
        return;
      }

      if (req.method === 'GET' && pathname === '/manifest.webmanifest') {
        res.writeHead(200, {
          'content-type': 'application/manifest+json; charset=utf-8',
          'content-length': Buffer.byteLength(manifestJson),
          'cache-control': 'public, max-age=3600',
        });
        res.end(manifestJson);
        return;
      }

      if (req.method === 'GET' && pathname === '/icon.svg') {
        res.writeHead(200, {
          'content-type': 'image/svg+xml; charset=utf-8',
          'content-length': Buffer.byteLength(PWA_ICON_SVG),
          'cache-control': 'public, max-age=86400',
        });
        res.end(PWA_ICON_SVG);
        return;
      }

      // 2. Public capability probe (no secrets or peer list)
      if (req.method === 'GET' && pathname === '/api/v1/info') {
        const addr = server.address();
        const activePort = addr && typeof addr === 'object' ? addr.port : opts.port;
        return sendJson(res, 200, {
          deviceId: hubId,
          deviceName: opts.name,
          platform: 'linux',
          version: '1.6.1',
          port: activePort,
          requiresToken: Boolean(token),
          acceptingFiles: false,
          acceptingClipboard: false,
          supportsFileOffer: true,
          supportsRelay: true,
          supportsPwa: true,
          isHub: true,
        });
      }

    // 3. Hub Peers list
    if (req.method === 'GET' && pathname === '/api/v1/hub/peers') {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      return sendJson(res, 200, {
        ok: true,
        hubId,
        hubName: opts.name,
        peers: getPeersSnapshot(),
      });
    }

    // 4. Hub Recent Inbox (15-min TTL clips & spooled files for iOS PWA wake-up)
    if (req.method === 'GET' && pathname === '/api/v1/hub/inbox') {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      purgeExpired();
      const files = Array.from(relayFiles.values())
        .sort((a, b) => b.createdAtMs - a.createdAtMs)
        .slice(0, 20)
        .map((e) => ({
          offerId: e.offerId,
          senderId: e.senderId,
          senderName: e.senderName,
          fileName: e.fileName,
          fileSize: e.fileSize,
          mimeType: e.mimeType,
          clipKind: e.clipKind,
          timestampMs: e.createdAtMs,
        }));
      return sendJson(res, 200, {
        ok: true,
        clips: inboxClips,
        files,
      });
    }

    // 5. Relay Clipboard (JSON)
    if (req.method === 'POST' && pathname === '/api/v1/relay/clipboard') {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      let data;
      try {
        const raw = await readTextBody(req);
        data = JSON.parse(raw);
      } catch (err) {
        return sendJson(res, 400, { ok: false, error: err.message });
      }
      const targetSpec = String(
        req.headers['x-linkdrop-target-id'] ||
          data.targetDeviceId ||
          urlObj.searchParams.get('target') ||
          ''
      ).trim();
      if (!targetSpec) {
        return sendJson(res, 400, { ok: false, error: 'Missing targetDeviceId' });
      }
      const originId = String(data.originDeviceId || '').trim();
      const payload = { ...data };
      delete payload.targetDeviceId;
      if (!payload.sha256 && payload.text) {
        payload.sha256 = crypto
          .createHash('sha256')
          .update(String(payload.text))
          .digest('hex');
      }
      if (!payload.timestampMs) payload.timestampMs = Date.now();
      if (!payload.id) payload.id = `clip-${payload.timestampMs}`;

      recordInboxClip(payload);
      const event = { type: 'clipboard', payload };

      if (targetSpec === originId) {
        return sendJson(res, 200, { ok: true, ignored: 'self-target' });
      }
      const resolved = resolveTargets(targetSpec, originId);
      let deliveredCount = 0;
      for (const c of resolved.list) {
        if (c.sendJson(event)) deliveredCount++;
      }
      if (!resolved.isBroadcast && deliveredCount === 0) {
        return sendJson(res, 404, {
          ok: false,
          error: '目标设备当前未连接到中转 Hub',
        });
      }
      return sendJson(res, 200, {
        ok: true,
        delivered: deliveredCount > 0,
        deliveredCount,
        targetId: targetSpec,
      });
    }

    // 6. iOS Shortcuts Quick Text endpoint (raw text/plain body — zero JSON escaping!)
    if (req.method === 'POST' && pathname === '/api/v1/quick/text') {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      let text;
      try {
        text = await readTextBody(req);
      } catch (err) {
        return sendJson(res, 400, { ok: false, error: err.message });
      }
      if (!text || !text.trim()) {
        return sendJson(res, 400, { ok: false, error: 'Empty text body' });
      }
      const senderName =
        safeDecodeComponent(
          urlObj.searchParams.get('sender') ||
            req.headers['x-linkdrop-sender-name'] ||
            'iPhone'
        ).trim() || 'iPhone';
      const senderId =
        String(
          urlObj.searchParams.get('senderId') ||
            req.headers['x-linkdrop-sender-id'] ||
            `shortcut-${senderName.toLowerCase().replace(/[^a-z0-9]/g, '') || 'ios'}`
        ).trim();
      const targetSpec = String(
        urlObj.searchParams.get('target') ||
          req.headers['x-linkdrop-target-id'] ||
          '*'
      ).trim();

      const now = Date.now();
      const payload = {
        id: `clip-${now}-sc`,
        originDeviceId: senderId,
        originDeviceName: senderName,
        contentType: 'text/plain',
        text,
        sha256: crypto.createHash('sha256').update(text).digest('hex'),
        timestampMs: now,
      };
      recordInboxClip(payload);
      const resolved = resolveTargets(targetSpec, senderId);
      let deliveredCount = 0;
      for (const c of resolved.list) {
        if (c.sendJson({ type: 'clipboard', payload })) deliveredCount++;
      }
      return sendJson(res, 200, {
        ok: true,
        deliveredCount,
        message: `已推送给 ${deliveredCount} 台设备`,
      });
    }

    // 7. iOS Shortcuts Quick File / Photo endpoint (raw binary body + auto magic detection!)
    if (req.method === 'POST' && pathname === '/api/v1/quick/file') {
      if (!isAuthorized(req, urlObj)) {
        req.resume();
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      const senderName =
        safeDecodeComponent(
          urlObj.searchParams.get('sender') ||
            req.headers['x-linkdrop-sender-name'] ||
            'iPhone'
        ).trim() || 'iPhone';
      const senderId =
        String(
          urlObj.searchParams.get('senderId') ||
            req.headers['x-linkdrop-sender-id'] ||
            `shortcut-${senderName.toLowerCase().replace(/[^a-z0-9]/g, '') || 'ios'}`
        ).trim();
      const targetSpec = String(
        urlObj.searchParams.get('target') ||
          req.headers['x-linkdrop-target-id'] ||
          '*'
      ).trim();
      const rawFileName =
        urlObj.searchParams.get('filename') ||
        urlObj.searchParams.get('name') ||
        req.headers['x-linkdrop-file-name'] ||
        '';
      const rawMimeType =
        req.headers['x-linkdrop-mime-type'] ||
        req.headers['content-type'] ||
        'application/octet-stream';

      return handleStreamRelayUpload(req, res, {
        targetSpec,
        senderId,
        senderName,
        rawFileName,
        rawMimeType,
        clipKind: 'file',
        allowEmptyTarget: true,
      });
    }

    // 8. Standard LinkDrop Relay Upload (used by Flutter Android/Desktop & Web PWA)
    if (req.method === 'POST' && pathname === '/api/v1/relay/upload') {
      if (!isAuthorized(req, urlObj)) {
        req.resume();
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      const targetSpec = String(
        req.headers['x-linkdrop-target-id'] ||
          urlObj.searchParams.get('target') ||
          ''
      ).trim();
      if (!targetSpec) {
        req.resume();
        return sendJson(res, 400, { ok: false, error: 'Missing targetDeviceId' });
      }
      const senderId = String(req.headers['x-linkdrop-sender-id'] || '').trim();
      const senderName =
        safeDecodeComponent(req.headers['x-linkdrop-sender-name']) || 'Peer';
      const rawFileName = req.headers['x-linkdrop-file-name'] || 'file.bin';
      const rawMimeType =
        req.headers['x-linkdrop-mime-type'] || 'application/octet-stream';
      const clipKind = String(req.headers['x-linkdrop-clip-kind'] || 'file')
        .trim()
        .toLowerCase();

      return handleStreamRelayUpload(req, res, {
        targetSpec,
        senderId,
        senderName,
        rawFileName,
        rawMimeType,
        clipKind,
        allowEmptyTarget: targetSpec === '*',
      });
    }

    // 9. Relay Download (shared by Flutter clients & Web PWA)
    const offerMatch =
      pathname.match(/^\/api\/v1\/files\/offer\/([^/]+)$/) ||
      pathname.match(/^\/api\/v1\/relay\/download\/([^/]+)$/);
    if (req.method === 'GET' && offerMatch) {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      purgeExpired();
      const offerId = safeDecodeComponent(offerMatch[1]);
      const entry = relayFiles.get(offerId);
      if (!entry || !fs.existsSync(entry.filePath)) {
        removeRelayFile(offerId);
        return sendJson(res, 404, {
          ok: false,
          error: 'Relay file expired or not found',
        });
      }
      let stat;
      try {
        stat = fs.statSync(entry.filePath);
      } catch (_) {
        removeRelayFile(offerId);
        return sendJson(res, 404, { ok: false, error: 'Relay file missing' });
      }
      const cleanupDelay =
        entry.targetId === '*'
          ? BROADCAST_POST_DOWNLOAD_MS
          : POST_DOWNLOAD_CLEANUP_MS;
      scheduleRelayCleanup(offerId, cleanupDelay);

      const headers = {
        'content-type': entry.mimeType || 'application/octet-stream',
        'content-length': stat.size,
        'x-linkdrop-file-name': encodeURIComponent(entry.fileName),
        'x-content-type-options': 'nosniff',
      };
      if (urlObj.searchParams.get('download') === '1') {
        const asciiFallback = entry.fileName.replace(/[^\x20-\x7e"]/g, '_');
        headers['content-disposition'] =
          `attachment; filename="${asciiFallback}"; filename*=UTF-8''${encodeURIComponent(entry.fileName)}`;
      }
      res.writeHead(200, headers);
      const stream = fs.createReadStream(entry.filePath);
      stream.on('error', () => {
        if (!res.destroyed) res.destroy();
      });
      stream.pipe(res);
      return;
    }

      return sendJson(res, 404, { ok: false, error: 'Not found' });
    } catch (err) {
      try {
        if (!res.headersSent) {
          sendJson(res, 500, { ok: false, error: 'Internal server error' });
        } else if (!res.destroyed) {
          res.destroy();
        }
      } catch (_) {}
    }
  });

  server.on('clientError', (err, socket) => {
    try {
      if (socket.writable) {
        socket.end('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
      }
    } catch (_) {}
    try {
      socket.destroy();
    } catch (_) {}
  });

  server.on('upgrade', (req, socket) => {
    try {
      const urlObj = parseRequestUrl(req);
      if (!urlObj) {
        socket.write('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
        socket.destroy();
        return;
      }
      if (urlObj.pathname !== '/api/v1/ws') {
        socket.write('HTTP/1.1 404 Not Found\r\nConnection: close\r\n\r\n');
        socket.destroy();
        return;
      }
      if (!isAuthorized(req, urlObj)) {
        socket.write('HTTP/1.1 401 Unauthorized\r\nConnection: close\r\n\r\n');
        socket.destroy();
        return;
      }
      const wsKey = req.headers['sec-websocket-key'];
      if (!wsKey) {
        socket.write('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
        socket.destroy();
        return;
      }

      const peerId = String(
        req.headers['x-linkdrop-sender-id'] ||
          urlObj.searchParams.get('deviceId') ||
          ''
      ).trim();
      const peerName =
        safeDecodeComponent(
          req.headers['x-linkdrop-sender-name'] ||
            urlObj.searchParams.get('deviceName') ||
            ''
        ).trim() || peerId;
      const peerPlatform = String(
        req.headers['x-linkdrop-platform'] ||
          urlObj.searchParams.get('platform') ||
          'unknown'
      ).trim();

      const accept = crypto
        .createHash('sha1')
        .update(`${wsKey}${WS_GUID}`)
        .digest('base64');

      socket.write(
        [
          'HTTP/1.1 101 Switching Protocols',
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Accept: ${accept}`,
          '',
          '',
        ].join('\r\n')
      );

      const effectiveId = peerId || `anon-${crypto.randomBytes(4).toString('hex')}`;
      const prev = clients.get(effectiveId);
      const client = new WsClient(socket, {
        id: effectiveId,
        name: peerName || effectiveId,
        platform: peerPlatform,
        onMessage: (c, text) => {
          try {
            const parsed = JSON.parse(text);
            if (parsed && parsed.type === 'ping') {
              c.sendJson({ type: 'pong', deviceId: hubId });
            }
          } catch (_) {}
        },
        onClose: (c) => {
          if (clients.get(c.id) === c) {
            clients.delete(c.id);
            log(`[hub] - disconnected: ${c.name} (${c.id}), online=${clients.size}`);
            broadcastHubPeers();
          }
        },
      });

      clients.set(effectiveId, client);
      if (prev && prev !== client) {
        prev.close();
      }
      log(
        `[hub] + connected: ${client.name} (${client.id}, ${client.platform}), online=${clients.size}`
      );
      client.sendJson({
        type: 'hello',
        deviceId: hubId,
        deviceName: opts.name,
        isHub: true,
      });
      broadcastHubPeers();
    } catch (_) {
      try {
        socket.write('HTTP/1.1 400 Bad Request\r\nConnection: close\r\n\r\n');
      } catch (_) {}
      try {
        socket.destroy();
      } catch (_) {}
    }
  });

  const heartbeat = setInterval(() => {
    const now = Date.now();
    for (const c of clients.values()) {
      if (now - c.lastActivityMs > 85 * 1000) {
        log(`[hub] ! timeout: ${c.name} (${c.id})`);
        c.close();
      } else {
        c.sendPing();
      }
    }
    purgeExpired();
  }, 25 * 1000);
  if (heartbeat.unref) heartbeat.unref();

  function close() {
    return new Promise((resolve) => {
      clearInterval(heartbeat);
      for (const c of clients.values()) c.close();
      for (const id of Array.from(relayFiles.keys())) removeRelayFile(id);
      server.close(() => resolve());
    });
  }

  return { server, token, hubId, opts, close };
}

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const hub = createHubServer(opts);

  function shutdown() {
    hub.close().then(() => process.exit(0));
    setTimeout(() => process.exit(0), 2000).unref();
  }
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);

  hub.server.listen(opts.port, opts.bind, () => {
    const addr = hub.server.address();
    const activePort = addr && typeof addr === 'object' ? addr.port : opts.port;
    const hubUri = `linkdrop://hub?host=${encodeURIComponent(opts.bind)}&port=${activePort}&token=${encodeURIComponent(hub.token)}&name=${encodeURIComponent(opts.name)}`;
    console.log(`[linkdrop-hub] listening on ${opts.bind}:${activePort} (name=${opts.name})`);
    console.log(`[linkdrop-hub] web PWA: http://${opts.bind}:${activePort}/`);
    console.log(`[linkdrop-hub] pair uri: ${hubUri}`);
  });
}

if (require.main === module) {
  main();
}

module.exports = {
  createHubServer,
  parseArgs,
  detectMagicFileType,
  sanitizeFileName,
};
