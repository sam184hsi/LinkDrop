import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

import '../models/clipboard_item.dart';
import '../models/device.dart';
import '../models/transfer_record.dart';
import '../services/clipboard_sync_service.dart';
import '../services/console_security.dart';
import '../services/linkdrop_client.dart';
import '../services/linkdrop_server.dart';
import '../services/native_bridge.dart';
import '../services/reverse_ws_manager.dart';
import '../services/rich_clipboard_service.dart';
import '../services/storage_service.dart';
import '../services/tailscale_discovery.dart';

class ClipboardPushReport {
  const ClipboardPushReport({
    this.clipboardEmpty = false,
    this.targetCount = 0,
    this.okCount = 0,
    this.failCount = 0,
    this.lastError,
    this.kindLabel,
  });

  final bool clipboardEmpty;
  final int targetCount;
  final int okCount;
  final int failCount;
  final String? lastError;
  final String? kindLabel;
}

class AppController extends ChangeNotifier {
  AppController({
    StorageService? storage,
    LinkDropClient? client,
    NativeBridge? nativeBridge,
  })  : _storage = storage ?? StorageService(),
        _client = client ?? LinkDropClient(),
        _nativeBridge = nativeBridge ?? NativeBridge();

  static const int maxAutoClipFileBytes = 500 * 1024 * 1024; // 500 MB

  final StorageService _storage;
  final LinkDropClient _client;
  final NativeBridge _nativeBridge;
  final RichClipboardService _richClipboard = RichClipboardService();

  LinkDropServer? _server;
  ClipboardSyncService? _clipboardSync;
  ReverseWsManager? _reverseWs;
  StreamSubscription<IncomingSharePayload>? _shareSub;
  StreamSubscription<({String text, String sha256, int timestampMs})>?
      _quickClipSub;
  StreamSubscription<List<String>>? _tempImagesRemovedSub;
  StreamSubscription<({List<String> refs, String? mediaUri})>?
      _tempImageKeptSub;
  StreamSubscription<int>? _imageMuteSub;
  StreamSubscription<({String offerId, bool accepted, String? fileName})>?
      _fileOfferDecisionSub;
  Timer? _probeTimer;
  Timer? _desktopClipTimer;
  Timer? _muteTickTimer;
  bool _desktopClipPolling = false;
  bool _desktopClipStarting = false;
  bool _desktopClipSeeded = false;
  bool _writingDesktopClip = false;
  int _desktopClipEpoch = 0;
  String? _lastDesktopClipSig;
  final Set<String> _appliedRichSignatures = {};
  final Map<String, int> _recentAutoSentSignatures = {};
  final Set<String> _handledOfferIds = {};
  final Map<String, int> _recentReceivedImageFingerprints = {};
  final Map<String, int> _recentReceivedImageHashes = {};
  final Map<String, ({String id, String name})> _receivedOrigins = {};
  final Set<int> _receivedFileSizes = {};
  int _trackedTempImageCount = 0;

  static const int _imageAutoDedupWindowMs = 5 * 60 * 1000;
  static const int _fileAutoDedupWindowMs = 10 * 1000;
  static const int _imageRxFingerprintWindowMs = 8 * 1000;
  static const int _imageRxHashWindowMs = 60 * 1000;

  bool _isDuplicateAutoSend(RichClipboardSnapshot snap, {int? nowMs}) {
    if (snap.signature.isEmpty) return false;
    final windowMs = switch (snap.kind) {
      RichClipboardKind.image => _imageAutoDedupWindowMs,
      RichClipboardKind.files => _fileAutoDedupWindowMs,
      _ => 0,
    };
    if (windowMs <= 0) return false;
    final prev = _recentAutoSentSignatures[snap.signature];
    if (prev == null) return false;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    return (now - prev) < windowMs;
  }

  void _recordAutoSentSignature(String signature, {int? nowMs}) {
    if (signature.isEmpty) return;
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    _recentAutoSentSignatures.remove(signature);
    _recentAutoSentSignatures[signature] = now;
    while (_recentAutoSentSignatures.length > 64) {
      _recentAutoSentSignatures.remove(_recentAutoSentSignatures.keys.first);
    }
  }

  /// Exposed for unit tests to verify auto-sync duplicate suppression.
  bool checkAndRecordAutoSendForTest(
    RichClipboardSnapshot snap, {
    int? nowMs,
  }) {
    if (_isDuplicateAutoSend(snap, nowMs: nowMs)) return false;
    _recordAutoSentSignature(snap.signature, nowMs: nowMs);
    return true;
  }

  void _recordBoundedSet(Set<String> set, String value, {int max = 128}) {
    if (value.isEmpty) return;
    set.remove(value);
    set.add(value);
    while (set.length > max) {
      set.remove(set.first);
    }
  }

  void _recordBoundedTimestamp(
    Map<String, int> map,
    String key,
    int nowMs, {
    int max = 64,
  }) {
    if (key.isEmpty) return;
    map.remove(key);
    map[key] = nowMs;
    while (map.length > max) {
      map.remove(map.keys.first);
    }
  }

  void _recordReceivedOrigin(
    String? key, {
    required String senderId,
    String senderName = '',
  }) {
    if (key == null || key.isEmpty) return;
    if (senderId.isEmpty && senderName.isEmpty) return;
    _receivedOrigins.remove(key);
    _receivedOrigins[key] = (id: senderId, name: senderName);
    while (_receivedOrigins.length > 250) {
      _receivedOrigins.remove(_receivedOrigins.keys.first);
    }
  }

  void _recordReceivedFileSize(int bytes) {
    if (bytes <= 0) return;
    _receivedFileSizes.remove(bytes);
    _receivedFileSizes.add(bytes);
    while (_receivedFileSizes.length > 250) {
      _receivedFileSizes.remove(_receivedFileSizes.first);
    }
  }

  bool _isOriginDevice(PeerDevice d, ({String id, String name})? origin) {
    if (origin == null) return false;
    if (origin.id.isNotEmpty && d.id == origin.id) return true;
    if (origin.id.isEmpty && origin.name.isNotEmpty && d.name == origin.name) {
      return true;
    }
    return false;
  }

  int get trackedTempImageCount => _trackedTempImageCount;
  bool get isImageReceiveMuted => _settings?.isImageReceiveMuted ?? false;

  bool get _useDesktopRichClipboard =>
      (Platform.isLinux || Platform.isWindows || Platform.isMacOS) &&
      _richClipboard.isSupported;

  bool get _isMobilePlatform => Platform.isAndroid || Platform.isIOS;

  bool isPeerConnectedViaReverseWs(String peerId) =>
      (_server?.isPeerConnectedViaWs(peerId) ?? false) ||
      (_reverseWs?.isConnected(peerId) ?? false);

  String get richClipboardBackend => _richClipboard.backendName;

  bool _initialized = false;
  AppSettings? _settings;
  List<String> _localIps = const [];
  List<PeerDevice> _devices = const [];
  final List<TransferRecord> _transfers = [];
  final List<ClipboardEntry> _clipboardHistory = [];
  final List<IncomingFileOffer> _pendingFileOffers = [];
  final Map<String, int> _offerNotifIds = {};
  final Map<String, String> _supersededOfferIds = {};
  final Map<String, TransferSpeedTracker> _transferSpeedTrackers = {};
  final Map<String, String> _offerToTransferId = {};
  final Map<String, HubPeerInfo> _hubPeers = {};
  final Set<String> _directOnlinePeerIds = {};
  IncomingSharePayload? _pendingShare;
  String? _serverError;
  String? _lastSyncError;
  bool _hubConnected = false;
  String? _hubError;
  int? _hubLatencyMs;
  bool _probing = false;

  bool get initialized => _initialized;
  AppSettings get settings => _settings!;
  List<String> get localIps => _localIps;
  List<PeerDevice> get devices => List.unmodifiable(_devices);
  List<TransferRecord> get transfers => List.unmodifiable(_transfers);
  List<ClipboardEntry> get clipboardHistory =>
      List.unmodifiable(_clipboardHistory);
  List<IncomingFileOffer> get pendingFileOffers =>
      List.unmodifiable(_pendingFileOffers);
  IncomingSharePayload? get pendingShare => _pendingShare;
  bool get serverRunning => _server?.isRunning ?? false;
  int? get boundPort => _server?.boundPort;
  String? get serverError => _serverError;
  String? get lastSyncError => _lastSyncError;
  bool get hubConnected => _hubConnected;
  String? get hubError => _hubError;
  int? get hubLatencyMs => _hubLatencyMs;
  int get hubOnlinePeerCount => _hubPeers.length;
  bool get probing => _probing;

  bool _isHubPeerId(String peerId) =>
      _settings != null &&
      _settings!.hasHub &&
      peerId == _settings!.hubConfig.peerId;

  bool isPeerReachableViaHub(String peerId) =>
      _settings != null &&
      _settings!.hasHub &&
      _hubConnected &&
      _hubPeers.containsKey(peerId);

  bool _shouldTryDirectFirst(PeerDevice target) {
    if (target.host.isEmpty ||
        TailscaleDiscovery.isVirtualTunnelIp(target.host)) {
      return false;
    }
    return _directOnlinePeerIds.contains(target.id) ||
        !isPeerReachableViaHub(target.id);
  }

  void clearLastSyncError() {
    if (_lastSyncError != null) {
      _lastSyncError = null;
      notifyListeners();
    }
  }
  NativeBridge get nativeBridge => _nativeBridge;

  String get preferredLocalIp =>
      _localIps.isNotEmpty ? _localIps.first : '127.0.0.1';

  String get myPairingUri {
    final s = settings;
    return PeerDevice.buildPairingUri(
      id: s.deviceId,
      name: s.deviceName,
      host: preferredLocalIp,
      port: boundPort ?? s.port,
      token: s.token,
      platform: StorageService.currentPlatform(),
    );
  }

  Future<void> initialize() async {
    if (_initialized) return;
    _settings = await _storage.loadSettings();
    if (Platform.isAndroid &&
        (_settings!.deviceName.toLowerCase() == 'localhost' ||
            _settings!.deviceName == 'Android Device')) {
      final model = await _nativeBridge.getDeviceModel();
      if (model != null && model.isNotEmpty) {
        _settings = _settings!.copyWith(deviceName: model);
        await _storage.saveSettings(_settings!);
      }
    }
    if (Platform.isAndroid) {
      final nativeMute = await _nativeBridge.getImageMuteUntilNative();
      if (nativeMute > _settings!.imageMuteUntilMs) {
        _settings = _settings!.copyWith(imageMuteUntilMs: nativeMute);
        await _storage.saveSettings(_settings!);
      } else if (_settings!.imageMuteUntilMs > 0) {
        unawaited(_nativeBridge.syncImageMuteNative(_settings!.imageMuteUntilMs));
      }
    }
    _devices = await _storage.loadDevices();
    _localIps = await TailscaleDiscovery.detectLocalIps();

    _server = LinkDropServer(
      configProvider: () {
        final s = settings;
        return LinkDropServerConfig(
          deviceId: s.deviceId,
          deviceName: s.deviceName,
          platform: StorageService.currentPlatform(),
          token: s.token,
          saveDirectory: s.saveDirectory,
          port: s.port,
          globalAcceptFiles: s.globalAcceptFiles,
          globalAcceptClipboard: s.globalAcceptClipboard,
          confirmBeforeReceiveFile:
              Platform.isAndroid && s.confirmBeforeReceiveFile,
          imageMuteUntilMs: s.imageMuteUntilMs,
        );
      },
      permissionLookup: _lookupPermissions,
      peerPermissionLookup: _lookupPermissionsWithHost,
      offerSourceLookup: _lookupOfferSource,
      onFileProgress: _handleIncomingFileProgress,
      onFileCompleted: _handleIncomingFileCompleted,
      onFileOfferReceived: _handleIncomingFileOffer,
      onOfferDownloadProgress: _handleOfferDownloadProgress,
      onClipboardReceived: _handleIncomingClipboard,
      onPeerPaired: _handleIncomingPair,
      onPeerWsConnectionChanged: _handlePeerWsConnectionChanged,
      filePersistHook: Platform.isAndroid ? _androidSafPersistHook : null,
    );

    await restartServer();
    _reverseWs = ReverseWsManager(
      selfIdProvider: () => settings.deviceId,
      selfNameProvider: () => settings.deviceName,
      selfPlatformProvider: StorageService.currentPlatform,
      onClipboard: _handleReverseWsClipboard,
      onFileOffer: _handleReverseWsFileOffer,
      onImagePush: _handleReverseWsImagePush,
      onHubPeersChanged: _handleHubPeersChanged,
      onConnectionChanged: _handlePeerWsConnectionChanged,
    );
    _syncReverseWsPeers();
    if (Platform.isAndroid && settings.keepAliveInBackground) {
      unawaited(
        _nativeBridge.startKeepAlive(
          subtitle: '监听 $preferredLocalIp:${boundPort ?? settings.port}',
        ),
      );
    }

    _clipboardSync = ClipboardSyncService(
      onLocalClipboardChanged: _handleLocalClipboardChanged,
    );
    if (settings.autoMonitorClipboard) {
      if (_useDesktopRichClipboard) {
        await _startDesktopClipboardMonitor();
      } else {
        _clipboardSync!.start();
      }
    }

    _shareSub = _nativeBridge.onIncomingShare.listen((payload) {
      _pendingShare = payload;
      notifyListeners();
      refreshAllDevices();
    });
    _quickClipSub = _nativeBridge.onQuickClipboardPushed.listen((ev) {
      _addClipboardHistory(
        ClipboardEntry(
          id: 'clip-${ev.timestampMs}-quick',
          originDeviceId: settings.deviceId,
          originDeviceName: settings.deviceName,
          text: ev.text,
          sha256Hex: ev.sha256,
          timestampMs: ev.timestampMs,
          isIncoming: false,
        ),
      );
    });
    _tempImagesRemovedSub = _nativeBridge.onTempImagesRemoved.listen((refs) {
      final refSet = refs.toSet();
      final before = _clipboardHistory.length;
      _clipboardHistory.removeWhere(
        (e) =>
            (e.savedPath != null && refSet.contains(e.savedPath)) ||
            (e.localImagePath != null && refSet.contains(e.localImagePath)),
      );
      final transfersUpdated = _markTransfersDeletedByRefs(refSet);
      unawaited(_refreshTempImageCount());
      if (_clipboardHistory.length != before || transfersUpdated) {
        notifyListeners();
      }
    });
    _tempImageKeptSub = _nativeBridge.onTempImageKept.listen((ev) {
      final refSet = ev.refs.toSet();
      var changed = false;
      for (var i = 0; i < _clipboardHistory.length; i++) {
        final e = _clipboardHistory[i];
        if ((e.savedPath != null && refSet.contains(e.savedPath)) ||
            (e.localImagePath != null && refSet.contains(e.localImagePath))) {
          _clipboardHistory[i] = e.copyWith(
            isKept: true,
            savedPath: ev.mediaUri ?? e.savedPath,
          );
          changed = true;
        }
      }
      unawaited(_refreshTempImageCount());
      if (changed) notifyListeners();
    });
    _imageMuteSub = _nativeBridge.onImageMuteChanged.listen((untilMs) async {
      if (_settings == null) return;
      _settings = _settings!.copyWith(imageMuteUntilMs: untilMs);
      await _storage.saveSettings(_settings!);
      notifyListeners();
    });
    _fileOfferDecisionSub = _nativeBridge.onFileOfferDecision.listen((ev) {
      if (ev.accepted) {
        unawaited(acceptFileOffer(ev.offerId, fileName: ev.fileName));
      } else {
        declineFileOffer(ev.offerId, fileName: ev.fileName);
      }
    });
    _muteTickTimer = Timer.periodic(const Duration(seconds: 30), (_) {
      if (_settings == null || _settings!.imageMuteUntilMs <= 0) return;
      if (!_settings!.isImageReceiveMuted) {
        unawaited(clearImageReceiveMute());
      } else {
        notifyListeners();
      }
    });
    unawaited(_syncNativeQuickPush());
    unawaited(_syncNativeImagePolicy());
    unawaited(_drainPendingOfferDecisions());

    final initialShare = await _nativeBridge.consumeInitialShare();
    if (initialShare != null && !initialShare.isEmpty) {
      _pendingShare = initialShare;
    }

    _initialized = true;
    notifyListeners();

    unawaited(refreshAllDevices());
    _probeTimer = Timer.periodic(
      const Duration(seconds: 25),
      (_) => unawaited(refreshAllDevices()),
    );
  }

