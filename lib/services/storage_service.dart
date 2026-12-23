import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../models/device.dart';

class AppSettings {
  const AppSettings({
    required this.deviceId,
    required this.deviceName,
    required this.token,
    required this.port,
    required this.saveDirectory,
    this.safTreeUri,
    this.safDisplayName,
    this.globalAcceptFiles = true,
    this.globalAcceptClipboard = true,
    this.autoMonitorClipboard = true,
    this.autoReturnAfterQuickShare = true,
    this.keepAliveInBackground = true,
    this.maxTempImages = 10,
    this.deleteImageAfterShare = true,
    this.confirmBeforeReceiveFile = true,
    this.imageMuteUntilMs = 0,
    this.hubHost = '',
    this.hubPort = 53320,
    this.hubToken = '',
    this.hubName = 'LinkDrop Hub',
    this.autoSendClipboardToHubPeers = false,
  });

  final String deviceId;
  final String deviceName;
  final String token;
  final int port;
  final String saveDirectory;
  final String? safTreeUri;
  final String? safDisplayName;
  final bool globalAcceptFiles;
  final bool globalAcceptClipboard;
  final bool autoMonitorClipboard;
  final bool autoReturnAfterQuickShare;
  final bool keepAliveInBackground;
  /// Max temporary received screenshots kept in Android Gallery (0 = unlimited).
  final int maxTempImages;
  /// Automatically remove temporary received screenshot from Gallery after sharing.
  final bool deleteImageAfterShare;
  /// Ask in the notification bar before downloading incoming file offers on mobile.
  final bool confirmBeforeReceiveFile;
  /// Epoch ms until which incoming clipboard screenshots are ignored (0 = active).
  final int imageMuteUntilMs;
  /// Optional always-reachable LinkDrop Relay Hub (e.g. Tailscale VPS or PC).
  final String hubHost;
  final int hubPort;
  final String hubToken;
  final String hubName;
  /// Whether newly auto-discovered Hub peers default to `sendClipboard = true`.
  /// Defaults to false so joining a shared Hub never silently leaks local clipboard.
  final bool autoSendClipboardToHubPeers;

  bool get hasHub => hubHost.trim().isNotEmpty;

  HubConfig get hubConfig => HubConfig(
        host: hubHost.trim(),
        port: hubPort,
        token: hubToken.trim(),
        name: hubName.trim().isNotEmpty ? hubName.trim() : 'LinkDrop Hub',
      );

  bool get isImageReceiveMuted =>
      imageMuteUntilMs > DateTime.now().millisecondsSinceEpoch;

  AppSettings copyWith({
    String? deviceId,
    String? deviceName,
    String? token,
    int? port,
    String? saveDirectory,
    String? safTreeUri,
    String? safDisplayName,
    bool clearSaf = false,
    bool? globalAcceptFiles,
    bool? globalAcceptClipboard,
    bool? autoMonitorClipboard,
    bool? autoReturnAfterQuickShare,
    bool? keepAliveInBackground,
    int? maxTempImages,
    bool? deleteImageAfterShare,
    bool? confirmBeforeReceiveFile,
    int? imageMuteUntilMs,
    String? hubHost,
    int? hubPort,
    String? hubToken,
    String? hubName,
    bool clearHub = false,
    bool? autoSendClipboardToHubPeers,
  }) {
    return AppSettings(
      deviceId: deviceId ?? this.deviceId,
      deviceName: deviceName ?? this.deviceName,
      token: token ?? this.token,
      port: port ?? this.port,
      saveDirectory: saveDirectory ?? this.saveDirectory,
      safTreeUri: clearSaf ? null : (safTreeUri ?? this.safTreeUri),
      safDisplayName:
          clearSaf ? null : (safDisplayName ?? this.safDisplayName),
      globalAcceptFiles: globalAcceptFiles ?? this.globalAcceptFiles,
      globalAcceptClipboard:
          globalAcceptClipboard ?? this.globalAcceptClipboard,
      autoMonitorClipboard: autoMonitorClipboard ?? this.autoMonitorClipboard,
      autoReturnAfterQuickShare:
          autoReturnAfterQuickShare ?? this.autoReturnAfterQuickShare,
      keepAliveInBackground:
          keepAliveInBackground ?? this.keepAliveInBackground,
      maxTempImages: maxTempImages ?? this.maxTempImages,
      deleteImageAfterShare:
          deleteImageAfterShare ?? this.deleteImageAfterShare,
      confirmBeforeReceiveFile:
          confirmBeforeReceiveFile ?? this.confirmBeforeReceiveFile,
      imageMuteUntilMs: imageMuteUntilMs ?? this.imageMuteUntilMs,
      hubHost: clearHub ? '' : (hubHost ?? this.hubHost),
      hubPort: clearHub ? 53320 : (hubPort ?? this.hubPort),
      hubToken: clearHub ? '' : (hubToken ?? this.hubToken),
      hubName: clearHub ? 'LinkDrop Hub' : (hubName ?? this.hubName),
      autoSendClipboardToHubPeers:
          autoSendClipboardToHubPeers ?? this.autoSendClipboardToHubPeers,
    );
  }
}

