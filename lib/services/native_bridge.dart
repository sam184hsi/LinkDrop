import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import '../models/device.dart';
import '../models/transfer_record.dart';

class SafDirectorySelection {
  const SafDirectorySelection({
    required this.treeUri,
    required this.displayName,
  });

  final String treeUri;
  final String displayName;
}

/// Bridges Flutter with our native Android Kotlin implementation in MainActivity:
/// 1) Incoming Share Intents (ACTION_SEND / ACTION_SEND_MULTIPLE) from Gallery, WeChat, etc.
/// 2) Android Storage Access Framework (SAF) directory selection & streaming writes without root.
/// Gracefully degrades on non-Android platforms.
class NativeBridge {
  NativeBridge() {
    _channel.setMethodCallHandler(_handleNativeCall);
  }

  static const MethodChannel _channel = MethodChannel('dev.linkdrop/native');

  final StreamController<IncomingSharePayload> _shareController =
      StreamController<IncomingSharePayload>.broadcast();
  final StreamController<({String text, String sha256, int timestampMs})>
      _quickClipController = StreamController.broadcast();
  final StreamController<List<String>> _tempImagesRemovedController =
      StreamController<List<String>>.broadcast();
  final StreamController<({List<String> refs, String? mediaUri})>
      _tempImageKeptController = StreamController.broadcast();
  final StreamController<int> _imageMuteChangedController =
      StreamController<int>.broadcast();
  final StreamController<
      ({String offerId, bool accepted, String? fileName, bool handledNatively})>
      _fileOfferDecisionController = StreamController.broadcast();
  final StreamController<Map<String, dynamic>> _nativeOfferCompletedController =
      StreamController.broadcast();

  Stream<IncomingSharePayload> get onIncomingShare => _shareController.stream;
  Stream<({String text, String sha256, int timestampMs})>
      get onQuickClipboardPushed => _quickClipController.stream;
  Stream<List<String>> get onTempImagesRemoved =>
      _tempImagesRemovedController.stream;
  Stream<({List<String> refs, String? mediaUri})> get onTempImageKept =>
      _tempImageKeptController.stream;
  Stream<int> get onImageMuteChanged => _imageMuteChangedController.stream;
  Stream<
      ({String offerId, bool accepted, String? fileName, bool handledNatively})>
      get onFileOfferDecision => _fileOfferDecisionController.stream;
  Stream<Map<String, dynamic>> get onNativeOfferCompleted =>
      _nativeOfferCompletedController.stream;

  Future<dynamic> _handleNativeCall(MethodCall call) async {
    if (call.method == 'onShareReceived') {
      final payload = _parsePayload(call.arguments);
      if (payload != null && !payload.isEmpty) {
        _shareController.add(payload);
      }
    } else if (call.method == 'onQuickClipboardPushed') {
      final args = call.arguments;
      if (args is Map) {
        final text = args['text'] as String?;
        final sha = args['sha256'] as String?;
        final ts = (args['timestampMs'] as num?)?.toInt();
        if (text != null && text.isNotEmpty && sha != null && ts != null) {
          _quickClipController.add((text: text, sha256: sha, timestampMs: ts));
        }
      }
    } else if (call.method == 'onTempImagesRemoved') {
      final args = call.arguments;
      if (args is Map) {
        final raw = args['refs'];
        if (raw is List) {
          final refs = raw.whereType<String>().where((s) => s.isNotEmpty).toList();
          if (refs.isNotEmpty) {
            _tempImagesRemovedController.add(refs);
          }
        }
      }
    } else if (call.method == 'onTempImageKept') {
      final args = call.arguments;
      if (args is Map) {
        final raw = args['refs'];
        final mediaUri = args['mediaUri'] as String?;
        if (raw is List) {
          final refs = raw.whereType<String>().where((s) => s.isNotEmpty).toList();
          if (refs.isNotEmpty) {
            _tempImageKeptController.add((refs: refs, mediaUri: mediaUri));
          }
        }
      }
    } else if (call.method == 'onImageMuteChanged') {
      final args = call.arguments;
      if (args is Map) {
        final untilMs = (args['untilMs'] as num?)?.toInt() ?? 0;
        _imageMuteChangedController.add(untilMs);
      }
    } else if (call.method == 'onFileOfferDecision') {
      final args = call.arguments;
      if (args is Map) {
        final offerId = args['offerId'] as String?;
        final accepted = args['accepted'] == true;
        final fileName = args['fileName'] as String?;
        final handledNatively = args['handledNatively'] == true;
        if (offerId != null && offerId.isNotEmpty) {
          _fileOfferDecisionController.add(
            (
              offerId: offerId,
              accepted: accepted,
              fileName: fileName,
              handledNatively: handledNatively,
            ),
          );
        }
      }
      return true;
    } else if (call.method == 'onNativeOfferCompleted') {
      final args = call.arguments;
      if (args is Map) {
        final normalized = <String, dynamic>{};
        args.forEach((k, v) {
          if (k is String) normalized[k] = v;
        });
        if (normalized.isNotEmpty) {
          _nativeOfferCompletedController.add(normalized);
        }
      }
      return true;
    }
  }