  Future<String?> _androidSafPersistHook({
    required String tempFilePath,
    required String fileName,
    required String mimeType,
    required String clipKind,
  }) async {
    final treeUri = _settings?.safTreeUri;
    final isImage = mimeType.toLowerCase().startsWith('image/') ||
        clipKind == 'clipboard_image';
    if (clipKind == 'clipboard_image' ||
        (isImage && (treeUri == null || treeUri.isEmpty))) {
      final res = await _nativeBridge.saveImageToGalleryAndClipboardNative(
        sourcePath: tempFilePath,
        fileName: fileName,
        mimeType: mimeType.toLowerCase().startsWith('image/')
            ? mimeType
            : 'image/png',
        writeClipboard: false,
        trackAsTemp: clipKind == 'clipboard_image',
      );
      if (res.mediaUri != null && res.mediaUri!.isNotEmpty) {
        return res.mediaUri;
      }
    }
    if (treeUri != null && treeUri.isNotEmpty) {
      return _nativeBridge.saveFileToSaf(
        treeUri: treeUri,
        fileName: fileName,
        mimeType: mimeType,
        sourcePath: tempFilePath,
      );
    }
    final downloadUri = await _nativeBridge.saveFileToDownloadsNative(
      sourcePath: tempFilePath,
      fileName: fileName,
      mimeType: mimeType,
    );
    if (downloadUri != null && downloadUri.isNotEmpty) {
      return downloadUri;
    }
    return null;
  }

  DevicePermissions _lookupPermissions(String senderId) {
    return _lookupPermissionsWithHost(senderId, '');
  }

  /// Resolves inbound permissions using BOTH the authenticated transport remote IP
  /// (cannot be spoofed over TCP/Tailscale) and declared senderId. If multiple
  /// paired entries match, takes their strict intersection so a blocked device
  /// cannot bypass permissions by spoofing a new senderId.
  DevicePermissions _lookupPermissionsWithHost(
    String senderId,
    String remoteHost,
  ) {
    final normalizedHost = LinkDropSecurity.normalizeRemoteHost(remoteHost);
    final matches = _devices.where((d) {
      final hostMatch = normalizedHost.isNotEmpty && d.host == normalizedHost;
      final idMatch = senderId.isNotEmpty && d.id == senderId;
      return hostMatch || idMatch;
    }).toList();

    if (matches.isNotEmpty) {
      return matches.fold<DevicePermissions>(
        matches.first.permissions,
        (acc, d) => DevicePermissions(
          allowReceiveFiles:
              acc.allowReceiveFiles && d.permissions.allowReceiveFiles,
          autoAcceptFiles:
              acc.autoAcceptFiles && d.permissions.autoAcceptFiles,
          sendClipboard: acc.sendClipboard && d.permissions.sendClipboard,
          receiveClipboard:
              acc.receiveClipboard && d.permissions.receiveClipboard,
        ),
      );
    }

    // Before any device is paired (or for local loopback testing), allow inbound
    // requests authorized by token. Once devices are paired, reject unknown
    // unpaired peers until they pair first.
    if (_devices.isEmpty || LinkDropSecurity.isLoopbackAddress(normalizedHost)) {
      return const DevicePermissions(
        allowReceiveFiles: true,
        autoAcceptFiles: true,
        sendClipboard: false,
        receiveClipboard: true,
      );
    }
    return const DevicePermissions(
      allowReceiveFiles: false,
      autoAcceptFiles: false,
      sendClipboard: false,
      receiveClipboard: false,
    );
  }

  /// Resolves the authoritative paired peer for direct HTTP file offers so an
  /// offer payload cannot redirect download pulls toward arbitrary internal hosts.
  PeerDevice? _lookupOfferSource(String senderId, String remoteHost) {
    final normalizedHost =
        LinkDropSecurity.normalizeRemoteHost(remoteHost).toLowerCase();
    if (senderId.isNotEmpty && normalizedHost.isNotEmpty) {
      final exact = _devices
          .where(
            (d) =>
                d.id == senderId &&
                LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
                    normalizedHost,
          )
          .firstOrNull;
      if (exact != null) return exact;
    }
    if (normalizedHost.isNotEmpty) {
      final byHost = _devices
          .where(
            (d) =>
                d.host.trim().isNotEmpty &&
                LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
                    normalizedHost,
          )
          .firstOrNull;
      if (byHost != null) return byHost;
    }
    if (senderId.isNotEmpty) {
      final byId = _devices
          .where((d) => d.id == senderId && d.host.trim().isNotEmpty)
          .firstOrNull;
      if (byId != null) return byId;
    }
    return null;
  }

  bool _isAllowedOfferDownloadEndpoint(String host, int port) {
    final normalized = LinkDropSecurity.normalizeRemoteHost(host).toLowerCase();
    if (normalized.isEmpty || port <= 0 || port > 65535) return false;
    if (settings.hasHub &&
        LinkDropSecurity.normalizeRemoteHost(settings.hubHost).toLowerCase() ==
            normalized &&
        settings.hubPort == port) {
      return true;
    }
    if (_devices.any(
      (d) =>
          d.host.trim().isNotEmpty &&
          LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
              normalized &&
          d.port == port,
    )) {
      return true;
    }
    return _devices.isEmpty && LinkDropSecurity.isLoopbackAddress(normalized);
  }

  Future<void> restartServer() async {
    _serverError = null;
    try {
      await _server?.start(port: settings.port);
    } catch (e) {
      _serverError = e.toString();
    }
    notifyListeners();
  }

  Future<void> refreshLocalIps() async {
    _localIps = await TailscaleDiscovery.detectLocalIps();
    notifyListeners();
  }

  Future<void> refreshAllDevices() async {
    if (_probing) return;
    if (_devices.isEmpty && !settings.hasHub) return;
    _probing = true;
    notifyListeners();
    try {
      if (settings.hasHub) {
        final hubProbe = await _client.probeHub(settings.hubConfig);
        if (hubProbe.ok) {
          _hubLatencyMs = hubProbe.latencyMs;
          _hubError = null;
        } else {
          _hubLatencyMs = null;
          _hubError = hubProbe.error;
        }
      } else {
        _hubLatencyMs = null;
        _hubError = null;
      }

      if (_devices.isNotEmpty) {
        final nextDirectIds = <String>{};
        final updated = await Future.wait(
          _devices.map((d) async {
            final hubOk = isPeerReachableViaHub(d.id);
            final skipDirect = d.host.isEmpty ||
                TailscaleDiscovery.isVirtualTunnelIp(d.host);
            if (!skipDirect) {
              final res = await _client.probe(d);
              final remoteId = res.remoteInfo?['deviceId'] as String?;
              final isSelfLoop =
                  remoteId != null && remoteId == settings.deviceId;
              if (res.online && !isSelfLoop) {
                final remotePlatform = res.remoteInfo?['platform'] as String?;
                final resolvedId =
                    (remoteId != null && remoteId.isNotEmpty) ? remoteId : d.id;
                nextDirectIds.add(resolvedId);
                return d.copyWith(
                  id: resolvedId,
                  platform: d.platform == DevicePlatform.unknown &&
                          remotePlatform != null
                      ? DevicePlatform.fromString(remotePlatform)
                      : d.platform,
                  isOnline: true,
                  isDirectOnline: true,
                  isHubReachable: hubOk,
                  latencyMs: res.latencyMs,
                  lastSeenMs: DateTime.now().millisecondsSinceEpoch,
                );
              }
            }
            final wsOk = isPeerConnectedViaReverseWs(d.id);
            if (wsOk || hubOk) {
              return d.copyWith(
                isOnline: true,
                isDirectOnline: false,
                isHubReachable: hubOk,
                clearLatency: true,
                lastSeenMs: DateTime.now().millisecondsSinceEpoch,
              );
            }
            return d.copyWith(
              isOnline: false,
              isDirectOnline: false,
              isHubReachable: false,
              clearLatency: true,
            );
          }),
        );
        _directOnlinePeerIds
          ..clear()
          ..addAll(nextDirectIds);
        _devices = _sortDevices(updated);
        await _storage.saveDevices(_devices);
        unawaited(_syncNativeQuickPush());
      }
      _syncReverseWsPeers();
    } finally {
      _probing = false;
      notifyListeners();
    }
  }

  void _syncReverseWsPeers() {
    if (_reverseWs == null || _settings == null) return;
    final targets = <PeerDevice>[];
    if (_isMobilePlatform) {
      for (final d in _devices) {
        if (d.host.isNotEmpty &&
            !TailscaleDiscovery.isVirtualTunnelIp(d.host) &&
            (d.permissions.receiveClipboard || d.permissions.allowReceiveFiles)) {
          targets.add(d);
        }
      }
    }
    if (settings.hasHub) {
      targets.add(settings.hubConfig.toHubPeer());
    }
    _reverseWs!.syncPeers(targets);
  }

  void _handlePeerWsConnectionChanged(String peerId, bool connected) {
    if (_isHubPeerId(peerId)) {
      _hubConnected = connected;
      if (connected) {
        _hubError = null;
      } else {
        _hubPeers.clear();
        _devices = _sortDevices(
          _devices.map((d) {
            final stillOnline =
                d.isDirectOnline || isPeerConnectedViaReverseWs(d.id);
            return d.copyWith(
              isHubReachable: false,
              isOnline: stillOnline,
            );
          }).toList(),
        );
        unawaited(_syncNativeQuickPush());
      }
      notifyListeners();
      return;
    }

    final idx = _devices.indexWhere((d) => d.id == peerId);
    if (idx < 0) return;
    final current = _devices[idx];
    final nextOnline = connected || current.isOnline;
    if (connected) {
      final updated = [..._devices];
      updated[idx] = current.copyWith(
        isOnline: true,
        lastSeenMs: DateTime.now().millisecondsSinceEpoch,
      );
      _devices = _sortDevices(updated);
      notifyListeners();
    } else if (nextOnline) {
      unawaited(refreshAllDevices());
    }
  }

