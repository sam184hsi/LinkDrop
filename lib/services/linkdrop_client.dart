import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';

import '../models/clipboard_item.dart';
import '../models/device.dart';
import '../models/transfer_record.dart';

class ProbeResult {
  const ProbeResult({
    required this.online,
    this.latencyMs,
    this.remoteInfo,
    this.error,
  });

  final bool online;
  final int? latencyMs;
  final Map<String, dynamic>? remoteInfo;
  final String? error;
}

class FileUploadResult {
  const FileUploadResult({
    required this.ok,
    this.savedPath,
    this.fileName,
    this.bytesSent = 0,
    this.ignoredReason,
    this.offerRequired = false,
    this.error,
  });

  final bool ok;
  final String? savedPath;
  final String? fileName;
  final int bytesSent;
  final String? ignoredReason;
  final bool offerRequired;
  final String? error;
}

class LinkDropClient {
  static const int defaultMaxDownloadBytes = 4 * 1024 * 1024 * 1024; // 4 GB
  static const Duration defaultIdleReadTimeout = Duration(seconds: 30);

  LinkDropClient({Duration? timeout})
      : _timeout = timeout ?? const Duration(seconds: 4);

  final Duration _timeout;

  HttpClient _createClient({Duration? connectionTimeout}) {
    final client = HttpClient()
      ..connectionTimeout = connectionTimeout ?? _timeout
      ..findProxy = (_) => 'DIRECT'; // Always connect directly to Tailscale/LAN IPs
    return client;
  }