  /// Syncs paired clipboard targets to Android SharedPreferences so the
  /// notification "推送剪贴板" action works instantaneously even if UI is closed.
  Future<void> syncQuickPushConfig({
    required String deviceId,
    required String deviceName,
    required List<PeerDevice> devices,
    HubConfig? hub,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      final hasHub = hub != null && hub.isConfigured;
      final targets = devices
          .where((d) => d.permissions.sendClipboard)
          .map(
            (d) => {
              'id': d.id,
              'name': d.name,
              'host': d.host,
              'port': d.port,
              'token': d.token,
              'preferHub': hasHub && !d.isDirectOnline && d.isHubReachable,
              if (hasHub) 'hubHost': hub.host.trim(),
              if (hasHub) 'hubPort': hub.port,
              if (hasHub) 'hubToken': hub.token.trim(),
            },
          )
          .toList();
      await _channel.invokeMethod<bool>('syncQuickPushConfig', {
        'deviceId': deviceId,
        'deviceName': deviceName,
        'targetsJson': jsonEncode(targets),
      });
    } catch (_) {}
  }

  /// Checks if the app was cold-started via an Android Share Intent.
  Future<IncomingSharePayload?> consumeInitialShare() async {
    if (!Platform.isAndroid) return null;
    try {
      final raw = await _channel.invokeMethod<dynamic>('getInitialShare');
      final payload = _parsePayload(raw);
      return (payload != null && !payload.isEmpty) ? payload : null;
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Launches Android ACTION_OPEN_DOCUMENT_TREE and persists URI permission.
  Future<SafDirectorySelection?> pickSafDirectory() async {
    if (!Platform.isAndroid) return null;
    try {
      final res =
          await _channel.invokeMapMethod<String, dynamic>('pickSafDirectory');
      if (res == null) return null;
      final uri = res['treeUri'] as String?;
      if (uri == null || uri.isEmpty) return null;
      return SafDirectorySelection(
        treeUri: uri,
        displayName: (res['displayName'] as String?) ?? uri,
      );
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Streams a staged temp file into the persisted Android SAF directory.
  Future<String?> saveFileToSaf({
    required String treeUri,
    required String fileName,
    required String mimeType,
    required String sourcePath,
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('saveFileToSaf', {
        'treeUri': treeUri,
        'fileName': fileName,
        'mimeType': mimeType,
        'sourcePath': sourcePath,
      });
    } on MissingPluginException {
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Launches Android native ACTION_OPEN_DOCUMENT multi-file picker and stages
  /// picked content:// URIs into local cache with original display names.
  Future<List<SharedIncomingFile>> pickFilesNative() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeMethod<List<dynamic>>('pickFilesNative');
      if (raw == null) return const [];
      final out = <SharedIncomingFile>[];
      for (final item in raw) {
        if (item is Map) {
          final path = item['path'] as String?;
          final name = item['name'] as String?;
          if (path != null && path.isNotEmpty) {
            out.add(
              SharedIncomingFile(
                path: path,
                name: (name != null && name.isNotEmpty) ? name : 'file',
                size: (item['size'] as num?)?.toInt() ?? 0,
                mimeType:
                    (item['mimeType'] as String?) ?? 'application/octet-stream',
              ),
            );
          }
        }
      }
      return out;
    } on MissingPluginException {
      return const [];
    } catch (_) {
      return const [];
    }
  }

  /// Returns real Android device model (instead of Dart's "localhost" hostname).
  Future<String?> getDeviceModel() async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('getDeviceModel');
    } catch (_) {
      return null;
    }
  }

  /// Starts Android Foreground Service so background socket :53320 stays alive.
  Future<bool> startKeepAlive({String? subtitle}) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('startKeepAlive', {
            'subtitle': subtitle,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  Future<void> stopKeepAlive() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('stopKeepAlive');
    } catch (_) {}
  }

  Future<void> notifyEvent({
    required String title,
    required String body,
    String? openUri,
    String? mimeType,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('notifyEvent', {
        'title': title,
        'body': body,
        if (openUri != null && openUri.isNotEmpty) 'openUri': openUri,
        if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
      });
    } catch (_) {}
  }

  /// Syncs temporary screenshot retention limit & delete-after-share preference to native Android.
  Future<({int pruned, int trackedCount})> syncImagePolicy({
    required int maxTempImages,
    required bool deleteAfterShare,
  }) async {
    if (!Platform.isAndroid) return (pruned: 0, trackedCount: 0);
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'syncImagePolicy',
        {
          'maxTempImages': maxTempImages,
          'deleteAfterShare': deleteAfterShare,
        },
      );
      return (
        pruned: (res?['pruned'] as num?)?.toInt() ?? 0,
        trackedCount: (res?['trackedCount'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return (pruned: 0, trackedCount: 0);
    }
  }

  /// Promotes a temporary screenshot to permanently kept (exempt from retention limit & delete-after-share).
  Future<({bool ok, String? mediaUri, int trackedCount})> keepTempImageNative({
    String? mediaUri,
    String? imagePath,
    String? fileName,
    String mimeType = 'image/png',
  }) async {
    if (!Platform.isAndroid) {
      return (ok: false, mediaUri: null, trackedCount: 0);
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'keepTempImageNative',
        {
          'mediaUri': mediaUri,
          'imagePath': imagePath,
          'fileName': fileName,
          'mimeType': mimeType,
        },
      );
      return (
        ok: res?['ok'] == true,
        mediaUri: res?['mediaUri'] as String?,
        trackedCount: (res?['trackedCount'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      return (ok: false, mediaUri: null, trackedCount: 0);
    }
  }

  /// Deletes a single temporary screenshot from Android MediaStore Gallery & local cache.
  Future<bool> deleteTempImageNative({
    String? mediaUri,
    String? imagePath,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('deleteTempImageNative', {
            'mediaUri': mediaUri,
            'imagePath': imagePath,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Deletes all LinkDrop-managed temporary screenshots from Android Gallery.
  Future<int> clearAllTempImagesNative() async {
    if (!Platform.isAndroid) return 0;
    try {
      return await _channel.invokeMethod<int>('clearAllTempImagesNative') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Returns how many LinkDrop temporary screenshots are currently tracked in Gallery.
  Future<int> getTempImageCountNative() async {
    if (!Platform.isAndroid) return 0;
    try {
      return await _channel.invokeMethod<int>('getTempImageCountNative') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Syncs screenshot mute timestamp to native SharedPreferences.
  Future<void> syncImageMuteNative(int untilMs) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<bool>('syncImageMuteNative', {
        'untilMs': untilMs,
      });
    } catch (_) {}
  }

  /// Reads native screenshot mute timestamp (in case set while Flutter was backgrounded).
  Future<int> getImageMuteUntilNative() async {
    if (!Platform.isAndroid) return 0;
    try {
      return await _channel.invokeMethod<int>('getImageMuteUntilNative') ?? 0;
    } catch (_) {
      return 0;
    }
  }

  /// Displays a full-width file confirmation pill in the notification bar with Accept/Decline buttons.
  /// Passing [downloadUrl] enables native Android background downloading directly from the
  /// notification action even if Flutter's UI/process was killed or background-frozen.
  Future<int> notifyFileOfferEvent({
    required String offerId,
    required String title,
    required String fileName,
    required String subtitle,
    String? downloadUrl,
    String? token,
    String? senderName,
    int? fileSize,
    String? mimeType,
    String? clipKind,
    String? safTreeUri,
  }) async {
    if (!Platform.isAndroid) return -1;
    try {
      return await _channel.invokeMethod<int>('notifyFileOfferEvent', {
            'offerId': offerId,
            'title': title,
            'fileName': fileName,
            'subtitle': subtitle,
            if (downloadUrl != null && downloadUrl.isNotEmpty)
              'downloadUrl': downloadUrl,
            if (token != null && token.isNotEmpty) 'token': token,
            if (senderName != null && senderName.isNotEmpty)
              'senderName': senderName,
            if (fileSize != null && fileSize > 0) 'fileSize': fileSize,
            if (mimeType != null && mimeType.isNotEmpty) 'mimeType': mimeType,
            if (clipKind != null && clipKind.isNotEmpty) 'clipKind': clipKind,
            if (safTreeUri != null && safTreeUri.isNotEmpty)
              'safTreeUri': safTreeUri,
          }) ??
          -1;
    } catch (_) {
      return -1;
    }
  }

  Future<void> cancelNotificationNative(int notifId) async {
    if (!Platform.isAndroid || notifId <= 0) return;
    try {
      await _channel.invokeMethod<bool>('cancelNotificationNative', {
        'notifId': notifId,
      });
    } catch (_) {}
  }

  /// Drains any notification Accept/Decline actions queued while Flutter's
  /// MethodChannel was detached or resuming in the background.
  Future<
      List<
          ({
            String offerId,
            bool accepted,
            String? fileName,
            bool handledNatively
          })>> consumePendingOfferDecisions() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<dynamic>(
        'consumePendingOfferDecisions',
      );
      if (raw == null || raw.isEmpty) return const [];
      final out = <({
        String offerId,
        bool accepted,
        String? fileName,
        bool handledNatively
      })>[];
      for (final item in raw) {
        if (item is Map) {
          final offerId = item['offerId'] as String?;
          final accepted = item['accepted'] == true;
          final fileName = item['fileName'] as String?;
          final handledNatively = item['handledNatively'] == true;
          if (offerId != null && offerId.isNotEmpty) {
            out.add((
              offerId: offerId,
              accepted: accepted,
              fileName: fileName,
              handledNatively: handledNatively,
            ));
          }
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Drains native background file-offer download results persisted while Flutter UI was detached.
  Future<List<Map<String, dynamic>>> consumeNativeOfferResults() async {
    if (!Platform.isAndroid) return const [];
    try {
      final raw = await _channel.invokeListMethod<dynamic>(
        'consumeNativeOfferResults',
      );
      if (raw == null || raw.isEmpty) return const [];
      final out = <Map<String, dynamic>>[];
      for (final item in raw) {
        if (item is Map) {
          final map = <String, dynamic>{};
          item.forEach((k, v) {
            if (k is String) map[k] = v;
          });
          if (map.isNotEmpty) out.add(map);
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// Shows a custom pill-style floating notification on Android with right-aligned
  /// Share Arrow and Delete icon buttons.
  Future<void> notifyImageEvent({
    required String title,
    required String body,
    required String imagePath,
    String? shareUri,
    String? fileName,
    String mimeType = 'image/png',
    bool deleteAfterShare = true,
  }) async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('notifyImageEvent', {
        'title': title,
        'body': body,
        'imagePath': imagePath,
        'shareUri': shareUri,
        'fileName': fileName,
        'mimeType': mimeType,
        'deleteAfterShare': deleteAfterShare,
      });
    } catch (_) {}
  }

  Future<bool> setClipboardNative(String text) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('setClipboardNative', {
            'text': text,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Inserts a received screenshot/image directly into Android MediaStore
  /// (`Pictures/LinkDrop`) so it appears instantly in Gallery & WeChat's
  /// "你可能要发送的图片" bubble, and optionally writes the public MediaStore URI
  /// into Android's system ClipboardManager.
  Future<({bool ok, String? mediaUri, bool savedToGallery})>
      saveImageToGalleryAndClipboardNative({
    required String sourcePath,
    required String fileName,
    String mimeType = 'image/png',
    bool writeClipboard = true,
    bool trackAsTemp = true,
  }) async {
    if (!Platform.isAndroid) {
      return (ok: false, mediaUri: null, savedToGallery: false);
    }
    try {
      final res = await _channel.invokeMapMethod<String, dynamic>(
        'saveImageToGalleryAndClipboardNative',
        {
          'sourcePath': sourcePath,
          'fileName': fileName,
          'mimeType': mimeType,
          'writeClipboard': writeClipboard,
          'trackAsTemp': trackAsTemp,
        },
      );
      if (res == null) {
        return (ok: false, mediaUri: null, savedToGallery: false);
      }
      return (
        ok: res['ok'] == true,
        mediaUri: res['mediaUri'] as String?,
        savedToGallery: res['savedToGallery'] == true,
      );
    } catch (_) {
      return (ok: false, mediaUri: null, savedToGallery: false);
    }
  }

  /// Copies a received image file (or existing MediaStore content:// URI) into Android's
  /// system clipboard so apps/keyboards that support rich image paste can paste it directly.
  Future<bool> setClipboardImageNative(
    String sourcePath, {
    String? existingUri,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('setClipboardImageNative', {
            'sourcePath': sourcePath,
            'existingUri': existingUri,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Opens Android's native Share Sheet (`ACTION_SEND`) for a received image or file.
  /// When [deleteAfterShare] is true for images, automatically deletes the temporary
  /// Gallery entry once the user picks a target app.
  Future<bool> shareFileNative({
    String? sourcePath,
    String? existingUri,
    String mimeType = '*/*',
    bool deleteAfterShare = false,
  }) async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('shareFileNative', {
            'sourcePath': sourcePath,
            'existingUri': existingUri,
            'mimeType': mimeType,
            'deleteAfterShare': deleteAfterShare,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Saves a received file into Android's public `Download/LinkDrop` directory via
  /// MediaStore.Downloads (Android 10+, zero storage permission required).
  Future<String?> saveFileToDownloadsNative({
    required String sourcePath,
    required String fileName,
    String mimeType = 'application/octet-stream',
  }) async {
    if (!Platform.isAndroid) return null;
    try {
      return await _channel.invokeMethod<String>('saveFileToDownloadsNative', {
        'sourcePath': sourcePath,
        'fileName': fileName,
        'mimeType': mimeType,
      });
    } catch (_) {
      return null;
    }
  }

  /// Opens a saved file (either `content://` URI or local path) using Android's
  /// native `ACTION_VIEW` handler.
  Future<bool> openFileNative({
    required String pathOrUri,
    String mimeType = '',
  }) async {
    if (!Platform.isAndroid || pathOrUri.isEmpty) return false;
    try {
      return await _channel.invokeMethod<bool>('openFileNative', {
            'pathOrUri': pathOrUri,
            'mimeType': mimeType,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Deletes a received file (`content://` MediaStore/SAF URI or local path) on Android.
  Future<bool> deleteSavedFileNative({
    required String pathOrUri,
    String? previewPath,
  }) async {
    if (!Platform.isAndroid ||
        (pathOrUri.isEmpty && (previewPath == null || previewPath.isEmpty))) {
      return false;
    }
    try {
      return await _channel.invokeMethod<bool>('deleteSavedFileNative', {
            'pathOrUri': pathOrUri,
            if (previewPath != null && previewPath.isNotEmpty)
              'previewPath': previewPath,
          }) ??
          false;
    } catch (_) {
      return false;
    }
  }

  /// Returns true on Android 13+ when the current clipboard item is marked sensitive
  /// (e.g. copied from a password manager or password field via EXTRA_IS_SENSITIVE).
  Future<bool> isClipboardSensitive() async {
    if (!Platform.isAndroid) return false;
    try {
      return await _channel.invokeMethod<bool>('isClipboardSensitive') ?? false;
    } catch (_) {
      return false;
    }
  }

  /// Returns user to the previous app (e.g., WeChat / Gallery) after Quick Share.
  Future<void> closeToPreviousApp() async {
    if (!Platform.isAndroid) return;
    try {
      await _channel.invokeMethod<void>('closeToPreviousApp');
    } catch (_) {}
  }

  IncomingSharePayload? _parsePayload(dynamic raw) {
    if (raw is! Map) return null;
    final text = raw['text'] as String?;
    final rawFiles = raw['files'] as List?;
    final files = <SharedIncomingFile>[];
    if (rawFiles != null) {
      for (final item in rawFiles) {
        if (item is Map) {
          final path = item['path'] as String?;
          final name = item['name'] as String?;
          if (path != null && path.isNotEmpty) {
            files.add(
              SharedIncomingFile(
                path: path,
                name: (name != null && name.isNotEmpty) ? name : 'shared_file',
                size: (item['size'] as num?)?.toInt() ?? 0,
                mimeType:
                    (item['mimeType'] as String?) ?? 'application/octet-stream',
              ),
            );
          }
        }
      }
    }
    return IncomingSharePayload(files: files, sharedText: text);
  }

  void dispose() {
    _shareController.close();
    _quickClipController.close();
    _tempImagesRemovedController.close();
    _tempImageKeptController.close();
    _imageMuteChangedController.close();
    _fileOfferDecisionController.close();
    _nativeOfferCompletedController.close();
  }
}
