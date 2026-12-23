enum TransferDirection { sending, receiving }

enum TransferStatus {
  pending,
  transferring,
  completed,
  failed,
  cancelled,
  deleted,
}

class SharedIncomingFile {
  const SharedIncomingFile({
    required this.path,
    required this.name,
    required this.size,
    this.mimeType = 'application/octet-stream',
  });

  final String path;
  final String name;
  final int size;
  final String mimeType;
}

class IncomingSharePayload {
  const IncomingSharePayload({
    this.files = const [],
    this.sharedText,
  });

  final List<SharedIncomingFile> files;
  final String? sharedText;

  bool get isEmpty => files.isEmpty && (sharedText == null || sharedText!.isEmpty);
  bool get hasFiles => files.isNotEmpty;
  bool get hasText => sharedText != null && sharedText!.isNotEmpty;

  int get totalBytes => files.fold(0, (sum, f) => sum + f.size);
}

class TransferSpeedTracker {
  TransferSpeedTracker({int? startedAtMs})
      : startedAtMs = startedAtMs ?? DateTime.now().millisecondsSinceEpoch {
    _lastSampleMs = this.startedAtMs;
  }

  final int startedAtMs;
  late int _lastSampleMs;
  int _lastSampleBytes = 0;
  double _smoothedBps = 0;

  double get currentBps => _smoothedBps;

  double recordProgress(int transferredBytes, {int? nowMs}) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    if (transferredBytes <= 0) return _smoothedBps;
    final dtMs = now - _lastSampleMs;
    final dBytes = transferredBytes - _lastSampleBytes;
    if (dtMs >= 150 && dBytes >= 0) {
      final instantBps = dBytes * 1000.0 / dtMs;
      _smoothedBps =
          _smoothedBps <= 0 ? instantBps : (_smoothedBps * 0.65 + instantBps * 0.35);
      _lastSampleMs = now;
      _lastSampleBytes = transferredBytes;
    } else if (_smoothedBps <= 0) {
      final elapsedMs = now - startedAtMs;
      if (elapsedMs >= 20) {
        _smoothedBps = transferredBytes * 1000.0 / elapsedMs;
      }
    }
    return _smoothedBps;
  }

  ({double averageBps, int durationMs}) finish(
    int totalTransferredBytes, {
    int? nowMs,
  }) {
    final now = nowMs ?? DateTime.now().millisecondsSinceEpoch;
    final elapsedMs = (now - startedAtMs).clamp(1, 24 * 3600 * 1000);
    if (totalTransferredBytes <= 0) {
      return (averageBps: 0.0, durationMs: elapsedMs);
    }
    final avg = totalTransferredBytes * 1000.0 / elapsedMs;
    _smoothedBps = avg;
    return (averageBps: avg, durationMs: elapsedMs);
  }
}

class TransferRecord {
  const TransferRecord({
    required this.id,
    required this.fileName,
    required this.peerName,
    required this.direction,
    required this.totalBytes,
    this.transferredBytes = 0,
    this.bytesPerSecond = 0.0,
    this.durationMs,
    this.status = TransferStatus.pending,
    this.savedPath,
    this.errorMessage,
    required this.createdAtMs,
  });

  final String id;
  final String fileName;
  final String peerName;
  final TransferDirection direction;
  final int totalBytes;
  final int transferredBytes;
  final double bytesPerSecond;
  final int? durationMs;
  final TransferStatus status;
  final String? savedPath;
  final String? errorMessage;
  final int createdAtMs;