  Future<ProbeResult> probe(PeerDevice device) async {
    final client = _createClient();
    final sw = Stopwatch()..start();
    try {
      final uri = device.baseUri.resolve('/api/v1/info');
      final req = await client.getUrl(uri).timeout(_timeout);
      if (device.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', device.token);
      }
      final resp = await req.close().timeout(_timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
      sw.stop();
      if (resp.statusCode == 200) {
        final json = jsonDecode(body) as Map<String, dynamic>;
        return ProbeResult(
          online: true,
          latencyMs: sw.elapsedMilliseconds,
          remoteInfo: json,
        );
      }
      return ProbeResult(
        online: false,
        error: 'HTTP ${resp.statusCode}',
      );
    } catch (e) {
      return ProbeResult(online: false, error: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  Future<FileUploadResult> sendFile({
    required PeerDevice target,
    required String senderId,
    required String senderName,
    required String filePath,
    required String fileName,
    String mimeType = 'application/octet-stream',
    String clipKind = 'file',
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return FileUploadResult(
        ok: false,
        fileName: fileName,
        error: 'Local file does not exist: $filePath',
      );
    }

    final totalBytes = await file.length();
    final client = _createClient(connectionTimeout: const Duration(seconds: 10));
    try {
      final uri = target.baseUri.resolve('/api/v1/files/upload');
      final req = await client.postUrl(uri);
      req.bufferOutput = false;
      req.headers.contentType = ContentType.binary;
      req.contentLength = totalBytes;
      if (target.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', target.token);
      }
      req.headers.set('X-LinkDrop-Sender-Id', senderId);
      req.headers.set(
        'X-LinkDrop-Sender-Name',
        Uri.encodeComponent(senderName),
      );
      req.headers.set('X-LinkDrop-File-Name', Uri.encodeComponent(fileName));
      req.headers.set('X-LinkDrop-File-Size', totalBytes.toString());
      req.headers.set('X-LinkDrop-Mime-Type', mimeType);
      req.headers.set('X-LinkDrop-Clip-Kind', clipKind);

      var sentBytes = 0;
      var lastNotifyMs = 0;
      onProgress?.call(0, totalBytes);

      await req.addStream(
        file.openRead().map((chunk) {
          sentBytes += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastNotifyMs >= 100) {
            lastNotifyMs = nowMs;
            onProgress?.call(sentBytes, totalBytes);
          }
          return chunk;
        }),
      );
      await req.flush();
      final resp = await req.close().timeout(defaultIdleReadTimeout);
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(defaultIdleReadTimeout);

      if (resp.statusCode == 200) {
        onProgress?.call(totalBytes, totalBytes);
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        return FileUploadResult(
          ok: true,
          fileName: decoded['fileName'] as String? ?? fileName,
          savedPath: decoded['savedPath'] as String?,
          bytesSent: sentBytes,
          ignoredReason: decoded['ignored'] as String?,
        );
      }
      String errMsg = 'HTTP ${resp.statusCode}';
      var offerRequired = false;
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (decoded['code'] == 'offer_required') {
          offerRequired = true;
        }
        if (decoded['error'] != null) {
          errMsg = '${resp.statusCode}: ${decoded['error']}';
        }
      } catch (_) {}
      return FileUploadResult(
        ok: false,
        fileName: fileName,
        bytesSent: sentBytes,
        offerRequired: offerRequired,
        error: errMsg,
      );
    } catch (e) {
      return FileUploadResult(
        ok: false,
        fileName: fileName,
        error: e.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }

  Future<({bool ok, String? error})> pairWith({
    required PeerDevice target,
    required String selfId,
    required String selfName,
    required String selfHost,
    required int selfPort,
    required String selfToken,
    required DevicePlatform selfPlatform,
  }) async {
    final client = _createClient();
    try {
      final uri = target.baseUri.resolve('/api/v1/pair');
      final req = await client.postUrl(uri).timeout(_timeout);
      req.headers.contentType = ContentType.json;
      if (target.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', target.token);
      }
      final bytes = utf8.encode(
        jsonEncode({
          'id': selfId,
          'name': selfName,
          'host': selfHost,
          'port': selfPort,
          'token': selfToken,
          'platform': selfPlatform.name,
        }),
      );
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(_timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
      if (resp.statusCode == 200) {
        return (ok: true, error: null);
      }
      return (ok: false, error: 'HTTP ${resp.statusCode}: $body');
    } catch (e) {
      return (ok: false, error: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  Future<({bool ok, String? error})> sendClipboard({
    required PeerDevice target,
    required ClipboardEntry entry,
  }) async {
    final client = _createClient();
    try {
      final uri = target.baseUri.resolve('/api/v1/clipboard');
      final req = await client.postUrl(uri).timeout(_timeout);
      req.headers.contentType = ContentType.json;
      if (target.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', target.token);
      }
      final bytes = utf8.encode(jsonEncode(entry.toJson()));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(_timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
      if (resp.statusCode == 200) {
        return (ok: true, error: null);
      }
      String err = 'HTTP ${resp.statusCode}';
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (decoded['error'] != null) err = decoded['error'].toString();
      } catch (_) {}
      return (ok: false, error: err);
    } catch (e) {
      return (ok: false, error: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  /// Sends a lightweight metadata-only file offer so the receiver can confirm
  /// in the notification bar before any file bytes are transferred.
  Future<({bool ok, bool unsupported, String? error})> sendFileOffer({
    required PeerDevice target,
    required IncomingFileOffer offer,
  }) async {
    final client = _createClient();
    try {
      final uri = target.baseUri.resolve('/api/v1/files/offer');
      final req = await client.postUrl(uri).timeout(_timeout);
      req.headers.contentType = ContentType.json;
      if (target.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', target.token);
      }
      final bytes = utf8.encode(jsonEncode(offer.toJson()));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(_timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
      if (resp.statusCode == 200) {
        return (ok: true, unsupported: false, error: null);
      }
      if (resp.statusCode == 404) {
        return (ok: false, unsupported: true, error: 'HTTP 404');
      }
      String err = 'HTTP ${resp.statusCode}';
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (decoded['error'] != null) err = decoded['error'].toString();
      } catch (_) {}
      return (ok: false, unsupported: false, error: err);
    } catch (e) {
      return (ok: false, unsupported: false, error: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  /// Downloads an accepted file offer directly from the authenticated sender
  /// or configured Hub, rejecting redirects and enforcing size & idle timeouts.
  Future<
      ({
        bool ok,
        int bytesReceived,
        String? sha256Hex,
        String? error,
      })> downloadFileOffer({
    required IncomingFileOffer offer,
    required String destPath,
    int maxDownloadBytes = defaultMaxDownloadBytes,
    Duration idleTimeout = defaultIdleReadTimeout,
    void Function(int receivedBytes, int totalBytes)? onProgress,
  }) async {
    final host = offer.senderHost.trim();
    final destFile = File(destPath);
    if (host.isEmpty || offer.senderPort <= 0 || offer.senderPort > 65535) {
      try {
        if (await destFile.exists()) await destFile.delete();
      } catch (_) {}
      return (
        ok: false,
        bytesReceived: 0,
        sha256Hex: null,
        error: '无效的下载地址',
      );
    }

    final client = _createClient(connectionTimeout: const Duration(seconds: 10));
    IOSink? sink;
    var completed = false;
    try {
      await destFile.parent.create(recursive: true);
      final uri = Uri(
        scheme: 'http',
        host: host,
        port: offer.senderPort,
        path: '/api/v1/files/offer/${Uri.encodeComponent(offer.offerId)}',
      );
      final req = await client.getUrl(uri).timeout(idleTimeout);
      req.followRedirects = false;
      req.maxRedirects = 0;
      if (offer.senderToken.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', offer.senderToken);
      }
      final resp = await req.close().timeout(idleTimeout);
      if (resp.isRedirect) {
        try {
          await resp.drain<void>().timeout(const Duration(seconds: 2));
        } catch (_) {}
        return (
          ok: false,
          bytesReceived: 0,
          sha256Hex: null,
          error: '已拒绝非法重定向 (HTTP ${resp.statusCode})',
        );
      }
      if (resp.statusCode != 200) {
        var body = '';
        try {
          body = await resp
              .transform(utf8.decoder)
              .join()
              .timeout(const Duration(seconds: 5));
        } catch (_) {}
        return (
          ok: false,
          bytesReceived: 0,
          sha256Hex: null,
          error: 'HTTP ${resp.statusCode}: $body',
        );
      }
      if (resp.contentLength > maxDownloadBytes) {
        return (
          ok: false,
          bytesReceived: 0,
          sha256Hex: null,
          error: '文件超过最大接收限制 ($maxDownloadBytes bytes)',
        );
      }
      final totalBytes =
          resp.contentLength > 0 ? resp.contentLength : offer.fileSize;
      sink = destFile.openWrite();
      final digestSink = _ClientDigestSink();
      final hashInput = sha256.startChunkedConversion(digestSink);
      var received = 0;
      var lastNotifyMs = 0;
      onProgress?.call(0, totalBytes);

      await for (final chunk in resp.timeout(idleTimeout)) {
        received += chunk.length;
        if (received > maxDownloadBytes) {
          return (
            ok: false,
            bytesReceived: received,
            sha256Hex: null,
            error: '文件超过最大接收限制 ($maxDownloadBytes bytes)',
          );
        }
        sink.add(chunk);
        hashInput.add(chunk);
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastNotifyMs >= 100) {
          lastNotifyMs = nowMs;
          onProgress?.call(received, totalBytes > 0 ? totalBytes : received);
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      hashInput.close();
      completed = true;
      onProgress?.call(received, totalBytes > 0 ? totalBytes : received);

      return (
        ok: true,
        bytesReceived: received,
        sha256Hex: digestSink.value?.toString(),
        error: null,
      );
    } on TimeoutException {
      return (
        ok: false,
        bytesReceived: 0,
        sha256Hex: null,
        error: '下载超时（连接长时间无响应）',
      );
    } catch (e) {
      return (
        ok: false,
        bytesReceived: 0,
        sha256Hex: null,
        error: e.toString(),
      );
    } finally {
      try {
        await sink?.close();
      } catch (_) {}
      if (!completed) {
        try {
          if (await destFile.exists()) await destFile.delete();
        } catch (_) {}
      }
      client.close(force: true);
    }
  }

  /// Verifies Hub reachability and token authentication via `/api/v1/hub/peers`.
  Future<({bool ok, int? latencyMs, String? hubName, String? error})> probeHub(
    HubConfig hub,
  ) async {
    if (!hub.isConfigured) {
      return (ok: false, latencyMs: null, hubName: null, error: '未配置 Hub 地址');
    }
    final client = _createClient();
    final sw = Stopwatch()..start();
    try {
      final uri = hub.baseUri.resolve('/api/v1/hub/peers');
      final req = await client.getUrl(uri).timeout(_timeout);
      if (hub.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', hub.token);
      }
      final resp = await req.close().timeout(_timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
      sw.stop();
      if (resp.statusCode == 200) {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        return (
          ok: true,
          latencyMs: sw.elapsedMilliseconds,
          hubName: decoded['hubName'] as String?,
          error: null,
        );
      }
      String err = 'HTTP ${resp.statusCode}';
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (decoded['error'] != null) err = decoded['error'].toString();
      } catch (_) {}
      return (
        ok: false,
        latencyMs: null,
        hubName: null,
        error: resp.statusCode == 401 ? 'Hub 口令不正确 ($err)' : err,
      );
    } catch (e) {
      return (ok: false, latencyMs: null, hubName: null, error: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  /// Relays a clipboard entry to [targetId] through the configured Hub.
  Future<({bool ok, String? error})> sendRelayClipboard({
    required HubConfig hub,
    required String targetId,
    required ClipboardEntry entry,
  }) async {
    final client = _createClient();
    try {
      final uri = hub.baseUri.resolve('/api/v1/relay/clipboard');
      final req = await client.postUrl(uri).timeout(_timeout);
      req.headers.contentType = ContentType.json;
      if (hub.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', hub.token);
      }
      req.headers.set('X-LinkDrop-Target-Id', targetId);
      final payload = {...entry.toJson(), 'targetDeviceId': targetId};
      final bytes = utf8.encode(jsonEncode(payload));
      req.contentLength = bytes.length;
      req.add(bytes);
      final resp = await req.close().timeout(_timeout);
      final body = await resp.transform(utf8.decoder).join().timeout(_timeout);
      if (resp.statusCode == 200) {
        return (ok: true, error: null);
      }
      String err = 'HTTP ${resp.statusCode}';
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (decoded['error'] != null) err = decoded['error'].toString();
      } catch (_) {}
      return (ok: false, error: err);
    } catch (e) {
      return (ok: false, error: e.toString());
    } finally {
      client.close(force: true);
    }
  }

  /// Streams a file/photo to the configured Hub for immediate push to [targetId].
  Future<FileUploadResult> sendRelayFile({
    required HubConfig hub,
    required String targetId,
    required String senderId,
    required String senderName,
    required String filePath,
    required String fileName,
    String mimeType = 'application/octet-stream',
    String clipKind = 'file',
    void Function(int sentBytes, int totalBytes)? onProgress,
  }) async {
    final file = File(filePath);
    if (!await file.exists()) {
      return FileUploadResult(
        ok: false,
        fileName: fileName,
        error: 'Local file does not exist: $filePath',
      );
    }

    final totalBytes = await file.length();
    final client = _createClient(connectionTimeout: const Duration(seconds: 10));
    try {
      final uri = hub.baseUri.resolve('/api/v1/relay/upload');
      final req = await client.postUrl(uri);
      req.bufferOutput = false;
      req.headers.contentType = ContentType.binary;
      req.contentLength = totalBytes;
      if (hub.token.isNotEmpty) {
        req.headers.set('X-LinkDrop-Token', hub.token);
      }
      req.headers.set('X-LinkDrop-Target-Id', targetId);
      req.headers.set('X-LinkDrop-Sender-Id', senderId);
      req.headers.set(
        'X-LinkDrop-Sender-Name',
        Uri.encodeComponent(senderName),
      );
      req.headers.set('X-LinkDrop-File-Name', Uri.encodeComponent(fileName));
      req.headers.set('X-LinkDrop-File-Size', totalBytes.toString());
      req.headers.set('X-LinkDrop-Mime-Type', mimeType);
      req.headers.set('X-LinkDrop-Clip-Kind', clipKind);

      var sentBytes = 0;
      var lastNotifyMs = 0;
      onProgress?.call(0, totalBytes);

      await req.addStream(
        file.openRead().map((chunk) {
          sentBytes += chunk.length;
          final nowMs = DateTime.now().millisecondsSinceEpoch;
          if (nowMs - lastNotifyMs >= 100) {
            lastNotifyMs = nowMs;
            onProgress?.call(sentBytes, totalBytes);
          }
          return chunk;
        }),
      );
      await req.flush();
      final resp = await req.close().timeout(defaultIdleReadTimeout);
      final body = await resp
          .transform(utf8.decoder)
          .join()
          .timeout(defaultIdleReadTimeout);

      if (resp.statusCode == 200) {
        onProgress?.call(totalBytes, totalBytes);
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        return FileUploadResult(
          ok: true,
          fileName: decoded['fileName'] as String? ?? fileName,
          savedPath: '已通过 Hub 中转发送',
          bytesSent: sentBytes,
        );
      }
      String errMsg = 'HTTP ${resp.statusCode}';
      try {
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        if (decoded['error'] != null) {
          errMsg = '${resp.statusCode}: ${decoded['error']}';
        }
      } catch (_) {}
      return FileUploadResult(
        ok: false,
        fileName: fileName,
        bytesSent: sentBytes,
        error: errMsg,
      );
    } catch (e) {
      return FileUploadResult(
        ok: false,
        fileName: fileName,
        error: e.toString(),
      );
    } finally {
      client.close(force: true);
    }
  }
}

class _ClientDigestSink implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}
