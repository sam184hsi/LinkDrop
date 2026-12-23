import 'dart:convert';
import 'dart:io';

import '../models/device.dart';

class TailscalePeerCandidate {
  const TailscalePeerCandidate({
    required this.id,
    required this.hostName,
    required this.ipv4,
    required this.platform,
    required this.online,
    this.relay = '',
  });

  final String id;
  final String hostName;
  final String ipv4;
  final DevicePlatform platform;
  final bool online;
  final String relay;
}

class TailscaleDiscovery {
  static const _virtualIfacePrefixes = [
    'tun',
    'utun',
    'tap',
    'wg',
    'ppp',
    'mihomo',
    'clash',
    'sing',
    'dummy',
    'docker',
    'br-',
    'virbr',
    'veth',
    'podman',
    'cni',
    'flannel',
    'lo',
  ];

  static const _preferredLanPrefixes = [
    'wlan',
    'wlp',
    'wifi',
    'eth',
    'eno',
    'enp',
    'ens',
    'en0',
    'en1',
    'ap',
    'swlan',
  ];

  static const _cellularPrefixes = [
    'rmnet',
    'ccmni',
    'pdp_ip',
    'wwan',
    'seth_lte',
  ];

  static bool isVirtualTunnelIp(String ip) {
    final trimmed = ip.trim();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('127.') ||
        trimmed.startsWith('169.254.') ||
        trimmed.startsWith('198.18.') ||
        trimmed.startsWith('198.19.')) {
      return true;
    }
    // Common local TUN gateway IPs used by Clash Meta / mihomo / sing-box.
    return trimmed == '172.19.0.1' ||
        trimmed == '172.19.0.2' ||
        trimmed == '172.18.0.1' ||
        trimmed == '172.18.0.2';
  }

  static bool isVirtualInterfaceName(String ifaceName) {
    final lower = ifaceName.trim().toLowerCase();
    if (lower.isEmpty) return false;
    return _virtualIfacePrefixes.any(lower.startsWith);
  }

  static bool _isPreferredLanInterface(String ifaceName) {
    final lower = ifaceName.trim().toLowerCase();
    return _preferredLanPrefixes.any(lower.startsWith);
  }

  static bool _isCellularInterface(String ifaceName) {
    final lower = ifaceName.trim().toLowerCase();
    return _cellularPrefixes.any(lower.startsWith);
  }

  /// Sorts and filters candidate `(ifaceName, ip)` entries:
  /// 1. Real Tailscale IPs (`100.64.0.0/10`) always come first (even on `tun*`).
  /// 2. Non-Tailscale VPN/TUN/container virtual interfaces and Clash TUN IPs
  ///    (such as `172.19.0.1` / `198.18.*`) are excluded to prevent self-looping.
  /// 3. Physical Wi-Fi / Ethernet LAN interfaces come before cellular interfaces.
  static List<String> sortAndFilterLocalIps(
    Iterable<({String ifaceName, String ip})> entries,
  ) {
    final tailscaleIps = <String>[];
    final preferredLanIps = <String>[];
    final otherLanIps = <String>[];
    final cellularIps = <String>[];

    void addUnique(List<String> bucket, String ip) {
      if (!bucket.contains(ip)) bucket.add(ip);
    }

    for (final entry in entries) {
      final ip = entry.ip.trim();
      final iface = entry.ifaceName.trim();
      if (ip.isEmpty) continue;
      if (PeerDevice.isTailscaleIp(ip)) {
        addUnique(tailscaleIps, ip);
        continue;
      }
      if (isVirtualTunnelIp(ip) || isVirtualInterfaceName(iface)) {
        continue;
      }
      if (_isPreferredLanInterface(iface)) {
        addUnique(preferredLanIps, ip);
      } else if (_isCellularInterface(iface)) {
        addUnique(cellularIps, ip);
      } else {
        addUnique(otherLanIps, ip);
      }
    }

    return [
      ...tailscaleIps,
      ...preferredLanIps,
      ...otherLanIps,
      ...cellularIps,
    ];
  }

  /// Returns local IPv4 addresses sorted with Tailscale (100.64.0.0/10) first,
  /// excluding non-Tailscale VPN/TUN/container virtual interfaces.
  static Future<List<String>> detectLocalIps() async {
    final entries = <({String ifaceName, String ip})>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          entries.add((ifaceName: iface.name, ip: addr.address));
        }
      }
    } catch (_) {}
    return sortAndFilterLocalIps(entries);
  }

  /// Runs `tailscale status --json` on desktop platforms to discover peers.
  static Future<List<TailscalePeerCandidate>> discoverDesktopPeers() async {
    if (!(Platform.isLinux || Platform.isMacOS || Platform.isWindows)) {
      return const [];
    }
    try {
      final executable = Platform.isMacOS
          ? (await File('/Applications/Tailscale.app/Contents/MacOS/Tailscale')
                  .exists()
              ? '/Applications/Tailscale.app/Contents/MacOS/Tailscale'
              : 'tailscale')
          : 'tailscale';

      final result = await Process.run(
        executable,
        const ['status', '--json'],
        runInShell: Platform.isWindows,
      ).timeout(const Duration(seconds: 4));

      if (result.exitCode != 0) return const [];
      return parseTailscaleStatusJson(result.stdout.toString());
    } catch (_) {
      return const [];
    }
  }

  static List<TailscalePeerCandidate> parseTailscaleStatusJson(String raw) {
    final decoded = jsonDecode(raw);
    if (decoded is! Map<String, dynamic>) return const [];
    final peersMap = decoded['Peer'];
    if (peersMap is! Map<String, dynamic>) return const [];

    final out = <TailscalePeerCandidate>[];
    for (final entry in peersMap.values) {
      if (entry is! Map<String, dynamic>) continue;
      final ips = (entry['TailscaleIPs'] as List?)
              ?.whereType<String>()
              .where((ip) => ip.contains('.'))
              .toList() ??
          const <String>[];
      if (ips.isEmpty) continue;
      final ipv4 = ips.first;
      final hostName = (entry['HostName'] as String?)?.trim();
      final dnsName = (entry['DNSName'] as String?)?.split('.').first.trim();
      final displayName = (hostName != null && hostName.isNotEmpty)
          ? hostName
          : (dnsName != null && dnsName.isNotEmpty ? dnsName : ipv4);
      final id = (entry['ID'] as String?) ?? 'ts-$ipv4';
      out.add(
        TailscalePeerCandidate(
          id: 'ts-$id',
          hostName: displayName,
          ipv4: ipv4,
          platform: DevicePlatform.fromString(entry['OS'] as String?),
          online: entry['Online'] as bool? ?? false,
          relay: entry['Relay'] as String? ?? '',
        ),
      );
    }

    out.sort((a, b) {
      if (a.online != b.online) return a.online ? -1 : 1;
      return a.hostName.toLowerCase().compareTo(b.hostName.toLowerCase());
    });
    return out;
  }
}