  ({List<PeerDevice> devices, bool shouldPersist}) _mergeHubPeers(
    Map<String, HubPeerInfo> nextMap, {
    required int nowMs,
  }) {
    final updated = [..._devices];
    var shouldPersist = false;

    for (var i = 0; i < updated.length; i++) {
      final d = updated[i];
      final hp = nextMap[d.id];
      if (hp != null) {
        final clearBrokenHost = TailscaleDiscovery.isVirtualTunnelIp(d.host);
        if (clearBrokenHost) shouldPersist = true;
        updated[i] = d.copyWith(
          name: d.name.isEmpty || d.name == d.host ? hp.name : d.name,
          host: clearBrokenHost ? '' : d.host,
          isTailscale:
              clearBrokenHost ? false : PeerDevice.isTailscaleIp(d.host),
          platform: d.platform == DevicePlatform.unknown
              ? hp.platform
              : d.platform,
          isOnline: true,
          isHubReachable: true,
          lastSeenMs: nowMs,
        );
      } else if (d.isHubReachable) {
        final stillOnline =
            d.isDirectOnline || isPeerConnectedViaReverseWs(d.id);
        updated[i] = d.copyWith(
          isHubReachable: false,
          isOnline: stillOnline,
        );
      }
    }

    for (final hp in nextMap.values) {
      final exists = updated.any((d) => d.id == hp.id);
      if (!exists) {
        updated.add(
          PeerDevice(
            id: hp.id,
            name: hp.name,
            host: '',
            port: 53320,
            token: '',
            platform: hp.platform,
            permissions: DevicePermissions(
              sendClipboard: settings.autoSendClipboardToHubPeers,
            ),
            isOnline: true,
            isHubReachable: true,
            lastSeenMs: nowMs,
          ),
        );
        shouldPersist = true;
      }
    }

    return (devices: _sortDevices(updated), shouldPersist: shouldPersist);
  }

  void _handleHubPeersChanged(PeerDevice hubPeer, List<HubPeerInfo> peers) {
    if (!_isHubPeerId(hubPeer.id)) return;
    _hubConnected = true;
    _hubError = null;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final nextMap = <String, HubPeerInfo>{};
    for (final p in peers) {
      if (p.id.isEmpty || p.id == settings.deviceId) continue;
      nextMap[p.id] = p;
    }
    _hubPeers
      ..clear()
      ..addAll(nextMap);

    final merged = _mergeHubPeers(nextMap, nowMs: nowMs);
    _devices = merged.devices;
    if (merged.shouldPersist) {
      unawaited(_storage.saveDevices(_devices));
    }
    unawaited(_syncNativeQuickPush());
    notifyListeners();
  }

  /// Exposed for unit tests to verify Hub peer auto-discovery default permissions
  /// via the exact production merge logic.
  List<PeerDevice> simulateHubPeersForTest({
    required AppSettings testSettings,
    List<PeerDevice> existingDevices = const [],
    required List<HubPeerInfo> incomingHubPeers,
  }) {
    _settings = testSettings;
    _devices = [...existingDevices];
    final nextMap = <String, HubPeerInfo>{};
    for (final p in incomingHubPeers) {
      if (p.id.isEmpty || p.id == testSettings.deviceId) continue;
      nextMap[p.id] = p;
    }
    final merged = _mergeHubPeers(
      nextMap,
      nowMs: DateTime.now().millisecondsSinceEpoch,
    );
    _devices = merged.devices;
    return devices;
  }

  DevicePermissions _resolveReverseWsPermissions(
    PeerDevice tunnelPeer,
    String senderId,
  ) {
    if (_isHubPeerId(tunnelPeer.id)) {
      final match = _devices.where((d) => d.id == senderId).firstOrNull;
      if (match != null) return match.permissions;
      // Authenticated through our private Hub token; allow if hub_peers hasn't
      // finished auto-adding this peer yet.
      return const DevicePermissions();
    }
    return _lookupPermissions(senderId);
  }

  Future<void> _handleReverseWsClipboard(
    PeerDevice peer,
    ClipboardEntry entry,
  ) async {
    if (entry.originDeviceId == settings.deviceId) return;
    final perms = _resolveReverseWsPermissions(peer, entry.originDeviceId);
    if (!settings.globalAcceptClipboard || !perms.receiveClipboard) return;
    await _handleIncomingClipboard(entry);
  }

  Future<void> _handleReverseWsFileOffer(
    PeerDevice peer,
    IncomingFileOffer offer,
  ) async {
    if (offer.senderId == settings.deviceId) return;
    final perms = _resolveReverseWsPermissions(peer, offer.senderId);
    if (!settings.globalAcceptFiles || !perms.allowReceiveFiles) return;
    await _handleIncomingFileOffer(offer);
  }

  Future<void> _handleReverseWsImagePush(
    PeerDevice peer,
    IncomingFileOffer offer,
  ) async {
    if (offer.senderId == settings.deviceId) return;
    if (settings.isImageReceiveMuted) return;
    final perms = _resolveReverseWsPermissions(peer, offer.senderId);
    if (!settings.globalAcceptFiles || !perms.allowReceiveFiles) return;
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    if (_handledOfferIds.contains(offer.offerId)) return;
    final fp = offer.fileSize > 0 ? '${offer.senderId}:${offer.fileSize}' : '';
    if (fp.isNotEmpty) {
      final prev = _recentReceivedImageFingerprints[fp];
      if (prev != null && (nowMs - prev) < _imageRxFingerprintWindowMs) {
        _recordBoundedSet(_handledOfferIds, offer.offerId);
        return;
      }
      _recordBoundedTimestamp(_recentReceivedImageFingerprints, fp, nowMs);
    }
    _recordBoundedSet(_handledOfferIds, offer.offerId);
    await _downloadAndCompleteOffer(offer);
  }

  List<PeerDevice> _sortDevices(List<PeerDevice> list) {
    final copy = [...list];
    copy.sort((a, b) {
      if (a.isFavorite != b.isFavorite) return a.isFavorite ? -1 : 1;
      if (a.isOnline != b.isOnline) return a.isOnline ? -1 : 1;
      return a.name.toLowerCase().compareTo(b.name.toLowerCase());
    });
    return copy;
  }

  Future<void> _handleIncomingPair(PeerDevice peer) async {
    await addOrUpdateDevice(peer, notifyRemote: false);
  }

  void onAppPaused() {
    if (!_initialized) return;
    if (!_useDesktopRichClipboard) {
      _clipboardSync?.setBackgroundPaused(true);
    }
  }

  Future<void> onAppResumed() async {
    if (!_initialized) return;
    await refreshLocalIps();
    if (!_useDesktopRichClipboard) {
      _clipboardSync?.setBackgroundPaused(false);
    }
    if (settings.autoMonitorClipboard) {
      if (_useDesktopRichClipboard) {
        unawaited(_pollDesktopClipboard());
      } else {
        await _clipboardSync?.pollNow();
        // On Android 10+ / HyperOS, window focus may settle ~100-300ms after onResume;
        // do a quick follow-up poll so switching back to LinkDrop pushes immediately.
        unawaited(
          Future<void>.delayed(const Duration(milliseconds: 350), () async {
            if (_initialized && settings.autoMonitorClipboard) {
              await _clipboardSync?.pollNow();
            }
          }),
        );
      }
    }
    _reverseWs?.reconnectNow();
    unawaited(_drainPendingOfferDecisions());
    unawaited(refreshAllDevices());
  }

  Future<void> _drainPendingOfferDecisions() async {
    if (!Platform.isAndroid) return;
    final pending = await _nativeBridge.consumePendingOfferDecisions();
    for (final ev in pending) {
      if (ev.accepted) {
        unawaited(acceptFileOffer(ev.offerId, fileName: ev.fileName));
      } else {
        declineFileOffer(ev.offerId, fileName: ev.fileName);
      }
    }
  }

  Future<void> addOrUpdateDevice(
    PeerDevice device, {
    bool notifyRemote = true,
  }) async {
    if (device.id.isNotEmpty && device.id == settings.deviceId) {
      return;
    }
    final cleanedHost = TailscaleDiscovery.isVirtualTunnelIp(device.host)
        ? ''
        : device.host.trim();
    final idx = _devices.indexWhere(
      (d) =>
          (device.id.isNotEmpty && d.id == device.id) ||
          (cleanedHost.isNotEmpty &&
              d.host == cleanedHost &&
              d.port == device.port),
    );
    final normalized = device.copyWith(
      id: device.id.isNotEmpty
          ? device.id
          : 'peer-${cleanedHost.isNotEmpty ? cleanedHost : device.name}-${device.port}',
      host: cleanedHost,
      isTailscale: PeerDevice.isTailscaleIp(cleanedHost),
      isHubReachable: isPeerReachableViaHub(device.id),
    );
    final next = [..._devices];
    if (idx >= 0) {
      // Preserve user-configured permissions & favorite status on re-pair so a
      // remote device cannot reset its own restrictions via /api/v1/pair.
      next[idx] = normalized.copyWith(
        permissions: _devices[idx].permissions,
        isFavorite: _devices[idx].isFavorite,
      );
    } else {
      next.add(normalized);
    }
    _devices = _sortDevices(next);
    await _storage.saveDevices(_devices);
    unawaited(_syncNativeQuickPush());
    _syncReverseWsPeers();
    notifyListeners();
    if (notifyRemote && normalized.host.isNotEmpty) {
      unawaited(pairBackToDevice(normalized));
    }
    unawaited(refreshAllDevices());
  }

  Future<({bool ok, String? error})> pairBackToDevice(PeerDevice target) async {
    if (target.host.isEmpty ||
        TailscaleDiscovery.isVirtualTunnelIp(target.host)) {
      if (isPeerReachableViaHub(target.id)) {
        return (ok: true, error: null);
      }
      return (
        ok: false,
        error: target.host.isEmpty
            ? '该设备仅通过 Hub 中转，无需手动同步本机地址'
            : '目标地址 ${target.host} 是 VPN 虚拟网卡地址，无法直连；请刷新对方配对码或配置中转 Hub',
      );
    }
    if (!_directOnlinePeerIds.contains(target.id)) {
      final probe = await _client.probe(target);
      final remoteId = probe.remoteInfo?['deviceId'] as String?;
      if (probe.online && remoteId == settings.deviceId) {
        return (
          ok: false,
          error: '地址 ${target.host} 指向本机自身（常见于 Clash 虚拟网卡 172.19.0.1），请改用真实 IP 或中转 Hub',
        );
      }
    }
    await refreshLocalIps();
    if (preferredLocalIp == '127.0.0.1') {
      return (ok: false, error: '未检测到可用的局域网或 Tailscale IP');
    }
    return _client.pairWith(
      target: target,
      selfId: settings.deviceId,
      selfName: settings.deviceName,
      selfHost: preferredLocalIp,
      selfPort: boundPort ?? settings.port,
      selfToken: settings.token,
      selfPlatform: StorageService.currentPlatform(),
    );
  }

  Future<({bool ok, int? latencyMs, String? error})> updateHubConfig(
    HubConfig? config,
  ) async {
    final clear = config == null || !config.isConfigured;
    final next = clear
        ? settings.copyWith(clearHub: true)
        : settings.copyWith(
            hubHost: config.host.trim(),
            hubPort: config.port,
            hubToken: config.token.trim(),
            hubName: config.name.trim().isNotEmpty
                ? config.name.trim()
                : config.host.trim(),
          );
    _settings = next;
    await _storage.saveSettings(next);
    if (clear) {
      _hubConnected = false;
      _hubLatencyMs = null;
      _hubError = null;
      _hubPeers.clear();
      _devices = _sortDevices(
        _devices
            .map(
              (d) => d.copyWith(
                isHubReachable: false,
                isOnline: d.isDirectOnline || isPeerConnectedViaReverseWs(d.id),
              ),
            )
            .toList(),
      );
      _syncReverseWsPeers();
      unawaited(_syncNativeQuickPush());
      notifyListeners();
      return (ok: true, latencyMs: null, error: null);
    }

    _syncReverseWsPeers();
    unawaited(_syncNativeQuickPush());
    notifyListeners();

    final probe = await _client.probeHub(next.hubConfig);
    if (probe.ok) {
      _hubLatencyMs = probe.latencyMs;
      _hubError = null;
      if (probe.hubName != null &&
          probe.hubName!.trim().isNotEmpty &&
          (next.hubName == next.hubHost || next.hubName == 'LinkDrop Hub')) {
        _settings = _settings!.copyWith(hubName: probe.hubName!.trim());
        await _storage.saveSettings(_settings!);
      }
      _reverseWs?.reconnectNow();
    } else {
      _hubLatencyMs = null;
      _hubError = probe.error;
    }
    notifyListeners();
    return (ok: probe.ok, latencyMs: probe.latencyMs, error: probe.error);
  }

  Future<void> _syncNativeQuickPush() {
    if (_settings == null) return Future.value();
    return _nativeBridge.syncQuickPushConfig(
      deviceId: settings.deviceId,
      deviceName: settings.deviceName,
      devices: _devices,
      hub: settings.hasHub ? settings.hubConfig : null,
    );
  }

