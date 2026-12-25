import 'dart:async';
import 'dart:convert';
import 'dart:io';

import '../models/clipboard_item.dart';
import '../models/device.dart';
import '../models/transfer_record.dart';

class HubPeerInfo {
  const HubPeerInfo({
    required this.id,
    required this.name,
    required this.platform,
    this.online = true,
  });

  final String id;
  final String name;
  final DevicePlatform platform;
  final bool online;

  factory HubPeerInfo.fromJson(Map<String, dynamic> json) {
    final id = (json['id'] as String?)?.trim() ?? '';
    final name = (json['name'] as String?)?.trim() ?? '';
    return HubPeerInfo(
      id: id,
      name: name.isNotEmpty ? name : id,
      platform: DevicePlatform.fromString(json['platform'] as String?),
      online: json['online'] as bool? ?? true,
    );
  }
}

/// Maintains lightweight outbound WebSocket tunnels to paired peers and/or a
/// configured Relay Hub (`/api/v1/ws`).
///
/// This enables instant bidirectional sync (clipboard, screenshots, photos, and
/// file offers) even when devices cannot accept inbound TCP connections—e.g.
/// when running Clash Meta (`type: tailscale` outbound-only), campus Wi-Fi
/// client isolation, CGNAT, or strict NAT—and its periodic keepalive ping also
/// wakes and keeps lazy Tailscale proxies online.
class ReverseWsManager {
  ReverseWsManager({
    required this.selfIdProvider,
    required this.selfNameProvider,
    required this.selfPlatformProvider,
    required this.onClipboard,
    required this.onFileOffer,
    required this.onImagePush,
    this.onHubPeersChanged,
    this.onConnectionChanged,
  });

  final String Function() selfIdProvider;
  final String Function() selfNameProvider;
  final DevicePlatform Function() selfPlatformProvider;
  final Future<void> Function(PeerDevice peer, ClipboardEntry entry)
      onClipboard;
  final Future<void> Function(PeerDevice peer, IncomingFileOffer offer)
      onFileOffer;
  final Future<void> Function(PeerDevice peer, IncomingFileOffer offer)
      onImagePush;
  final void Function(PeerDevice peer, List<HubPeerInfo> peers)?
      onHubPeersChanged;
  final void Function(String peerId, bool connected)? onConnectionChanged;

  final Map<String, _PeerWsSession> _sessions = {};
  bool _disposed = false;

  bool isConnected(String peerId) => _sessions[peerId]?.connected ?? false;

  void syncPeers(List<PeerDevice> peers) {
    if (_disposed) return;
    final desired = <String, PeerDevice>{};
    final seenEndpoints = <String>{};
    for (final p in peers) {
      final host = p.host.trim();
      if (host.isEmpty) continue;
      final endpointKey = '${host.toLowerCase()}:${p.port}';
      if (!seenEndpoints.add(endpointKey)) continue;
      desired[p.id] = p;
    }

    // Close removed sessions.
    for (final id in _sessions.keys.toList()) {
      if (!desired.containsKey(id)) {
        _sessions.remove(id)?.dispose();
      }
    }

    // Create or update sessions.
    for (final entry in desired.entries) {
      final existing = _sessions[entry.key];
      if (existing != null) {
        existing.updatePeer(entry.value);
      } else {
        final session = _PeerWsSession(
          manager: this,
          peer: entry.value,
        );
        _sessions[entry.key] = session;
        session.start();
      }
    }
  }

  /// Nudges any disconnected sessions to reconnect immediately (e.g. app resume).
  void reconnectNow() {
    if (_disposed) return;
    for (final s in _sessions.values) {
      s.reconnectIfDisconnected();
    }
  }

  void dispose() {
    _disposed = true;
    for (final s in _sessions.values) {
      s.dispose();
    }
    _sessions.clear();
  }
}

class _PeerWsSession {
  _PeerWsSession({
    required this.manager,
    required this.peer,
  });

  final ReverseWsManager manager;
  PeerDevice peer;

  WebSocket? _socket;
  HttpClient? _httpClient;
  StreamSubscription<dynamic>? _sub;
  Timer? _reconnectTimer;
  Timer? _pingTimer;
  bool _connecting = false;
  bool _disposed = false;
  bool _connected = false;
  DateTime? _connectedAt;
  int _backoffSec = 2;

  bool get connected => _connected;

  void start() {
    unawaited(_connect());
  }

  void updatePeer(PeerDevice next) {
    final endpointChanged = next.host != peer.host ||
        next.port != peer.port ||
        next.token != peer.token;
    peer = next;
    if (endpointChanged) {
      _backoffSec = 2;
      _closeSocket(notify: true);
      _reconnectTimer?.cancel();
      unawaited(_connect());
    }
  }

  void reconnectIfDisconnected() {
    if (_disposed || _connected || _connecting) return;
    _backoffSec = 2;
    _reconnectTimer?.cancel();
    unawaited(_connect());
  }

