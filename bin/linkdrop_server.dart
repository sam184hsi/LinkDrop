import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:linkdrop/models/clipboard_item.dart';
import 'package:linkdrop/models/device.dart';
import 'package:linkdrop/models/transfer_record.dart';
import 'package:linkdrop/services/console_security.dart';
import 'package:linkdrop/services/linkdrop_client.dart';
import 'package:linkdrop/services/linkdrop_server.dart';
import 'package:linkdrop/services/rich_clipboard_service.dart';
import 'package:linkdrop/services/tailscale_discovery.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';
import 'package:shelf_router/shelf_router.dart';

const int _maxAutoClipFileBytes = 500 * 1024 * 1024; // 500 MB

/// Full-featured PC terminal + Local Web Console receiver & sender for LinkDrop.
///
/// Features:
/// - Receives & sends files and Rich Clipboard (text + screenshots/images + copied files ≤50MB)
///   directly over Tailscale / LAN (`:53320`).
/// - Cross-platform native Rich Clipboard engine:
///   Linux X11 (GTK3 + GdkPixbuf ctypes), Linux Wayland (wl-clipboard),
///   Windows (PowerShell WinForms Clipboard), macOS (osascript / pbcopy).
/// - Hosts a local-only frosted-glass Web Console at http://127.0.0.1:53320/.
///
/// Usage:
///   dart run bin/linkdrop_server.dart [--port 53320] [--token <secret>] [--bind 0.0.0.0|tailscale|<ip>] [--dir ~/Downloads/LinkDrop] [--name MyPC]
Future<void> main(List<String> args) async {
  var port = 53320;
  String? explicitToken;
  var bindArg = '0.0.0.0';
  final home = Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  var saveDir = p.join(home, 'Downloads', 'LinkDrop');
  var name = Platform.localHostname;

  for (var i = 0; i < args.length; i++) {
    final arg = args[i];
    if (arg == '--port' && i + 1 < args.length) {
      port = int.tryParse(args[++i]) ?? port;
    } else if (arg == '--token' && i + 1 < args.length) {
      explicitToken = args[++i];
    } else if (arg == '--bind' && i + 1 < args.length) {
      bindArg = args[++i].trim();
    } else if (arg == '--dir' && i + 1 < args.length) {
      saveDir = args[++i];
    } else if (arg == '--name' && i + 1 < args.length) {
      name = args[++i];
    }
  }

  // Never fall back to a hardcoded public default password. If --token is not
  // provided, load or generate a cryptographically random persistent token.
  final tokenFile = File(p.join(home, '.linkdrop_cli_token'));
  late final String token;
  if (explicitToken != null && explicitToken.trim().isNotEmpty) {
    token = explicitToken.trim();
    if (token.length < 10 || token.toLowerCase() == 'mylinkdrop') {
      stderr.writeln(
        '[安全警告] 当前 --token 过弱（建议使用至少 12 位随机口令，或省略 --token 让程序自动生成强随机口令）。',
      );
    }
  } else if (await tokenFile.exists() &&
      (await tokenFile.readAsString()).trim().isNotEmpty) {
    token = (await tokenFile.readAsString()).trim();
  } else {
    token = LinkDropSecurity.generateSecureToken(length: 20);
    try {
      await tokenFile.writeAsString('$token\n');
      if (!Platform.isWindows) {
        await Process.run('chmod', ['600', tokenFile.path]);
      }
    } catch (_) {}
  }

  final ips = await TailscaleDiscovery.detectLocalIps();
  final preferredIp = ips.isNotEmpty ? ips.first : '127.0.0.1';
  var bindAddress = bindArg.isEmpty ? '0.0.0.0' : bindArg;
  if (bindAddress.toLowerCase() == 'tailscale') {
    final tsIp = ips.where(PeerDevice.isTailscaleIp).firstOrNull;
    if (tsIp != null) {
      bindAddress = tsIp;
    } else {
      stderr.writeln('[提示] 未检测到 Tailscale 100.x IP，已回退绑定 127.0.0.1。');
      bindAddress = '127.0.0.1';
    }
  }
  final platform = Platform.isLinux
      ? DevicePlatform.linux
      : (Platform.isWindows
          ? DevicePlatform.windows
          : (Platform.isMacOS
              ? DevicePlatform.macos
              : DevicePlatform.unknown));
  final deviceId = 'pc-${name.hashCode.abs()}';

  final peersFile = File(p.join(home, '.linkdrop_cli_peers.json'));
  var peers = <PeerDevice>[];
  if (await peersFile.exists()) {
    try {
      peers = PeerDevice.decodeList(await peersFile.readAsString());
    } catch (_) {}
  }

  Future<void> savePeers() async {
    try {
      await peersFile.writeAsString(PeerDevice.encodeList(peers));
    } catch (_) {}
  }

  Future<void> upsertPeer(PeerDevice peer) async {
    final idx = peers.indexWhere(
      (d) =>
          (peer.id.isNotEmpty && d.id == peer.id) ||
          (d.host == peer.host && d.port == peer.port),
    );
    final normalized = peer.copyWith(
      id: peer.id.isNotEmpty ? peer.id : 'peer-${peer.host}-${peer.port}',
      isTailscale: PeerDevice.isTailscaleIp(peer.host),
    );
    if (idx >= 0) {
      peers[idx] = normalized.copyWith(permissions: peers[idx].permissions);
    } else {
      peers.add(normalized);
    }
    await savePeers();
  }

  DevicePermissions lookupPermissionsWithHost(
    String senderId,
    String remoteHost,
  ) {
    final normalizedHost = LinkDropSecurity.normalizeRemoteHost(remoteHost);
    final matches = peers.where((d) {
      final hostMatch = normalizedHost.isNotEmpty && d.host == normalizedHost;
      final idMatch = senderId.isNotEmpty && d.id == senderId;
      return hostMatch || idMatch;
    }).toList();
    if (matches.isNotEmpty) {
      return matches.fold<DevicePermissions>(
        matches.first.permissions,
        (acc, d) => DevicePermissions(
          allowReceiveFiles:
              acc.allowReceiveFiles && d.permissions.allowReceiveFiles,
          autoAcceptFiles:
              acc.autoAcceptFiles && d.permissions.autoAcceptFiles,
          sendClipboard: acc.sendClipboard && d.permissions.sendClipboard,
          receiveClipboard:
              acc.receiveClipboard && d.permissions.receiveClipboard,
        ),
      );
    }
    if (peers.isEmpty || LinkDropSecurity.isLoopbackAddress(normalizedHost)) {
      return const DevicePermissions();
    }
    return const DevicePermissions(
      allowReceiveFiles: false,
      autoAcceptFiles: false,
      sendClipboard: false,
      receiveClipboard: false,
    );
  }

  DevicePermissions lookupPermissions(String senderId) =>
      lookupPermissionsWithHost(senderId, '');

  PeerDevice? lookupOfferSource(String senderId, String remoteHost) {
    final normalizedHost =
        LinkDropSecurity.normalizeRemoteHost(remoteHost).toLowerCase();
    if (senderId.isNotEmpty && normalizedHost.isNotEmpty) {
      final exact = peers
          .where(
            (d) =>
                d.id == senderId &&
                LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
                    normalizedHost,
          )
          .firstOrNull;
      if (exact != null) return exact;
    }
    if (normalizedHost.isNotEmpty) {
      final byHost = peers
          .where(
            (d) =>
                d.host.trim().isNotEmpty &&
                LinkDropSecurity.normalizeRemoteHost(d.host).toLowerCase() ==
                    normalizedHost,
          )
          .firstOrNull;
      if (byHost != null) return byHost;
    }
    if (senderId.isNotEmpty) {
      final byId = peers
          .where((d) => d.id == senderId && d.host.trim().isNotEmpty)
          .firstOrNull;
      if (byId != null) return byId;
    }
    return null;
  }

  final client = LinkDropClient();
  late final LinkDropServer server;
  var boundPort = port;
  final receivedFiles = <Map<String, dynamic>>[];
  final clipboardHistory = <Map<String, dynamic>>[];
  final richClip = RichClipboardService();

  var autoSyncClipboard = true;
  var autoSyncImages = true;
  var autoSyncFiles = true;
  String? lastClipSig;
  final appliedSignatures = <String>{};
  final receivedOrigins = <String, ({String id, String name})>{};
  final receivedFileSizes = <int>{};
  var pollingClip = false;
  var writingClip = false;
  var clipEpoch = 0;

  void recordReceivedOrigin(
    String? key, {
    required String senderId,
    String senderName = '',
  }) {
    if (key == null || key.isEmpty) return;
    if (senderId.isEmpty && senderName.isEmpty) return;
    receivedOrigins.remove(key);
    receivedOrigins[key] = (id: senderId, name: senderName);
    while (receivedOrigins.length > 250) {
      receivedOrigins.remove(receivedOrigins.keys.first);
    }
  }

  void recordReceivedFileSize(int bytes) {
    if (bytes <= 0) return;
    receivedFileSizes.remove(bytes);
    receivedFileSizes.add(bytes);
    while (receivedFileSizes.length > 250) {
      receivedFileSizes.remove(receivedFileSizes.first);
    }
  }

  bool isOriginPeer(PeerDevice d, ({String id, String name})? origin) {
    if (origin == null) return false;
    if (origin.id.isNotEmpty && d.id == origin.id) return true;
    if (origin.id.isEmpty && origin.name.isNotEmpty && d.name == origin.name) {
      return true;
    }
    return false;
  }

  void addClipHistory(ClipboardEntry entry) {
    clipboardHistory.removeWhere((e) => e['sha256'] == entry.sha256Hex);
    clipboardHistory.insert(0, {
      ...entry.toJson(),
      'isIncoming': entry.isIncoming,
      'isImage': entry.isImage,
      'isFile': entry.isFile,
    });
    if (clipboardHistory.length > 40) {
      clipboardHistory.removeRange(40, clipboardHistory.length);
    }
  }

  Future<bool> applyLocalText(String text, String sig) async {
    writingClip = true;
    clipEpoch++;
    try {
      lastClipSig = sig;
      appliedSignatures.add(sig);
      final ok = await richClip.writeText(text);
      if (ok) {
        final post = await richClip.readSnapshot();
        if (post.kind == RichClipboardKind.text && post.signature.isNotEmpty) {
          lastClipSig = post.pollKey;
          appliedSignatures.add(post.signature);
        }
      }
      return ok;
    } finally {
      clipEpoch++;
      writingClip = false;
    }
  }

  Future<bool> applyLocalImage(
    String path,
    String? sig, {
    ({String id, String name})? origin,
  }) async {
    writingClip = true;
    clipEpoch++;
    try {
      final effectiveSha = (sig != null && sig.isNotEmpty)
          ? sig
          : await RichClipboardService.computeFileSha256(path);
      if (effectiveSha != null && effectiveSha.isNotEmpty) {
        lastClipSig = effectiveSha;
        appliedSignatures.add(effectiveSha);
      }
      final ok = await richClip.writeImage(path);
      if (ok) {
        final post = await richClip.readSnapshot();
        if (post.kind == RichClipboardKind.image && post.signature.isNotEmpty) {
          lastClipSig = post.pollKey;
          appliedSignatures.add(post.signature);
          if (origin != null) {
            recordReceivedOrigin(
              post.signature,
              senderId: origin.id,
              senderName: origin.name,
            );
          }
        }
      }
      return ok;
    } finally {
      clipEpoch++;
      writingClip = false;
    }
  }

  Future<bool> applyLocalFiles(
    List<String> paths, {
    ({String id, String name})? origin,
  }) async {
    writingClip = true;
    clipEpoch++;
    try {
      if (origin != null) {
        for (final fp in paths) {
          recordReceivedOrigin(
            p.normalize(fp),
            senderId: origin.id,
            senderName: origin.name,
          );
        }
      }
      final sig = await RichClipboardService.computeFileListSignature(paths);
      lastClipSig = sig;
      appliedSignatures.add(sig);
      final ok = await richClip.writeFiles(paths);
      if (ok) {
        final post = await richClip.readSnapshot();
        if (post.kind == RichClipboardKind.files && post.signature.isNotEmpty) {
          lastClipSig = post.pollKey;
          appliedSignatures.add(post.signature);
        }
      }
      return ok;
    } finally {
      clipEpoch++;
      writingClip = false;
    }
  }

  Future<Map<String, dynamic>> pushClipToPeers(
    ClipboardEntry entry, {
    String? onlyPeerId,
    bool isAutoSync = false,
  }) async {
    final origin = isAutoSync ? receivedOrigins[entry.sha256Hex] : null;
    final targets = onlyPeerId != null
        ? peers.where((d) => d.id == onlyPeerId).toList()
        : peers
            .where((d) => d.permissions.sendClipboard && !isOriginPeer(d, origin))
            .toList();
    if (targets.isEmpty) {
      return {'ok': false, 'sent': 0, 'error': '没有开启剪贴板发出的目标设备'};
    }
    var ok = 0;
    String? lastErr;
    await Future.wait(
      targets.map((target) async {
        if (server.sendWsEventToPeer(target.id, {
          'type': 'clipboard',
          'payload': entry.toJson(),
        })) {
          ok++;
          return;
        }
        final res = await client.sendClipboard(target: target, entry: entry);
        if (res.ok) {
          ok++;
        } else {
          lastErr = '${target.name}: ${res.error}';
        }
      }),
    );
    if (ok > 0) addClipHistory(entry);
    return {
      'ok': ok > 0,
      'sent': ok,
      'total': targets.length,
      'kind': '文本',
      'error': lastErr,
    };
  }

  Future<Map<String, dynamic>> pushImageSnapshotToPeers(
    RichClipboardSnapshot snap, {
    String? onlyPeerId,
    bool isAutoSync = false,
  }) async {
    final origin = isAutoSync
        ? (receivedOrigins[snap.signature] ??
            (snap.imagePath != null
                ? receivedOrigins[p.normalize(snap.imagePath!)]
                : null))
        : null;
    final targets = onlyPeerId != null
        ? peers.where((d) => d.id == onlyPeerId).toList()
        : peers
            .where((d) => d.permissions.sendClipboard && !isOriginPeer(d, origin))
            .toList();
    if (targets.isEmpty) {
      return {'ok': false, 'sent': 0, 'error': '没有开启剪贴板发出的目标设备'};
    }
    final srcPath = snap.imagePath;
    if (srcPath == null || !await File(srcPath).exists()) {
      return {'ok': false, 'sent': 0, 'error': '截图缓存不存在'};
    }
    final ts = DateTime.now().millisecondsSinceEpoch;
    final ext = snap.imageMimeType.contains('jpeg')
        ? '.jpg'
        : (snap.imageMimeType.contains('webp') ? '.webp' : '.png');
    final fileName = 'screenshot_$ts$ext';
    var previewPath = srcPath;
    try {
      final previewDir = Directory(
        p.join(Directory.systemTemp.path, 'linkdrop_img_previews'),
      );
      final copied =
          await LinkDropServer.allocateUniqueFile(previewDir, fileName);
      await File(srcPath).copy(copied.path);
      previewPath = copied.path;
    } catch (_) {}

    var ok = 0;
    String? lastErr;
    final previewFile = File(previewPath);
    final previewSize =
        await previewFile.exists() ? await previewFile.length() : 0;
    String? wsImageOfferId;
    await Future.wait(
      targets.map((target) async {
        if (server.isPeerConnectedViaWs(target.id)) {
          wsImageOfferId ??= server.registerOutgoingOffer(
            filePath: previewPath,
            fileName: fileName,
            mimeType: snap.imageMimeType,
          );
          final offer = IncomingFileOffer(
            offerId: wsImageOfferId!,
            senderId: deviceId,
            senderName: name,
            senderHost: preferredIp,
            senderPort: boundPort,
            senderToken: token,
            fileName: fileName,
            fileSize: previewSize,
            mimeType: snap.imageMimeType,
            clipKind: 'clipboard_image',
            timestampMs: ts,
          );
          if (server.sendWsEventToPeer(target.id, {
            'type': 'image_push',
            'payload': offer.toJson(),
          })) {
            ok++;
            return;
          }
        }
        final res = await client.sendFile(
          target: target,
          senderId: deviceId,
          senderName: name,
          filePath: previewPath,
          fileName: fileName,
          mimeType: snap.imageMimeType,
          clipKind: 'clipboard_image',
        );
        if (res.ok && res.ignoredReason == 'image_muted') {
          stdout.writeln(
            '[CLIPBOARD IMAGE SKIP] ${target.name} 当前已暂停接收截图（免打扰中）',
          );
        } else if (res.ok) {
          ok++;
        } else {
          lastErr = '${target.name}: ${res.error}';
        }
      }),
    );
    if (ok > 0) {
      addClipHistory(
        ClipboardEntry(
          id: 'clip-img-$ts',
          originDeviceId: deviceId,
          originDeviceName: name,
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
      stdout.writeln(
        '[CLIPBOARD IMAGE -> $ok台设备] $fileName (${snap.imageMimeType})',
      );
    }
    return {
      'ok': ok > 0,
      'sent': ok,
      'total': targets.length,
      'kind': '截图/图片',
      'error': lastErr,
    };
  }

  Future<Map<String, dynamic>> pushFilesSnapshotToPeers(
    RichClipboardSnapshot snap, {
    String? onlyPeerId,
    bool isAutoSync = false,
  }) async {
    final targets = onlyPeerId != null
        ? peers.where((d) => d.id == onlyPeerId).toList()
        : peers.where((d) => d.permissions.sendClipboard).toList();
    if (targets.isEmpty) {
      return {'ok': false, 'sent': 0, 'error': '没有开启剪贴板发出的目标设备'};
    }
    final allowed = <File>[];
    for (final fp in snap.filePaths) {
      final f = File(fp);
      if (!await f.exists()) continue;
      final size = await f.length();
      if (size > _maxAutoClipFileBytes) {
        stdout.writeln(
          '[CLIPBOARD FILE SKIP] ${p.basename(fp)} 超过 500 MB 自动同步上限 (${(size / 1024 / 1024).toStringAsFixed(1)} MB)，请用拖拽发送',
        );
        continue;
      }
      if (size > 0) allowed.add(f);
    }
    if (allowed.isEmpty) {
      return {
        'ok': false,
        'sent': 0,
        'error': '复制的文件为空或超过 500 MB 自动同步上限',
      };
    }

    var totalSent = 0;
    String? lastErr;
    for (final file in allowed) {
      final fileName = p.basename(file.path);
      final fileSize = await file.length();
      ({String id, String name})? origin;
      if (isAutoSync) {
        origin = receivedOrigins[p.normalize(file.path)];
        if (origin == null && receivedFileSizes.contains(fileSize)) {
          final hash = await RichClipboardService.computeFileSha256(file.path);
          if (hash != null) origin = receivedOrigins[hash];
        }
      }
      final fileTargets =
          targets.where((d) => !isOriginPeer(d, origin)).toList();
      if (fileTargets.isEmpty) continue;
      final mime = _guessMimeType(file.path);
      final offerId = server.registerOutgoingOffer(
        filePath: file.path,
        fileName: fileName,
        mimeType: mime,
      );
      var sentTo = 0;
      await Future.wait(
        fileTargets.map((target) async {
          final wsConnected = server.isPeerConnectedViaWs(target.id);
          if (wsConnected || preferredIp != '127.0.0.1') {
            final offer = IncomingFileOffer(
              offerId: offerId,
              senderId: deviceId,
              senderName: name,
              senderHost: preferredIp,
              senderPort: boundPort,
              senderToken: token,
              fileName: fileName,
              fileSize: fileSize,
              mimeType: mime,
              clipKind: 'clipboard_file',
              timestampMs: DateTime.now().millisecondsSinceEpoch,
            );
            if (wsConnected &&
                server.sendWsEventToPeer(target.id, {
                  'type': 'file_offer',
                  'payload': offer.toJson(),
                })) {
              sentTo++;
              return;
            }
            final offerRes =
                await client.sendFileOffer(target: target, offer: offer);
            if (offerRes.ok) {
              sentTo++;
              return;
            }
            if (!offerRes.unsupported) {
              lastErr = '${target.name}: ${offerRes.error}';
              return;
            }
          }
          final res = await client.sendFile(
            target: target,
            senderId: deviceId,
            senderName: name,
            filePath: file.path,
            fileName: fileName,
            mimeType: mime,
            clipKind: 'clipboard_file',
          );
          if (res.ok) {
            sentTo++;
          } else {
            lastErr = '${target.name}: ${res.error}';
          }
        }),
      );
      if (sentTo > 0) {
        totalSent += sentTo;
        final ts = DateTime.now().millisecondsSinceEpoch;
        addClipHistory(
          ClipboardEntry(
            id: 'clip-file-$ts-${fileName.hashCode.abs()}',
            originDeviceId: deviceId,
            originDeviceName: name,
            contentType: 'application/x-linkdrop-file',
            text: '[文件] $fileName',
            sha256Hex: ClipboardEntry.computeHash('${snap.signature}:$fileName'),
            timestampMs: ts,
            isIncoming: false,
            fileName: fileName,
            savedPath: file.path,
          ),
        );
        stdout.writeln('[CLIPBOARD FILE -> $sentTo台设备] $fileName');
      }
    }
    return {
      'ok': totalSent > 0,
      'sent': totalSent,
      'total': targets.length,
      'kind': '复制的文件',
      'error': lastErr,
    };
  }

  server = LinkDropServer(
    configProvider: () => LinkDropServerConfig(
      deviceId: deviceId,
      deviceName: name,
      platform: platform,
      token: token,
      saveDirectory: saveDir,
      port: port,
    ),
    permissionLookup: lookupPermissions,
    peerPermissionLookup: lookupPermissionsWithHost,
    offerSourceLookup: lookupOfferSource,
    onPeerPaired: (peer) async {
      await upsertPeer(peer);
      stdout.writeln(
        '[PAIRED] Auto-registered peer ${peer.name} (${peer.host}:${peer.port})',
      );
    },
    onFileProgress: ({
      required transferId,
      required fileName,
      required senderName,
      required totalBytes,
      required receivedBytes,
      required completed,
      savedPath,
      error,
    }) {
      if (error != null) {
        stderr.writeln('[ERROR] $fileName from $senderName: $error');
      } else if (completed) {
        stdout.writeln(
          '[RECEIVED] $fileName ($receivedBytes bytes) from $senderName -> $savedPath',
        );
        receivedFiles.insert(0, {
          'id': transferId,
          'fileName': fileName,
          'senderName': senderName,
          'bytes': receivedBytes,
          'savedPath': savedPath ?? '',
          'timestampMs': DateTime.now().millisecondsSinceEpoch,
        });
        if (receivedFiles.length > 50) {
          receivedFiles.removeRange(50, receivedFiles.length);
        }
      }
    },
    onFileCompleted: ({
      required transferId,
      required fileName,
      required senderId,
      required senderName,
      required mimeType,
      required clipKind,
      required savedPath,
      localCachePath,
      required bytesReceived,
      required sha256Hex,
    }) async {
      final perms = lookupPermissions(senderId);
      final isImg = mimeType.toLowerCase().startsWith('image/') ||
          clipKind == 'clipboard_image';
      final ts = DateTime.now().millisecondsSinceEpoch;
      final hash = sha256Hex.isNotEmpty
          ? sha256Hex
          : ClipboardEntry.computeHash('$fileName:$bytesReceived:$ts');
      final origin = (id: senderId, name: senderName);
      recordReceivedOrigin(hash, senderId: senderId, senderName: senderName);
      recordReceivedOrigin(
        p.normalize(savedPath),
        senderId: senderId,
        senderName: senderName,
      );
      if (localCachePath != null && localCachePath.isNotEmpty) {
        recordReceivedOrigin(
          p.normalize(localCachePath),
          senderId: senderId,
          senderName: senderName,
        );
      }
      recordReceivedFileSize(bytesReceived);

      if (isImg && (clipKind == 'clipboard_image' || perms.receiveClipboard)) {
        addClipHistory(
          ClipboardEntry(
            id: 'clip-img-$ts',
            originDeviceId: senderId,
            originDeviceName: senderName,
            contentType:
                mimeType.toLowerCase().startsWith('image/') ? mimeType : 'image/png',
            text: '[图片] $fileName',
            sha256Hex: hash,
            timestampMs: ts,
            isIncoming: true,
            localImagePath: localCachePath ?? savedPath,
            fileName: fileName,
            savedPath: savedPath,
          ),
        );
        if (perms.receiveClipboard) {
          final wrote = await applyLocalImage(savedPath, hash, origin: origin);
          if (wrote) {
            stdout.writeln('  -> 已写入电脑图片剪贴板（可直接 Ctrl+V 粘贴）');
          }
        }
        return;
      }

      if (clipKind == 'clipboard_file') {
        addClipHistory(
          ClipboardEntry(
            id: 'clip-file-$ts',
            originDeviceId: senderId,
            originDeviceName: senderName,
            contentType: 'application/x-linkdrop-file',
            text: '[文件] $fileName',
            sha256Hex: hash,
            timestampMs: ts,
            isIncoming: true,
            fileName: fileName,
            savedPath: savedPath,
          ),
        );
        if (perms.receiveClipboard) {
          final wrote = await applyLocalFiles([savedPath], origin: origin);
          if (wrote) {
            stdout.writeln('  -> 已写入电脑文件剪贴板（可在文件夹直接 Ctrl+V 粘贴）');
          }
        }
      }
    },
    onClipboardReceived: (entry) async {
      stdout.writeln(
        '[CLIPBOARD] from ${entry.originDeviceName}: ${entry.text}',
      );
      recordReceivedOrigin(
        entry.sha256Hex,
        senderId: entry.originDeviceId,
        senderName: entry.originDeviceName,
      );
      addClipHistory(entry);
      final wrote = await applyLocalText(entry.text, entry.sha256Hex);
      if (wrote) {
        stdout.writeln('  -> 已写入本机系统剪贴板（可直接 Ctrl+V 粘贴）');
      } else {
        stdout.writeln('  -> 提示：未能自动写入系统剪贴板，可在 http://127.0.0.1:$port/ 一键复制');
      }
    },
  );

  // Per-session secret token protecting all local Web Console APIs against CSRF & DNS rebinding.
  final consoleSecret = LinkDropSecurity.generateSecureToken(length: 32);

  bool isSafeConsoleReq(Request req, {bool requireToken = true}) {
    final connInfo =
        req.context['shelf.io.connection_info'] as HttpConnectionInfo?;
    final provided = req.headers['x-console-token']?.trim() ??
        req.url.queryParameters['ct']?.trim();
    return LinkDropSecurity.isSafeConsoleRequest(
      remoteAddress: connInfo?.remoteAddress.address ?? '',
      port: boundPort,
      hostHeader: req.headers['host'],
      originHeader: req.headers['origin'],
      secFetchSite: req.headers['sec-fetch-site'],
      providedConsoleToken: provided,
      expectedConsoleToken: consoleSecret,
      requireConsoleToken: requireToken,
    );
  }

  Response jsonResp(int code, Object body) => Response(
        code,
        body: jsonEncode(body),
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'cache-control': 'no-store',
        },
      );

  String buildPairUri() => PeerDevice.buildPairingUri(
        id: deviceId,
        name: name,
        host: preferredIp,
        port: boundPort,
        token: token,
        platform: platform,
      );

  final consoleRouter = Router()
    ..get('/', (Request req) {
      if (!isSafeConsoleReq(req, requireToken: false)) {
        return Response.forbidden('Console is only accessible on localhost');
      }
      return Response.ok(
        _consoleHtml.replaceFirst('__LINKDROP_CONSOLE_TOKEN__', consoleSecret),
        headers: {
          'content-type': 'text/html; charset=utf-8',
          'cache-control': 'no-store',
          'x-frame-options': 'DENY',
          'content-security-policy': "frame-ancestors 'none'",
        },
      );
    })
    ..get('/console/state', (Request req) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      return jsonResp(200, {
        'deviceId': deviceId,
        'deviceName': name,
        'platform': platform.label,
        'port': boundPort,
        'ips': ips,
        'preferredIp': preferredIp,
        'token': token,
        'saveDir': saveDir,
        'pairUri': buildPairUri(),
        'autoSyncClipboard': autoSyncClipboard,
        'autoSyncImages': autoSyncImages,
        'autoSyncFiles': autoSyncFiles,
        'clipboardBackend': richClip.backendName,
        'peers': peers.map((d) => d.toJson()).toList(),
        'receivedFiles': receivedFiles,
        'clipboardHistory': clipboardHistory,
      });
    })
    ..get('/console/clip-image/<id>', (Request req, String id) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final item =
          clipboardHistory.where((e) => e['id'] == id).firstOrNull;
      final imgPath = (item?['localImagePath'] as String?) ??
          (item?['savedPath'] as String?);
      if (imgPath == null || imgPath.isEmpty) {
        return Response.notFound('Image not found');
      }
      final file = File(imgPath);
      if (!await file.exists()) {
        return Response.notFound('File missing');
      }
      final mime = (item?['contentType'] as String?) ?? 'image/png';
      return Response.ok(
        file.openRead(),
        headers: {'content-type': mime, 'cache-control': 'no-store'},
      );
    })
    ..post('/console/copy-clip/<id>', (Request req, String id) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final item =
          clipboardHistory.where((e) => e['id'] == id).firstOrNull;
      if (item == null) {
        return jsonResp(404, {'ok': false, 'error': '记录不存在'});
      }
      final isImg = item['isImage'] == true;
      final isFile = item['isFile'] == true;
      if (isImg) {
        final path = (item['localImagePath'] as String?) ??
            (item['savedPath'] as String?) ??
            '';
        final ok = await applyLocalImage(path, item['sha256'] as String?);
        return jsonResp(200, {'ok': ok, 'kind': '图片'});
      }
      if (isFile) {
        final path = (item['savedPath'] as String?) ?? '';
        final ok = await applyLocalFiles([path]);
        return jsonResp(200, {'ok': ok, 'kind': '文件'});
      }
      final text = (item['text'] as String?) ?? '';
      final ok = await applyLocalText(
        text,
        (item['sha256'] as String?) ?? ClipboardEntry.computeHash(text),
      );
      return jsonResp(200, {'ok': ok, 'kind': '文本'});
    })
    ..post('/console/peers', (Request req) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final data = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
      final pairUri = (data['pairUri'] as String?)?.trim() ?? '';
      PeerDevice? peer;
      if (pairUri.isNotEmpty) {
        peer = PeerDevice.parsePairingUri(pairUri);
        if (peer == null) {
          return jsonResp(400, {'ok': false, 'error': '无法解析配对链接'});
        }
      } else {
        final host = (data['host'] as String?)?.trim() ?? '';
        if (host.isEmpty) {
          return jsonResp(400, {'ok': false, 'error': '请填写 IP 或配对链接'});
        }
        peer = PeerDevice(
          id: 'peer-$host-${data['port'] ?? 53320}',
          name: (data['name'] as String?)?.trim().isNotEmpty == true
              ? (data['name'] as String).trim()
              : host,
          host: host,
          port: (data['port'] as num?)?.toInt() ?? 53320,
          token: (data['token'] as String?)?.trim() ?? '',
          platform: DevicePlatform.fromString(data['platform'] as String?),
        );
      }
      await upsertPeer(peer);
      final probe = await client.probe(peer);
      if (probe.online) {
        await client.pairWith(
          target: peer,
          selfId: deviceId,
          selfName: name,
          selfHost: preferredIp,
          selfPort: boundPort,
          selfToken: token,
          selfPlatform: platform,
        );
      }
      return jsonResp(200, {
        'ok': true,
        'online': probe.online,
        'latencyMs': probe.latencyMs,
      });
    })
    ..post('/console/peers/<id>/perms', (Request req, String id) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final data = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
      peers = peers.map((d) {
        if (d.id != id) return d;
        return d.copyWith(
          permissions: d.permissions.copyWith(
            allowReceiveFiles: data['allowReceiveFiles'] as bool?,
            sendClipboard: data['sendClipboard'] as bool?,
            receiveClipboard: data['receiveClipboard'] as bool?,
          ),
        );
      }).toList();
      await savePeers();
      return jsonResp(200, {'ok': true});
    })
    ..delete('/console/peers/<id>', (Request req, String id) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      peers.removeWhere((d) => d.id == id);
      await savePeers();
      return jsonResp(200, {'ok': true});
    })
    ..post('/console/settings/auto-clip', (Request req) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final data = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
      if (data.containsKey('enabled')) {
        autoSyncClipboard = data['enabled'] as bool? ?? autoSyncClipboard;
      }
      if (data.containsKey('images')) {
        autoSyncImages = data['images'] as bool? ?? autoSyncImages;
      }
      if (data.containsKey('files')) {
        autoSyncFiles = data['files'] as bool? ?? autoSyncFiles;
      }
      return jsonResp(200, {
        'ok': true,
        'enabled': autoSyncClipboard,
        'images': autoSyncImages,
        'files': autoSyncFiles,
      });
    })
    ..post('/console/send-clipboard', (Request req) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final data = jsonDecode(await req.readAsString()) as Map<String, dynamic>;
      final onlyPeerId = data['peerId'] as String?;
      final text = (data['text'] as String?) ?? '';
      if (text.isEmpty && (data['fromSystem'] as bool? ?? false)) {
        final snap = await richClip.readSnapshot();
        if (snap.kind == RichClipboardKind.empty) {
          return jsonResp(400, {'ok': false, 'error': '电脑当前剪贴板为空'});
        }
        lastClipSig = snap.pollKey;
        if (snap.kind == RichClipboardKind.image) {
          final res =
              await pushImageSnapshotToPeers(snap, onlyPeerId: onlyPeerId);
          return jsonResp(200, res);
        }
        if (snap.kind == RichClipboardKind.files) {
          final res =
              await pushFilesSnapshotToPeers(snap, onlyPeerId: onlyPeerId);
          return jsonResp(200, res);
        }
        if (snap.kind == RichClipboardKind.text &&
            snap.text != null &&
            snap.text!.isNotEmpty) {
          final entry = ClipboardEntry.create(
            originDeviceId: deviceId,
            originDeviceName: name,
            text: snap.text!,
            isIncoming: false,
          );
          final res = await pushClipToPeers(entry, onlyPeerId: onlyPeerId);
          return jsonResp(200, res);
        }
        return jsonResp(400, {'ok': false, 'error': '未能读取当前剪贴板内容'});
      }
      if (text.isEmpty) {
        return jsonResp(400, {'ok': false, 'error': '请输入要发送的文本'});
      }
      final entry = ClipboardEntry.create(
        originDeviceId: deviceId,
        originDeviceName: name,
        text: text,
        isIncoming: false,
      );
      lastClipSig = entry.sha256Hex;
      final res = await pushClipToPeers(entry, onlyPeerId: onlyPeerId);
      return jsonResp(200, res);
    })
    ..post('/console/send-file', (Request req) async {
      if (!isSafeConsoleReq(req)) return Response.forbidden('Forbidden');
      final peerId = req.headers['x-target-peer-id']?.trim() ?? '';
      final rawName = req.headers['x-file-name'] ?? 'file.bin';
      final fileName = LinkDropServer.sanitizeFileName(rawName);
      final mimeType =
          req.headers['x-mime-type'] ?? 'application/octet-stream';
      final peer = peers.where((d) => d.id == peerId).firstOrNull;
      if (peer == null) {
        return jsonResp(404, {'ok': false, 'error': '未找到目标设备'});
      }

      final tempDir =
          Directory(p.join(Directory.systemTemp.path, 'linkdrop_pc_out'));
      final staged = await LinkDropServer.allocateUniqueFile(tempDir, fileName);
      var keepStagedForOffer = false;
      try {
        final sink = staged.openWrite();
        var bytesWritten = 0;
        await for (final chunk in req.read()) {
          bytesWritten += chunk.length;
          sink.add(chunk);
        }
        await sink.flush();
        await sink.close();

        Future<Map<String, dynamic>?> trySendAsOffer() async {
          final wsConnected = server.isPeerConnectedViaWs(peer.id);
          if (!wsConnected && preferredIp == '127.0.0.1') return null;
          final offerId = server.registerOutgoingOffer(
            filePath: staged.path,
            fileName: fileName,
            mimeType: mimeType,
          );
          final offer = IncomingFileOffer(
            offerId: offerId,
            senderId: deviceId,
            senderName: name,
            senderHost: preferredIp,
            senderPort: boundPort,
            senderToken: token,
            fileName: fileName,
            fileSize: bytesWritten,
            mimeType: mimeType,
            clipKind: 'file',
            timestampMs: DateTime.now().millisecondsSinceEpoch,
          );
          if (wsConnected &&
              server.sendWsEventToPeer(peer.id, {
                'type': 'file_offer',
                'payload': offer.toJson(),
              })) {
            keepStagedForOffer = true;
            Timer(const Duration(minutes: 31), () {
              unawaited(staged.delete().catchError((_) => staged));
            });
            return {
              'ok': true,
              'fileName': fileName,
              'bytesSent': 0,
              'savedPath': '已推送通知到 ${peer.name}，等待对方点击接收',
            };
          }
          final offerRes =
              await client.sendFileOffer(target: peer, offer: offer);
          if (offerRes.ok) {
            keepStagedForOffer = true;
            Timer(const Duration(minutes: 31), () {
              unawaited(staged.delete().catchError((_) => staged));
            });
            return {
              'ok': true,
              'fileName': fileName,
              'bytesSent': 0,
              'savedPath': '已推送通知到 ${peer.name}，等待对方点击接收',
            };
          }
          return null;
        }

        if (server.isPeerConnectedViaWs(peer.id) ||
            peer.platform == DevicePlatform.android) {
          final offered = await trySendAsOffer();
          if (offered != null) {
            stdout.writeln('[OFFER SENT] $fileName -> ${peer.name}');
            return jsonResp(200, offered);
          }
        }

        final result = await client.sendFile(
          target: peer,
          senderId: deviceId,
          senderName: name,
          filePath: staged.path,
          fileName: fileName,
          mimeType: mimeType,
        );
        if (result.offerRequired) {
          final offered = await trySendAsOffer();
          if (offered != null) {
            stdout.writeln('[OFFER SENT] $fileName -> ${peer.name}');
            return jsonResp(200, offered);
          }
        }
        if (result.ok) {
          stdout.writeln(
            '[SENT] $fileName (${result.bytesSent} bytes) -> ${peer.name}',
          );
          return jsonResp(200, {
            'ok': true,
            'fileName': fileName,
            'bytesSent': result.bytesSent,
            'savedPath': result.savedPath,
          });
        }
        return jsonResp(502, {
          'ok': false,
          'error': result.error ?? '发送到目标设备失败',
        });
      } finally {
        if (!keepStagedForOffer) {
          try {
            if (await staged.exists()) await staged.delete();
          } catch (_) {}
        }
      }
    });

  boundPort = await server.start(
    bindAddress: bindAddress,
    port: port,
    fallbackHandler: consoleRouter.call,
  );

  // Seed initial clipboard signature so startup doesn't re-broadcast stale clipboard content.
  final initialSnap = await richClip.readSnapshot();
  if (initialSnap.signature.isNotEmpty) {
    lastClipSig = initialSnap.pollKey;
  }

  // Poll PC Rich Clipboard (text + screenshots/images + copied files ≤50MB).
  final clipTimer =
      Timer.periodic(const Duration(milliseconds: 1400), (_) async {
    if (pollingClip || writingClip) return;
    if (!autoSyncClipboard && !autoSyncImages && !autoSyncFiles) return;
    final epoch = clipEpoch;
    pollingClip = true;
    try {
      final snap = await richClip.readSnapshot();
      if (writingClip || epoch != clipEpoch) return;
      if (snap.kind == RichClipboardKind.empty || snap.signature.isEmpty) {
        return;
      }
      if (snap.pollKey == lastClipSig) return;
      lastClipSig = snap.pollKey;
      if (appliedSignatures.remove(snap.signature)) return;

      if (peers.where((d) => d.permissions.sendClipboard).isEmpty) {
        final label = snap.kind == RichClipboardKind.image
            ? '截图/图片'
            : (snap.kind == RichClipboardKind.files ? '复制的文件' : '文字');
        stdout.writeln(
          '[提示] 检测到电脑剪贴板更新（$label），但当前「已配对设备」为空或未勾选「推给它」，未推送。请在手机「设备」页点「双向配对」或在控制台添加手机。',
        );
        return;
      }

      if (snap.kind == RichClipboardKind.text && autoSyncClipboard) {
        final text = snap.text ?? '';
        if (text.isEmpty || text.length > 256 * 1024) return;
        final entry = ClipboardEntry(
          id: 'clip-${DateTime.now().millisecondsSinceEpoch}',
          originDeviceId: deviceId,
          originDeviceName: name,
          text: text,
          sha256Hex: snap.signature,
          timestampMs: DateTime.now().millisecondsSinceEpoch,
          isIncoming: false,
        );
        final res = await pushClipToPeers(entry, isAutoSync: true);
        if ((res['sent'] as int? ?? 0) > 0) {
          stdout.writeln(
            '[CLIPBOARD -> ${res['sent']}台设备] ${text.length > 60 ? '${text.substring(0, 60)}...' : text}',
          );
        }
      } else if (snap.kind == RichClipboardKind.image && autoSyncImages) {
        await pushImageSnapshotToPeers(snap, isAutoSync: true);
      } else if (snap.kind == RichClipboardKind.files && autoSyncFiles) {
        await pushFilesSnapshotToPeers(snap, isAutoSync: true);
      }
    } finally {
      pollingClip = false;
    }
  });

  stdout.writeln('==============================================');
  stdout.writeln('  LinkDrop 电脑端服务已启动（富媒体剪贴板 + Web 控制台）');
  stdout.writeln('==============================================');
  stdout.writeln('电脑控制台 : http://127.0.0.1:$boundPort/');
  stdout.writeln('设备名称   : $name (${platform.label})');
  stdout.writeln('监听地址   : $bindAddress:$boundPort');
  stdout.writeln('本机 IP    : ${ips.join(', ')}');
  stdout.writeln('保存目录   : $saveDir');
  stdout.writeln('剪贴板引擎 : ${richClip.backendName}（文字 / 截图图片 / 复制的文件 ≤50MB）');
  stdout.writeln('配对口令   : $token');
  stdout.writeln('配对链接   : ${buildPairUri()}');
  stdout.writeln('已保存设备 : ${peers.length} 台');
  stdout.writeln('----------------------------------------------');
  stdout.writeln('在浏览器打开 http://127.0.0.1:$boundPort/ 即可管理与同步！');
  stdout.writeln('按 Ctrl+C 退出。');

  await ProcessSignal.sigint.watch().first;
  stdout.writeln('\n正在关闭 LinkDrop 服务...');
  clipTimer.cancel();
  await richClip.dispose();
  await server.stop();
}

