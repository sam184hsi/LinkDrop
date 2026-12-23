import 'dart:convert';

enum DevicePlatform {
  android,
  ios,
  windows,
  macos,
  linux,
  unknown;

  static DevicePlatform fromString(String? value) {
    switch ((value ?? '').toLowerCase()) {
      case 'android':
        return DevicePlatform.android;
      case 'ios':
        return DevicePlatform.ios;
      case 'windows':
      case 'win32':
        return DevicePlatform.windows;
      case 'macos':
      case 'darwin':
        return DevicePlatform.macos;
      case 'linux':
        return DevicePlatform.linux;
      default:
        return DevicePlatform.unknown;
    }
  }

  String get label {
    switch (this) {
      case DevicePlatform.android:
        return 'Android';
      case DevicePlatform.ios:
        return 'iOS';
      case DevicePlatform.windows:
        return 'Windows';
      case DevicePlatform.macos:
        return 'macOS';
      case DevicePlatform.linux:
        return 'Linux';
      case DevicePlatform.unknown:
        return 'Unknown';
    }
  }
}

class DevicePermissions {
  const DevicePermissions({
    this.allowReceiveFiles = true,
    this.autoAcceptFiles = true,
    this.sendClipboard = true,
    this.receiveClipboard = true,
  });

  final bool allowReceiveFiles;
  final bool autoAcceptFiles;
  final bool sendClipboard;
  final bool receiveClipboard;

  DevicePermissions copyWith({
    bool? allowReceiveFiles,
    bool? autoAcceptFiles,
    bool? sendClipboard,
    bool? receiveClipboard,
  }) {
    return DevicePermissions(
      allowReceiveFiles: allowReceiveFiles ?? this.allowReceiveFiles,
      autoAcceptFiles: autoAcceptFiles ?? this.autoAcceptFiles,
      sendClipboard: sendClipboard ?? this.sendClipboard,
      receiveClipboard: receiveClipboard ?? this.receiveClipboard,
    );
  }

  Map<String, dynamic> toJson() => {
        'allowReceiveFiles': allowReceiveFiles,
        'autoAcceptFiles': autoAcceptFiles,
        'sendClipboard': sendClipboard,
        'receiveClipboard': receiveClipboard,
      };

  factory DevicePermissions.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const DevicePermissions();
    return DevicePermissions(
      allowReceiveFiles: json['allowReceiveFiles'] as bool? ?? true,
      autoAcceptFiles: json['autoAcceptFiles'] as bool? ?? true,
      sendClipboard: json['sendClipboard'] as bool? ?? true,
      receiveClipboard: json['receiveClipboard'] as bool? ?? true,
    );
  }
}

class HubConfig {
  const HubConfig({
    this.host = '',
    this.port = 53320,
    this.token = '',
    this.name = 'LinkDrop Hub',
  });

  final String host;
  final int port;
  final String token;
  final String name;

  bool get isConfigured => host.trim().isNotEmpty;

  String get peerId => 'hub-${host.trim()}-$port';

  Uri get baseUri => Uri(scheme: 'http', host: host.trim(), port: port);

  HubConfig copyWith({
    String? host,
    int? port,
    String? token,
    String? name,
  }) {
    return HubConfig(
      host: host ?? this.host,
      port: port ?? this.port,
      token: token ?? this.token,
      name: name ?? this.name,
    );
  }

  PeerDevice toHubPeer() {
    final trimmedHost = host.trim();
    return PeerDevice(
      id: peerId,
      name: name.trim().isNotEmpty ? name.trim() : trimmedHost,
      host: trimmedHost,
      port: port,
      token: token.trim(),
      platform: DevicePlatform.linux,
      isTailscale: PeerDevice.isTailscaleIp(trimmedHost),
    );
  }

  String toHubUri() => buildHubUri(
        host: host.trim(),
        port: port,
        token: token.trim(),
        name: name.trim(),
      );

  static String buildHubUri({
    required String host,
    int port = 53320,
    required String token,
    String name = 'LinkDrop Hub',
  }) {
    return Uri(
      scheme: 'linkdrop',
      host: 'hub',
      queryParameters: {
        'host': host.trim(),
        'port': port.toString(),
        'token': token.trim(),
        if (name.trim().isNotEmpty) 'name': name.trim(),
      },
    ).toString();
  }

  static HubConfig? parseHubUri(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'linkdrop' || uri.host != 'hub') {
      return null;
    }
    final host = uri.queryParameters['host']?.trim() ?? '';
    if (host.isEmpty) return null;
    final port = int.tryParse(uri.queryParameters['port'] ?? '') ?? 53320;
    final token = uri.queryParameters['token']?.trim() ?? '';
    final name = uri.queryParameters['name']?.trim();
    return HubConfig(
      host: host,
      port: port,
      token: token,
      name: (name != null && name.isNotEmpty) ? name : host,
    );
  }
}

