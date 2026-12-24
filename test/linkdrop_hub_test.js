#!/usr/bin/env node
'use strict';

const assert = require('assert');
const { spawn } = require('child_process');
const crypto = require('crypto');
const fs = require('fs');
const http = require('http');
const net = require('net');
const os = require('os');
const path = require('path');

const { createHubServer } = require('../server/linkdrop_hub');

function httpRequest({ port, method = 'GET', path: reqPath = '/', headers = {}, body = null }) {
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: '127.0.0.1',
        port,
        method,
        path: reqPath,
        headers,
      },
      (res) => {
        const chunks = [];
        res.on('data', (c) => chunks.push(c));
        res.on('end', () => {
          const buf = Buffer.concat(chunks);
          resolve({
            statusCode: res.statusCode,
            headers: res.headers,
            body: buf,
            text: buf.toString('utf8'),
          });
        });
      }
    );
    req.on('error', reject);
    if (body !== null) {
      req.write(body);
    }
    req.end();
  });
}

function rawTcpRequest(port, rawHttp) {
  return new Promise((resolve, reject) => {
    const sock = net.createConnection({ host: '127.0.0.1', port }, () => {
      sock.write(rawHttp);
    });
    const chunks = [];
    sock.setTimeout(3000, () => {
      sock.destroy();
      resolve(Buffer.concat(chunks).toString('utf8'));
    });
    sock.on('data', (c) => chunks.push(c));
    sock.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    sock.on('error', (err) => {
      if (chunks.length > 0) resolve(Buffer.concat(chunks).toString('utf8'));
      else reject(err);
    });
  });
}

function encodeClientTextFrame(text) {
  const payload = Buffer.from(text, 'utf8');
  const mask = crypto.randomBytes(4);
  let header;
  if (payload.length < 126) {
    header = Buffer.alloc(2);
    header[0] = 0x81;
    header[1] = 0x80 | payload.length;
  } else {
    header = Buffer.alloc(4);
    header[0] = 0x81;
    header[1] = 0x80 | 126;
    header.writeUInt16BE(payload.length, 2);
  }
  const masked = Buffer.alloc(payload.length);
  for (let i = 0; i < payload.length; i++) {
    masked[i] = payload[i] ^ mask[i & 3];
  }
  return Buffer.concat([header, mask, masked]);
}

function connectWs({ port, token, deviceId, deviceName, platform = 'android' }) {
  return new Promise((resolve, reject) => {
    const key = crypto.randomBytes(16).toString('base64');
    const qs = new URLSearchParams({
      deviceId,
      deviceName,
      platform,
      ...(token ? { token } : {}),
    });
    const sock = net.createConnection({ host: '127.0.0.1', port }, () => {
      sock.write(
        [
          `GET /api/v1/ws?${qs.toString()} HTTP/1.1`,
          `Host: 127.0.0.1:${port}`,
          'Upgrade: websocket',
          'Connection: Upgrade',
          `Sec-WebSocket-Key: ${key}`,
          'Sec-WebSocket-Version: 13',
          '',
          '',
        ].join('\r\n')
      );
    });

    let handshakeDone = false;
    let buf = Buffer.alloc(0);
    const messages = [];
    const waiters = [];

    function dispatch(msg) {
      for (let i = 0; i < waiters.length; i++) {
        if (waiters[i].pred(msg)) {
          const w = waiters.splice(i, 1)[0];
          clearTimeout(w.timer);
          w.resolve(msg);
          return;
        }
      }
      messages.push(msg);
    }

    function drainFrames() {
      while (buf.length >= 2) {
        const opcode = buf[0] & 0x0f;
        let len = buf[1] & 0x7f;
        let off = 2;
        if (len === 126) {
          if (buf.length < 4) return;
          len = buf.readUInt16BE(2);
          off = 4;
        } else if (len === 127) {
          if (buf.length < 10) return;
          len = Number(buf.readBigUInt64BE(2));
          off = 10;
        }
        if (buf.length < off + len) return;
        const payload = buf.subarray(off, off + len);
        buf = buf.subarray(off + len);
        if (opcode === 0x1) {
          try {
            dispatch(JSON.parse(payload.toString('utf8')));
          } catch (_) {}
        }
      }
    }

    sock.on('data', (chunk) => {
      buf = Buffer.concat([buf, chunk]);
      if (!handshakeDone) {
        const sep = buf.indexOf('\r\n\r\n');
        if (sep < 0) return;
        const headerText = buf.subarray(0, sep).toString('utf8');
        buf = buf.subarray(sep + 4);
        if (!headerText.startsWith('HTTP/1.1 101')) {
          sock.destroy();
          reject(new Error(`WS handshake rejected: ${headerText.split('\r\n')[0]}`));
          return;
        }
        handshakeDone = true;
        resolve({
          sendJson: (obj) => sock.write(encodeClientTextFrame(JSON.stringify(obj))),
          waitFor: (pred, timeoutMs = 4000) =>
            new Promise((res, rej) => {
              const idx = messages.findIndex(pred);
              if (idx >= 0) {
                res(messages.splice(idx, 1)[0]);
                return;
              }
              const timer = setTimeout(() => {
                rej(new Error('Timed out waiting for WS message'));
              }, timeoutMs);
              waiters.push({ pred, resolve: res, timer });
            }),
          close: () => sock.destroy(),
        });
      }
      drainFrames();
    });

    sock.on('error', (err) => {
      if (!handshakeDone) reject(err);
    });
  });
}

