#!/usr/bin/env node
'use strict';

/**
 * LinkDrop Standalone Relay Hub (Zero external dependencies, Node.js 16+).
 *
 * Bridges LinkDrop mobile & desktop peers that cannot accept inbound TCP
 * connections (e.g. Clash Meta outbound-only Tailscale, AP-isolated campus
 * Wi-Fi, CGNAT, or cellular networks).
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
const MAX_WS_MESSAGE_BYTES = 1024 * 1024; // 1 MB
const MAX_JSON_BODY_BYTES = 1024 * 1024; // 1 MB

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
    else if (a === '--port') opts.port = parseInt(next(), 10) || opts.port;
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
    // Still perform a dummy comparison to keep timing uniform on mismatched lengths.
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

function main() {
  const opts = parseArgs(process.argv.slice(2));
  const token = loadOrCreateToken(opts);
  const hubId = `hub-${crypto.createHash('sha256').update(opts.name).digest('hex').slice(0, 10)}`;
  const maxFileBytes = opts.maxFileMb * 1024 * 1024;
  const maxSpoolBytes = opts.maxSpoolMb * 1024 * 1024;

  fs.mkdirSync(opts.spoolDir, { recursive: true });
  // Purge any leftover spool files from a previous crash.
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
  /** @type {Map<string, {filePath: string, fileName: string, mimeType: string, fileSize: number, createdAtMs: number, timer?: NodeJS.Timeout}>} */
  const relayFiles = new Map();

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

  function purgeExpiredRelayFiles() {
    const now = Date.now();
    for (const [id, entry] of relayFiles.entries()) {
      if (now - entry.createdAtMs > RELAY_TTL_MS) {
        removeRelayFile(id);
      }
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
    return new URL(req.url || '/', `http://${req.headers.host || 'localhost'}`);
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
    });
    res.end(body);
  }

  function readJsonBody(req) {
    return new Promise((resolve, reject) => {
      const chunks = [];
      let total = 0;
      req.on('data', (chunk) => {
        total += chunk.length;
        if (total > MAX_JSON_BODY_BYTES) {
          reject(new Error('Body too large'));
          req.destroy();
          return;
        }
        chunks.push(chunk);
      });
      req.on('end', () => {
        try {
          const text = Buffer.concat(chunks).toString('utf8');
          resolve(JSON.parse(text));
        } catch (_) {
          reject(new Error('Invalid JSON body'));
        }
      });
      req.on('error', reject);
    });
  }

  const server = http.createServer(async (req, res) => {
    const urlObj = parseRequestUrl(req);
    const pathname = urlObj.pathname;

    if (req.method === 'GET' && pathname === '/api/v1/info') {
      return sendJson(res, 200, {
        deviceId: hubId,
        deviceName: opts.name,
        platform: 'linux',
        version: '1.5.0',
        port: opts.port,
        requiresToken: Boolean(token),
        acceptingFiles: false,
        acceptingClipboard: false,
        supportsFileOffer: true,
        supportsRelay: true,
        isHub: true,
      });
    }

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

    if (req.method === 'POST' && pathname === '/api/v1/relay/clipboard') {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      let data;
      try {
        data = await readJsonBody(req);
      } catch (err) {
        return sendJson(res, 400, { ok: false, error: err.message });
      }
      const targetId = String(
        req.headers['x-linkdrop-target-id'] || data.targetDeviceId || ''
      ).trim();
      if (!targetId) {
        return sendJson(res, 400, { ok: false, error: 'Missing targetDeviceId' });
      }
      const originId = String(data.originDeviceId || '').trim();
      const payload = { ...data };
      delete payload.targetDeviceId;
      const event = { type: 'clipboard', payload };

      if (targetId === '*') {
        let deliveredCount = 0;
        for (const [peerId, client] of clients.entries()) {
          if (peerId === originId) continue;
          if (client.sendJson(event)) deliveredCount++;
        }
        return sendJson(res, 200, { ok: true, deliveredCount });
      }

      if (targetId === originId) {
        return sendJson(res, 200, { ok: true, ignored: 'self-target' });
      }
      const target = clients.get(targetId);
      if (!target || !target.sendJson(event)) {
        return sendJson(res, 404, {
          ok: false,
          error: '目标设备当前未连接到中转 Hub',
        });
      }
      return sendJson(res, 200, { ok: true, delivered: true, targetId });
    }

    if (req.method === 'POST' && pathname === '/api/v1/relay/upload') {
      if (!isAuthorized(req, urlObj)) {
        req.resume();
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      purgeExpiredRelayFiles();

      const targetId = String(req.headers['x-linkdrop-target-id'] || '').trim();
      if (!targetId) {
        req.resume();
        return sendJson(res, 400, { ok: false, error: 'Missing targetDeviceId' });
      }
      if (!clients.has(targetId)) {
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

      const senderId = String(req.headers['x-linkdrop-sender-id'] || '').trim();
      const senderName =
        safeDecodeComponent(req.headers['x-linkdrop-sender-name']) || 'Peer';
      const fileName = sanitizeFileName(
        req.headers['x-linkdrop-file-name'] || 'file.bin'
      );
      const mimeType = String(
        req.headers['x-linkdrop-mime-type'] || 'application/octet-stream'
      );
      const clipKind = String(req.headers['x-linkdrop-clip-kind'] || 'file')
        .trim()
        .toLowerCase();

      const relayId = `relay-${Date.now()}-${crypto.randomBytes(6).toString('hex')}`;
      const filePath = path.join(opts.spoolDir, `${relayId}.bin`);
      const out = fs.createWriteStream(filePath);
      let bytesReceived = 0;
      let aborted = false;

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
          const nowMs = Date.now();
          relayFiles.set(relayId, {
            filePath,
            fileName,
            mimeType,
            fileSize: bytesReceived,
            createdAtMs: nowMs,
          });
          scheduleRelayCleanup(relayId, RELAY_TTL_MS);

          const target = clients.get(targetId);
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
          if (!target || !target.sendJson({ type: eventType, payload: offer })) {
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
            delivered: true,
          });
        });
      });
      return;
    }

    const offerMatch =
      pathname.match(/^\/api\/v1\/files\/offer\/([^/]+)$/) ||
      pathname.match(/^\/api\/v1\/relay\/download\/([^/]+)$/);
    if (req.method === 'GET' && offerMatch) {
      if (!isAuthorized(req, urlObj)) {
        return sendJson(res, 401, { ok: false, error: 'Invalid token' });
      }
      purgeExpiredRelayFiles();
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
      scheduleRelayCleanup(offerId, POST_DOWNLOAD_CLEANUP_MS);
      res.writeHead(200, {
        'content-type': entry.mimeType || 'application/octet-stream',
        'content-length': stat.size,
        'x-linkdrop-file-name': encodeURIComponent(entry.fileName),
      });
      const stream = fs.createReadStream(entry.filePath);
      stream.on('error', () => {
        if (!res.destroyed) res.destroy();
      });
      stream.pipe(res);
      return;
    }

    return sendJson(res, 404, { ok: false, error: 'Not found' });
  });

  server.on('upgrade', (req, socket) => {
    const urlObj = parseRequestUrl(req);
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
          console.log(`[hub] - disconnected: ${c.name} (${c.id}), online=${clients.size}`);
          broadcastHubPeers();
        }
      },
    });

    clients.set(effectiveId, client);
    if (prev && prev !== client) {
      prev.close();
    }
    console.log(
      `[hub] + connected: ${client.name} (${client.id}, ${client.platform}), online=${clients.size}`
    );
    client.sendJson({
      type: 'hello',
      deviceId: hubId,
      deviceName: opts.name,
      isHub: true,
    });
    broadcastHubPeers();
  });

  // Periodic keepalive & dead-socket / expired-spool sweep.
  const heartbeat = setInterval(() => {
    const now = Date.now();
    for (const c of clients.values()) {
      if (now - c.lastActivityMs > 85 * 1000) {
        console.log(`[hub] ! timeout: ${c.name} (${c.id})`);
        c.close();
      } else {
        c.sendPing();
      }
    }
    purgeExpiredRelayFiles();
  }, 25 * 1000);
  if (heartbeat.unref) heartbeat.unref();

  function shutdown() {
    clearInterval(heartbeat);
    for (const c of clients.values()) c.close();
    for (const id of Array.from(relayFiles.keys())) removeRelayFile(id);
    server.close(() => process.exit(0));
    setTimeout(() => process.exit(0), 2000).unref();
  }
  process.on('SIGINT', shutdown);
  process.on('SIGTERM', shutdown);

  server.listen(opts.port, opts.bind, () => {
    const hubUri = `linkdrop://hub?host=${encodeURIComponent(opts.bind)}&port=${opts.port}&token=${encodeURIComponent(token)}&name=${encodeURIComponent(opts.name)}`;
    console.log(`[linkdrop-hub] listening on ${opts.bind}:${opts.port} (name=${opts.name})`);
    console.log(`[linkdrop-hub] maxFile=${opts.maxFileMb}MB maxSpool=${opts.maxSpoolMb}MB spool=${opts.spoolDir}`);
    console.log(`[linkdrop-hub] pair uri: ${hubUri}`);
  });
}

main();
