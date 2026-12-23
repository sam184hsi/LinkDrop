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
  /// Returns local IPv4 addresses sorted with Tailscale (100.64.0.0/10) first.
  static Future<List<String>> detectLocalIps() async {
    final tailscaleIps = <String>[];
    final lanIps = <String>[];
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          final ip = addr.address;
          if (PeerDevice.isTailscaleIp(ip)) {
            if (!tailscaleIps.contains(ip)) tailscaleIps.add(ip);
          } else if (!ip.startsWith('169.254.') && !ip.startsWith('198.18.')) {
            if (!lanIps.contains(ip)) lanIps.add(ip);
          }
        }
      }
    } catch (_) {}
    return [...tailscaleIps, ...lanIps];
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