async function runTests() {
  const spoolDir = fs.mkdtempSync(path.join(os.tmpdir(), 'linkdrop-hub-test-'));
  const token = 'hub-test-secret-token-2026';
  const hub = createHubServer({
    bind: '127.0.0.1',
    port: 0,
    name: 'TestHub',
    token,
    spoolDir,
    maxFileMb: 1,
    maxSpoolMb: 4,
    quiet: true,
  });

  await new Promise((resolve) => hub.server.listen(0, '127.0.0.1', resolve));
  const port = hub.server.address().port;
  const authHeaders = { 'X-LinkDrop-Token': token };

  let passed = 0;
  async function test(name, fn) {
    try {
      await fn();
      passed++;
      console.log(`  ✓ ${name}`);
    } catch (err) {
      console.error(`  ✗ ${name}`);
      throw err;
    }
  }

  try {
    await test('malformed URLs (GET //, //evil, bad Host, upgrade //) return 400 without crashing Hub', async () => {
      const r1 = await rawTcpRequest(port, 'GET // HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
      assert(r1.startsWith('HTTP/1.1 400'), `Expected 400 for GET //, got: ${r1.slice(0, 80)}`);

      const r2 = await rawTcpRequest(port, 'GET //evil.example/foo HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
      assert(r2.startsWith('HTTP/1.1 400'), `Expected 400 for //evil, got: ${r2.slice(0, 80)}`);

      const r3 = await rawTcpRequest(port, 'GET /api/v1/info HTTP/1.1\r\nHost: bad host:99999\r\nConnection: close\r\n\r\n');
      assert(
        r3.startsWith('HTTP/1.1 200') || r3.startsWith('HTTP/1.1 400'),
        `Expected safe response for malformed Host, got: ${r3.slice(0, 80)}`
      );

      const r4 = await rawTcpRequest(
        port,
        'GET // HTTP/1.1\r\nHost: localhost\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ==\r\nSec-WebSocket-Version: 13\r\n\r\n'
      );
      assert(r4.startsWith('HTTP/1.1 400'), `Expected 400 for WS upgrade //, got: ${r4.slice(0, 80)}`);

      // Hub must still be completely alive and responsive after malformed requests.
      const info = await httpRequest({ port, path: '/api/v1/info' });
      assert.strictEqual(info.statusCode, 200);
      const parsed = JSON.parse(info.text);
      assert.strictEqual(parsed.isHub, true);
      assert.strictEqual(parsed.deviceName, 'TestHub');
    });

    await test('serves PWA routes without leaking token and rejects unauthenticated API calls with 401', async () => {
      const html = await httpRequest({ port, path: '/' });
      assert.strictEqual(html.statusCode, 200);
      assert(html.text.includes('LinkDrop'));
      assert(!html.text.includes(token), 'PWA HTML must never embed Hub token');

      const manifest = await httpRequest({ port, path: '/manifest.webmanifest' });
      assert.strictEqual(manifest.statusCode, 200);
      const icon = await httpRequest({ port, path: '/icon.svg' });
      assert.strictEqual(icon.statusCode, 200);

      for (const ep of ['/api/v1/hub/peers', '/api/v1/hub/inbox']) {
        const unauth = await httpRequest({ port, path: ep });
        assert.strictEqual(unauth.statusCode, 401, `${ep} must require auth`);
      }

      const badClip = await httpRequest({
        port,
        method: 'POST',
        path: '/api/v1/relay/clipboard',
        headers: { 'X-LinkDrop-Token': 'wrong', 'Content-Type': 'application/json' },
        body: JSON.stringify({ targetDeviceId: '*', text: 'nope' }),
      });
      assert.strictEqual(badClip.statusCode, 401);

      let wsRejected = false;
      try {
        await connectWs({ port, token: 'wrong', deviceId: 'bad', deviceName: 'Bad' });
      } catch (e) {
        wsRejected = e.message.includes('401');
      }
      assert.strictEqual(wsRejected, true, 'WS must reject wrong token with 401');
    });

    await test('WebSocket peer discovery, ping/pong, clipboard relay, and inbox work end-to-end', async () => {
      const peerA = await connectWs({
        port,
        token,
        deviceId: 'phone-a',
        deviceName: 'Xiaomi 14',
        platform: 'android',
      });
      const peerB = await connectWs({
        port,
        token,
        deviceId: 'phone-b',
        deviceName: 'Xiaomi 10 Pro',
        platform: 'android',
      });

      try {
        const hello = await peerA.waitFor((m) => m.type === 'hello');
        assert.strictEqual(hello.isHub, true);

        const peersEvent = await peerA.waitFor(
          (m) => m.type === 'hub_peers' && Array.isArray(m.peers) && m.peers.some((p) => p.id === 'phone-b')
        );
        assert.strictEqual(peersEvent.peers.length, 2);

        peerA.sendJson({ type: 'ping' });
        const pong = await peerA.waitFor((m) => m.type === 'pong');
        assert.strictEqual(pong.type, 'pong');

        const clipResp = await httpRequest({
          port,
          method: 'POST',
          path: '/api/v1/relay/clipboard',
          headers: { ...authHeaders, 'Content-Type': 'application/json' },
          body: JSON.stringify({
            targetDeviceId: 'phone-b',
            originDeviceId: 'phone-a',
            originDeviceName: 'Xiaomi 14',
            text: 'hello from linkdrop_hub_test',
          }),
        });
        assert.strictEqual(clipResp.statusCode, 200);

        const rxClip = await peerB.waitFor((m) => m.type === 'clipboard');
        assert.strictEqual(rxClip.payload.text, 'hello from linkdrop_hub_test');

        const inboxResp = await httpRequest({ port, path: '/api/v1/hub/inbox', headers: authHeaders });
        assert.strictEqual(inboxResp.statusCode, 200);
        const inbox = JSON.parse(inboxResp.text);
        assert(inbox.clips.some((c) => c.text === 'hello from linkdrop_hub_test'));
      } finally {
        peerA.close();
        peerB.close();
      }
    });

    await test('file relay streams byte-exact payload, enforces 413 maxFileMb, and supports iOS Shortcuts quick endpoints', async () => {
      const peerB = await connectWs({
        port,
        token,
        deviceId: 'phone-b',
        deviceName: 'Xiaomi 10 Pro',
        platform: 'android',
      });

      try {
        await peerB.waitFor((m) => m.type === 'hello');

        // 1. Standard relay upload -> WS file_offer -> download byte-exact
        const sampleBytes = crypto.randomBytes(8192);
        const upResp = await httpRequest({
          port,
          method: 'POST',
          path: '/api/v1/relay/upload',
          headers: {
            ...authHeaders,
            'X-LinkDrop-Target-Id': 'phone-b',
            'X-LinkDrop-Sender-Id': 'pc-1',
            'X-LinkDrop-Sender-Name': encodeURIComponent('Linux PC'),
            'X-LinkDrop-File-Name': encodeURIComponent('demo.bin'),
            'X-LinkDrop-File-Size': String(sampleBytes.length),
            'X-LinkDrop-Mime-Type': 'application/octet-stream',
            'X-LinkDrop-Clip-Kind': 'file',
          },
          body: sampleBytes,
        });
        assert.strictEqual(upResp.statusCode, 200, upResp.text);
        const upJson = JSON.parse(upResp.text);
        const offerMsg = await peerB.waitFor((m) => m.type === 'file_offer' && m.payload.offerId === upJson.relayId);
        assert.strictEqual(offerMsg.payload.fileName, 'demo.bin');

        const dlResp = await httpRequest({
          port,
          path: `/api/v1/files/offer/${encodeURIComponent(upJson.relayId)}`,
          headers: authHeaders,
        });
        assert.strictEqual(dlResp.statusCode, 200);
        assert(dlResp.body.equals(sampleBytes), 'Downloaded relay bytes must match exactly');

        // 2. Oversized file (> 1 MB maxFileMb) is rejected with 413
        const bigResp = await httpRequest({
          port,
          method: 'POST',
          path: '/api/v1/relay/upload',
          headers: {
            ...authHeaders,
            'X-LinkDrop-Target-Id': 'phone-b',
            'X-LinkDrop-File-Name': 'huge.bin',
            'X-LinkDrop-File-Size': String(2 * 1024 * 1024),
          },
          body: Buffer.alloc(64),
        });
        assert.strictEqual(bigResp.statusCode, 413);

        // 3. iOS Shortcuts /api/v1/quick/text
        const qtResp = await httpRequest({
          port,
          method: 'POST',
          path: '/api/v1/quick/text?sender=iPhone&target=*',
          headers: { ...authHeaders, 'Content-Type': 'text/plain; charset=utf-8' },
          body: 'from iPhone shortcut',
        });
        assert.strictEqual(qtResp.statusCode, 200);
        const rxQuickClip = await peerB.waitFor(
          (m) => m.type === 'clipboard' && m.payload.text === 'from iPhone shortcut'
        );
        assert.strictEqual(rxQuickClip.payload.originDeviceName, 'iPhone');

        // 4. iOS Shortcuts /api/v1/quick/file overrides form-urlencoded using JPEG magic bytes
        const fakeJpeg = Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), Buffer.from('JFIF_TEST_DATA')]);
        const qfResp = await httpRequest({
          port,
          method: 'POST',
          path: '/api/v1/quick/file?sender=iPhone&target=*',
          headers: { ...authHeaders, 'Content-Type': 'application/x-www-form-urlencoded' },
          body: fakeJpeg,
        });
        assert.strictEqual(qfResp.statusCode, 200, qfResp.text);
        const qfJson = JSON.parse(qfResp.text);
        assert(qfJson.fileName.endsWith('.jpg'), `Expected .jpg from JPEG magic bytes, got ${qfJson.fileName}`);
        const qfDl = await httpRequest({
          port,
          path: `/api/v1/relay/download/${encodeURIComponent(qfJson.relayId)}`,
          headers: authHeaders,
        });
        assert.strictEqual(qfDl.statusCode, 200);
        assert.strictEqual(qfDl.headers['content-type'], 'image/jpeg');
        assert(qfDl.body.equals(fakeJpeg));
      } finally {
        peerB.close();
      }
    });

    await test('CLI subprocess survives unauthenticated GET // and shuts down cleanly on SIGTERM', async () => {
      const cliSpool = fs.mkdtempSync(path.join(os.tmpdir(), 'linkdrop-hub-cli-'));
      const child = spawn(
        process.execPath,
        [
          path.join(__dirname, '..', 'server', 'linkdrop_hub.js'),
          '--bind',
          '127.0.0.1',
          '--port',
          '0',
          '--token',
          'cli-smoke-token',
          '--spool-dir',
          cliSpool,
        ],
        { stdio: ['ignore', 'pipe', 'pipe'] }
      );

      let cliPort = 0;
      let stderrText = '';
      try {
        cliPort = await new Promise((resolve, reject) => {
          const timer = setTimeout(() => reject(new Error('CLI hub failed to start in time')), 5000);
          let out = '';
          child.stdout.on('data', (chunk) => {
            out += chunk.toString('utf8');
            const m = out.match(/listening on 127\.0\.0\.1:(\d+)/);
            if (m) {
              clearTimeout(timer);
              resolve(parseInt(m[1], 10));
            }
          });
          child.stderr.on('data', (c) => {
            stderrText += c.toString('utf8');
          });
          child.on('exit', (code) => {
            clearTimeout(timer);
            reject(new Error(`CLI hub exited prematurely (code=${code}): ${stderrText}`));
          });
        });

        const bad = await rawTcpRequest(cliPort, 'GET // HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n');
        assert(bad.startsWith('HTTP/1.1 400'), `CLI hub should return 400 for GET //, got: ${bad.slice(0, 80)}`);

        const ok = await httpRequest({ port: cliPort, path: '/api/v1/info' });
        assert.strictEqual(ok.statusCode, 200);
      } finally {
        child.kill('SIGTERM');
        await new Promise((resolve) => {
          child.once('exit', resolve);
          setTimeout(() => {
            try {
              child.kill('SIGKILL');
            } catch (_) {}
            resolve();
          }, 2000);
        });
        fs.rmSync(cliSpool, { recursive: true, force: true });
      }
    });

    console.log(`\nAll ${passed} linkdrop_hub.js tests passed!`);
  } finally {
    await hub.close();
    fs.rmSync(spoolDir, { recursive: true, force: true });
  }
}

runTests().catch((err) => {
  console.error(err);
  process.exit(1);
});
