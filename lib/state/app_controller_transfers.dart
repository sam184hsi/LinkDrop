part of 'app_controller.dart';

/// Outgoing/incoming file transfers, offer confirmation queue, speed tracking,
/// Android SAF/MediaStore persistence, temporary screenshot policy, and file actions.
mixin _AppControllerTransfersMixin on _AppControllerBase {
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

  Future<void> _drainPendingOfferDecisions() async {
    if (!Platform.isAndroid) return;
    final pending = await _nativeBridge.consumePendingOfferDecisions();
    for (final ev in pending) {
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
    }
    final nativeDone = await _nativeBridge.consumeNativeOfferResults();
    for (final item in nativeDone) {
      _recordNativeOfferResult(item);
    }
  }

  void _restorePendingOfferForRetry(IncomingFileOffer offer) {
    final exists = _pendingFileOffers.any((o) => o.offerId == offer.offerId);
    if (!exists) {
      _pendingFileOffers.insert(0, offer);
      if (_pendingFileOffers.length > 20) {
        _pendingFileOffers.removeRange(20, _pendingFileOffers.length);
      }
    }
  }

  void _dismissOfferLocally(
    String offerId, {
    String? fileName,
    bool parkForRetry = false,
  }) {
    final idx = _findPendingOfferIndex(offerId, fileName: fileName);
    if (idx < 0) return;
    final offer = _pendingFileOffers.removeAt(idx);
    if (parkForRetry) {
      _inFlightNativeOffers.remove(offer.offerId);
      _inFlightNativeOffers[offer.offerId] = offer;
      while (_inFlightNativeOffers.length > 32) {
        _inFlightNativeOffers.remove(_inFlightNativeOffers.keys.first);
      }
    } else {
      _inFlightNativeOffers.remove(offer.offerId);
      _inFlightNativeOffers.remove(offerId);
    }
    final notifId =
        _offerNotifIds.remove(offer.offerId) ?? _offerNotifIds.remove(offerId);
    if (notifId != null) {
      unawaited(_nativeBridge.cancelNotificationNative(notifId));
    }
    notifyListeners();
  }

  void _recordNativeOfferResult(Map<String, dynamic> data) {
    final offerId = (data['offerId'] as String?)?.trim() ?? '';
    final fileName = (data['fileName'] as String?)?.trim() ?? '文件';
    final senderName = (data['senderName'] as String?)?.trim() ?? '对方';
    final ok = data['ok'] == true;
    final retryable = data['retryable'] == true;
    final savedPath = (data['savedPath'] as String?)?.trim();
    final error = (data['error'] as String?)?.trim();
    final bytesReceived = (data['bytesReceived'] as num?)?.toInt() ?? 0;
    final totalBytes = (data['totalBytes'] as num?)?.toInt() ?? bytesReceived;
    final timestampMs = (data['timestampMs'] as num?)?.toInt() ??
        DateTime.now().millisecondsSinceEpoch;

    if (offerId.isNotEmpty) {
      final resolvedId = _resolveOfferIdAlias(offerId);
      if (!ok && retryable) {
        final parked = _inFlightNativeOffers.remove(resolvedId) ??
            _inFlightNativeOffers.remove(offerId);
        if (parked != null) {
          _restorePendingOfferForRetry(parked);
        }
      } else {
        _inFlightNativeOffers.remove(resolvedId);
        _inFlightNativeOffers.remove(offerId);
        _dismissOfferLocally(offerId, fileName: fileName);
        _recordBoundedSet(_handledOfferIds, offerId);
      }
    }
    final transferId = offerId.isNotEmpty
        ? 'rx-native-$offerId-$timestampMs'
        : 'rx-native-$timestampMs-${fileName.hashCode.abs()}';
    _upsertTransfer(
      TransferRecord(
        id: transferId,
        fileName: fileName,
        peerName: senderName,
        direction: TransferDirection.receiving,
        totalBytes: totalBytes > 0 ? totalBytes : bytesReceived,
        transferredBytes: bytesReceived,
        status: ok ? TransferStatus.completed : TransferStatus.failed,
        savedPath: ok ? savedPath : null,
        errorMessage: ok ? null : (error ?? '后台接收失败'),
        createdAtMs: timestampMs,
      ),
    );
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

  @override
  Future<void> _syncNativeImagePolicy() async {
    if (!Platform.isAndroid || _settings == null) return;
    final res = await _nativeBridge.syncImagePolicy(
      maxTempImages: settings.maxTempImages,
      deleteAfterShare: settings.deleteImageAfterShare,
    );
    _trackedTempImageCount = res.trackedCount;
    notifyListeners();
  }

  @override
  Future<void> _refreshTempImageCount() async {
    if (!Platform.isAndroid) return;
    _trackedTempImageCount = await _nativeBridge.getTempImageCountNative();
    notifyListeners();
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
    if (!AppController.isOpenableSavedPath(pathOrUri)) return false;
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
    if (!AppController.isOpenableSavedPath(path)) return false;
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
    if (!Platform.isAndroid || !AppController.isOpenableSavedPath(pathOrUri)) return false;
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

  @override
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
        AppController.isOpenableSavedPath(record.savedPath);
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
      String? downloadUrl;
      if (_isAllowedOfferDownloadEndpoint(offer.senderHost, offer.senderPort)) {
        downloadUrl = Uri(
          scheme: 'http',
          host: offer.senderHost.trim(),
          port: offer.senderPort,
          path: '/api/v1/files/offer/${Uri.encodeComponent(offer.offerId)}',
        ).toString();
      }
      final notifId = await _nativeBridge.notifyFileOfferEvent(
        offerId: offer.offerId,
        title: '$prefix · ${offer.formattedSize}',
        fileName: offer.fileName,
        subtitle: offer.fileName,
        downloadUrl: downloadUrl,
        token: offer.senderToken,
        senderName: offer.senderName,
        fileSize: offer.fileSize,
        mimeType: offer.mimeType,
        clipKind: offer.clipKind,
        safTreeUri: _settings?.safTreeUri,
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
      final errText = dl.error ?? '下载失败';
      final permanentFailure = errText.startsWith('HTTP 404') ||
          errText.startsWith('HTTP 401') ||
          errText.startsWith('HTTP 403') ||
          errText.contains('已拒绝非法重定向') ||
          errText.contains('超过最大接收限制');
      if (!permanentFailure && offer.clipKind != 'clipboard_image') {
        _restorePendingOfferForRetry(offer);
      }
      _updateTransfer(
        transferId,
        status: TransferStatus.failed,
        errorMessage: errText,
      );
      if (Platform.isAndroid) {
        unawaited(
          _nativeBridge.notifyEvent(
            title: '接收文件失败',
            body: '${offer.fileName}：$errText',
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
    final resolvedId = _resolveOfferIdAlias(offerId);
    _inFlightNativeOffers.remove(resolvedId);
    _inFlightNativeOffers.remove(offerId);
    final idx = _findPendingOfferIndex(offerId, fileName: fileName);
    if (idx < 0) return;
    final offer = _pendingFileOffers.removeAt(idx);
    _inFlightNativeOffers.remove(offer.offerId);
    final notifId =
        _offerNotifIds.remove(offer.offerId) ?? _offerNotifIds.remove(offerId);
    if (notifId != null) {
      unawaited(_nativeBridge.cancelNotificationNative(notifId));
    }
    notifyListeners();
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
}