  Future<void> removeDevice(String id) async {
    _devices = _devices.where((d) => d.id != id).toList();
    await _storage.saveDevices(_devices);
    unawaited(_syncNativeQuickPush());
    _syncReverseWsPeers();
    notifyListeners();
  }

  Future<void> updateDevicePermissions(
    String id,
    DevicePermissions permissions,
  ) async {
    _devices = _devices
        .map((d) => d.id == id ? d.copyWith(permissions: permissions) : d)
        .toList();
    await _storage.saveDevices(_devices);
    unawaited(_syncNativeQuickPush());
    _syncReverseWsPeers();
    notifyListeners();
  }

  Future<void> toggleFavorite(String id) async {
    _devices = _sortDevices(
      _devices
          .map((d) => d.id == id ? d.copyWith(isFavorite: !d.isFavorite) : d)
          .toList(),
    );
    await _storage.saveDevices(_devices);
    notifyListeners();
  }

  Future<List<TailscalePeerCandidate>> discoverTailscalePeers() {
    return TailscaleDiscovery.discoverDesktopPeers();
  }

  Future<void> updateSettings(
    AppSettings next, {
    bool shouldRestartServer = false,
  }) async {
    _settings = next;
    await _storage.saveSettings(next);
    unawaited(_syncNativeQuickPush());
    if (next.autoMonitorClipboard) {
      if (_useDesktopRichClipboard) {
        unawaited(_startDesktopClipboardMonitor());
      } else {
        _clipboardSync?.start();
      }
    } else {
      _stopDesktopClipboardMonitor();
      _clipboardSync?.stop();
    }
    if (Platform.isAndroid) {
      unawaited(_syncNativeImagePolicy());
      unawaited(_nativeBridge.syncImageMuteNative(next.imageMuteUntilMs));
      if (next.keepAliveInBackground) {
        unawaited(
          _nativeBridge.startKeepAlive(
            subtitle: '监听 $preferredLocalIp:${boundPort ?? next.port}',
          ),
        );
      } else {
        unawaited(_nativeBridge.stopKeepAlive());
      }
    }
    if (shouldRestartServer) {
      await restartServer();
    } else {
      notifyListeners();
    }
  }

  Future<SafDirectorySelection?> pickAndroidSafDirectory() async {
    final selected = await _nativeBridge.pickSafDirectory();
    if (selected != null) {
      await updateSettings(
        settings.copyWith(
          safTreeUri: selected.treeUri,
          safDisplayName: selected.displayName,
        ),
      );
    }
    return selected;
  }

