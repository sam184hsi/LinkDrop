import 'dart:async';

import 'package:flutter/services.dart';

import '../models/clipboard_item.dart';

/// Polls system clipboard changes cleanly across desktop & mobile while in foreground,
/// with SHA-256 loop prevention so incoming clipboard updates are never echoed back.
class ClipboardSyncService {
  ClipboardSyncService({
    required this.onLocalClipboardChanged,
    this.pollInterval = const Duration(milliseconds: 1200),
    this.maxTextLength = 256 * 1024,
  });

  final Future<void> Function(String text, String sha256Hex)
      onLocalClipboardChanged;
  final Duration pollInterval;
  final int maxTextLength;

  Timer? _timer;
  String? _lastSeenHash;
  final Set<String> _recentAppliedHashes = {};
  bool _running = false;

  bool get isRunning => _running;

  void start() {
    if (_running) return;
    _running = true;
    _seedInitial();
    _timer = Timer.periodic(pollInterval, (_) => _pollOnce());
  }

  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
  }

  /// Triggers an immediate poll (useful when Android app returns to foreground).
  Future<void> pollNow() => _pollOnce();

  Future<void> _seedInitial() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text != null && text.isNotEmpty) {
        _lastSeenHash = ClipboardEntry.computeHash(text);
      }
    } catch (_) {}
  }

  Future<void> _pollOnce() async {
    if (!_running) return;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      final text = data?.text;
      if (text == null || text.isEmpty) return;
      if (text.length > maxTextLength) return;

      final hash = ClipboardEntry.computeHash(text);
      if (hash == _lastSeenHash) return;
      _lastSeenHash = hash;

      if (_recentAppliedHashes.remove(hash)) {
        // This change came from a remote LinkDrop device; never echo it back.
        return;
      }

      await onLocalClipboardChanged(text, hash);
    } catch (_) {
      // On Android/iOS background or restricted states, reading clipboard may throw.
    }
  }

  /// Writes incoming remote clipboard text to local system clipboard without triggering echo.
  Future<bool> applyRemoteClipboard(
    ClipboardEntry entry, {
    Future<bool> Function(String text)? nativeSetter,
  }) async {
    if (entry.text.isEmpty || entry.text.length > maxTextLength) return false;
    if (_lastSeenHash == entry.sha256Hex) return false;

    _lastSeenHash = entry.sha256Hex;
    _recentAppliedHashes.add(entry.sha256Hex);
    if (_recentAppliedHashes.length > 32) {
      _recentAppliedHashes.remove(_recentAppliedHashes.first);
    }
    try {
      if (nativeSetter != null) {
        final ok = await nativeSetter(entry.text);
        if (ok) return true;
      }
      await Clipboard.setData(ClipboardData(text: entry.text));
      return true;
    } catch (_) {
      return false;
    }
  }

  Future<String?> readCurrentText() async {
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      return data?.text;
    } catch (_) {
      return null;
    }
  }

  void dispose() {
    stop();
  }
}
