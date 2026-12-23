import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf/shelf_io.dart' as shelf_io;
import 'package:shelf_router/shelf_router.dart';
import 'package:shelf_web_socket/shelf_web_socket.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/clipboard_item.dart';
import '../models/device.dart';
import '../models/transfer_record.dart';
import 'console_security.dart';

typedef FilePersistHook = Future<String?> Function({
  required String tempFilePath,
  required String fileName,
  required String mimeType,
  required String clipKind,
});

typedef FileProgressCallback = void Function({
  required String transferId,
  required String fileName,
  required String senderName,
  required int totalBytes,
  required int receivedBytes,
  required bool completed,
  String? savedPath,
  String? error,
});

typedef FileCompletedCallback = FutureOr<void> Function({
  required String transferId,
  required String fileName,
  required String senderId,
  required String senderName,
  required String mimeType,
  required String clipKind,
  required String savedPath,
  String? localCachePath,
  required int bytesReceived,
  required String sha256Hex,
});

typedef SenderPermissionLookup = DevicePermissions Function(String senderId);
typedef PeerPermissionLookup = DevicePermissions Function(
  String senderId,
  String remoteHost,
);

class LinkDropServerConfig {
  const LinkDropServerConfig({
    required this.deviceId,
    required this.deviceName,
    required this.platform,
    required this.token,
    required this.saveDirectory,
    this.port = 53320,
    this.globalAcceptFiles = true,
    this.globalAcceptClipboard = true,
    this.imageMuteUntilMs = 0,
  });

  final String deviceId;
  final String deviceName;
  final DevicePlatform platform;
  final String token;
  final String saveDirectory;
  final int port;
  final bool globalAcceptFiles;
  final bool globalAcceptClipboard;
  final int imageMuteUntilMs;

  bool get isImageReceiveMuted =>
      imageMuteUntilMs > DateTime.now().millisecondsSinceEpoch;
}

class _OutgoingOfferEntry {
  const _OutgoingOfferEntry({
    required this.filePath,
    required this.fileName,
    required this.mimeType,
    required this.createdAtMs,
  });

  final String filePath;
  final String fileName;
  final String mimeType;
  final int createdAtMs;
}

class LinkDropServer {
  LinkDropServer({
    required this.configProvider,
    required this.permissionLookup,
    this.peerPermissionLookup,
    this.onFileProgress,
    this.onFileCompleted,
    this.onFileOfferReceived,
    this.onClipboardReceived,
    this.onPeerPaired,
    this.onPeerWsConnectionChanged,
    this.filePersistHook,
  });

  final LinkDropServerConfig Function() configProvider;
  final SenderPermissionLookup permissionLookup;
  final PeerPermissionLookup? peerPermissionLookup;
  final FileProgressCallback? onFileProgress;
  final FileCompletedCallback? onFileCompleted;
  final FutureOr<void> Function(IncomingFileOffer offer)? onFileOfferReceived;
  final FutureOr<void> Function(ClipboardEntry entry)? onClipboardReceived;
  final FutureOr<void> Function(PeerDevice peer)? onPeerPaired;
  final void Function(String peerId, bool connected)? onPeerWsConnectionChanged;
  final FilePersistHook? filePersistHook;

  HttpServer? _httpServer;
  final Set<WebSocketChannel> _wsClients = {};
  final Map<String, WebSocketChannel> _peerWsClients = {};
  final Map<String, _OutgoingOfferEntry> _outgoingOffers = {};

  bool get isRunning => _httpServer != null;
  int? get boundPort => _httpServer?.port;
  bool isPeerConnectedViaWs(String peerId) =>
      peerId.isNotEmpty && _peerWsClients.containsKey(peerId);
  Set<String> get connectedWsPeerIds => Set.unmodifiable(_peerWsClients.keys);

  /// Sends a JSON event down an active reverse WebSocket tunnel initiated by [peerId].
  /// Returns true if queued on an active session, false if no WS tunnel exists.
  bool sendWsEventToPeer(String peerId, Map<String, dynamic> event) {
    final channel = _peerWsClients[peerId];
    if (channel == null) return false;
    try {
      channel.sink.add(jsonEncode(event));
      return true;
    } catch (_) {
      if (_peerWsClients[peerId] == channel) {
        _peerWsClients.remove(peerId);
        onPeerWsConnectionChanged?.call(peerId, false);
      }
      _wsClients.remove(channel);
      return false;
    }
  }