class StorageService {
  static const _kDeviceId = 'linkdrop_device_id';
  static const _kDeviceName = 'linkdrop_device_name';
  static const _kToken = 'linkdrop_token';
  static const _kPort = 'linkdrop_port';
  static const _kSaveDir = 'linkdrop_save_dir';
  static const _kSafTreeUri = 'linkdrop_saf_tree_uri';
  static const _kSafDisplayName = 'linkdrop_saf_display_name';
  static const _kGlobalAcceptFiles = 'linkdrop_global_accept_files';
  static const _kGlobalAcceptClipboard = 'linkdrop_global_accept_clipboard';
  static const _kAutoMonitorClipboard = 'linkdrop_auto_monitor_clipboard';
  static const _kAutoReturnQuickShare = 'linkdrop_auto_return_quick_share';
  static const _kKeepAliveBackground = 'linkdrop_keep_alive_bg';
  static const _kMaxTempImages = 'linkdrop_max_temp_images';
  static const _kDeleteImageAfterShare = 'linkdrop_delete_image_after_share';
  static const _kConfirmBeforeReceiveFile =
      'linkdrop_confirm_before_receive_file';
  static const _kImageMuteUntilMs = 'linkdrop_image_mute_until_ms';
  static const _kHubHost = 'linkdrop_hub_host';
  static const _kHubPort = 'linkdrop_hub_port';
  static const _kHubToken = 'linkdrop_hub_token';
  static const _kHubName = 'linkdrop_hub_name';
  static const _kAutoSendClipboardToHubPeers =
      'linkdrop_auto_send_clipboard_hub_peers';
  static const _kPeers = 'linkdrop_peers_json';

  static String generateRandomToken({int length = 12}) {
    const chars = 'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';
    final rng = Random.secure();
    return List.generate(length, (_) => chars[rng.nextInt(chars.length)])
        .join();
  }

  static DevicePlatform currentPlatform() {
    if (Platform.isAndroid) return DevicePlatform.android;
    if (Platform.isIOS) return DevicePlatform.ios;
    if (Platform.isWindows) return DevicePlatform.windows;
    if (Platform.isMacOS) return DevicePlatform.macos;
    if (Platform.isLinux) return DevicePlatform.linux;
    return DevicePlatform.unknown;
  }

  Future<String> _resolveDefaultSaveDir() async {
    try {
      final downloads = await getDownloadsDirectory();
      if (downloads != null) {
        return p.join(downloads.path, 'LinkDrop');
      }
    } catch (_) {}
    try {
      final docs = await getApplicationDocumentsDirectory();
      return p.join(docs.path, 'LinkDrop');
    } catch (_) {}
    return p.join(Directory.systemTemp.path, 'LinkDrop');
  }

