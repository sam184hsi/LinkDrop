import 'dart:convert';
import 'package:crypto/crypto.dart';

class ClipboardEntry {
  const ClipboardEntry({
    required this.id,
    required this.originDeviceId,
    required this.originDeviceName,
    required this.text,
    required this.sha256Hex,
    required this.timestampMs,
    this.contentType = 'text/plain',
    this.isIncoming = true,
    this.localImagePath,
    this.fileName,
    this.savedPath,
    this.isKept = false,
  });

  final String id;
  final String originDeviceId;
  final String originDeviceName;
  final String contentType;
  final String text;
  final String sha256Hex;
  final int timestampMs;
  final bool isIncoming;
  final String? localImagePath;
  final String? fileName;
  final String? savedPath;
  final bool isKept;

  bool get isImage => contentType.startsWith('image/');
  bool get isFile => contentType == 'application/x-linkdrop-file';

  ClipboardEntry copyWith({
    bool? isKept,
    String? savedPath,
  }) {
    return ClipboardEntry(
      id: id,
      originDeviceId: originDeviceId,
      originDeviceName: originDeviceName,
      contentType: contentType,
      text: text,
      sha256Hex: sha256Hex,
      timestampMs: timestampMs,
      isIncoming: isIncoming,
      localImagePath: localImagePath,
      fileName: fileName,
      savedPath: savedPath ?? this.savedPath,
      isKept: isKept ?? this.isKept,
    );
  }

  static String computeHash(String text) {
    return sha256.convert(utf8.encode(text)).toString();
  }

  factory ClipboardEntry.create({
    required String originDeviceId,
    required String originDeviceName,
    required String text,
    bool isIncoming = false,
  }) {
    final now = DateTime.now().millisecondsSinceEpoch;
    return ClipboardEntry(
      id: 'clip-$now-${originDeviceId.hashCode.abs()}',
      originDeviceId: originDeviceId,
      originDeviceName: originDeviceName,
      text: text,
      sha256Hex: computeHash(text),
      timestampMs: now,
      isIncoming: isIncoming,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'originDeviceId': originDeviceId,
        'originDeviceName': originDeviceName,
        'contentType': contentType,
        'text': text,
        'sha256': sha256Hex,
        'timestampMs': timestampMs,
        if (localImagePath != null) 'localImagePath': localImagePath,
        if (fileName != null) 'fileName': fileName,
        if (savedPath != null) 'savedPath': savedPath,
      };

  factory ClipboardEntry.fromJson(
    Map<String, dynamic> json, {
    bool isIncoming = true,
  }) {
    final text = json['text'] as String? ?? '';
    return ClipboardEntry(
      id: json['id'] as String? ??
          'clip-${DateTime.now().millisecondsSinceEpoch}',
      originDeviceId: json['originDeviceId'] as String? ?? '',
      originDeviceName: json['originDeviceName'] as String? ?? 'Unknown',
      contentType: json['contentType'] as String? ?? 'text/plain',
      text: text,
      sha256Hex: (json['sha256'] as String?)?.isNotEmpty == true
          ? json['sha256'] as String
          : computeHash(text),
      timestampMs: (json['timestampMs'] as num?)?.toInt() ??
          DateTime.now().millisecondsSinceEpoch,
      isIncoming: isIncoming,
      localImagePath: json['localImagePath'] as String?,
      fileName: json['fileName'] as String?,
      savedPath: json['savedPath'] as String?,
    );
  }
}
