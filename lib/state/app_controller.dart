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

part 'app_controller_clipboard.dart';
part 'app_controller_devices.dart';
part 'app_controller_transfers.dart';

const int _imageAutoDedupWindowMs = 5 * 60 * 1000;
const int _fileAutoDedupWindowMs = 10 * 1000;
const int _imageRxFingerprintWindowMs = 8 * 1000;
const int _imageRxHashWindowMs = 60 * 1000;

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


abstract class _AppControllerBase extends ChangeNotifier {
  _AppControllerBase({
    StorageService? storage,
    LinkDropClient? client,
    NativeBridge? nativeBridge,
  })  : _storage = storage ?? StorageService(),
        _client = client ?? LinkDropClient(),
        _nativeBridge = nativeBridge ?? NativeBridge();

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
  StreamSubscription<
      ({String offerId, bool accepted, String? fileName, bool handledNatively})>?
      _fileOfferDecisionSub;
  StreamSubscription<Map<String, dynamic>>? _nativeOfferCompletedSub;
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
  int _lastWsDisconnectRefreshMs = 0;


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

  bool _initialized = false;
  AppSettings? _settings;
  List<String> _localIps = const [];
  List<PeerDevice> _devices = const [];
  final List<TransferRecord> _transfers = [];
  final List<ClipboardEntry> _clipboardHistory = [];
  final List<IncomingFileOffer> _pendingFileOffers = [];
  final Map<String, IncomingFileOffer> _inFlightNativeOffers = {};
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


  // Cross-mixin contracts implemented by sibling feature mixins.
  DevicePermissions _lookupPermissions(String senderId);
  DevicePermissions _resolveReverseWsPermissions(
    PeerDevice tunnelPeer,
    String senderId,
  );
  bool _isAllowedOfferDownloadEndpoint(String host, int port);
  Future<void> updateSettings(
    AppSettings next, {
    bool shouldRestartServer = false,
  });
  Future<void> _syncNativeImagePolicy();
  Future<void> _refreshTempImageCount();
  bool _markTransfersDeletedByRefs(Set<String> refSet);
  Future<({bool ok, String? error})> pushTextToDevice(
    PeerDevice target,
    String text,
  );
  void _addClipboardHistory(ClipboardEntry entry);
  Future<void> _startDesktopClipboardMonitor();
  void _stopDesktopClipboardMonitor();
  Future<bool> _applyDesktopImageClipboard(
    String path,
    String? sha256Hex, {
    ({String id, String name})? origin,
  });
  Future<bool> _applyDesktopFilesClipboard(
    List<String> paths, {
    ({String id, String name})? origin,
  });
}

class AppController extends _AppControllerBase
    with
        _AppControllerDevicesMixin,
        _AppControllerTransfersMixin,
        _AppControllerClipboardMixin {
  AppController({
    super.storage,
    super.client,
    super.nativeBridge,
  });

  static const int maxAutoClipFileBytes = 500 * 1024 * 1024; // 500 MB

  static bool isOpenableSavedPath(String? path) {
    if (path == null) return false;
    final trimmed = path.trim();
    if (trimmed.isEmpty) return false;
    return trimmed.startsWith('content://') ||
        trimmed.startsWith('/') ||
        RegExp(r'^[A-Za-z]:[\\/]').hasMatch(trimmed);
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
      isClipboardSensitive:
          Platform.isAndroid ? _nativeBridge.isClipboardSensitive : null,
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
        if (ev.handledNatively) {
          _dismissOfferLocally(
            ev.offerId,
            fileName: ev.fileName,
            parkForRetry: true,
          );
        } else {
          unawaited(acceptFileOffer(ev.offerId, fileName: ev.fileName));
        }
      } else {
        declineFileOffer(ev.offerId, fileName: ev.fileName);
      }
    });
    _nativeOfferCompletedSub = _nativeBridge.onNativeOfferCompleted.listen(
      _recordNativeOfferResult,
    );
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

  void onAppPaused() {
    if (!_initialized) return;
    if (!_useDesktopRichClipboard) {
      _clipboardSync?.setBackgroundPaused(true);
    }
  }

  Future<void> onAppResumed() async {
    if (!_initialized) return;
    await refreshLocalIps();
    if (Platform.isAndroid && settings.keepAliveInBackground) {
      unawaited(
        _nativeBridge.startKeepAlive(
          subtitle: '监听 $preferredLocalIp:${boundPort ?? settings.port}',
        ),
      );
    }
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
    _nativeOfferCompletedSub?.cancel();
    _reverseWs?.dispose();
    _clipboardSync?.dispose();
    unawaited(_richClipboard.dispose());
    _nativeBridge.dispose();
    _server?.stop();
    super.dispose();
  }
}

String _guessMimeType(String path) {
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