  /// Registers a local file as a pullable offer (`GET /api/v1/files/offer/<id>`)
  /// so receivers can confirm in the notification bar before downloading bytes.
  String registerOutgoingOffer({
    required String filePath,
    required String fileName,
    String mimeType = 'application/octet-stream',
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    _outgoingOffers.removeWhere(
      (_, v) => now - v.createdAtMs > 30 * 60 * 1000,
    );
    final id =
        'offer-${DateTime.now().microsecondsSinceEpoch}-${fileName.hashCode.abs()}';
    _outgoingOffers[id] = _OutgoingOfferEntry(
      filePath: filePath,
      fileName: fileName,
      mimeType: mimeType,
      createdAtMs: now,
    );
    return id;
  }

  static String sanitizeFileName(String raw) {
    final decoded = () {
      try {
        return Uri.decodeComponent(raw);
      } catch (_) {
        return raw;
      }
    }();
    var base = p.basename(decoded.replaceAll('\\', '/')).trim();
    base = base.replaceAll(RegExp(r'[\x00-\x1f<>:"/\\|?*]'), '_');
    if (base.isEmpty || base == '.' || base == '..') {
      base = 'linkdrop_${DateTime.now().millisecondsSinceEpoch}.bin';
    }
    return base;
  }

  static Future<File> allocateUniqueFile(Directory dir, String fileName) async {
    await dir.create(recursive: true);
    var candidate = File(p.join(dir.path, fileName));
    if (!await candidate.exists()) return candidate;

    final ext = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    for (var i = 1; i < 10000; i++) {
      candidate = File(p.join(dir.path, '$stem ($i)$ext'));
      if (!await candidate.exists()) return candidate;
    }
    return File(
      p.join(dir.path, '${stem}_${DateTime.now().millisecondsSinceEpoch}$ext'),
    );
  }

  Handler buildHandler() {
    final router = Router()
      ..get('/api/v1/info', _handleInfo)
      ..post('/api/v1/pair', _handlePair)
      ..post('/api/v1/files/upload', _handleFileUpload)
      ..post('/api/v1/files/offer', _handleFileOfferReceive)
      ..get('/api/v1/files/offer/<offerId>', _handleFileOfferDownload)
      ..post('/api/v1/clipboard', _handleClipboard)
      ..get('/api/v1/ws', _handleWebSocket);

    // Do NOT attach wildcard CORS (`Access-Control-Allow-Origin: *`): all LinkDrop
    // clients are native HTTP clients, and disabling cross-origin browser access
    // prevents arbitrary websites from probing or interacting with local endpoints.
    return router.call;
  }

  Future<int> start({
    String bindAddress = '0.0.0.0',
    int? port,
    Handler? fallbackHandler,
  }) async {
    await stop();
    final cfg = configProvider();
    final listenPort = port ?? cfg.port;

    final apiHandler = buildHandler();
    final handler = fallbackHandler == null
        ? apiHandler
        : Cascade().add(apiHandler).add(fallbackHandler).handler;

    _httpServer = await shelf_io.serve(
      handler,
      bindAddress,
      listenPort,
      shared: true,
    );
    return _httpServer!.port;
  }

  Future<void> stop() async {
    for (final ws in _wsClients.toList()) {
      try {
        await ws.sink.close();
      } catch (_) {}
    }
    _wsClients.clear();
    _peerWsClients.clear();
    await _httpServer?.close(force: true);
    _httpServer = null;
  }

  void broadcastEvent(Map<String, dynamic> event) {
    final payload = jsonEncode(event);
    for (final ws in _wsClients.toList()) {
      try {
        ws.sink.add(payload);
      } catch (_) {
        _wsClients.remove(ws);
      }
    }
  }

  String _remoteHost(Request request) {
    final connInfo =
        request.context['shelf.io.connection_info'] as HttpConnectionInfo?;
    return LinkDropSecurity.normalizeRemoteHost(
      connInfo?.remoteAddress.address ?? '',
    );
  }

  DevicePermissions _resolvePermissions(Request request, String senderId) {
    final remoteHost = _remoteHost(request);
    if (peerPermissionLookup != null) {
      return peerPermissionLookup!(senderId, remoteHost);
    }
    return permissionLookup(senderId);
  }

  bool _isAuthorized(Request request) {
    final cfg = configProvider();
    if (cfg.token.isEmpty) return true;
    final headerToken = request.headers['x-linkdrop-token']?.trim() ??
        request.url.queryParameters['token']?.trim() ??
        '';
    return LinkDropSecurity.constantTimeEquals(headerToken, cfg.token);
  }

  Response _jsonResponse(int statusCode, Map<String, dynamic> body) {
    return Response(
      statusCode,
      body: jsonEncode(body),
      headers: {'content-type': 'application/json; charset=utf-8'},
    );
  }

  Future<Response> _handlePair(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    final cfg = configProvider();
    final bodyStr = await request.readAsString();
    Map<String, dynamic> data;
    try {
      data = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      return _jsonResponse(400, {'ok': false, 'error': 'Invalid JSON body'});
    }

    final host = (data['host'] as String?)?.trim() ?? '';
    if (host.isEmpty) {
      return _jsonResponse(400, {'ok': false, 'error': 'Missing host'});
    }
    final port = (data['port'] as num?)?.toInt() ?? 53320;
    final peer = PeerDevice(
      id: (data['id'] as String?)?.trim().isNotEmpty == true
          ? (data['id'] as String).trim()
          : 'peer-$host-$port',
      name: (data['name'] as String?)?.trim().isNotEmpty == true
          ? (data['name'] as String).trim()
          : host,
      host: host,
      port: port,
      token: (data['token'] as String?)?.trim() ?? '',
      platform: DevicePlatform.fromString(data['platform'] as String?),
      isTailscale: PeerDevice.isTailscaleIp(host),
      isOnline: true,
      lastSeenMs: DateTime.now().millisecondsSinceEpoch,
    );
    if (peer.id != cfg.deviceId) {
      await onPeerPaired?.call(peer);
    }
    return _jsonResponse(200, {
      'ok': true,
      'deviceId': cfg.deviceId,
      'deviceName': cfg.deviceName,
      'platform': cfg.platform.name,
    });
  }

  Future<Response> _handleInfo(Request request) async {
    final cfg = configProvider();
    return _jsonResponse(200, {
      'deviceId': cfg.deviceId,
      'deviceName': cfg.deviceName,
      'platform': cfg.platform.name,
      'version': '1.4.0',
      'port': boundPort ?? cfg.port,
      'requiresToken': cfg.token.isNotEmpty,
      'acceptingFiles': cfg.globalAcceptFiles,
      'acceptingClipboard': cfg.globalAcceptClipboard,
      'supportsFileOffer': true,
      'imageReceiveMuted': cfg.isImageReceiveMuted,
      'imageMuteUntilMs': cfg.imageMuteUntilMs,
    });
  }

  Future<Response> _handleFileOfferReceive(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    final cfg = configProvider();
    final bodyStr = await request.readAsString();
    Map<String, dynamic> data;
    try {
      data = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      return _jsonResponse(400, {'ok': false, 'error': 'Invalid JSON body'});
    }
    final offer = IncomingFileOffer.fromJson(data);
    if (offer.offerId.isEmpty || offer.senderHost.isEmpty) {
      return _jsonResponse(400, {'ok': false, 'error': 'Missing offerId/host'});
    }
    if (offer.senderId == cfg.deviceId) {
      return _jsonResponse(200, {'ok': true, 'ignored': 'self-origin'});
    }
    final perms = _resolvePermissions(request, offer.senderId);
    if (!cfg.globalAcceptFiles || !perms.allowReceiveFiles) {
      return _jsonResponse(403, {
        'ok': false,
        'error': 'File receiving is disabled for this device',
      });
    }
    await onFileOfferReceived?.call(offer);
    return _jsonResponse(200, {
      'ok': true,
      'offerId': offer.offerId,
      'queued': true,
    });
  }

  Future<Response> _handleFileOfferDownload(
    Request request,
    String offerId,
  ) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    final entry = _outgoingOffers[offerId];
    if (entry == null) {
      return _jsonResponse(404, {'ok': false, 'error': 'Offer expired or not found'});
    }
    final file = File(entry.filePath);
    if (!await file.exists()) {
      _outgoingOffers.remove(offerId);
      return _jsonResponse(404, {'ok': false, 'error': 'Source file no longer exists'});
    }
    final length = await file.length();
    return Response.ok(
      file.openRead(),
      headers: {
        'content-type': entry.mimeType,
        'content-length': length.toString(),
        'x-linkdrop-file-name': Uri.encodeComponent(entry.fileName),
      },
    );
  }

