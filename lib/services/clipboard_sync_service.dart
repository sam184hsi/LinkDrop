import 'dart:async';

import 'package:flutter/services.dart';

import '../models/clipboard_item.dart';

/// Polls system clipboard changes cleanly across desktop & mobile while in foreground,
/// with SHA-256 loop prevention so incoming clipboard updates are never echoed back.
class ClipboardSyncService {
  ClipboardSyncService({
    required this.onLocalClipboardChanged,
    this.isClipboardSensitive,
    this.pollInterval = const Duration(milliseconds: 1200),
    this.maxTextLength = 256 * 1024,
  });

  final Future<void> Function(String text, String sha256Hex)
      onLocalClipboardChanged;
  final Future<bool> Function()? isClipboardSensitive;
  final Duration pollInterval;
  final int maxTextLength;

  Timer? _timer;
  String? _lastSeenHash;
  final Set<String> _recentAppliedHashes = {};
  bool _running = false;
  bool _backgroundPaused = false;
  bool _writing = false;
  int _epoch = 0;

  bool get isRunning => _running;

  void start() {
    if (_running) return;
    _running = true;
    _seedInitial();
    if (!_backgroundPaused) {
      _timer = Timer.periodic(pollInterval, (_) => _pollOnce());
    }
  }

  void stop() {
    _running = false;
    _timer?.cancel();
    _timer = null;
  }

  /// Pauses/resumes periodic polling when Android/iOS moves between background and
  /// foreground (keeping `_lastSeenHash` intact so returning to foreground pushes
  /// newly copied clipboard content immediately without spamming OS background denials).
  void setBackgroundPaused(bool paused) {
    _backgroundPaused = paused;
    if (paused) {
      _timer?.cancel();
      _timer = null;
    } else if (_running && _timer == null) {
      _timer = Timer.periodic(pollInterval, (_) => _pollOnce());
    }
  }

  /// Triggers an immediate poll (useful when Android app returns to foreground).
  Future<void> pollNow() => _pollOnce();

  Future<void> _seedInitial() async {
    final epoch = _epoch;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (_writing || epoch != _epoch) return;
      final text = data?.text;
      if (text != null && text.isNotEmpty) {
        _lastSeenHash = ClipboardEntry.computeHash(text);
      }
    } catch (_) {}
  }

  Future<void> _pollOnce() async {
    if (!_running || _writing) return;
    final epoch = _epoch;
    try {
      if (isClipboardSensitive != null && await isClipboardSensitive!()) {
        return;
      }
      if (!_running || _writing || epoch != _epoch) return;
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!_running || _writing || epoch != _epoch) return;
      final text = data?.text;
      if (text == null || text.isEmpty) return;
      if (text.length > maxTextLength) return;

      final hash = ClipboardEntry.computeHash(text);
      if (hash == _lastSeenHash) return;
      _lastSeenHash = hash;

      // Never sync device-local Android content:// URIs (e.g. MediaStore URI coerced
      // to text by Clipboard.getData when a media clip is placed on Android clipboard).
      if (text.trimLeft().startsWith('content://')) {
        return;
      }

      if (_recentAppliedHashes.remove(hash)) {
        // This change came from a remote LinkDrop device or an in-app copy; never echo it back.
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

    _writing = true;
    _epoch++;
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
    } finally {
      _epoch++;
      _writing = false;
    }
  }

  /// Writes text to the local system clipboard intentionally (e.g., tapping "Copy"
  /// on an existing history card) WITHOUT triggering an outgoing broadcast loop.
  Future<void> copyLocallyWithoutBroadcast(String text) async {
    if (text.isEmpty) return;
    _writing = true;
    _epoch++;
    final hash = ClipboardEntry.computeHash(text);
    _lastSeenHash = hash;
    _recentAppliedHashes.add(hash);
    if (_recentAppliedHashes.length > 32) {
      _recentAppliedHashes.remove(_recentAppliedHashes.first);
    }
    try {
      await Clipboard.setData(ClipboardData(text: text));
    } catch (_) {
    } finally {
      _epoch++;
      _writing = false;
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