  Future<void> _connect() async {
    if (_disposed || _connecting || _connected) return;
    _connecting = true;
    try {
      final selfId = manager.selfIdProvider();
      final selfName = manager.selfNameProvider();
      final selfPlatform = manager.selfPlatformProvider().name;
      final uri = Uri(
        scheme: 'ws',
        host: peer.host,
        port: peer.port,
        path: '/api/v1/ws',
        queryParameters: {
          'deviceId': selfId,
          'deviceName': selfName,
          'platform': selfPlatform,
        },
      );
      final client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 6)
        ..findProxy = (_) => 'DIRECT';
      _httpClient = client;

      final headers = <String, dynamic>{
        'X-LinkDrop-Sender-Id': selfId,
        'X-LinkDrop-Sender-Name': Uri.encodeComponent(selfName),
        'X-LinkDrop-Platform': selfPlatform,
      };
      if (peer.token.isNotEmpty) {
        headers['X-LinkDrop-Token'] = peer.token;
      }

      final ws = await WebSocket.connect(
        uri.toString(),
        headers: headers,
        customClient: client,
      ).timeout(const Duration(seconds: 8));

      if (_disposed) {
        await ws.close();
        client.close(force: true);
        return;
      }

      ws.pingInterval = const Duration(seconds: 25);
      _socket = ws;
      _connected = true;
      _connectedAt = DateTime.now();
      manager.onConnectionChanged?.call(peer.id, true);

      _pingTimer?.cancel();
      _pingTimer = Timer.periodic(const Duration(seconds: 30), (_) {
        try {
          _socket?.add(jsonEncode({'type': 'ping'}));
        } catch (_) {
          _handleDisconnect();
        }
      });

      _sub = ws.listen(
        (raw) => unawaited(_handleMessage(raw)),
        onDone: _handleDisconnect,
        onError: (_) => _handleDisconnect(),
        cancelOnError: true,
      );
    } catch (_) {
      _closeSocket(notify: false);
      _scheduleReconnect();
    } finally {
      _connecting = false;
    }
  }

  IncomingFileOffer _normalizeOffer(Map<String, dynamic> payload) {
    final raw = IncomingFileOffer.fromJson(payload);
    // Always pull from the authenticated peer endpoint we connected to, avoiding
    // multi-NIC or LAN-vs-Tailscale IP mismatches.
    return IncomingFileOffer(
      offerId: raw.offerId,
      senderId: raw.senderId.isNotEmpty ? raw.senderId : peer.id,
      senderName: raw.senderName.isNotEmpty ? raw.senderName : peer.name,
      senderHost: peer.host,
      senderPort: peer.port,
      senderToken: peer.token.isNotEmpty ? peer.token : raw.senderToken,
      fileName: raw.fileName,
      fileSize: raw.fileSize,
      mimeType: raw.mimeType,
      clipKind: raw.clipKind,
      timestampMs: raw.timestampMs,
    );
  }

  Future<void> _handleMessage(dynamic raw) async {
    if (raw is! String) return;
    try {
      final parsed = jsonDecode(raw);
      if (parsed is! Map<String, dynamic>) return;
      final type = parsed['type'] as String? ?? '';
      final payload = parsed['payload'];
      if (type == 'clipboard' && payload is Map<String, dynamic>) {
        final entry = ClipboardEntry.fromJson(payload, isIncoming: true);
        await manager.onClipboard(peer, entry);
      } else if (type == 'file_offer' && payload is Map<String, dynamic>) {
        final offer = _normalizeOffer(payload);
        if (offer.offerId.isNotEmpty) {
          await manager.onFileOffer(peer, offer);
        }
      } else if (type == 'image_push' && payload is Map<String, dynamic>) {
        final offer = _normalizeOffer(payload);
        if (offer.offerId.isNotEmpty) {
          await manager.onImagePush(peer, offer);
        }
      } else if (type == 'hub_peers' && parsed['peers'] is List) {
        final rawPeers = parsed['peers'] as List;
        final peers = rawPeers
            .whereType<Map<String, dynamic>>()
            .map(HubPeerInfo.fromJson)
            .where((p) => p.id.isNotEmpty)
            .toList();
        manager.onHubPeersChanged?.call(peer, peers);
      }
    } catch (_) {}
  }

  void _handleDisconnect() {
    final connectedAt = _connectedAt;
    _connectedAt = null;
    if (connectedAt != null &&
        DateTime.now().difference(connectedAt) >= const Duration(seconds: 10)) {
      _backoffSec = 2;
    }
    _closeSocket(notify: true);
    _scheduleReconnect();
  }

  void _scheduleReconnect() {
    if (_disposed) return;
    _reconnectTimer?.cancel();
    final delay = Duration(seconds: _backoffSec);
    _backoffSec = (_backoffSec * 2).clamp(2, 12);
    _reconnectTimer = Timer(delay, () {
      if (!_disposed) unawaited(_connect());
    });
  }

  void _closeSocket({required bool notify}) {
    _pingTimer?.cancel();
    _pingTimer = null;
    unawaited(_sub?.cancel());
    _sub = null;
    try {
      _socket?.close();
    } catch (_) {}
    _socket = null;
    try {
      _httpClient?.close(force: true);
    } catch (_) {}
    _httpClient = null;
    if (_connected) {
      _connected = false;
      if (notify) {
        manager.onConnectionChanged?.call(peer.id, false);
      }
    }
  }

  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _reconnectTimer = null;
    _closeSocket(notify: false);
  }
}