  Future<AppSettings> loadSettings() async {
    final prefs = await SharedPreferences.getInstance();
    var deviceId = prefs.getString(_kDeviceId);
    if (deviceId == null || deviceId.isEmpty) {
      deviceId = 'ld-${generateRandomToken(length: 10)}';
      await prefs.setString(_kDeviceId, deviceId);
    }

    var deviceName = prefs.getString(_kDeviceName);
    if (deviceName == null || deviceName.isEmpty) {
      final host = () {
        try {
          return Platform.localHostname;
        } catch (_) {
          return '';
        }
      }();
      deviceName = host.isNotEmpty ? host : '${currentPlatform().label} Device';
      await prefs.setString(_kDeviceName, deviceName);
    }

    var token = prefs.getString(_kToken);
    if (token == null || token.isEmpty) {
      token = generateRandomToken(length: 12);
      await prefs.setString(_kToken, token);
    }

    var saveDir = prefs.getString(_kSaveDir);
    if (saveDir == null || saveDir.isEmpty) {
      saveDir = await _resolveDefaultSaveDir();
      await prefs.setString(_kSaveDir, saveDir);
    }

    return AppSettings(
      deviceId: deviceId,
      deviceName: deviceName,
      token: token,
      port: prefs.getInt(_kPort) ?? 53320,
      saveDirectory: saveDir,
      safTreeUri: prefs.getString(_kSafTreeUri),
      safDisplayName: prefs.getString(_kSafDisplayName),
      globalAcceptFiles: prefs.getBool(_kGlobalAcceptFiles) ?? true,
      globalAcceptClipboard: prefs.getBool(_kGlobalAcceptClipboard) ?? true,
      autoMonitorClipboard: prefs.getBool(_kAutoMonitorClipboard) ?? true,
      autoReturnAfterQuickShare:
          prefs.getBool(_kAutoReturnQuickShare) ?? true,
      keepAliveInBackground: prefs.getBool(_kKeepAliveBackground) ?? true,
      maxTempImages: prefs.getInt(_kMaxTempImages) ?? 10,
      deleteImageAfterShare: prefs.getBool(_kDeleteImageAfterShare) ?? true,
      confirmBeforeReceiveFile:
          prefs.getBool(_kConfirmBeforeReceiveFile) ?? true,
      imageMuteUntilMs: prefs.getInt(_kImageMuteUntilMs) ?? 0,
      hubHost: prefs.getString(_kHubHost) ?? '',
      hubPort: prefs.getInt(_kHubPort) ?? 53320,
      hubToken: prefs.getString(_kHubToken) ?? '',
      hubName: prefs.getString(_kHubName) ?? 'LinkDrop Hub',
      autoSendClipboardToHubPeers:
          prefs.getBool(_kAutoSendClipboardToHubPeers) ?? false,
    );
  }

  Future<void> saveSettings(AppSettings s) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kDeviceId, s.deviceId);
    await prefs.setString(_kDeviceName, s.deviceName);
    await prefs.setString(_kToken, s.token);
    await prefs.setInt(_kPort, s.port);
    await prefs.setString(_kSaveDir, s.saveDirectory);
    if (s.safTreeUri != null && s.safTreeUri!.isNotEmpty) {
      await prefs.setString(_kSafTreeUri, s.safTreeUri!);
      await prefs.setString(_kSafDisplayName, s.safDisplayName ?? s.safTreeUri!);
    } else {
      await prefs.remove(_kSafTreeUri);
      await prefs.remove(_kSafDisplayName);
    }
    await prefs.setBool(_kGlobalAcceptFiles, s.globalAcceptFiles);
    await prefs.setBool(_kGlobalAcceptClipboard, s.globalAcceptClipboard);
    await prefs.setBool(_kAutoMonitorClipboard, s.autoMonitorClipboard);
    await prefs.setBool(_kAutoReturnQuickShare, s.autoReturnAfterQuickShare);
    await prefs.setBool(_kKeepAliveBackground, s.keepAliveInBackground);
    await prefs.setInt(_kMaxTempImages, s.maxTempImages);
    await prefs.setBool(_kDeleteImageAfterShare, s.deleteImageAfterShare);
    await prefs.setBool(_kConfirmBeforeReceiveFile, s.confirmBeforeReceiveFile);
    await prefs.setInt(_kImageMuteUntilMs, s.imageMuteUntilMs);
    await prefs.setBool(
      _kAutoSendClipboardToHubPeers,
      s.autoSendClipboardToHubPeers,
    );
    if (s.hubHost.trim().isNotEmpty) {
      await prefs.setString(_kHubHost, s.hubHost.trim());
      await prefs.setInt(_kHubPort, s.hubPort);
      await prefs.setString(_kHubToken, s.hubToken.trim());
      await prefs.setString(
        _kHubName,
        s.hubName.trim().isNotEmpty ? s.hubName.trim() : 'LinkDrop Hub',
      );
    } else {
      await prefs.remove(_kHubHost);
      await prefs.remove(_kHubPort);
      await prefs.remove(_kHubToken);
      await prefs.remove(_kHubName);
    }
  }

  Future<List<PeerDevice>> loadDevices() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString(_kPeers) ?? '';
    return PeerDevice.decodeList(raw);
  }

  Future<void> saveDevices(List<PeerDevice> devices) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_kPeers, PeerDevice.encodeList(devices));
  }
}
