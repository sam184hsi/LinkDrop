import 'dart:convert';
import 'dart:math';

/// Cryptographic & HTTP hardening utilities shared by LinkDropServer and the local Web Console.
class LinkDropSecurity {
  static const _tokenAlphabet =
      'ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz23456789';

  /// Generates a cryptographically strong random token using [Random.secure].
  static String generateSecureToken({int length = 24}) {
    final rng = Random.secure();
    return List.generate(
      length,
      (_) => _tokenAlphabet[rng.nextInt(_tokenAlphabet.length)],
    ).join();
  }

  /// Constant-time UTF-8 string comparison to avoid token timing leaks.
  static bool constantTimeEquals(String a, String b) {
    final bytesA = utf8.encode(a);
    final bytesB = utf8.encode(b);
    final maxLen = bytesA.length > bytesB.length ? bytesA.length : bytesB.length;
    var diff = bytesA.length ^ bytesB.length;
    for (var i = 0; i < maxLen; i++) {
      final ca = i < bytesA.length ? bytesA[i] : 0;
      final cb = i < bytesB.length ? bytesB[i] : 0;
      diff |= ca ^ cb;
    }
    return diff == 0;
  }

  /// Strips IPv4-mapped IPv6 prefix (`::ffff:1.2.3.4` -> `1.2.3.4`).
  static String normalizeRemoteHost(String raw) {
    final trimmed = raw.trim();
    if (trimmed.startsWith('::ffff:')) {
      return trimmed.substring('::ffff:'.length);
    }
    return trimmed;
  }

  static bool isLoopbackAddress(String raw) {
    final host = normalizeRemoteHost(raw);
    return host == '127.0.0.1' || host == '::1';
  }

  /// Strict guard for the local-only Web Console defending against:
  /// - remote network access (must come from loopback IP)
  /// - DNS rebinding (Host header must match loopback host + bound port)
  /// - cross-origin / cross-site browser CSRF (Origin, Sec-Fetch-Site, and per-session X-Console-Token)
  static bool isSafeConsoleRequest({
    required String remoteAddress,
    required int port,
    String? hostHeader,
    String? originHeader,
    String? secFetchSite,
    String? providedConsoleToken,
    required String expectedConsoleToken,
    bool requireConsoleToken = true,
  }) {
    if (!isLoopbackAddress(remoteAddress)) return false;

    final host = (hostHeader ?? '').trim().toLowerCase();
    final allowedHosts = <String>{
      '127.0.0.1:$port',
      'localhost:$port',
      '[::1]:$port',
      if (port == 80) ...{'127.0.0.1', 'localhost', '[::1]'},
    };
    if (!allowedHosts.contains(host)) return false;

    final origin = (originHeader ?? '').trim().toLowerCase();
    if (origin.isNotEmpty) {
      final allowedOrigins = <String>{
        'http://127.0.0.1:$port',
        'http://localhost:$port',
        'http://[::1]:$port',
        if (port == 80) ...{'http://127.0.0.1', 'http://localhost', 'http://[::1]'},
      };
      if (!allowedOrigins.contains(origin)) return false;
    }

    final fetchSite = (secFetchSite ?? '').trim().toLowerCase();
    if (fetchSite.isNotEmpty &&
        fetchSite != 'same-origin' &&
        fetchSite != 'none') {
      return false;
    }

    if (requireConsoleToken) {
      if (providedConsoleToken == null ||
          providedConsoleToken.isEmpty ||
          expectedConsoleToken.isEmpty) {
        return false;
      }
      if (!constantTimeEquals(providedConsoleToken, expectedConsoleToken)) {
        return false;
      }
    }

    return true;
  }
}
