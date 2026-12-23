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
import 'tailscale_discovery.dart';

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
typedef OfferDownloadProgressCallback = void Function({
  required String offerId,
  required String fileName,
  required int sentBytes,
  required int totalBytes,
  required bool completed,
});

typedef PeerPermissionLookup = DevicePermissions Function(
  String senderId,
  String remoteHost,
);

typedef OfferSourceLookup = PeerDevice? Function(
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
    this.confirmBeforeReceiveFile = false,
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
  /// When true, ordinary files (`clipKind != 'clipboard_image'`) arriving on
  /// direct `/api/v1/files/upload` are rejected with 409 `offer_required` so
  /// senders must use `/api/v1/files/offer` and wait for user approval.
  final bool confirmBeforeReceiveFile;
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

class _PeerWsMeta {
  const _PeerWsMeta({
    required this.id,
    required this.name,
    required this.platform,
    required this.connectedAtMs,
  });

  final String id;
  final String name;
  final DevicePlatform platform;
  final int connectedAtMs;

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'platform': platform.name,
        'online': true,
      };
}

class _RelayFileEntry {
  const _RelayFileEntry({
    required this.filePath,
    required this.fileName,
    required this.mimeType,
    required this.fileSize,
    required this.createdAtMs,
  });

  final String filePath;
  final String fileName;
  final String mimeType;
  final int fileSize;
  final int createdAtMs;
}

class LinkDropServer {
  static const int defaultMaxRelayFileBytes = 512 * 1024 * 1024; // 512 MB
  static const int defaultMaxUploadFileBytes = 4 * 1024 * 1024 * 1024; // 4 GB
  static const Duration defaultStreamReadTimeout = Duration(seconds: 45);
  static const int _relayTtlMs = 15 * 60 * 1000; // 15 minutes

  LinkDropServer({
    required this.configProvider,
    required this.permissionLookup,
    this.peerPermissionLookup,
    this.offerSourceLookup,
    this.onFileProgress,
    this.onFileCompleted,
    this.onFileOfferReceived,
    this.onOfferDownloadProgress,
    this.onClipboardReceived,
    this.onPeerPaired,
    this.onPeerWsConnectionChanged,
    this.filePersistHook,
    this.maxRelayFileBytes = defaultMaxRelayFileBytes,
    this.maxUploadFileBytes = defaultMaxUploadFileBytes,
    this.streamReadTimeout = defaultStreamReadTimeout,
  });

  final LinkDropServerConfig Function() configProvider;
  final SenderPermissionLookup permissionLookup;
  final PeerPermissionLookup? peerPermissionLookup;
  final OfferSourceLookup? offerSourceLookup;
  final FileProgressCallback? onFileProgress;
  final FileCompletedCallback? onFileCompleted;
  final FutureOr<void> Function(IncomingFileOffer offer)? onFileOfferReceived;
  final OfferDownloadProgressCallback? onOfferDownloadProgress;
  final FutureOr<void> Function(ClipboardEntry entry)? onClipboardReceived;
  final FutureOr<void> Function(PeerDevice peer)? onPeerPaired;
  final void Function(String peerId, bool connected)? onPeerWsConnectionChanged;
  final FilePersistHook? filePersistHook;
  final int maxRelayFileBytes;
  final int maxUploadFileBytes;
  final Duration streamReadTimeout;

  HttpServer? _httpServer;
  final Set<WebSocketChannel> _wsClients = {};
  final Map<String, WebSocketChannel> _peerWsClients = {};
  final Map<String, _PeerWsMeta> _peerWsMeta = {};
  final Map<String, _OutgoingOfferEntry> _outgoingOffers = {};
  final Map<String, _RelayFileEntry> _relayFiles = {};
  final Map<String, Timer> _relayDeleteTimers = {};

  bool get isRunning => _httpServer != null;
  int? get boundPort => _httpServer?.port;
  bool isPeerConnectedViaWs(String peerId) =>
      peerId.isNotEmpty && _peerWsClients.containsKey(peerId);
  Set<String> get connectedWsPeerIds => Set.unmodifiable(_peerWsClients.keys);

  List<Map<String, dynamic>> get connectedWsPeersSnapshot =>
      _peerWsMeta.values.map((m) => m.toJson()).toList();

  void _broadcastHubPeers() {
    broadcastEvent({
      'type': 'hub_peers',
      'peers': connectedWsPeersSnapshot,
    });
  }

