import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/clipboard_item.dart';
import '../models/device.dart';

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
    this.error,
  });

  final bool ok;
  final String? savedPath;
  final String? fileName;
  final int bytesSent;
  final String? error;
}

class LinkDropClient {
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

      await for (final chunk in file.openRead()) {
        req.add(chunk);
        sentBytes += chunk.length;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastNotifyMs >= 100) {
          lastNotifyMs = nowMs;
          onProgress?.call(sentBytes, totalBytes);
        }
      }
      await req.flush();
      final resp = await req.close();
      final body = await resp.transform(utf8.decoder).join();

      if (resp.statusCode == 200) {
        onProgress?.call(totalBytes, totalBytes);
        final decoded = jsonDecode(body) as Map<String, dynamic>;
        return FileUploadResult(
          ok: true,
          fileName: decoded['fileName'] as String? ?? fileName,
          savedPath: decoded['savedPath'] as String?,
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
}
