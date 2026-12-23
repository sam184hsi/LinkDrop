enum TransferDirection { sending, receiving }

enum TransferStatus { pending, transferring, completed, failed, cancelled }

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

class TransferRecord {
  const TransferRecord({
    required this.id,
    required this.fileName,
    required this.peerName,
    required this.direction,
    required this.totalBytes,
    this.transferredBytes = 0,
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
  final TransferStatus status;
  final String? savedPath;
  final String? errorMessage;
  final int createdAtMs;

  double get progress {
    if (status == TransferStatus.completed) return 1.0;
    if (totalBytes <= 0) return 0.0;
    return (transferredBytes / totalBytes).clamp(0.0, 1.0);
  }

  TransferRecord copyWith({
    int? transferredBytes,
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
}