  void _purgeExpiredRelayFiles() {
    final now = DateTime.now().millisecondsSinceEpoch;
    final expiredIds = _relayFiles.entries
        .where((e) => now - e.value.createdAtMs > _relayTtlMs)
        .map((e) => e.key)
        .toList();
    for (final id in expiredIds) {
      _removeRelayFile(id);
    }
  }

  void _removeRelayFile(String id) {
    _relayDeleteTimers.remove(id)?.cancel();
    final entry = _relayFiles.remove(id);
    if (entry != null) {
      unawaited(
        File(entry.filePath).delete().catchError((_) => File(entry.filePath)),
      );
    }
  }

  void _scheduleRelayCleanup(String id, {Duration delay = const Duration(seconds: 90)}) {
    _relayDeleteTimers.remove(id)?.cancel();
    _relayDeleteTimers[id] = Timer(delay, () => _removeRelayFile(id));
  }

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
        _peerWsMeta.remove(peerId);
        onPeerWsConnectionChanged?.call(peerId, false);
        _broadcastHubPeers();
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

  /// Atomically reserves a unique file path inside [dir] using OS-level
  /// exclusive creation (`O_CREAT | O_EXCL`), preventing concurrent transfers
  /// with identical filenames from racing and overwriting one another.
  static Future<File> allocateUniqueFile(Directory dir, String fileName) async {
    await dir.create(recursive: true);

    Future<File?> tryReserve(String name) async {
      final candidate = File(p.join(dir.path, name));
      try {
        await candidate.create(exclusive: true);
        return candidate;
      } on PathExistsException {
        return null;
      } on FileSystemException catch (e) {
        final code = e.osError?.errorCode;
        if (code == 17 /* EEXIST */ ||
            code == 80 /* ERROR_FILE_EXISTS */ ||
            code == 183 /* ERROR_ALREADY_EXISTS */) {
          return null;
        }
        rethrow;
      }
    }

    final initial = await tryReserve(fileName);
    if (initial != null) return initial;

    final ext = p.extension(fileName);
    final stem = p.basenameWithoutExtension(fileName);
    for (var i = 1; i < 10000; i++) {
      final reserved = await tryReserve('$stem ($i)$ext');
      if (reserved != null) return reserved;
    }

    for (var attempt = 0; attempt < 32; attempt++) {
      final nonce = LinkDropSecurity.generateSecureToken(length: 6);
      final reserved = await tryReserve(
        '${stem}_${DateTime.now().microsecondsSinceEpoch}_$nonce$ext',
      );
      if (reserved != null) return reserved;
    }
    throw FileSystemException(
      'Unable to allocate unique filename',
      p.join(dir.path, fileName),
    );
  }