  Future<FileUploadResult> sendFileToDevice({
    required PeerDevice target,
    required String filePath,
    required String fileName,
    String mimeType = 'application/octet-stream',
  }) async {
    final file = File(filePath);
    final totalBytes = await file.exists() ? await file.length() : 0;
    final transferId =
        'tx-${DateTime.now().microsecondsSinceEpoch}-${fileName.hashCode.abs()}';

    _upsertTransfer(
      TransferRecord(
        id: transferId,
        fileName: fileName,
        peerName: target.name,
        direction: TransferDirection.sending,
        totalBytes: totalBytes,
        status: TransferStatus.transferring,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );

    // 1. Direct reverse WebSocket tunnel initiated by the target (e.g. PC -> Phone).
    final wsConnected = _server?.isPeerConnectedViaWs(target.id) ?? false;
    final hubReachable = isPeerReachableViaHub(target.id);
    final tryDirect = _shouldTryDirectFirst(target);

    if ((wsConnected || (tryDirect && target.platform == DevicePlatform.android)) &&
        _server != null &&
        (wsConnected || preferredLocalIp != '127.0.0.1')) {
      final offerId = _server!.registerOutgoingOffer(
        filePath: filePath,
        fileName: fileName,
        mimeType: mimeType,
      );
      final offer = IncomingFileOffer(
        offerId: offerId,
        senderId: settings.deviceId,
        senderName: settings.deviceName,
        senderHost: preferredLocalIp,
        senderPort: boundPort ?? settings.port,
        senderToken: settings.token,
        fileName: fileName,
        fileSize: totalBytes,
        mimeType: mimeType,
        clipKind: 'file',
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );
      if (wsConnected &&
          _server!.sendWsEventToPeer(target.id, {
            'type': 'file_offer',
            'payload': offer.toJson(),
          })) {
        _offerToTransferId[offerId] = transferId;
        _updateTransfer(
          transferId,
          transferredBytes: 0,
          status: TransferStatus.pending,
          savedPath: '已通知 ${target.name}，等待对方点击接收',
          recordFinalSpeed: false,
        );
        return FileUploadResult(
          ok: true,
          fileName: fileName,
          savedPath: '已发送接收询问',
          bytesSent: 0,
        );
      }
      if (tryDirect) {
        final offerRes =
            await _client.sendFileOffer(target: target, offer: offer);
        if (offerRes.ok) {
          _offerToTransferId[offerId] = transferId;
          _updateTransfer(
            transferId,
            transferredBytes: 0,
            status: TransferStatus.pending,
            savedPath: '已推送通知到 ${target.name}，等待对方点击接收',
            recordFinalSpeed: false,
          );
          return FileUploadResult(
            ok: true,
            fileName: fileName,
            savedPath: '已发送接收询问',
            bytesSent: 0,
          );
        }
        if (!offerRes.unsupported && !hubReachable) {
          _updateTransfer(
            transferId,
            status: TransferStatus.failed,
            errorMessage: offerRes.error,
          );
          return FileUploadResult(
            ok: false,
            fileName: fileName,
            error: offerRes.error,
          );
        }
      }
      // Fall through to direct upload or Hub relay.
    }

    // 2. Direct HTTP upload when direct path is preferred.
    if (tryDirect) {
      final result = await _client.sendFile(
        target: target,
        senderId: settings.deviceId,
        senderName: settings.deviceName,
        filePath: filePath,
        fileName: fileName,
        mimeType: mimeType,
        onProgress: (sent, total) {
          _updateTransfer(
            transferId,
            transferredBytes: sent,
            status: TransferStatus.transferring,
          );
        },
      );
      if (result.offerRequired &&
          _server != null &&
          preferredLocalIp != '127.0.0.1') {
        final offerId = _server!.registerOutgoingOffer(
          filePath: filePath,
          fileName: fileName,
          mimeType: mimeType,
        );
        final offer = IncomingFileOffer(
          offerId: offerId,
          senderId: settings.deviceId,
          senderName: settings.deviceName,
          senderHost: preferredLocalIp,
          senderPort: boundPort ?? settings.port,
          senderToken: settings.token,
          fileName: fileName,
          fileSize: totalBytes,
          mimeType: mimeType,
          clipKind: 'file',
          timestampMs: DateTime.now().millisecondsSinceEpoch,
        );
        final offerRes =
            await _client.sendFileOffer(target: target, offer: offer);
        if (offerRes.ok) {
          _offerToTransferId[offerId] = transferId;
          _updateTransfer(
            transferId,
            transferredBytes: 0,
            status: TransferStatus.pending,
            savedPath: '已推送通知到 ${target.name}，等待对方点击接收',
            recordFinalSpeed: false,
          );
          return FileUploadResult(
            ok: true,
            fileName: fileName,
            savedPath: '已发送接收询问',
            bytesSent: 0,
          );
        }
      }
      if (result.ok || !hubReachable) {
        _updateTransfer(
          transferId,
          transferredBytes: result.ok ? totalBytes : null,
          status: result.ok ? TransferStatus.completed : TransferStatus.failed,
          savedPath: result.savedPath,
          errorMessage: result.error,
        );
        return result;
      }
    }

    // 3. Hub Auto-Relay (instant when direct is unavailable, e.g. Phone <-> Phone
    //    behind Clash Meta outbound-only Tailscale or AP-isolated campus Wi-Fi).
    if (hubReachable) {
      final relayResult = await _client.sendRelayFile(
        hub: settings.hubConfig,
        targetId: target.id,
        senderId: settings.deviceId,
        senderName: settings.deviceName,
        filePath: filePath,
        fileName: fileName,
        mimeType: mimeType,
        clipKind: 'file',
        onProgress: (sent, total) {
          _updateTransfer(
            transferId,
            transferredBytes: sent,
            status: TransferStatus.transferring,
          );
        },
      );
      _updateTransfer(
        transferId,
        transferredBytes: relayResult.ok ? totalBytes : null,
        status:
            relayResult.ok ? TransferStatus.completed : TransferStatus.failed,
        savedPath: relayResult.ok
            ? '已通过 Hub 发给 ${target.name}'
            : relayResult.savedPath,
        errorMessage: relayResult.error,
      );
      return relayResult;
    }

    final noRouteErr = target.host.isEmpty
        ? '目标设备当前离线，且未通过中转 Hub 在线'
        : '无法直连 ${target.host}:${target.port}，且未通过中转 Hub 在线';
    _updateTransfer(
      transferId,
      status: TransferStatus.failed,
      errorMessage: noRouteErr,
    );
    return FileUploadResult(
      ok: false,
      fileName: fileName,
      error: noRouteErr,
    );
  }

  Future<({int succeeded, int failed, String? lastError})> sendSharePayloadTo(
    PeerDevice target,
    IncomingSharePayload payload,
  ) async {
    var succeeded = 0;
    var failed = 0;
    String? lastError;

    if (payload.hasText) {
      final res = await pushTextToDevice(target, payload.sharedText!);
      if (res.ok) {
        succeeded++;
      } else {
        failed++;
        lastError = res.error;
      }
    }

    for (final file in payload.files) {
      final res = await sendFileToDevice(
        target: target,
        filePath: file.path,
        fileName: file.name,
        mimeType: file.mimeType,
      );
      if (res.ok) {
        succeeded++;
      } else {
        failed++;
        lastError = res.error;
      }
    }
    return (succeeded: succeeded, failed: failed, lastError: lastError);
  }

  void clearPendingShare() {
    _pendingShare = null;
    notifyListeners();
  }

  Future<({bool ok, String? error})> pushTextToDevice(
    PeerDevice target,
    String text,
  ) async {
    final entry = ClipboardEntry.create(
      originDeviceId: settings.deviceId,
      originDeviceName: settings.deviceName,
      text: text,
      isIncoming: false,
    );
    if (_server?.sendWsEventToPeer(target.id, {
          'type': 'clipboard',
          'payload': entry.toJson(),
        }) ==
        true) {
      _addClipboardHistory(entry);
      return (ok: true, error: null);
    }
    final hubReachable = isPeerReachableViaHub(target.id);
    if (_shouldTryDirectFirst(target)) {
      final res = await _client.sendClipboard(target: target, entry: entry);
      if (res.ok) {
        _addClipboardHistory(entry);
        return res;
      }
      if (!hubReachable) return res;
    }
    if (hubReachable) {
      final relayRes = await _client.sendRelayClipboard(
        hub: settings.hubConfig,
        targetId: target.id,
        entry: entry,
      );
      if (relayRes.ok) {
        _addClipboardHistory(entry);
      }
      return relayRes;
    }
    return (ok: false, error: '目标设备离线，且未连接到中转 Hub');
  }

  Future<ClipboardPushReport> pushCurrentClipboardNow() async {
    if (_useDesktopRichClipboard) {
      final snap = await _richClipboard.readSnapshot();
      if (snap.kind == RichClipboardKind.empty) {
        return const ClipboardPushReport(clipboardEmpty: true);
      }
      _lastDesktopClipSig = snap.pollKey;
      _recordAutoSentSignature(snap.signature);
      return _broadcastRichSnapshot(snap);
    }
    final text = await _clipboardSync?.readCurrentText();
    if (text == null || text.isEmpty) {
      return const ClipboardPushReport(clipboardEmpty: true);
    }
    return pushManualClipboardText(text);
  }

  Future<ClipboardPushReport> pushManualClipboardText(String text) async {
    if (text.isEmpty) {
      return const ClipboardPushReport(clipboardEmpty: true);
    }
    final entry = ClipboardEntry.create(
      originDeviceId: settings.deviceId,
      originDeviceName: settings.deviceName,
      text: text,
      isIncoming: false,
    );
    return _broadcastClipboard(entry);
  }

  Future<void> copyTextToLocalClipboard(String text) async {
    if (text.isEmpty) return;
    if (_useDesktopRichClipboard) {
      await _applyDesktopTextClipboard(text, ClipboardEntry.computeHash(text));
    } else {
      await _clipboardSync?.copyLocallyWithoutBroadcast(text);
    }
  }

  Future<bool> copyImageToClipboard(
    String path, {
    String? existingUri,
    String? sha256Hex,
    String? originDeviceId,
    String? originDeviceName,
  }) async {
    if (Platform.isAndroid) {
      return _nativeBridge.setClipboardImageNative(
        path,
        existingUri: existingUri,
      );
    }
    if (!await File(path).exists()) return false;
    if (_useDesktopRichClipboard) {
      final origin = (originDeviceId != null && originDeviceId.isNotEmpty) ||
              (originDeviceName != null && originDeviceName.isNotEmpty)
          ? (id: originDeviceId ?? '', name: originDeviceName ?? '')
          : null;
      return _applyDesktopImageClipboard(path, sha256Hex, origin: origin);
    }
    return false;
  }

  Future<void> _syncNativeImagePolicy() async {
    if (!Platform.isAndroid || _settings == null) return;
    final res = await _nativeBridge.syncImagePolicy(
      maxTempImages: settings.maxTempImages,
      deleteAfterShare: settings.deleteImageAfterShare,
    );
    _trackedTempImageCount = res.trackedCount;
    notifyListeners();
  }

  Future<void> _refreshTempImageCount() async {
    if (!Platform.isAndroid) return;
    _trackedTempImageCount = await _nativeBridge.getTempImageCountNative();
    notifyListeners();
  }

  static bool isOpenableSavedPath(String? path) {
    if (path == null) return false;
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    return trimmed.startsWith('content://') ||
        trimmed.startsWith('/') ||
        RegExp(r'^[A-Za-z]:[\\/]').hasMatch(trimmed);
  }

  String formatDisplayPath(String? savedPath, {String? fileName}) {
    if (savedPath == null || savedPath.isEmpty) return '';
    final suffix = (fileName != null && fileName.isNotEmpty) ? '/$fileName' : '';
    if (savedPath.startsWith('content://media/')) {
      final lower = savedPath.toLowerCase();
      if (lower.contains('/downloads/')) {
        return '下载/LinkDrop$suffix';
      }
      if (lower.contains('/images/')) {
        return '相册/LinkDrop$suffix';
      }
      return '系统媒体库$suffix';
    }
    if (savedPath.startsWith('content://')) {
      final safName = _settings?.safDisplayName?.trim() ?? '';
      return '${safName.isNotEmpty ? safName : '已选目录'}$suffix';
    }
    return savedPath;
  }

  Future<bool> openSavedFile(
    String? pathOrUri, {
    String? fileName,
    String? mimeType,
  }) async {
    if (!isOpenableSavedPath(pathOrUri)) return false;
    final target = pathOrUri!.trim();
    if (Platform.isAndroid) {
      final effectiveMime = (mimeType != null &&
              mimeType.isNotEmpty &&
              mimeType != 'application/octet-stream')
          ? mimeType
          : _guessMimeType(fileName ?? target);
      return _nativeBridge.openFileNative(
        pathOrUri: target,
        mimeType: effectiveMime,
      );
    }
    if (!await File(target).exists()) return false;
    try {
      if (Platform.isLinux) {
        await Process.start(
          'xdg-open',
          [target],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isWindows) {
        await Process.start(
          'cmd',
          ['/c', 'start', '', target],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isMacOS) {
        await Process.start(
          'open',
          [target],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<bool> openContainingFolder(String? path) async {
    if (Platform.isAndroid || Platform.isIOS) return false;
    if (!isOpenableSavedPath(path)) return false;
    final target = path!.trim();
    final file = File(target);
    if (!await file.exists()) return false;
    try {
      if (Platform.isLinux) {
        await Process.start(
          'xdg-open',
          [file.parent.path],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isWindows) {
        await Process.start(
          'explorer',
          ['/select,$target'],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
      if (Platform.isMacOS) {
        await Process.start(
          'open',
          ['-R', target],
          mode: ProcessStartMode.detached,
        );
        return true;
      }
    } catch (_) {}
    return false;
  }

  Future<bool> shareSavedFile({
    required String pathOrUri,
    String? fileName,
    String? mimeType,
  }) async {
    if (!Platform.isAndroid || !isOpenableSavedPath(pathOrUri)) return false;
    final target = pathOrUri.trim();
    final isContent = target.startsWith('content://');
    final effectiveMime = (mimeType != null &&
            mimeType.isNotEmpty &&
            mimeType != 'application/octet-stream')
        ? mimeType
        : _guessMimeType(fileName ?? target);
    return _nativeBridge.shareFileNative(
      sourcePath: isContent ? null : target,
      existingUri: isContent ? target : null,
      mimeType: effectiveMime,
    );
  }

  Future<bool> shareClipboardEntry(ClipboardEntry item) async {
    if (!Platform.isAndroid) return false;
    final existingUri = (item.savedPath != null &&
            item.savedPath!.startsWith('content://'))
        ? item.savedPath
        : null;
    final sourcePath = item.isImage ? item.localImagePath : item.savedPath;
    final mime = item.isImage
        ? item.contentType
        : _guessMimeType(item.fileName ?? item.savedPath ?? '');
    return _nativeBridge.shareFileNative(
      sourcePath: sourcePath,
      existingUri: existingUri,
      mimeType: mime,
      deleteAfterShare:
          item.isImage && !item.isKept && settings.deleteImageAfterShare,
    );
  }

  Future<bool> keepClipboardEntry(ClipboardEntry item) async {
    if (!Platform.isAndroid || !item.isImage) return false;
    final res = await _nativeBridge.keepTempImageNative(
      mediaUri: item.savedPath,
      imagePath: item.localImagePath,
      fileName: item.fileName,
      mimeType: item.contentType,
    );
    _trackedTempImageCount = res.trackedCount;
    final idx = _clipboardHistory.indexWhere((e) => e.id == item.id);
    if (idx >= 0) {
      _clipboardHistory[idx] = _clipboardHistory[idx].copyWith(
        isKept: true,
        savedPath: res.mediaUri ?? _clipboardHistory[idx].savedPath,
      );
    }
    notifyListeners();
    return res.ok;
  }

  bool _markTransfersDeletedByRefs(Set<String> refSet) {
    if (refSet.isEmpty) return false;
    var changed = false;
    for (var i = 0; i < _transfers.length; i++) {
      final t = _transfers[i];
      if (t.status == TransferStatus.deleted) continue;
      if (t.direction != TransferDirection.receiving) continue;
      if (t.savedPath != null && refSet.contains(t.savedPath)) {
        _transfers[i] = t.copyWith(status: TransferStatus.deleted);
        changed = true;
      }
    }
    return changed;
  }

  /// Exposed for unit tests to verify deleted-transfer state synchronization.
  void seedTransferForTest(TransferRecord record) {
    _transfers.insert(0, record);
  }

  bool markTransfersDeletedForTest(Iterable<String> refs) {
    return _markTransfersDeletedByRefs(refs.toSet());
  }

  Future<bool> deleteTransferRecord(
    TransferRecord record, {
    bool deleteLocalFile = true,
  }) async {
    var deletedFile = false;
    String? matchedPreviewPath;
    if (record.direction == TransferDirection.receiving &&
        record.savedPath != null &&
        record.savedPath!.isNotEmpty) {
      for (final e in _clipboardHistory) {
        if (e.isIncoming && e.savedPath == record.savedPath) {
          matchedPreviewPath ??= e.localImagePath;
        }
      }
      _clipboardHistory.removeWhere(
        (e) => e.isIncoming && e.savedPath == record.savedPath,
      );
    }

    _transfers.removeWhere((t) => t.id == record.id);
    notifyListeners();

    final canDeleteLocal = deleteLocalFile &&
        record.direction == TransferDirection.receiving &&
        record.status != TransferStatus.deleted &&
        isOpenableSavedPath(record.savedPath);
    if (canDeleteLocal) {
      final target = record.savedPath!.trim();
      if (Platform.isAndroid) {
        deletedFile = await _nativeBridge.deleteSavedFileNative(
          pathOrUri: target,
          previewPath: matchedPreviewPath,
        );
        unawaited(_refreshTempImageCount());
      } else {
        try {
          final f = File(target);
          if (await f.exists()) {
            await f.delete();
            deletedFile = true;
          }
        } catch (_) {}
        if (matchedPreviewPath != null && matchedPreviewPath != target) {
          try {
            final pf = File(matchedPreviewPath);
            if (await pf.exists()) await pf.delete();
          } catch (_) {}
        }
      }
    }
    return deletedFile;
  }

  Future<bool> deleteClipboardEntry(ClipboardEntry item) async {
    var deletedFile = false;
    final refs = <String>{
      if (item.savedPath != null && item.savedPath!.isNotEmpty) item.savedPath!,
      if (item.localImagePath != null && item.localImagePath!.isNotEmpty)
        item.localImagePath!,
    };

    if (item.isImage) {
      if (Platform.isAndroid) {
        deletedFile = await _nativeBridge.deleteTempImageNative(
          mediaUri: item.savedPath,
          imagePath: item.localImagePath,
        );
      } else if (item.isIncoming && item.localImagePath != null) {
        try {
          final f = File(item.localImagePath!);
          if (await f.exists()) {
            await f.delete();
            deletedFile = true;
          }
        } catch (_) {}
      }
    } else if (item.isIncoming &&
        item.isFile &&
        isOpenableSavedPath(item.savedPath)) {
      final target = item.savedPath!.trim();
      if (Platform.isAndroid) {
        deletedFile = await _nativeBridge.deleteSavedFileNative(
          pathOrUri: target,
        );
      } else {
        try {
          final f = File(target);
          if (await f.exists()) {
            await f.delete();
            deletedFile = true;
          }
        } catch (_) {}
      }
    }

    _clipboardHistory.removeWhere((e) => e.id == item.id);
    if (item.isIncoming && (item.isImage || item.isFile)) {
      _markTransfersDeletedByRefs(refs);
    }
    unawaited(_refreshTempImageCount());
    notifyListeners();
    return deletedFile;
  }

  Future<int> clearAllTempImages() async {
    if (!Platform.isAndroid) return 0;
    final count = await _nativeBridge.clearAllTempImagesNative();
    _trackedTempImageCount = 0;
    notifyListeners();
    return count;
  }

  Future<void> muteImageReceiveFor(Duration duration) async {
    final untilMs = DateTime.now().add(duration).millisecondsSinceEpoch;
    await updateSettings(settings.copyWith(imageMuteUntilMs: untilMs));
  }

  Future<void> clearImageReceiveMute() async {
    await updateSettings(settings.copyWith(imageMuteUntilMs: 0));
  }

  String _resolveOfferIdAlias(String offerId) {
    var current = offerId;
    for (var depth = 0; depth < 8; depth++) {
      final next = _supersededOfferIds[current];
      if (next == null || next == current) break;
      current = next;
    }
    return current;
  }

  int _findPendingOfferIndex(String offerId, {String? fileName}) {
    final resolved = _resolveOfferIdAlias(offerId);
    final exact = _pendingFileOffers.indexWhere(
      (o) => o.offerId == resolved || o.offerId == offerId,
    );
    if (exact >= 0) return exact;
    if (fileName != null && fileName.isNotEmpty) {
      return _pendingFileOffers.indexWhere((o) => o.fileName == fileName);
    }
    return -1;
  }

  Future<void> _handleIncomingFileOffer(IncomingFileOffer offer) async {
    // Deduplicate both by offerId and by identical already-pending file from the same sender.
    final dupOffers = _pendingFileOffers
        .where(
          (o) =>
              o.offerId == offer.offerId ||
              (o.senderId == offer.senderId &&
                  o.fileName == offer.fileName &&
                  o.fileSize == offer.fileSize),
        )
        .toList();
    int? preservedNotifId;
    for (final old in dupOffers) {
      if (old.offerId != offer.offerId) {
        _supersededOfferIds[old.offerId] = offer.offerId;
        while (_supersededOfferIds.length > 64) {
          _supersededOfferIds.remove(_supersededOfferIds.keys.first);
        }
      }
      final oldNotif = _offerNotifIds.remove(old.offerId);
      if (oldNotif != null) {
        // Keep the existing notification intact when an identical offer arrives
        // again so we never cancel it out from under the user's thumb.
        if (preservedNotifId == null) {
          preservedNotifId = oldNotif;
        } else {
          unawaited(_nativeBridge.cancelNotificationNative(oldNotif));
        }
      }
    }
    final dupIds = dupOffers.map((o) => o.offerId).toSet();
    _pendingFileOffers.removeWhere((o) => dupIds.contains(o.offerId));
    _pendingFileOffers.insert(0, offer);
    if (_pendingFileOffers.length > 20) {
      _pendingFileOffers.removeRange(20, _pendingFileOffers.length);
    }
    if (preservedNotifId != null) {
      _offerNotifIds[offer.offerId] = preservedNotifId;
    }
    notifyListeners();

    final perms = _lookupPermissions(offer.senderId);
    final shouldAsk = Platform.isAndroid
        ? settings.confirmBeforeReceiveFile
        : !perms.autoAcceptFiles;

    if (!shouldAsk) {
      unawaited(acceptFileOffer(offer.offerId));
      return;
    }

    if (Platform.isAndroid && preservedNotifId == null) {
      final fromLabel =
          offer.senderName.isNotEmpty ? offer.senderName : '对方';
      final prefix = offer.clipKind == 'clipboard_file'
          ? '$fromLabel 复制文件'
          : '$fromLabel 发来文件';
      final notifId = await _nativeBridge.notifyFileOfferEvent(
        offerId: offer.offerId,
        title: '$prefix · ${offer.formattedSize}',
        fileName: offer.fileName,
        subtitle: offer.fileName,
      );
      if (notifId > 0) {
        _offerNotifIds[offer.offerId] = notifId;
      }
    }
  }

  Future<void> acceptFileOffer(String offerId, {String? fileName}) async {
    final idx = _findPendingOfferIndex(offerId, fileName: fileName);
    if (idx < 0) return;
    final offer = _pendingFileOffers.removeAt(idx);
    final notifId =
        _offerNotifIds.remove(offer.offerId) ?? _offerNotifIds.remove(offerId);
    if (notifId != null) {
      unawaited(_nativeBridge.cancelNotificationNative(notifId));
    }
    notifyListeners();
    await _downloadAndCompleteOffer(offer);
  }

  Future<void> _downloadAndCompleteOffer(IncomingFileOffer offer) async {
    final transferId =
        'rx-offer-${DateTime.now().microsecondsSinceEpoch}-${offer.fileName.hashCode.abs()}';
    _upsertTransfer(
      TransferRecord(
        id: transferId,
        fileName: offer.fileName,
        peerName: offer.senderName,
        direction: TransferDirection.receiving,
        totalBytes: offer.fileSize,
        status: TransferStatus.transferring,
        createdAtMs: DateTime.now().millisecondsSinceEpoch,
      ),
    );

    final safeName = LinkDropServer.sanitizeFileName(offer.fileName);
    if (!_isAllowedOfferDownloadEndpoint(offer.senderHost, offer.senderPort)) {
      _updateTransfer(
        transferId,
        status: TransferStatus.failed,
        errorMessage: '已拦截未授权的下载地址 (${offer.senderHost}:${offer.senderPort})',
      );
      return;
    }
    final saveDir = Directory(settings.saveDirectory);
    final stagingDir =
        Directory(p.join(Directory.systemTemp.path, 'linkdrop_offer_in'));
    final stagedFile =
        await LinkDropServer.allocateUniqueFile(stagingDir, safeName);

    final dl = await _client.downloadFileOffer(
      offer: offer,
      destPath: stagedFile.path,
      onProgress: (received, total) {
        _updateTransfer(
          transferId,
          transferredBytes: received,
          status: TransferStatus.transferring,
        );
      },
    );

    if (!dl.ok) {
      _updateTransfer(
        transferId,
        status: TransferStatus.failed,
        errorMessage: dl.error ?? '下载失败',
      );
      if (Platform.isAndroid) {
        unawaited(
          _nativeBridge.notifyEvent(
            title: '接收文件失败',
            body: '${offer.fileName}：${dl.error ?? "连接失败"}',
          ),
        );
      }
      return;
    }

    // Deduplicate identical auto-pushed clipboard screenshots by content hash
    // so a double-sent screenshot never creates duplicate Gallery items or transfers.
    final rxHash = dl.sha256Hex ?? '';
    if (offer.clipKind == 'clipboard_image' && rxHash.isNotEmpty) {
      final nowMs = DateTime.now().millisecondsSinceEpoch;
      final prev = _recentReceivedImageHashes[rxHash];
      if (prev != null && (nowMs - prev) < _imageRxHashWindowMs) {
        try {
          await stagedFile.delete();
        } catch (_) {}
        _transfers.removeWhere((t) => t.id == transferId);
        notifyListeners();
        return;
      }
      _recordBoundedTimestamp(_recentReceivedImageHashes, rxHash, nowMs);
    }

    var finalPath = stagedFile.path;
    String? localCachePath;
    final isImg = offer.mimeType.toLowerCase().startsWith('image/');
    if (isImg) {
      try {
        final previewDir = Directory(
          p.join(Directory.systemTemp.path, 'linkdrop_img_previews'),
        );
        final preview =
            await LinkDropServer.allocateUniqueFile(previewDir, safeName);
        await stagedFile.copy(preview.path);
        localCachePath = preview.path;
      } catch (_) {}
    }

    if (Platform.isAndroid) {
      final persisted = await _androidSafPersistHook(
        tempFilePath: stagedFile.path,
        fileName: safeName,
        mimeType: offer.mimeType,
        clipKind: offer.clipKind,
      );
      if (persisted != null && persisted.isNotEmpty) {
        finalPath = persisted;
        try {
          await stagedFile.delete();
        } catch (_) {}
      } else {
        final fallback =
            await LinkDropServer.allocateUniqueFile(saveDir, safeName);
        await stagedFile.copy(fallback.path);
        try {
          await stagedFile.delete();
        } catch (_) {}
        finalPath = fallback.path;
      }
    } else {
      final dest = await LinkDropServer.allocateUniqueFile(saveDir, safeName);
      await stagedFile.copy(dest.path);
      try {
        await stagedFile.delete();
      } catch (_) {}
      finalPath = dest.path;
    }

    _updateTransfer(
      transferId,
      transferredBytes: dl.bytesReceived,
      status: TransferStatus.completed,
      savedPath: finalPath,
    );

    await _handleIncomingFileCompleted(
      transferId: transferId,
      fileName: safeName,
      senderId: offer.senderId,
      senderName: offer.senderName,
      mimeType: offer.mimeType,
      clipKind: offer.clipKind,
      savedPath: finalPath,
      localCachePath: localCachePath ?? finalPath,
      bytesReceived: dl.bytesReceived,
      sha256Hex: dl.sha256Hex ?? '',
    );
  }

  void declineFileOffer(String offerId, {String? fileName}) {
    final idx = _findPendingOfferIndex(offerId, fileName: fileName);
    if (idx < 0) return;
    final offer = _pendingFileOffers.removeAt(idx);
    final notifId =
        _offerNotifIds.remove(offer.offerId) ?? _offerNotifIds.remove(offerId);
    if (notifId != null) {
      unawaited(_nativeBridge.cancelNotificationNative(notifId));
    }
    notifyListeners();
  }

  Future<bool> copyFilesToClipboard(
    List<String> paths, {
    String? originDeviceId,
    String? originDeviceName,
  }) async {
    if (_useDesktopRichClipboard) {
      final origin = (originDeviceId != null && originDeviceId.isNotEmpty) ||
              (originDeviceName != null && originDeviceName.isNotEmpty)
          ? (id: originDeviceId ?? '', name: originDeviceName ?? '')
          : null;
      return _applyDesktopFilesClipboard(paths, origin: origin);
    }
    return false;
  }

  Future<void> _startDesktopClipboardMonitor() async {
    if (_desktopClipTimer != null || _desktopClipStarting) return;
    _desktopClipStarting = true;
    try {
      // Seed current key so startup doesn't re-broadcast stale clipboard content.
      try {
        final snap = await _richClipboard.readSnapshot();
        if (snap.signature.isNotEmpty) {
          _lastDesktopClipSig = snap.pollKey;
          if (snap.kind == RichClipboardKind.image ||
              snap.kind == RichClipboardKind.files) {
            _recordAutoSentSignature(snap.signature);
          }
        }
      } catch (_) {}
      _desktopClipSeeded = true;
      _desktopClipTimer = Timer.periodic(
        const Duration(milliseconds: 1400),
        (_) => unawaited(_pollDesktopClipboard()),
      );
    } finally {
      _desktopClipStarting = false;
    }
  }

  void _stopDesktopClipboardMonitor() {
    _desktopClipTimer?.cancel();
    _desktopClipTimer = null;
    _desktopClipSeeded = false;
  }

  Future<void> _pollDesktopClipboard() async {
    if (!_desktopClipSeeded ||
        _desktopClipPolling ||
        _writingDesktopClip ||
        !settings.autoMonitorClipboard) {
      return;
    }
    if (_devices.where((d) => d.permissions.sendClipboard).isEmpty) return;
    final epoch = _desktopClipEpoch;
    _desktopClipPolling = true;
    try {
      final snap = await _richClipboard.readSnapshot();
      if (_writingDesktopClip || epoch != _desktopClipEpoch) {
        return;
      }
      if (snap.kind == RichClipboardKind.empty || snap.signature.isEmpty) {
        return;
      }
      if (snap.pollKey == _lastDesktopClipSig) return;
      _lastDesktopClipSig = snap.pollKey;
      if (_appliedRichSignatures.remove(snap.signature)) return;
      if (_isDuplicateAutoSend(snap)) return;
      if (snap.kind == RichClipboardKind.image ||
          snap.kind == RichClipboardKind.files) {
        _recordAutoSentSignature(snap.signature);
      }
      final report = await _broadcastRichSnapshot(snap, isAutoSync: true);
      if (report.lastError != null &&
          (report.failCount > 0 || report.okCount == 0)) {
        final raw = report.lastError!;
        _lastSyncError = raw.contains('401') || raw.contains('Invalid token')
            ? '$raw（配对口令不匹配：请在「设备」页粘贴对方配对链接，或在两端的「设置」里统一口令）'
            : raw;
        notifyListeners();
      } else if (report.okCount > 0 && _lastSyncError != null) {
        _lastSyncError = null;
        notifyListeners();
      }
    } finally {
      _desktopClipPolling = false;
    }
  }

  Future<ClipboardPushReport> _broadcastRichSnapshot(
    RichClipboardSnapshot snap, {
    bool isAutoSync = false,
  }) async {
    if (snap.kind == RichClipboardKind.text &&
        snap.text != null &&
        snap.text!.isNotEmpty) {
      if (snap.text!.length > 256 * 1024) {
        return const ClipboardPushReport(clipboardEmpty: true);
      }
      final entry = ClipboardEntry(
        id: 'clip-${DateTime.now().millisecondsSinceEpoch}',
        originDeviceId: settings.deviceId,
        originDeviceName: settings.deviceName,
        text: snap.text!,
        sha256Hex: snap.signature,
        timestampMs: DateTime.now().millisecondsSinceEpoch,
        isIncoming: false,
      );
      return _broadcastClipboard(
        entry,
        excludeOrigin: isAutoSync ? _receivedOrigins[snap.signature] : null,
      );
    }

    final targets =
        _devices.where((d) => d.permissions.sendClipboard).toList();
    if (targets.isEmpty) {
      return const ClipboardPushReport(targetCount: 0);
    }

    if (snap.kind == RichClipboardKind.image && snap.imagePath != null) {
      final src = File(snap.imagePath!);
      if (!await src.exists()) {
        return const ClipboardPushReport(clipboardEmpty: true);
      }
      final origin = isAutoSync
          ? (_receivedOrigins[snap.signature] ??
              _receivedOrigins[p.normalize(snap.imagePath!)])
          : null;
      final imageTargets =
          targets.where((d) => !_isOriginDevice(d, origin)).toList();
      if (imageTargets.isEmpty) {
        return const ClipboardPushReport(targetCount: 0);
      }
      final ext = snap.imageMimeType.contains('jpeg')
          ? '.jpg'
          : (snap.imageMimeType.contains('webp') ? '.webp' : '.png');
      final ts = DateTime.now().millisecondsSinceEpoch;
      final fileName = 'screenshot_$ts$ext';
      String previewPath = src.path;
      try {
        final previewDir = Directory(
          p.join(Directory.systemTemp.path, 'linkdrop_img_previews'),
        );
        final copied =
            await LinkDropServer.allocateUniqueFile(previewDir, fileName);
        await src.copy(copied.path);
        previewPath = copied.path;
      } catch (_) {}

      var okCount = 0;
      var failCount = 0;
      String? lastError;
      final previewFile = File(previewPath);
      final previewSize =
          await previewFile.exists() ? await previewFile.length() : 0;
      String? wsImageOfferId;
      await Future.wait(
        imageTargets.map((target) async {
          if (_server != null && _server!.isPeerConnectedViaWs(target.id)) {
            wsImageOfferId ??= _server!.registerOutgoingOffer(
              filePath: previewPath,
              fileName: fileName,
              mimeType: snap.imageMimeType,
            );
            final offer = IncomingFileOffer(
              offerId: wsImageOfferId!,
              senderId: settings.deviceId,
              senderName: settings.deviceName,
              senderHost: preferredLocalIp,
              senderPort: boundPort ?? settings.port,
              senderToken: settings.token,
              fileName: fileName,
              fileSize: previewSize,
              mimeType: snap.imageMimeType,
              clipKind: 'clipboard_image',
              timestampMs: ts,
            );
            if (_server!.sendWsEventToPeer(target.id, {
              'type': 'image_push',
              'payload': offer.toJson(),
            })) {
              okCount++;
              return;
            }
          }
          final hubReachable = isPeerReachableViaHub(target.id);
          if (_shouldTryDirectFirst(target)) {
            final res = await _client.sendFile(
              target: target,
              senderId: settings.deviceId,
              senderName: settings.deviceName,
              filePath: previewPath,
              fileName: fileName,
              mimeType: snap.imageMimeType,
              clipKind: 'clipboard_image',
            );
            if (res.ok) {
              if (res.ignoredReason != 'image_muted') okCount++;
              return;
            }
            if (!hubReachable) {
              failCount++;
              lastError = '${target.name}: ${res.error ?? "失败"}';
              return;
            }
          }
          if (hubReachable) {
            final relayRes = await _client.sendRelayFile(
              hub: settings.hubConfig,
              targetId: target.id,
              senderId: settings.deviceId,
              senderName: settings.deviceName,
              filePath: previewPath,
              fileName: fileName,
              mimeType: snap.imageMimeType,
              clipKind: 'clipboard_image',
            );
            if (relayRes.ok) {
              okCount++;
            } else {
              failCount++;
              lastError = '${target.name}: ${relayRes.error ?? "Hub 中转失败"}';
            }
            return;
          }
          failCount++;
          lastError = '${target.name}: 离线';
        }),
      );
      if (okCount > 0) {
        _addClipboardHistory(
          ClipboardEntry(
            id: 'clip-img-$ts',
            originDeviceId: settings.deviceId,
            originDeviceName: settings.deviceName,
            contentType: snap.imageMimeType,
            text: '[图片] $fileName',
            sha256Hex: snap.signature,
            timestampMs: ts,
            isIncoming: false,
            localImagePath: previewPath,
            fileName: fileName,
            savedPath: previewPath,
          ),
        );
      }
      return ClipboardPushReport(
        targetCount: imageTargets.length,
        okCount: okCount,
        failCount: failCount,
        lastError: lastError,
        kindLabel: '截图/图片',
      );
    }

    if (snap.kind == RichClipboardKind.files && snap.filePaths.isNotEmpty) {
      final allowed = <File>[];
      final oversized = <({String name, int bytes})>[];
      for (final fp in snap.filePaths) {
        final f = File(fp);
        if (!await f.exists()) continue;
        final len = await f.length();
        if (len > maxAutoClipFileBytes) {
          oversized.add((name: p.basename(fp), bytes: len));
        } else if (len > 0) {
          allowed.add(f);
        }
      }
      String? oversizedMessage;
      if (oversized.isNotEmpty) {
        if (oversized.length == 1) {
          final mb = (oversized.first.bytes / (1024 * 1024)).toStringAsFixed(0);
          oversizedMessage =
              '「${oversized.first.name}」($mb MB) 超过 500 MB 复制自动同步上限，请在「传输」页手动发送';
        } else {
          oversizedMessage =
              '有 ${oversized.length} 个复制文件超过 500 MB 自动同步上限，请在「传输」页手动发送';
        }
      }
      if (allowed.isEmpty) {
        return ClipboardPushReport(
          targetCount: 0,
          failCount: oversized.isNotEmpty ? oversized.length : 0,
          lastError: oversizedMessage ??
              '复制的文件为空或超过 500 MB 自动同步上限，请在「传输」页发送',
          kindLabel: '复制的文件',
        );
      }
      var okCount = 0;
      var failCount = oversized.length;
      String? lastError = oversizedMessage;
      for (final file in allowed) {
        final fileName = p.basename(file.path);
        final fileSize = await file.length();
        ({String id, String name})? origin;
        if (isAutoSync) {
          origin = _receivedOrigins[p.normalize(file.path)];
          if (origin == null && _receivedFileSizes.contains(fileSize)) {
            final hash = await RichClipboardService.computeFileSha256(file.path);
            if (hash != null) {
              origin = _receivedOrigins[hash];
            }
          }
        }
        final fileTargets =
            targets.where((d) => !_isOriginDevice(d, origin)).toList();
        if (fileTargets.isEmpty) {
          // File originated from the only enabled peer; never bounce it back.
          continue;
        }
        final mime = _guessMimeType(file.path);
        final offerId = _server?.registerOutgoingOffer(
          filePath: file.path,
          fileName: fileName,
          mimeType: mime,
        );
        var sentAny = false;
        await Future.wait(
          fileTargets.map((target) async {
            final wsConnected =
                _server?.isPeerConnectedViaWs(target.id) ?? false;
            final hubReachable = isPeerReachableViaHub(target.id);
            final tryDirect = _shouldTryDirectFirst(target);
            if (offerId != null &&
                (wsConnected || (tryDirect && preferredLocalIp != '127.0.0.1'))) {
              final offer = IncomingFileOffer(
                offerId: offerId,
                senderId: settings.deviceId,
                senderName: settings.deviceName,
                senderHost: preferredLocalIp,
                senderPort: boundPort ?? settings.port,
                senderToken: settings.token,
                fileName: fileName,
                fileSize: fileSize,
                mimeType: mime,
                clipKind: 'clipboard_file',
                timestampMs: DateTime.now().millisecondsSinceEpoch,
              );
              if (wsConnected &&
                  _server!.sendWsEventToPeer(target.id, {
                    'type': 'file_offer',
                    'payload': offer.toJson(),
                  })) {
                okCount++;
                sentAny = true;
                return;
              }
              if (tryDirect) {
                final offerRes =
                    await _client.sendFileOffer(target: target, offer: offer);
                if (offerRes.ok) {
                  okCount++;
                  sentAny = true;
                  return;
                }
                if (!offerRes.unsupported && !hubReachable) {
                  failCount++;
                  lastError = '${target.name}: ${offerRes.error ?? "失败"}';
                  return;
                }
              }
            }
            if (tryDirect) {
              final res = await _client.sendFile(
                target: target,
                senderId: settings.deviceId,
                senderName: settings.deviceName,
                filePath: file.path,
                fileName: fileName,
                mimeType: mime,
                clipKind: 'clipboard_file',
              );
              if (res.ok) {
                okCount++;
                sentAny = true;
                return;
              }
              if (!hubReachable) {
                failCount++;
                lastError = '${target.name}: ${res.error ?? "失败"}';
                return;
              }
            }
            if (hubReachable) {
              final relayRes = await _client.sendRelayFile(
                hub: settings.hubConfig,
                targetId: target.id,
                senderId: settings.deviceId,
                senderName: settings.deviceName,
                filePath: file.path,
                fileName: fileName,
                mimeType: mime,
                clipKind: 'clipboard_file',
              );
              if (relayRes.ok) {
                okCount++;
                sentAny = true;
              } else {
                failCount++;
                lastError = '${target.name}: ${relayRes.error ?? "Hub 中转失败"}';
              }
              return;
            }
            failCount++;
            lastError = '${target.name}: 离线';
          }),
        );
        if (sentAny) {
          final ts = DateTime.now().millisecondsSinceEpoch;
          _addClipboardHistory(
            ClipboardEntry(
              id: 'clip-file-$ts-${fileName.hashCode.abs()}',
              originDeviceId: settings.deviceId,
              originDeviceName: settings.deviceName,
              contentType: 'application/x-linkdrop-file',
              text: '[文件] $fileName',
              sha256Hex: ClipboardEntry.computeHash('${snap.signature}:$fileName'),
              timestampMs: ts,
              isIncoming: false,
              fileName: fileName,
              savedPath: file.path,
            ),
          );
        }
      }
      return ClipboardPushReport(
        targetCount: targets.length,
        okCount: okCount,
        failCount: failCount,
        lastError: lastError,
        kindLabel: '文件',
      );
    }

    return const ClipboardPushReport(clipboardEmpty: true);
  }

  Future<bool> _applyDesktopTextClipboard(String text, String sha256Hex) async {
    _writingDesktopClip = true;
    _desktopClipEpoch++;
    final prevSig = _lastDesktopClipSig;
    try {
      _lastDesktopClipSig = sha256Hex;
      _appliedRichSignatures.add(sha256Hex);
      final ok = await _richClipboard.writeText(text);
      if (ok) {
        final post = await _richClipboard.readSnapshot();
        if (post.kind == RichClipboardKind.text && post.signature.isNotEmpty) {
          _lastDesktopClipSig = post.pollKey;
          _appliedRichSignatures.add(post.signature);
        }
      } else {
        _lastDesktopClipSig = prevSig;
      }
      return ok;
    } finally {
      _desktopClipEpoch++;
      _writingDesktopClip = false;
    }
  }

  Future<bool> _applyDesktopImageClipboard(
    String path,
    String? sha256Hex, {
    ({String id, String name})? origin,
  }) async {
    _writingDesktopClip = true;
    _desktopClipEpoch++;
    final prevSig = _lastDesktopClipSig;
    try {
      final effectiveSha = (sha256Hex != null && sha256Hex.isNotEmpty)
          ? sha256Hex
          : await RichClipboardService.computeFileSha256(path);
      if (effectiveSha != null && effectiveSha.isNotEmpty) {
        _lastDesktopClipSig = effectiveSha;
        _appliedRichSignatures.add(effectiveSha);
      }
      final ok = await _richClipboard.writeImage(path);
      if (ok) {
        final post = await _richClipboard.readSnapshot();
        if (post.kind == RichClipboardKind.image && post.signature.isNotEmpty) {
          _lastDesktopClipSig = post.pollKey;
          _appliedRichSignatures.add(post.signature);
          if (origin != null) {
            _recordReceivedOrigin(
              post.signature,
              senderId: origin.id,
              senderName: origin.name,
            );
          }
        }
      } else {
        _lastDesktopClipSig = prevSig;
      }
      return ok;
    } finally {
      _desktopClipEpoch++;
      _writingDesktopClip = false;
    }
  }

  Future<bool> _applyDesktopFilesClipboard(
    List<String> paths, {
    ({String id, String name})? origin,
  }) async {
    _writingDesktopClip = true;
    _desktopClipEpoch++;
    final prevSig = _lastDesktopClipSig;
    try {
      if (origin != null) {
        for (final fp in paths) {
          _recordReceivedOrigin(
            p.normalize(fp),
            senderId: origin.id,
            senderName: origin.name,
          );
        }
      }
      final sig = await RichClipboardService.computeFileListSignature(paths);
      _lastDesktopClipSig = sig;
      _appliedRichSignatures.add(sig);
      final ok = await _richClipboard.writeFiles(paths);
      if (ok) {
        final post = await _richClipboard.readSnapshot();
        if (post.kind == RichClipboardKind.files && post.signature.isNotEmpty) {
          _lastDesktopClipSig = post.pollKey;
          _appliedRichSignatures.add(post.signature);
        }
      } else {
        _lastDesktopClipSig = prevSig;
      }
      return ok;
    } finally {
      _desktopClipEpoch++;
      _writingDesktopClip = false;
    }
  }

  static String _guessMimeType(String path) {
    final ext = p.extension(path).toLowerCase();
    switch (ext) {
      case '.png':
        return 'image/png';
      case '.jpg':
      case '.jpeg':
        return 'image/jpeg';
      case '.webp':
        return 'image/webp';
      case '.gif':
        return 'image/gif';
      case '.pdf':
        return 'application/pdf';
      case '.txt':
      case '.md':
      case '.yaml':
      case '.yml':
      case '.json':
      case '.log':
      case '.csv':
      case '.ini':
      case '.conf':
      case '.toml':
      case '.sh':
      case '.py':
      case '.dart':
        return 'text/plain';
      case '.doc':
        return 'application/msword';
      case '.docx':
        return 'application/vnd.openxmlformats-officedocument.wordprocessingml.document';
      case '.xls':
        return 'application/vnd.ms-excel';
      case '.xlsx':
        return 'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet';
      case '.ppt':
        return 'application/vnd.ms-powerpoint';
      case '.pptx':
        return 'application/vnd.openxmlformats-officedocument.presentationml.presentation';
      case '.mp4':
        return 'video/mp4';
      case '.mov':
        return 'video/quicktime';
      case '.mkv':
        return 'video/x-matroska';
      case '.mp3':
        return 'audio/mpeg';
      case '.wav':
        return 'audio/wav';
      case '.zip':
        return 'application/zip';
      case '.7z':
        return 'application/x-7z-compressed';
      case '.rar':
        return 'application/vnd.rar';
      case '.apk':
        return 'application/vnd.android.package-archive';
      default:
        return 'application/octet-stream';
    }
  }

  Future<void> _handleLocalClipboardChanged(
    String text,
    String sha256Hex,
  ) async {
    final entry = ClipboardEntry(
      id: 'clip-${DateTime.now().millisecondsSinceEpoch}',
      originDeviceId: settings.deviceId,
      originDeviceName: settings.deviceName,
      text: text,
      sha256Hex: sha256Hex,
      timestampMs: DateTime.now().millisecondsSinceEpoch,
      isIncoming: false,
    );
    final report = await _broadcastClipboard(
      entry,
      excludeOrigin: _receivedOrigins[sha256Hex],
    );
    if (report.failCount > 0 && report.lastError != null) {
      final raw = report.lastError!;
      _lastSyncError = raw.contains('401') || raw.contains('Invalid token')
          ? '$raw（配对口令不匹配：请在「设备」页重新配对，或在两端统一口令）'
          : raw;
      notifyListeners();
    } else if (report.okCount > 0 && _lastSyncError != null) {
      _lastSyncError = null;
      notifyListeners();
    }
  }

  Future<ClipboardPushReport> _broadcastClipboard(
    ClipboardEntry entry, {
    ({String id, String name})? excludeOrigin,
  }) async {
    final targets = _devices
        .where((d) =>
            d.permissions.sendClipboard && !_isOriginDevice(d, excludeOrigin))
        .toList();
    if (targets.isEmpty) {
      return const ClipboardPushReport(targetCount: 0);
    }
    var okCount = 0;
    var failCount = 0;
    String? lastError;
    await Future.wait(
      targets.map((target) async {
        if (_server?.sendWsEventToPeer(target.id, {
              'type': 'clipboard',
              'payload': entry.toJson(),
            }) ==
            true) {
          okCount++;
          return;
        }
        final hubReachable = isPeerReachableViaHub(target.id);
        if (_shouldTryDirectFirst(target)) {
          final res = await _client.sendClipboard(target: target, entry: entry);
          if (res.ok) {
            okCount++;
            return;
          }
          if (!hubReachable) {
            failCount++;
            lastError = '${target.name}: ${res.error ?? "失败"}';
            return;
          }
        }
        if (hubReachable) {
          final relayRes = await _client.sendRelayClipboard(
            hub: settings.hubConfig,
            targetId: target.id,
            entry: entry,
          );
          if (relayRes.ok) {
            okCount++;
          } else {
            failCount++;
            lastError = '${target.name}: ${relayRes.error ?? "Hub 中转失败"}';
          }
          return;
        }
        failCount++;
        lastError = '${target.name}: 离线';
      }),
    );
    if (okCount > 0) {
      _addClipboardHistory(entry);
    }
    return ClipboardPushReport(
      targetCount: targets.length,
      okCount: okCount,
      failCount: failCount,
      lastError: lastError,
    );
  }

  Future<void> _handleIncomingClipboard(ClipboardEntry entry) async {
    _recordReceivedOrigin(
      entry.sha256Hex,
      senderId: entry.originDeviceId,
      senderName: entry.originDeviceName,
    );
    _addClipboardHistory(entry);
    // Run clipboard write & notification asynchronously so HTTP 200 returns immediately
    // even when Android is in background/doze.
    if (_useDesktopRichClipboard) {
      unawaited(_applyDesktopTextClipboard(entry.text, entry.sha256Hex));
    } else {
      unawaited(
        _clipboardSync?.applyRemoteClipboard(
          entry,
          nativeSetter:
              Platform.isAndroid ? _nativeBridge.setClipboardNative : null,
        ),
      );
    }
    if (Platform.isAndroid) {
      final preview = entry.text.length > 60
          ? '${entry.text.substring(0, 60)}...'
          : entry.text;
      unawaited(
        _nativeBridge.notifyEvent(
          title: '收到来自 ${entry.originDeviceName} 的剪贴板',
          body: preview,
        ),
      );
    }
  }

  Future<void> _handleIncomingFileCompleted({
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
  }) async {
    final perms = _lookupPermissions(senderId);
    final allowClipReceive =
        settings.globalAcceptClipboard && perms.receiveClipboard;
    final isImageMime = mimeType.toLowerCase().startsWith('image/');
    final nowMs = DateTime.now().millisecondsSinceEpoch;
    final effectiveHash = sha256Hex.isNotEmpty
        ? sha256Hex
        : ClipboardEntry.computeHash('$fileName:$bytesReceived:$nowMs');

    final origin = (id: senderId, name: senderName);
    _recordReceivedOrigin(
      effectiveHash,
      senderId: senderId,
      senderName: senderName,
    );
    _recordReceivedOrigin(
      p.normalize(savedPath),
      senderId: senderId,
      senderName: senderName,
    );
    if (localCachePath != null && localCachePath.isNotEmpty) {
      _recordReceivedOrigin(
        p.normalize(localCachePath),
        senderId: senderId,
        senderName: senderName,
      );
    }
    _recordReceivedFileSize(bytesReceived);

    if (clipKind == 'clipboard_image' || (isImageMime && allowClipReceive)) {
      if (sha256Hex.isNotEmpty) {
        _recordBoundedTimestamp(_recentReceivedImageHashes, sha256Hex, nowMs);
      }
      final preview = localCachePath ?? savedPath;
      final effectiveMime = isImageMime ? mimeType : 'image/png';
      String? mediaUri =
          savedPath.startsWith('content://media/') ? savedPath : null;

      final isTempScreenshot = clipKind == 'clipboard_image';
      if (allowClipReceive) {
        if (Platform.isAndroid && localCachePath != null) {
          // On Android, images go directly to Gallery + floating Share/Save/Delete banner.
          // Do NOT write ClipData.newUri into Android's clipboard (unsupported by most Android
          // apps like WeChat, triggers OEM UniClip noise, and can coerce back as content:// text).
          if (mediaUri == null) {
            final res = await _nativeBridge.saveImageToGalleryAndClipboardNative(
              sourcePath: localCachePath,
              fileName: fileName,
              mimeType: effectiveMime,
              writeClipboard: false,
              trackAsTemp: isTempScreenshot,
            );
            mediaUri = res.mediaUri;
          }
          final senderLabel =
              senderName.isNotEmpty ? senderName : '对方设备';
          final title = isTempScreenshot ? '电脑截图' : '$senderLabel 发来照片';
          final subtitle = !isTempScreenshot
              ? '已原图保存至相册/LinkDrop'
              : (settings.deleteImageAfterShare
                  ? '临时 · 分享后自动删'
                  : (settings.maxTempImages > 0
                      ? '临时 · 保留${settings.maxTempImages}张'
                      : '已入相册'));
          unawaited(
            _nativeBridge.notifyImageEvent(
              title: title,
              body: subtitle,
              imagePath: localCachePath,
              shareUri: mediaUri ??
                  (savedPath.startsWith('content://') ? savedPath : null),
              fileName: fileName,
              mimeType: effectiveMime,
              deleteAfterShare:
                  isTempScreenshot && settings.deleteImageAfterShare,
            ),
          );
          unawaited(_refreshTempImageCount());
        } else if (_useDesktopRichClipboard) {
          unawaited(
            _applyDesktopImageClipboard(
              preview,
              effectiveHash,
              origin: origin,
            ),
          );
        }
      } else if (Platform.isAndroid && localCachePath != null) {
        final senderLabel = senderName.isNotEmpty ? senderName : '对方设备';
        unawaited(
          _nativeBridge.notifyImageEvent(
            title: isTempScreenshot ? '电脑图片' : '$senderLabel 发来照片',
            body: fileName,
            imagePath: localCachePath,
            shareUri: mediaUri ??
                (savedPath.startsWith('content://') ? savedPath : null),
            fileName: fileName,
            mimeType: effectiveMime,
            deleteAfterShare:
                isTempScreenshot && settings.deleteImageAfterShare,
          ),
        );
        unawaited(_refreshTempImageCount());
      }

      _addClipboardHistory(
        ClipboardEntry(
          id: 'clip-img-$nowMs',
          originDeviceId: senderId,
          originDeviceName: senderName,
          contentType: effectiveMime,
          text: '[图片] $fileName',
          sha256Hex: effectiveHash,
          timestampMs: nowMs,
          isIncoming: true,
          localImagePath: preview,
          fileName: fileName,
          savedPath: mediaUri ?? savedPath,
          isKept: !isTempScreenshot,
        ),
      );
      return;
    }

    if (clipKind == 'clipboard_file') {
      _addClipboardHistory(
        ClipboardEntry(
          id: 'clip-file-$nowMs',
          originDeviceId: senderId,
          originDeviceName: senderName,
          contentType: 'application/x-linkdrop-file',
          text: '[文件] $fileName',
          sha256Hex: effectiveHash,
          timestampMs: nowMs,
          isIncoming: true,
          fileName: fileName,
          savedPath: savedPath,
        ),
      );
      if (allowClipReceive && _useDesktopRichClipboard) {
        unawaited(_applyDesktopFilesClipboard([savedPath], origin: origin));
      }
      if (Platform.isAndroid) {
        final loc = formatDisplayPath(savedPath);
        unawaited(
          _nativeBridge.notifyEvent(
            title: '已保存文件 · 点击打开',
            body: '$fileName\n位置：$loc',
            openUri: savedPath,
            mimeType: _guessMimeType(fileName),
          ),
        );
      }
      return;
    }

    if (Platform.isAndroid) {
      final loc = formatDisplayPath(savedPath);
      unawaited(
        _nativeBridge.notifyEvent(
          title: '已收到文件 · 点击打开',
          body: '$fileName\n位置：$loc',
          openUri: savedPath,
          mimeType: _guessMimeType(fileName),
        ),
      );
    }
  }

  void _addClipboardHistory(ClipboardEntry entry) {
    _clipboardHistory.removeWhere((e) => e.sha256Hex == entry.sha256Hex);
    _clipboardHistory.insert(0, entry);
    if (_clipboardHistory.length > 50) {
      _clipboardHistory.removeRange(50, _clipboardHistory.length);
    }
    notifyListeners();
  }

  void clearClipboardHistory() {
    _clipboardHistory.clear();
    notifyListeners();
  }

  void clearCompletedTransfers() {
    _transfers.removeWhere(
      (t) =>
          t.status == TransferStatus.completed ||
          t.status == TransferStatus.failed ||
          t.status == TransferStatus.deleted,
    );
    notifyListeners();
  }

  void _handleOfferDownloadProgress({
    required String offerId,
    required String fileName,
    required int sentBytes,
    required int totalBytes,
    required bool completed,
  }) {
    final transferId = _offerToTransferId[offerId];
    if (transferId == null) return;
    if (completed) {
      _offerToTransferId.remove(offerId);
      _updateTransfer(
        transferId,
        transferredBytes: sentBytes > 0 ? sentBytes : totalBytes,
        status: TransferStatus.completed,
        savedPath: '对方已接收完成',
      );
      return;
    }
    _updateTransfer(
      transferId,
      transferredBytes: sentBytes,
      status: TransferStatus.transferring,
      resetSpeedTracker: sentBytes == 0,
    );
  }

  void _handleIncomingFileProgress({
    required String transferId,
    required String fileName,
    required String senderName,
    required int totalBytes,
    required int receivedBytes,
    required bool completed,
    String? savedPath,
    String? error,
  }) {
    final status = error != null
        ? TransferStatus.failed
        : (completed ? TransferStatus.completed : TransferStatus.transferring);

    final idx = _transfers.indexWhere((t) => t.id == transferId);
    if (idx < 0) {
      final tracker = TransferSpeedTracker();
      if (status == TransferStatus.transferring) {
        _transferSpeedTrackers[transferId] = tracker;
      }
      final bps = status == TransferStatus.transferring
          ? tracker.recordProgress(receivedBytes)
          : (status == TransferStatus.completed
              ? tracker.finish(receivedBytes).averageBps
              : 0.0);
      _upsertTransfer(
        TransferRecord(
          id: transferId,
          fileName: fileName,
          peerName: senderName,
          direction: TransferDirection.receiving,
          totalBytes: totalBytes,
          transferredBytes: receivedBytes,
          bytesPerSecond: bps,
          status: status,
          savedPath: savedPath,
          errorMessage: error,
          createdAtMs: DateTime.now().millisecondsSinceEpoch,
        ),
      );
    } else {
      _updateTransfer(
        transferId,
        transferredBytes: receivedBytes,
        status: status,
        savedPath: savedPath,
        errorMessage: error,
      );
    }
  }

  void _upsertTransfer(TransferRecord record) {
    if (record.status == TransferStatus.transferring) {
      _transferSpeedTrackers.putIfAbsent(record.id, TransferSpeedTracker.new);
    }
    _transfers.insert(0, record);
    if (_transfers.length > 100) {
      final removed = _transfers.removeLast();
      _transferSpeedTrackers.remove(removed.id);
    }
    notifyListeners();
  }

  void _updateTransfer(
    String id, {
    int? transferredBytes,
    TransferStatus? status,
    String? savedPath,
    String? errorMessage,
    bool resetSpeedTracker = false,
    bool recordFinalSpeed = true,
  }) {
    final idx = _transfers.indexWhere((t) => t.id == id);
    if (idx < 0) return;
    final current = _transfers[idx];
    final nextStatus = status ?? current.status;
    final nextBytes = transferredBytes ?? current.transferredBytes;

    double? nextBps;
    int? nextDurationMs;
    if (resetSpeedTracker) {
      _transferSpeedTrackers[id] = TransferSpeedTracker();
      nextBps = 0.0;
    } else if (nextStatus == TransferStatus.transferring) {
      final tracker =
          _transferSpeedTrackers.putIfAbsent(id, TransferSpeedTracker.new);
      nextBps = tracker.recordProgress(nextBytes);
    } else if (nextStatus == TransferStatus.completed) {
      final tracker = _transferSpeedTrackers.remove(id);
      if (recordFinalSpeed && tracker != null && nextBytes > 0) {
        final done = tracker.finish(nextBytes);
        nextBps = done.averageBps;
        nextDurationMs = done.durationMs;
      } else if (!recordFinalSpeed) {
        nextBps = 0.0;
      }
    } else if (nextStatus == TransferStatus.failed ||
        nextStatus == TransferStatus.cancelled ||
        nextStatus == TransferStatus.pending) {
      _transferSpeedTrackers.remove(id);
      nextBps = 0.0;
    }

    _transfers[idx] = current.copyWith(
      transferredBytes: transferredBytes,
      bytesPerSecond: nextBps,
      durationMs: nextDurationMs,
      status: status,
      savedPath: savedPath,
      errorMessage: errorMessage,
    );
    notifyListeners();
  }

  @override
  void dispose() {
    _probeTimer?.cancel();
    _desktopClipTimer?.cancel();
    _muteTickTimer?.cancel();
    _shareSub?.cancel();
    _quickClipSub?.cancel();
    _tempImagesRemovedSub?.cancel();
    _tempImageKeptSub?.cancel();
    _imageMuteSub?.cancel();
    _fileOfferDecisionSub?.cancel();
    _reverseWs?.dispose();
    _clipboardSync?.dispose();
    unawaited(_richClipboard.dispose());
    _nativeBridge.dispose();
    _server?.stop();
    super.dispose();
  }
}
