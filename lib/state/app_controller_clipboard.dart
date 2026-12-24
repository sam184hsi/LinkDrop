part of 'app_controller.dart';

/// Desktop rich clipboard polling (text, screenshots, copied files), mobile
/// clipboard sync, anti-loop origin tracking, and clipboard history actions.
mixin _AppControllerClipboardMixin on _AppControllerBase {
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

  Future<void> _handleReverseWsClipboard(
    PeerDevice peer,
    ClipboardEntry entry,
  ) async {
    if (entry.originDeviceId == settings.deviceId) return;
    final perms = _resolveReverseWsPermissions(peer, entry.originDeviceId);
    if (!settings.globalAcceptClipboard || !perms.receiveClipboard) return;
    await _handleIncomingClipboard(entry);
  }

  @override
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
        AppController.isOpenableSavedPath(item.savedPath)) {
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

  @override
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

  @override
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
        if (len > AppController.maxAutoClipFileBytes) {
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

  @override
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

  @override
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

  @override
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
}