class PeerDevice {
  const PeerDevice({
    required this.id,
    required this.name,
    required this.host,
    this.port = 53320,
    this.token = '',
    this.platform = DevicePlatform.unknown,
    this.permissions = const DevicePermissions(),
    this.isFavorite = false,
    this.isTailscale = false,
    this.isOnline = false,
    this.isDirectOnline = false,
    this.isHubReachable = false,
    this.latencyMs,
    this.lastSeenMs,
  });

  final String id;
  final String name;
  final String host;
  final int port;
  final String token;
  final DevicePlatform platform;
  final DevicePermissions permissions;
  final bool isFavorite;
  final bool isTailscale;
  final bool isOnline;
  final bool isDirectOnline;
  final bool isHubReachable;
  final int? latencyMs;
  final int? lastSeenMs;

  Uri get baseUri => Uri(scheme: 'http', host: host, port: port);

  PeerDevice copyWith({
    String? id,
    String? name,
    String? host,
    int? port,
    String? token,
    DevicePlatform? platform,
    DevicePermissions? permissions,
    bool? isFavorite,
    bool? isTailscale,
    bool? isOnline,
    bool? isDirectOnline,
    bool? isHubReachable,
    int? latencyMs,
    bool clearLatency = false,
    int? lastSeenMs,
  }) {
    return PeerDevice(
      id: id ?? this.id,
      name: name ?? this.name,
      host: host ?? this.host,
      port: port ?? this.port,
      token: token ?? this.token,
      platform: platform ?? this.platform,
      permissions: permissions ?? this.permissions,
      isFavorite: isFavorite ?? this.isFavorite,
      isTailscale: isTailscale ?? this.isTailscale,
      isOnline: isOnline ?? this.isOnline,
      isDirectOnline: isDirectOnline ?? this.isDirectOnline,
      isHubReachable: isHubReachable ?? this.isHubReachable,
      latencyMs: clearLatency ? null : (latencyMs ?? this.latencyMs),
      lastSeenMs: lastSeenMs ?? this.lastSeenMs,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'host': host,
        'port': port,
        'token': token,
        'platform': platform.name,
        'permissions': permissions.toJson(),
        'isFavorite': isFavorite,
        'isTailscale': isTailscale,
        'lastSeenMs': lastSeenMs,
      };

  factory PeerDevice.fromJson(Map<String, dynamic> json) {
    return PeerDevice(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? 'Unnamed Device',
      host: json['host'] as String? ?? '',
      port: (json['port'] as num?)?.toInt() ?? 53320,
      token: json['token'] as String? ?? '',
      platform: DevicePlatform.fromString(json['platform'] as String?),
      permissions: DevicePermissions.fromJson(
        json['permissions'] as Map<String, dynamic>?,
      ),
      isFavorite: json['isFavorite'] as bool? ?? false,
      isTailscale: json['isTailscale'] as bool? ?? false,
      lastSeenMs: (json['lastSeenMs'] as num?)?.toInt(),
    );
  }

  static String buildPairingUri({
    required String id,
    required String name,
    required String host,
    required int port,
    required String token,
    required DevicePlatform platform,
  }) {
    return Uri(
      scheme: 'linkdrop',
      host: 'pair',
      queryParameters: {
        'id': id,
        'name': name,
        'host': host,
        'port': port.toString(),
        'token': token,
        'platform': platform.name,
      },
    ).toString();
  }

  static PeerDevice? parsePairingUri(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.scheme != 'linkdrop' || uri.host != 'pair') {
      return null;
    }
    final host = uri.queryParameters['host']?.trim() ?? '';
    if (host.isEmpty) return null;
    final port = int.tryParse(uri.queryParameters['port'] ?? '') ?? 53320;
    final name = uri.queryParameters['name']?.trim();
    final id = uri.queryParameters['id']?.trim();
    final token = uri.queryParameters['token']?.trim() ?? '';
    final platform = DevicePlatform.fromString(uri.queryParameters['platform']);

    return PeerDevice(
      id: (id != null && id.isNotEmpty) ? id : 'peer-$host-$port',
      name: (name != null && name.isNotEmpty) ? name : host,
      host: host,
      port: port,
      token: token,
      platform: platform,
      isTailscale: isTailscaleIp(host),
    );
  }

  static bool isTailscaleIp(String host) {
    final parts = host.split('.');
    if (parts.length != 4) return false;
    final a = int.tryParse(parts[0]);
    final b = int.tryParse(parts[1]);
    if (a == null || b == null) return false;
    // Tailscale uses CGNAT range 100.64.0.0/10 (100.64.x.x - 100.127.x.x)
    return a == 100 && b >= 64 && b <= 127;
  }

  static String encodeList(List<PeerDevice> devices) =>
      jsonEncode(devices.map((d) => d.toJson()).toList());

  static List<PeerDevice> decodeList(String raw) {
    if (raw.trim().isEmpty) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return decoded
        .whereType<Map<String, dynamic>>()
        .map(PeerDevice.fromJson)
        .toList();
  }
}