  Future<Response> _handleFileUpload(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }

    final cfg = configProvider();
    final senderId = request.headers['x-linkdrop-sender-id']?.trim() ?? '';
    final rawSenderName =
        request.headers['x-linkdrop-sender-name']?.trim() ?? 'Peer';
    final senderName = () {
      try {
        return Uri.decodeComponent(rawSenderName);
      } catch (_) {
        return rawSenderName;
      }
    }();

    final perms = _resolvePermissions(request, senderId);
    if (!cfg.globalAcceptFiles || !perms.allowReceiveFiles) {
      return _jsonResponse(403, {
        'ok': false,
        'error': 'File receiving is disabled for this device',
      });
    }

    final rawFileName = request.headers['x-linkdrop-file-name'] ?? 'file.bin';
    final fileName = sanitizeFileName(rawFileName);
    final totalBytes =
        int.tryParse(request.headers['x-linkdrop-file-size'] ?? '') ?? 0;
    final mimeType =
        request.headers['x-linkdrop-mime-type'] ?? 'application/octet-stream';
    final clipKind =
        (request.headers['x-linkdrop-clip-kind']?.trim().toLowerCase()) ??
            'file';
    if (clipKind == 'clipboard_image' && cfg.isImageReceiveMuted) {
      try {
        await request.read().drain<void>();
      } catch (_) {}
      return _jsonResponse(200, {
        'ok': true,
        'ignored': 'image_muted',
        'muteUntilMs': cfg.imageMuteUntilMs,
      });
    }
    final transferId =
        'rx-${DateTime.now().microsecondsSinceEpoch}-${fileName.hashCode.abs()}';