  double get progress {
    if (status == TransferStatus.completed || status == TransferStatus.deleted) {
      return 1.0;
    }
    if (totalBytes <= 0) return 0.0;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  String get formattedSpeed => formatSpeed(bytesPerSecond);

  String get formattedEta =>
      formatEta(totalBytes - transferredBytes, bytesPerSecond);

  bool get isImageFile {
    final lower = fileName.toLowerCase();
    return lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.heic') ||
        lower.endsWith('.heif') ||
        lower.endsWith('.gif') ||
        lower.endsWith('.bmp') ||
        lower.endsWith('.dng') ||
        lower.endsWith('.avif');
  }

  TransferRecord copyWith({
    int? transferredBytes,
    double? bytesPerSecond,
    int? durationMs,
    TransferStatus? status,
    String? savedPath,
    String? errorMessage,
  }) {
    return TransferRecord(
      id: id,
      fileName: fileName,
      peerName: peerName,
      direction: direction,
      totalBytes: totalBytes,
      transferredBytes: transferredBytes ?? this.transferredBytes,
      bytesPerSecond: bytesPerSecond ?? this.bytesPerSecond,
      durationMs: durationMs ?? this.durationMs,
      status: status ?? this.status,
      savedPath: savedPath ?? this.savedPath,
      errorMessage: errorMessage ?? this.errorMessage,
      createdAtMs: createdAtMs,
    );
  }

  static String formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  static String formatSpeed(double bytesPerSecond) {
    if (!bytesPerSecond.isFinite || bytesPerSecond <= 0) return '';
    if (bytesPerSecond < 1024) return '${bytesPerSecond.round()} B/s';
    if (bytesPerSecond < 1024 * 1024) {
      return '${(bytesPerSecond / 1024).toStringAsFixed(1)} KB/s';
    }
    if (bytesPerSecond < 1024 * 1024 * 1024) {
      return '${(bytesPerSecond / (1024 * 1024)).toStringAsFixed(1)} MB/s';
    }
    return '${(bytesPerSecond / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB/s';
  }

  static String formatEta(int remainingBytes, double bytesPerSecond) {
    if (remainingBytes <= 0 ||
        !bytesPerSecond.isFinite ||
        bytesPerSecond <= 0) {
      return '';
    }
    final secs = (remainingBytes / bytesPerSecond).ceil();
    if (secs <= 1) return '< 1s';
    if (secs < 60) return '${secs}s';
    final mins = secs ~/ 60;
    final remSecs = secs % 60;
    if (mins < 60) return '${mins}m ${remSecs}s';
    final hours = mins ~/ 60;
    final remMins = mins % 60;
    return '${hours}h ${remMins}m';
  }
}

/// Lightweight metadata-only file offer sent before streaming file bytes,
/// allowing the receiving device (e.g. Android) to ask the user in the
/// notification bar before downloading anything.
class IncomingFileOffer {
  const IncomingFileOffer({
    required this.offerId,
    required this.senderId,
    required this.senderName,
    required this.senderHost,
    required this.senderPort,
    required this.senderToken,
    required this.fileName,
    required this.fileSize,
    this.mimeType = 'application/octet-stream',
    this.clipKind = 'clipboard_file',
    required this.timestampMs,
  });

  final String offerId;
  final String senderId;
  final String senderName;
  final String senderHost;
  final int senderPort;
  final String senderToken;
  final String fileName;
  final int fileSize;
  final String mimeType;
  final String clipKind;
  final int timestampMs;

  String get formattedSize => TransferRecord.formatBytes(fileSize);

  Map<String, dynamic> toJson() => {
        'offerId': offerId,
        'senderId': senderId,
        'senderName': senderName,
        'senderHost': senderHost,
        'senderPort': senderPort,
        'senderToken': senderToken,
        'fileName': fileName,
        'fileSize': fileSize,
        'mimeType': mimeType,
        'clipKind': clipKind,
        'timestampMs': timestampMs,
      };

  factory IncomingFileOffer.fromJson(Map<String, dynamic> json) {
    return IncomingFileOffer(
      offerId: (json['offerId'] as String?)?.trim() ?? '',
      senderId: (json['senderId'] as String?)?.trim() ?? '',
      senderName: (json['senderName'] as String?)?.trim() ?? 'Peer',
      senderHost: (json['senderHost'] as String?)?.trim() ?? '',
      senderPort: (json['senderPort'] as num?)?.toInt() ?? 53320,
      senderToken: (json['senderToken'] as String?)?.trim() ?? '',
      fileName: (json['fileName'] as String?)?.trim() ?? 'file.bin',
      fileSize: (json['fileSize'] as num?)?.toInt() ?? 0,
      mimeType: (json['mimeType'] as String?)?.trim() ??
          'application/octet-stream',
      clipKind:
          (json['clipKind'] as String?)?.trim().toLowerCase() ?? 'clipboard_file',
      timestampMs: (json['timestampMs'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch,
    );
  }
}