String _guessMimeType(String path) {
  final ext = p.extension(path).toLowerCase();
  switch (ext) {
    case '.png':
      return 'image/png';
    case '.jpg':
    case '.jpeg':
      return 'image/jpeg';
    case '.webp':
      return 'image/webp';
    case '.gif':
      return 'image/gif';
    case '.pdf':
      return 'application/pdf';
    case '.txt':
    case '.md':
      return 'text/plain';
    case '.mp4':
      return 'video/mp4';
    case '.zip':
      return 'application/zip';
    default:
      return 'application/octet-stream';
  }
}

const String _consoleHtml = r'''<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>LinkDrop 桌面控制台</title>
<style>
  :root {
    --bg: #0c0c0e;
    --glass: rgba(24, 24, 28, 0.72);
    --glass-hi: rgba(34, 34, 40, 0.78);
    --border: rgba(255, 255, 255, 0.085);
    --border-hi: rgba(255, 255, 255, 0.16);
    --text: #f3f1ed;
    --muted: #9b9995;
    --subtle: #696763;
    --accent: #e8a87c;
    --accent-soft: rgba(232, 168, 124, 0.14);
    --ok: #5ec28e;
    --err: #e56b6f;
  }
  * { box-sizing: border-box; }
  body {
    margin: 0;
    min-height: 100vh;
    font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", "Segoe UI", system-ui, sans-serif;
    background:
      radial-gradient(640px 420px at 14% -4%, rgba(232, 168, 124, 0.11), transparent 65%),
      radial-gradient(520px 380px at 88% 8%, rgba(164, 152, 200, 0.08), transparent 60%),
      var(--bg);
    color: var(--text);
    -webkit-font-smoothing: antialiased;
  }
  .wrap { max-width: 1020px; margin: 0 auto; padding: 28px 20px 56px; }
  .header { display: flex; align-items: baseline; justify-content: space-between; gap: 16px; flex-wrap: wrap; margin-bottom: 18px; }
  h1 { margin: 0; font-size: 24px; font-weight: 600; letter-spacing: -0.02em; display: flex; align-items: center; gap: 10px; }
  .dot { width: 9px; height: 9px; border-radius: 50%; background: var(--ok); box-shadow: 0 0 12px rgba(94, 194, 142, 0.7); display: inline-block; }
  .sub { color: var(--muted); font-size: 12.5px; line-height: 1.5; }
  .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(310px, 1fr)); gap: 16px; }
  .card {
    background: var(--glass);
    backdrop-filter: blur(24px) saturate(140%);
    -webkit-backdrop-filter: blur(24px) saturate(140%);
    border: 1px solid var(--border);
    border-radius: 22px;
    padding: 18px 20px;
    margin-bottom: 16px;
    box-shadow: 0 12px 32px rgba(0, 0, 0, 0.28), inset 0 1px 0 rgba(255, 255, 255, 0.06);
    transition: border-color 0.2s ease, transform 0.2s ease;
  }
  .card:hover { border-color: var(--border-hi); }
  .card h2 {
    margin: 0 0 12px; font-size: 13px; font-weight: 600;
    letter-spacing: 0.02em; color: var(--muted); text-transform: uppercase;
  }
  .row { display: flex; gap: 10px; align-items: center; flex-wrap: wrap; }
  input, select, textarea {
    width: 100%; background: rgba(12, 12, 14, 0.72); color: var(--text);
    border: 1px solid var(--border); border-radius: 14px;
    padding: 10px 13px; font-size: 13px; outline: none;
    transition: border-color 0.18s ease, box-shadow 0.18s ease;
  }
  input:focus, select:focus, textarea:focus {
    border-color: rgba(232, 168, 124, 0.55);
    box-shadow: 0 0 0 3px rgba(232, 168, 124, 0.12);
  }
  button {
    background: var(--accent); color: #1a1410; border: 0; border-radius: 13px;
    padding: 9px 15px; font-weight: 600; cursor: pointer; font-size: 13px;
    transition: transform 0.14s ease, filter 0.14s ease, background 0.14s ease;
  }
  button:hover { filter: brightness(1.06); }
  button:active { transform: scale(0.97); }
  button.sec {
    background: rgba(255, 255, 255, 0.07); color: var(--text);
    border: 1px solid var(--border);
  }
  button.sec:hover { background: rgba(255, 255, 255, 0.12); }
  button.danger {
    background: rgba(229, 107, 111, 0.14); color: #f6a4a7;
    border: 1px solid rgba(229, 107, 111, 0.28);
  }
  button:disabled { opacity: 0.45; cursor: not-allowed; }
  .mono {
    font-family: "JetBrains Mono", ui-monospace, SFMono-Regular, monospace;
    font-size: 12px; word-break: break-all; color: #cbc7bf;
    background: rgba(10, 10, 12, 0.55); padding: 10px 12px;
    border-radius: 13px; border: 1px solid var(--border);
  }
  .dropzone {
    border: 1.5px dashed rgba(255, 255, 255, 0.16); border-radius: 16px;
    padding: 26px 16px; text-align: center; cursor: pointer;
    color: var(--muted); font-size: 13px;
    background: rgba(255, 255, 255, 0.02);
    transition: border-color .18s, background .18s, transform .18s; margin: 10px 0;
  }
  .dropzone:hover, .dropzone.over {
    border-color: var(--accent); background: var(--accent-soft); color: var(--text);
  }
  .item { border-top: 1px solid var(--border); padding: 12px 0; font-size: 13px; }
  .item:first-child { border-top: 0; padding-top: 0; }
  .badge {
    display: inline-flex; align-items: center; padding: 2px 9px;
    border-radius: 999px; font-size: 11px; font-weight: 500;
    background: var(--accent-soft); color: var(--accent);
  }
  .badge.in { background: rgba(94, 194, 142, 0.14); color: var(--ok); }
  .thumb {
    display: block; max-width: 100%; max-height: 180px; border-radius: 13px;
    margin-top: 8px; border: 1px solid var(--border); object-fit: cover;
  }
  .toast {
    position: fixed; bottom: 24px; right: 24px;
    background: rgba(28, 28, 33, 0.92); backdrop-filter: blur(16px);
    color: var(--text); border: 1px solid var(--border-hi);
    padding: 11px 16px; border-radius: 14px; display: none;
    box-shadow: 0 12px 32px rgba(0, 0, 0, .48); z-index: 99; max-width: 380px;
    font-size: 13px;
  }
  label.pill {
    display: inline-flex; align-items: center; gap: 7px;
    font-size: 12.5px; color: var(--text); cursor: pointer;
    padding: 6px 12px; border-radius: 999px;
    background: rgba(255, 255, 255, 0.05); border: 1px solid var(--border);
    transition: border-color 0.16s, background 0.16s;
  }
  label.pill:hover { border-color: var(--border-hi); background: rgba(255, 255, 255, 0.08); }
  label.pill input { width: auto; accent-color: var(--accent); margin: 0; }
</style>
</head>
<body>
<div class="wrap">
  <div class="header">
    <h1><span class="dot"></span> LinkDrop</h1>
    <div class="sub" id="statusLine">正在加载状态...</div>
  </div>
  <div id="emptyPeersAlert" class="card" style="display:none;border-color:rgba(232,168,124,0.45);background:rgba(232,168,124,0.09);">
    <div style="font-weight:600;color:var(--accent);margin-bottom:4px;">尚未添加手机设备，电脑截图/复制暂不会自动推送</div>
    <div class="sub">请在手机 LinkDrop「设备」页点击本电脑卡片的「双向配对」，或在下方「已配对设备」中粘贴手机设置页的配对链接。</div>
  </div>

  <div class="card">
    <h2>配对与富媒体剪贴板自动同步</h2>
    <div class="mono" id="pairUri" style="margin-bottom:12px;"></div>
    <div class="row">
      <button onclick="copyPairUri()">复制配对链接</button>
      <label class="pill">
        <input type="checkbox" id="autoClipChk" onchange="updateAutoSettings()" />
        自动同步文字
      </label>
      <label class="pill">
        <input type="checkbox" id="autoImgChk" onchange="updateAutoSettings()" />
        自动同步截图 / 图片
      </label>
      <label class="pill">
        <input type="checkbox" id="autoFileChk" onchange="updateAutoSettings()" />
        自动同步复制的文件 (≤50MB)
      </label>
    </div>
  </div>

  <div class="grid">
    <div class="card">
      <h2>发送文件</h2>
      <select id="targetSelect" style="margin-bottom:8px;"></select>
      <div class="dropzone" id="dropzone" onclick="document.getElementById('fileInput').click()">
        拖拽任意文件到这里，或点击选择多个文件直发手机
      </div>
      <input type="file" id="fileInput" multiple style="display:none" onchange="sendFiles(this.files)" />
      <div id="uploadLog" class="sub" style="margin:6px 0 0;"></div>
    </div>

    <div class="card">
      <h2>发送剪贴板（文字 / 截图 / 文件）</h2>
      <textarea id="clipInput" rows="3" placeholder="输入或粘贴文本，或直接点右侧推送电脑当前剪贴板（支持截图与复制的文件）..."></textarea>
      <div class="row" style="margin-top:10px;">
        <button onclick="sendClip(false)">发送上方文本</button>
        <button class="sec" onclick="sendClip(true)">推送当前剪贴板</button>
      </div>
    </div>
  </div>

  <div class="card">
    <h2>已配对设备</h2>
    <div class="row" style="margin-bottom:12px;">
      <input id="addPairInput" placeholder="粘贴手机设置页的配对链接 linkdrop://pair?..." style="flex:1;min-width:220px;" />
      <button onclick="addPeer()">添加设备</button>
    </div>
    <div id="peersList"></div>
  </div>

  <div class="grid">
    <div class="card">
      <h2>剪贴板同步记录</h2>
      <div id="clipHistory"></div>
    </div>
    <div class="card">
      <h2>电脑已接收文件</h2>
      <div id="filesList"></div>
    </div>
  </div>
</div>
<div class="toast" id="toast"></div>

<script>
const CONSOLE_TOKEN = '__LINKDROP_CONSOLE_TOKEN__';
let state = null;

function consoleFetch(url, opts = {}) {
  const headers = Object.assign({}, opts.headers || {}, {
    'x-console-token': CONSOLE_TOKEN,
  });
  return fetch(url, Object.assign({}, opts, { headers }));
}

function toast(msg, isErr=false) {
  const el = document.getElementById('toast');
  el.textContent = msg;
  el.style.borderColor = isErr ? 'rgba(229,107,111,0.55)' : 'rgba(232,168,124,0.45)';
  el.style.display = 'block';
  clearTimeout(window._t);
  window._t = setTimeout(() => el.style.display = 'none', 3200);
}

function esc(s) {
  return String(s ?? '').replace(/[&<>"']/g, c => ({'&':'&amp;','<':'&lt;','>':'&gt;','"':'&quot;',"'":'&#39;'}[c]));
}

async function refresh() {
  try {
    const r = await consoleFetch('/console/state');
    state = await r.json();
    render();
  } catch (e) {}
}

function render() {
  if (!state) return;
  document.getElementById('statusLine').textContent =
    `${state.deviceName} · ${state.preferredIp}:${state.port} · 引擎 ${state.clipboardBackend} · 保存至 ${state.saveDir}`;
  document.getElementById('pairUri').textContent = state.pairUri;
  document.getElementById('autoClipChk').checked = !!state.autoSyncClipboard;
  document.getElementById('autoImgChk').checked = !!state.autoSyncImages;
  document.getElementById('autoFileChk').checked = !!state.autoSyncFiles;
  document.getElementById('emptyPeersAlert').style.display = state.peers.length === 0 ? 'block' : 'none';

  const sel = document.getElementById('targetSelect');
  const prevVal = sel.value;
  sel.innerHTML = state.peers.length === 0
    ? '<option value="">请先配对手机设备</option>'
    : state.peers.map(p => `<option value="${esc(p.id)}">${esc(p.name)} (${esc(p.host)}:${p.port})</option>`).join('');
  if (prevVal && state.peers.some(p => p.id === prevVal)) sel.value = prevVal;

  const peersEl = document.getElementById('peersList');
  if (state.peers.length === 0) {
    peersEl.innerHTML = '<div class="sub">暂无设备：在手机 LinkDrop 里粘贴上方配对链接即可自动双向同步。</div>';
  } else {
    peersEl.innerHTML = state.peers.map(p => `
      <div class="item">
        <div class="row" style="justify-content:space-between;">
          <div>
            <strong>${esc(p.name)}</strong>
            <span class="badge" style="margin-left:6px;">${esc(p.platform)}</span>
            <span class="sub" style="margin-left:8px;font-family:ui-monospace,monospace;">${esc(p.host)}:${p.port}</span>
          </div>
          <div class="row">
            <label class="pill"><input type="checkbox" ${p.permissions.sendClipboard?'checked':''} onchange="setPerm('${esc(p.id)}','sendClipboard',this.checked)"> 推给它</label>
            <label class="pill"><input type="checkbox" ${p.permissions.receiveClipboard?'checked':''} onchange="setPerm('${esc(p.id)}','receiveClipboard',this.checked)"> 收它的</label>
            <button class="danger" onclick="delPeer('${esc(p.id)}')">删除</button>
          </div>
        </div>
      </div>`).join('');
  }

  const ch = document.getElementById('clipHistory');
  ch.innerHTML = state.clipboardHistory.length === 0
    ? '<div class="sub">暂无剪贴板记录</div>'
    : state.clipboardHistory.map(c => {
        const badgeCls = c.isIncoming ? 'badge in' : 'badge';
        const kindTag = c.isImage ? '图片' : (c.isFile ? '文件' : '文本');
        const bodyHtml = c.isImage
          ? `<img class="thumb" src="/console/clip-image/${encodeURIComponent(c.id)}?ct=${encodeURIComponent(CONSOLE_TOKEN)}" alt="${esc(c.fileName || 'image')}" /><div class="sub" style="margin-top:6px;">${esc(c.fileName || c.text)}</div>`
          : (c.isFile
              ? `<div style="margin-top:6px;font-weight:600;">${esc(c.fileName || c.text)}</div><div class="sub" style="font-family:ui-monospace,monospace;">${esc(c.savedPath || '')}</div>`
              : `<div style="margin-top:6px;white-space:pre-wrap;word-break:break-word;line-height:1.5;">${esc(c.text)}</div>`);
        return `
          <div class="item">
            <div class="row" style="justify-content:space-between;">
              <div class="row" style="gap:6px;">
                <span class="${badgeCls}">${c.isIncoming ? '来自 ' : '发自 '}${esc(c.originDeviceName)}</span>
                <span class="badge">${kindTag}</span>
              </div>
              <button class="sec" style="padding:4px 10px;font-size:12px;" onclick="copyClipItem('${esc(c.id)}')">写入本机剪贴板</button>
            </div>
            ${bodyHtml}
          </div>`;
      }).join('');

  const fl = document.getElementById('filesList');
  fl.innerHTML = state.receivedFiles.length === 0
    ? '<div class="sub">暂无已接收文件</div>'
    : state.receivedFiles.map(f => `
      <div class="item">
        <div><strong>${esc(f.fileName)}</strong> <span class="badge" style="margin-left:6px;">${(f.bytes/1024).toFixed(1)} KB</span></div>
        <div class="sub" style="margin-top:4px;font-family:ui-monospace,monospace;">来自 ${esc(f.senderName)} → ${esc(f.savedPath)}</div>
      </div>`).join('');
}

async function copyPairUri() {
  if (!state) return;
  await navigator.clipboard.writeText(state.pairUri);
  toast('已复制电脑配对链接');
}

async function copyClipItem(id) {
  const r = await consoleFetch(`/console/copy-clip/${encodeURIComponent(id)}`, { method: 'POST' });
  const j = await r.json();
  if (j.ok) toast(`已将${j.kind || '内容'}写入电脑剪贴板，可直接 Ctrl+V 粘贴`);
  else toast(j.error || '写入失败', true);
}

async function addPeer() {
  const pairUri = document.getElementById('addPairInput').value.trim();
  if (!pairUri) return toast('请粘贴手机设置页的配对链接', true);
  const r = await consoleFetch('/console/peers', {
    method: 'POST', headers: {'content-type':'application/json'},
    body: JSON.stringify({ pairUri })
  });
  const j = await r.json();
  if (j.ok) {
    document.getElementById('addPairInput').value = '';
    toast(j.online ? `添加成功，设备在线 (${j.latencyMs}ms)` : '已添加（设备暂未响应，请确认手机端已打开）');
    refresh();
  } else {
    toast(j.error || '添加失败', true);
  }
}

async function setPerm(id, key, val) {
  await consoleFetch(`/console/peers/${encodeURIComponent(id)}/perms`, {
    method: 'POST', headers: {'content-type':'application/json'},
    body: JSON.stringify({ [key]: val })
  });
  refresh();
}

async function delPeer(id) {
  await consoleFetch(`/console/peers/${encodeURIComponent(id)}`, { method: 'DELETE' });
  refresh();
}

async function updateAutoSettings() {
  const enabled = document.getElementById('autoClipChk').checked;
  const images = document.getElementById('autoImgChk').checked;
  const files = document.getElementById('autoFileChk').checked;
  await consoleFetch('/console/settings/auto-clip', {
    method: 'POST', headers: {'content-type':'application/json'},
    body: JSON.stringify({ enabled, images, files })
  });
  toast('已更新自动同步策略');
}

async function sendClip(fromSystem) {
  const peerId = document.getElementById('targetSelect').value || null;
  const text = fromSystem ? '' : document.getElementById('clipInput').value;
  const r = await consoleFetch('/console/send-clipboard', {
    method: 'POST', headers: {'content-type':'application/json'},
    body: JSON.stringify({ text, fromSystem, peerId })
  });
  const j = await r.json();
  if (j.ok) {
    if (!fromSystem) document.getElementById('clipInput').value = '';
    toast(`已推送${j.kind || '剪贴板'}到 ${j.sent} 台设备`);
    refresh();
  } else {
    toast(j.error || '发送失败', true);
  }
}

async function sendFiles(fileList) {
  const peerId = document.getElementById('targetSelect').value;
  if (!peerId) return toast('请先选择目标设备', true);
  const log = document.getElementById('uploadLog');
  let ok = 0, fail = 0;
  for (const file of fileList) {
    log.textContent = `正在发送 ${file.name} (${(file.size/1024/1024).toFixed(2)} MB)...`;
    try {
      const r = await consoleFetch('/console/send-file', {
        method: 'POST',
        headers: {
          'x-target-peer-id': peerId,
          'x-file-name': encodeURIComponent(file.name),
          'x-mime-type': file.type || 'application/octet-stream'
        },
        body: file
      });
      const j = await r.json();
      if (j.ok) ok++; else { fail++; toast(`发送 ${file.name} 失败: ${j.error}`, true); }
    } catch (e) {
      fail++; toast(`发送 ${file.name} 异常: ${e}`, true);
    }
  }
  log.textContent = `发送完成：成功 ${ok}，失败 ${fail}`;
  if (fail === 0 && ok > 0) toast(`已成功发送 ${ok} 个文件`);
  document.getElementById('fileInput').value = '';
}

const dz = document.getElementById('dropzone');
dz.addEventListener('dragover', e => { e.preventDefault(); dz.classList.add('over'); });
dz.addEventListener('dragleave', () => dz.classList.remove('over'));
dz.addEventListener('drop', e => {
  e.preventDefault(); dz.classList.remove('over');
  if (e.dataTransfer.files.length) sendFiles(e.dataTransfer.files);
});

refresh();
setInterval(refresh, 2500);
</script>
</body>
</html>
''';