    final saveDir = Directory(cfg.saveDirectory);
    final useHook = filePersistHook != null;
    final targetDir = useHook
        ? Directory(p.join(Directory.systemTemp.path, 'linkdrop_staging'))
        : saveDir;
    final targetFile = await allocateUniqueFile(targetDir, fileName);

    onFileProgress?.call(
      transferId: transferId,
      fileName: fileName,
      senderName: senderName,
      totalBytes: totalBytes,
      receivedBytes: 0,
      completed: false,
    );

    IOSink? sink;
    var bytesReceived = 0;
    final digestSink = _DigestAccumulator();
    final hashInput = sha256.startChunkedConversion(digestSink);

    try {
      sink = targetFile.openWrite();
      var lastNotifyMs = 0;
      await for (final chunk in request.read()) {
        sink.add(chunk);
        hashInput.add(chunk);
        bytesReceived += chunk.length;
        final nowMs = DateTime.now().millisecondsSinceEpoch;
        if (nowMs - lastNotifyMs >= 120) {
          lastNotifyMs = nowMs;
          onFileProgress?.call(
            transferId: transferId,
            fileName: fileName,
            senderName: senderName,
            totalBytes: totalBytes > 0 ? totalBytes : bytesReceived,
            receivedBytes: bytesReceived,
            completed: false,
          );
        }
      }
      await sink.flush();
      await sink.close();
      sink = null;
      hashInput.close();

      var finalPath = targetFile.path;
      String? localCachePath;
      final isImg = mimeType.toLowerCase().startsWith('image/') ||
          clipKind == 'clipboard_image';
      if (isImg) {
        try {
          final previewDir = Directory(
            p.join(Directory.systemTemp.path, 'linkdrop_img_previews'),
          );
          final previewFile = await allocateUniqueFile(previewDir, fileName);
          await targetFile.copy(previewFile.path);
          localCachePath = previewFile.path;
        } catch (_) {}
      }

      if (useHook) {
        final persisted = await filePersistHook!(
          tempFilePath: targetFile.path,
          fileName: fileName,
          mimeType: mimeType,
          clipKind: clipKind,
        );
        if (persisted != null && persisted.isNotEmpty) {
          finalPath = persisted;
          try {
            await targetFile.delete();
          } catch (_) {}
        } else {
          // Fallback to regular saveDir if SAF persist returned null.
          final fallback = await allocateUniqueFile(saveDir, fileName);
          await targetFile.copy(fallback.path);
          try {
            await targetFile.delete();
          } catch (_) {}
          finalPath = fallback.path;
        }
      } else {
        localCachePath ??= finalPath;
      }

      final shaHex = digestSink.value?.toString() ?? '';
      onFileProgress?.call(
        transferId: transferId,
        fileName: fileName,
        senderName: senderName,
        totalBytes: totalBytes > 0 ? totalBytes : bytesReceived,
        receivedBytes: bytesReceived,
        completed: true,
        savedPath: finalPath,
      );
      await onFileCompleted?.call(
        transferId: transferId,
        fileName: fileName,
        senderId: senderId,
        senderName: senderName,
        mimeType: mimeType,
        clipKind: clipKind,
        savedPath: finalPath,
        localCachePath: localCachePath,
        bytesReceived: bytesReceived,
        sha256Hex: shaHex,
      );

      return _jsonResponse(200, {
        'ok': true,
        'fileName': fileName,
        'savedPath': finalPath,
        'bytesReceived': bytesReceived,
        'sha256': shaHex,
        'clipKind': clipKind,
      });
    } catch (e) {
      try {
        await sink?.close();
      } catch (_) {}
      try {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      } catch (_) {}
      onFileProgress?.call(
        transferId: transferId,
        fileName: fileName,
        senderName: senderName,
        totalBytes: totalBytes,
        receivedBytes: bytesReceived,
        completed: false,
        error: e.toString(),
      );
      return _jsonResponse(500, {'ok': false, 'error': e.toString()});
    }
  }

  Future<Response> _handleClipboard(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }

    final cfg = configProvider();
    final bodyStr = await request.readAsString();
    Map<String, dynamic> data;
    try {
      data = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      return _jsonResponse(400, {'ok': false, 'error': 'Invalid JSON body'});
    }

    final entry = ClipboardEntry.fromJson(data, isIncoming: true);
    if (entry.originDeviceId == cfg.deviceId) {
      return _jsonResponse(200, {'ok': true, 'ignored': 'self-origin'});
    }

    final perms = _resolvePermissions(request, entry.originDeviceId);
    if (!cfg.globalAcceptClipboard || !perms.receiveClipboard) {
      return _jsonResponse(403, {
        'ok': false,
        'error': 'Clipboard receiving is disabled for this device',
      });
    }

    await onClipboardReceived?.call(entry);
    return _jsonResponse(200, {'ok': true, 'id': entry.id});
  }

  FutureOr<Response> _handleWebSocket(Request request) {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    final peerId = (request.headers['x-linkdrop-sender-id'] ??
            request.url.queryParameters['deviceId'] ??
            '')
        .trim();
    final cfg = configProvider();
    final handler = webSocketHandler((WebSocketChannel channel, String? _) {
      _wsClients.add(channel);
      if (peerId.isNotEmpty && peerId != cfg.deviceId) {
        final prev = _peerWsClients[peerId];
        _peerWsClients[peerId] = channel;
        if (prev != null && prev != channel) {
          _wsClients.remove(prev);
          try {
            prev.sink.close();
          } catch (_) {}
        }
        onPeerWsConnectionChanged?.call(peerId, true);
      }
      try {
        channel.sink.add(
          jsonEncode({
            'type': 'hello',
            'deviceId': cfg.deviceId,
            'deviceName': cfg.deviceName,
          }),
        );
      } catch (_) {}

      void cleanup() {
        _wsClients.remove(channel);
        if (peerId.isNotEmpty && _peerWsClients[peerId] == channel) {
          _peerWsClients.remove(peerId);
          onPeerWsConnectionChanged?.call(peerId, false);
        }
      }

      channel.stream.listen(
        (message) async {
          if (message is! String) return;
          try {
            final parsed = jsonDecode(message);
            if (parsed is! Map<String, dynamic>) return;
            final type = parsed['type'] as String? ?? '';
            if (type == 'ping') {
              try {
                channel.sink.add(
                  jsonEncode({'type': 'pong', 'deviceId': cfg.deviceId}),
                );
              } catch (_) {}
              return;
            }
            if (type == 'clipboard' &&
                parsed['payload'] is Map<String, dynamic>) {
              final currentCfg = configProvider();
              final entry = ClipboardEntry.fromJson(
                parsed['payload'] as Map<String, dynamic>,
                isIncoming: true,
              );
              final perms = _resolvePermissions(request, entry.originDeviceId);
              if (entry.originDeviceId != currentCfg.deviceId &&
                  currentCfg.globalAcceptClipboard &&
                  perms.receiveClipboard) {
                await onClipboardReceived?.call(entry);
              }
            }
          } catch (_) {}
        },
        onDone: cleanup,
        onError: (_) => cleanup(),
      );
    });
    return handler(request);
  }
}

class _DigestAccumulator implements Sink<Digest> {
  Digest? value;

  @override
  void add(Digest data) {
    value = data;
  }

  @override
  void close() {}
}