  Handler buildHandler() {
    final router = Router()
      ..get('/api/v1/info', _handleInfo)
      ..get('/api/v1/hub/peers', _handleHubPeers)
      ..post('/api/v1/pair', _handlePair)
      ..post('/api/v1/files/upload', _handleFileUpload)
      ..post('/api/v1/files/offer', _handleFileOfferReceive)
      ..get('/api/v1/files/offer/<offerId>', _handleFileOfferDownload)
      ..post('/api/v1/relay/clipboard', _handleRelayClipboard)
      ..post('/api/v1/relay/upload', _handleRelayUpload)
      ..get('/api/v1/relay/download/<offerId>', _handleFileOfferDownload)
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
    _peerWsMeta.clear();
    for (final id in _relayFiles.keys.toList()) {
      _removeRelayFile(id);
    }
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

  Response _jsonResponse(
    int statusCode,
    Map<String, dynamic> body, {
    Map<String, String>? extraHeaders,
  }) {
    return Response(
      statusCode,
      body: jsonEncode(body),
      headers: {
        'content-type': 'application/json; charset=utf-8',
        ...?extraHeaders,
      },
    );
  }

  Future<void> _drainSmallBody(Request request, int declaredBytes) async {
    if (declaredBytes <= 0 || declaredBytes > 256 * 1024) return;
    try {
      await request.read().drain<void>().timeout(const Duration(seconds: 2));
    } catch (_) {}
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

    var host = (data['host'] as String?)?.trim() ?? '';
    final remoteHost = _remoteHost(request);
    if ((host.isEmpty || TailscaleDiscovery.isVirtualTunnelIp(host)) &&
        remoteHost.isNotEmpty &&
        !TailscaleDiscovery.isVirtualTunnelIp(remoteHost)) {
      host = remoteHost;
    }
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
      'version': '1.5.0',
      'port': boundPort ?? cfg.port,
      'requiresToken': cfg.token.isNotEmpty,
      'acceptingFiles': cfg.globalAcceptFiles,
      'acceptingClipboard': cfg.globalAcceptClipboard,
      'supportsFileOffer': true,
      'supportsRelay': true,
      'isHub': true,
      'imageReceiveMuted': cfg.isImageReceiveMuted,
      'imageMuteUntilMs': cfg.imageMuteUntilMs,
    });
  }

  Future<Response> _handleHubPeers(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    final cfg = configProvider();
    return _jsonResponse(200, {
      'ok': true,
      'hubId': cfg.deviceId,
      'hubName': cfg.deviceName,
      'peers': connectedWsPeersSnapshot,
    });
  }

  Future<Response> _handleRelayClipboard(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    final bodyStr = await request.readAsString();
    Map<String, dynamic> data;
    try {
      data = jsonDecode(bodyStr) as Map<String, dynamic>;
    } catch (_) {
      return _jsonResponse(400, {'ok': false, 'error': 'Invalid JSON body'});
    }

    final targetId = (request.headers['x-linkdrop-target-id'] ??
            data['targetDeviceId'] as String? ??
            '')
        .trim();
    if (targetId.isEmpty) {
      return _jsonResponse(400, {'ok': false, 'error': 'Missing targetDeviceId'});
    }

    final originId = (data['originDeviceId'] as String?)?.trim() ?? '';
    final payload = Map<String, dynamic>.from(data)..remove('targetDeviceId');
    final event = {'type': 'clipboard', 'payload': payload};

    if (targetId == '*') {
      var delivered = 0;
      for (final peerId in _peerWsClients.keys.toList()) {
        if (peerId == originId) continue;
        if (sendWsEventToPeer(peerId, event)) {
          delivered++;
        }
      }
      return _jsonResponse(200, {'ok': true, 'deliveredCount': delivered});
    }

    if (targetId == originId) {
      return _jsonResponse(200, {'ok': true, 'ignored': 'self-target'});
    }
    if (!sendWsEventToPeer(targetId, event)) {
      return _jsonResponse(
        404,
        {'ok': false, 'error': '目标设备当前未连接到中转 Hub'},
      );
    }
    return _jsonResponse(200, {
      'ok': true,
      'delivered': true,
      'targetId': targetId,
    });
  }

  Future<Response> _handleRelayUpload(Request request) async {
    if (!_isAuthorized(request)) {
      return _jsonResponse(401, {'ok': false, 'error': 'Invalid token'});
    }
    _purgeExpiredRelayFiles();

    final targetId = request.headers['x-linkdrop-target-id']?.trim() ?? '';
    if (targetId.isEmpty) {
      return _jsonResponse(400, {'ok': false, 'error': 'Missing targetDeviceId'});
    }
    if (!isPeerConnectedViaWs(targetId)) {
      try {
        await request.read().drain<void>();
      } catch (_) {}
      return _jsonResponse(
        404,
        {'ok': false, 'error': '目标设备当前未连接到中转 Hub'},
      );
    }

    final declaredSize =
        int.tryParse(request.headers['x-linkdrop-file-size'] ?? '') ??
            int.tryParse(request.headers['content-length'] ?? '') ??
            0;
    if (declaredSize > maxRelayFileBytes) {
      try {
        await request.read().drain<void>();
      } catch (_) {}
      return _jsonResponse(413, {
        'ok': false,
        'error':
            '文件超过中转上限 (${(maxRelayFileBytes / (1024 * 1024)).round()} MB)',
      });
    }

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
    final fileName =
        sanitizeFileName(request.headers['x-linkdrop-file-name'] ?? 'file.bin');
    final mimeType =
        request.headers['x-linkdrop-mime-type'] ?? 'application/octet-stream';
    final clipKind =
        (request.headers['x-linkdrop-clip-kind']?.trim().toLowerCase()) ??
            'file';

    final relayId =
        'relay-${DateTime.now().microsecondsSinceEpoch}-${LinkDropSecurity.generateSecureToken(length: 8)}';
    final relayDir =
        Directory(p.join(Directory.systemTemp.path, 'linkdrop_relay_spool'));
    await relayDir.create(recursive: true);
    final spoolFile = File(p.join(relayDir.path, '$relayId.bin'));

    final sink = spoolFile.openWrite();
    var sinkClosed = false;
    var bytesReceived = 0;
    try {
      await for (final chunk in request.read().timeout(streamReadTimeout)) {
        bytesReceived += chunk.length;
        if (bytesReceived > maxRelayFileBytes) {
          await sink.close();
          sinkClosed = true;
          if (await spoolFile.exists()) await spoolFile.delete();
          return _jsonResponse(
            413,
            {
              'ok': false,
              'error':
                  '文件超过中转上限 (${(maxRelayFileBytes / (1024 * 1024)).round()} MB)',
            },
            extraHeaders: const {'connection': 'close'},
          );
        }
        sink.add(chunk);
      }
      await sink.flush();
      await sink.close();
      sinkClosed = true;
    } on TimeoutException {
      if (!sinkClosed) {
        try {
          await sink.close();
        } catch (_) {}
      }
      try {
        if (await spoolFile.exists()) await spoolFile.delete();
      } catch (_) {}
      return _jsonResponse(
        408,
        {'ok': false, 'error': '中转上传超时，请重试'},
        extraHeaders: const {'connection': 'close'},
      );
    } catch (e) {
      if (!sinkClosed) {
        try {
          await sink.close();
        } catch (_) {}
      }
      try {
        if (await spoolFile.exists()) await spoolFile.delete();
      } catch (_) {}
      return _jsonResponse(500, {'ok': false, 'error': e.toString()});
    }

    final nowMs = DateTime.now().millisecondsSinceEpoch;
    _relayFiles[relayId] = _RelayFileEntry(
      filePath: spoolFile.path,
      fileName: fileName,
      mimeType: mimeType,
      fileSize: bytesReceived,
      createdAtMs: nowMs,
    );
    _scheduleRelayCleanup(
      relayId,
      delay: const Duration(milliseconds: _relayTtlMs),
    );

    final offer = IncomingFileOffer(
      offerId: relayId,
      senderId: senderId,
      senderName: senderName,
      senderHost: '',
      senderPort: 0,
      senderToken: '',
      fileName: fileName,
      fileSize: bytesReceived,
      mimeType: mimeType,
      clipKind: clipKind,
      timestampMs: nowMs,
    );
    final eventType =
        clipKind == 'clipboard_image' ? 'image_push' : 'file_offer';
    final delivered = sendWsEventToPeer(targetId, {
      'type': eventType,
      'payload': offer.toJson(),
    });
    if (!delivered) {
      _removeRelayFile(relayId);
      return _jsonResponse(
        404,
        {'ok': false, 'error': '目标设备已断开中转 Hub'},
      );
    }

    return _jsonResponse(200, {
      'ok': true,
      'relayId': relayId,
      'fileName': fileName,
      'bytesReceived': bytesReceived,
      'delivered': true,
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
    final rawOffer = IncomingFileOffer.fromJson(data);
    if (rawOffer.offerId.isEmpty) {
      return _jsonResponse(400, {'ok': false, 'error': 'Missing offerId'});
    }
    if (rawOffer.senderId == cfg.deviceId) {
      return _jsonResponse(200, {'ok': true, 'ignored': 'self-origin'});
    }
    final perms = _resolvePermissions(request, rawOffer.senderId);
    if (!cfg.globalAcceptFiles || !perms.allowReceiveFiles) {
      return _jsonResponse(403, {
        'ok': false,
        'error': 'File receiving is disabled for this device',
      });
    }

    // Bind download endpoint to the authenticated paired peer (or TCP remoteHost
    // when no peer registry is configured) so an untrusted JSON payload can
    // never redirect receiver pulls toward arbitrary internal LAN/loopback URLs.
    final remoteHost = _remoteHost(request);
    String resolvedHost;
    int resolvedPort;
    String resolvedToken;

    if (offerSourceLookup != null) {
      final paired = offerSourceLookup!(rawOffer.senderId, remoteHost);
      if (paired != null &&
          paired.host.trim().isNotEmpty &&
          paired.port > 0 &&
          paired.port <= 65535) {
        resolvedHost = paired.host.trim();
        resolvedPort = paired.port;
        resolvedToken =
            paired.token.isNotEmpty ? paired.token : rawOffer.senderToken;
      } else if (LinkDropSecurity.isLoopbackAddress(remoteHost) &&
          rawOffer.senderPort > 0 &&
          rawOffer.senderPort <= 65535) {
        resolvedHost = remoteHost;
        resolvedPort = rawOffer.senderPort;
        resolvedToken = rawOffer.senderToken;
      } else {
        return _jsonResponse(403, {
          'ok': false,
          'error': 'Offer sender is not a paired direct device',
        });
      }
    } else {
      if (remoteHost.isEmpty ||
          rawOffer.senderPort <= 0 ||
          rawOffer.senderPort > 65535) {
        return _jsonResponse(400, {'ok': false, 'error': 'Invalid offer source'});
      }
      resolvedHost = remoteHost;
      resolvedPort = rawOffer.senderPort;
      resolvedToken = rawOffer.senderToken;
    }

    final boundOffer = IncomingFileOffer(
      offerId: rawOffer.offerId,
      senderId: rawOffer.senderId,
      senderName: rawOffer.senderName,
      senderHost: resolvedHost,
      senderPort: resolvedPort,
      senderToken: resolvedToken,
      fileName: rawOffer.fileName,
      fileSize: rawOffer.fileSize,
      mimeType: rawOffer.mimeType,
      clipKind: rawOffer.clipKind,
      timestampMs: rawOffer.timestampMs,
    );

    await onFileOfferReceived?.call(boundOffer);
    return _jsonResponse(200, {
      'ok': true,
      'offerId': boundOffer.offerId,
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
    _purgeExpiredRelayFiles();
    final entry = _outgoingOffers[offerId];
    if (entry != null) {
      final file = File(entry.filePath);
      if (!await file.exists()) {
        _outgoingOffers.remove(offerId);
        return _jsonResponse(
          404,
          {'ok': false, 'error': 'Source file no longer exists'},
        );
      }
      final length = await file.length();
      Stream<List<int>> bodyStream = file.openRead();
      if (onOfferDownloadProgress != null) {
        var sentBytes = 0;
        var lastNotifyMs = 0;
        onOfferDownloadProgress!(
          offerId: offerId,
          fileName: entry.fileName,
          sentBytes: 0,
          totalBytes: length,
          completed: false,
        );
        bodyStream = bodyStream.transform(
          StreamTransformer<List<int>, List<int>>.fromHandlers(
            handleData: (chunk, sink) {
              sentBytes += chunk.length;
              final nowMs = DateTime.now().millisecondsSinceEpoch;
              if (nowMs - lastNotifyMs >= 120) {
                lastNotifyMs = nowMs;
                onOfferDownloadProgress!(
                  offerId: offerId,
                  fileName: entry.fileName,
                  sentBytes: sentBytes,
                  totalBytes: length,
                  completed: false,
                );
              }
              sink.add(chunk);
            },
            handleDone: (sink) {
              onOfferDownloadProgress!(
                offerId: offerId,
                fileName: entry.fileName,
                sentBytes: sentBytes,
                totalBytes: length,
                completed: true,
              );
              sink.close();
            },
          ),
        );
      }
      return Response.ok(
        bodyStream,
        headers: {
          'content-type': entry.mimeType,
          'content-length': length.toString(),
          'x-linkdrop-file-name': Uri.encodeComponent(entry.fileName),
        },
      );
    }

    final relay = _relayFiles[offerId];
    if (relay == null) {
      return _jsonResponse(
        404,
        {'ok': false, 'error': 'Offer expired or not found'},
      );
    }
    final file = File(relay.filePath);
    if (!await file.exists()) {
      _removeRelayFile(offerId);
      return _jsonResponse(
        404,
        {'ok': false, 'error': 'Relay file no longer exists'},
      );
    }
    final length = await file.length();
    // Keep spooled file briefly (90s) after download begins so a single retry
    // succeeds, then automatically reclaim disk space.
    _scheduleRelayCleanup(offerId, delay: const Duration(seconds: 90));
    return Response.ok(
      file.openRead(),
      headers: {
        'content-type': relay.mimeType,
        'content-length': length.toString(),
        'x-linkdrop-file-name': Uri.encodeComponent(relay.fileName),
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
    final declaredSize =
        int.tryParse(request.headers['x-linkdrop-file-size'] ?? '') ??
            int.tryParse(request.headers['content-length'] ?? '') ??
            0;
    final totalBytes = declaredSize;
    final mimeType =
        request.headers['x-linkdrop-mime-type'] ?? 'application/octet-stream';
    final clipKind =
        (request.headers['x-linkdrop-clip-kind']?.trim().toLowerCase()) ??
            'file';

    // Enforce receiver-side confirmation uniformly across direct HTTP uploads
    // for ordinary files (screenshots `clipboard_image` still land in the temp
    // ring buffer unless muted).
    if (clipKind != 'clipboard_image' &&
        (cfg.confirmBeforeReceiveFile || !perms.autoAcceptFiles)) {
      await _drainSmallBody(request, declaredSize);
      return _jsonResponse(
        409,
        {
          'ok': false,
          'code': 'offer_required',
          'error': '接收端开启了接收前询问，请通过文件邀约 (/api/v1/files/offer) 发送',
        },
        extraHeaders: const {'connection': 'close'},
      );
    }

    if (declaredSize > maxUploadFileBytes) {
      await _drainSmallBody(request, declaredSize);
      return _jsonResponse(
        413,
        {
          'ok': false,
          'error':
              '文件超过单文件接收上限 (${(maxUploadFileBytes / (1024 * 1024)).round()} MB)',
        },
        extraHeaders: const {'connection': 'close'},
      );
    }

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

    final fileSink = targetFile.openWrite();
    var sinkClosed = false;
    var bytesReceived = 0;
    final digestSink = _DigestAccumulator();
    final hashInput = sha256.startChunkedConversion(digestSink);

    Future<void> closeSinkSafely() async {
      if (sinkClosed) return;
      sinkClosed = true;
      try {
        await fileSink.close();
      } catch (_) {}
    }

    try {
      var lastNotifyMs = 0;
      await for (final chunk in request.read().timeout(streamReadTimeout)) {
        bytesReceived += chunk.length;
        if (bytesReceived > maxUploadFileBytes) {
          await closeSinkSafely();
          try {
            if (await targetFile.exists()) await targetFile.delete();
          } catch (_) {}
          final errMsg =
              '文件超过单文件接收上限 (${(maxUploadFileBytes / (1024 * 1024)).round()} MB)';
          onFileProgress?.call(
            transferId: transferId,
            fileName: fileName,
            senderName: senderName,
            totalBytes: totalBytes,
            receivedBytes: bytesReceived,
            completed: false,
            error: errMsg,
          );
          return _jsonResponse(
            413,
            {'ok': false, 'error': errMsg},
            extraHeaders: const {'connection': 'close'},
          );
        }
        fileSink.add(chunk);
        hashInput.add(chunk);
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
      await fileSink.flush();
      await closeSinkSafely();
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
    } on TimeoutException {
      await closeSinkSafely();
      try {
        if (await targetFile.exists()) {
          await targetFile.delete();
        }
      } catch (_) {}
      const errMsg = '文件接收超时（连接长时间无数据）';
      onFileProgress?.call(
        transferId: transferId,
        fileName: fileName,
        senderName: senderName,
        totalBytes: totalBytes,
        receivedBytes: bytesReceived,
        completed: false,
        error: errMsg,
      );
      return _jsonResponse(
        408,
        {'ok': false, 'error': errMsg},
        extraHeaders: const {'connection': 'close'},
      );
    } catch (e) {
      await closeSinkSafely();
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
    final rawPeerName = (request.headers['x-linkdrop-sender-name'] ??
            request.url.queryParameters['deviceName'] ??
            '')
        .trim();
    final peerName = () {
      if (rawPeerName.isEmpty) return peerId;
      try {
        return Uri.decodeComponent(rawPeerName);
      } catch (_) {
        return rawPeerName;
      }
    }();
    final peerPlatform = DevicePlatform.fromString(
      request.headers['x-linkdrop-platform'] ??
          request.url.queryParameters['platform'],
    );
    final cfg = configProvider();
    final handler = webSocketHandler((WebSocketChannel channel, String? _) {
      _wsClients.add(channel);
      if (peerId.isNotEmpty && peerId != cfg.deviceId) {
        final prev = _peerWsClients[peerId];
        _peerWsClients[peerId] = channel;
        _peerWsMeta[peerId] = _PeerWsMeta(
          id: peerId,
          name: peerName.isNotEmpty ? peerName : peerId,
          platform: peerPlatform,
          connectedAtMs: DateTime.now().millisecondsSinceEpoch,
        );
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
            'isHub': true,
          }),
        );
      } catch (_) {}
      _broadcastHubPeers();

      void cleanup() {
        _wsClients.remove(channel);
        if (peerId.isNotEmpty && _peerWsClients[peerId] == channel) {
          _peerWsClients.remove(peerId);
          _peerWsMeta.remove(peerId);
          onPeerWsConnectionChanged?.call(peerId, false);
          _broadcastHubPeers();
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
