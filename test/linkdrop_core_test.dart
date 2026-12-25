import 'dart:async';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:linkdrop/models/clipboard_item.dart';
import 'package:linkdrop/models/device.dart';
import 'package:linkdrop/models/transfer_record.dart';
import 'package:linkdrop/services/clipboard_sync_service.dart';
import 'package:linkdrop/services/console_security.dart';
import 'package:linkdrop/services/linkdrop_client.dart';
import 'package:linkdrop/services/linkdrop_server.dart';
import 'package:linkdrop/services/reverse_ws_manager.dart';
import 'package:linkdrop/services/rich_clipboard_service.dart';
import 'package:linkdrop/services/storage_service.dart';
import 'package:linkdrop/services/tailscale_discovery.dart';
import 'package:linkdrop/state/app_controller.dart';
import 'package:path/path.dart' as p;

void main() {
  group('PeerDevice & Pairing URI', () {
    test('builds and parses pairing URI roundtrip with Tailscale IP', () {
      final uri = PeerDevice.buildPairingUri(
        id: 'dev-win-1',
        name: 'Windows 笔记本',
        host: '100.64.10.20',
        port: 53320,
        token: 'SecretToken99',
        platform: DevicePlatform.windows,
      );

      final parsed = PeerDevice.parsePairingUri(uri);
      expect(parsed, isNotNull);
      expect(parsed!.id, 'dev-win-1');
      expect(parsed.name, 'Windows 笔记本');
      expect(parsed.host, '100.64.10.20');
      expect(parsed.port, 53320);
      expect(parsed.token, 'SecretToken99');
      expect(parsed.platform, DevicePlatform.windows);
      expect(parsed.isTailscale, isTrue);
    });

    test('correctly distinguishes Tailscale CGNAT IPs vs LAN IPs', () {
      expect(PeerDevice.isTailscaleIp('100.64.0.1'), isTrue);
      expect(PeerDevice.isTailscaleIp('100.64.10.20'), isTrue);
      expect(PeerDevice.isTailscaleIp('100.127.255.254'), isTrue);
      expect(PeerDevice.isTailscaleIp('100.63.0.1'), isFalse);
      expect(PeerDevice.isTailscaleIp('100.128.0.1'), isFalse);
      expect(PeerDevice.isTailscaleIp('192.168.1.10'), isFalse);
    });
  });

  group('Filename Sanitization', () {
    test('strips traversal paths and illegal characters', () {
      expect(
        LinkDropServer.sanitizeFileName('../../etc/passwd'),
        'passwd',
      );
      expect(
        LinkDropServer.sanitizeFileName(r'C:\Users\ASUS\report:final?.pdf'),
        'report_final_.pdf',
      );
      expect(
        LinkDropServer.sanitizeFileName(Uri.encodeComponent('我的照片 01.jpg')),
        '我的照片 01.jpg',
      );
    });
  });

  group('Tailscale Discovery Parser', () {
    test('parses peers from tailscale status --json', () {
      const sample = '''
      {
        "Peer": {
          "node1": {
            "ID": "n1",
            "HostName": "win-laptop",
            "OS": "windows",
            "Online": true,
            "Relay": "tx-cn",
            "TailscaleIPs": ["100.64.10.20", "fd7a::1"]
          },
          "node2": {
            "ID": "n2",
            "HostName": "iphone",
            "OS": "iOS",
            "Online": false,
            "Relay": "",
            "TailscaleIPs": ["100.77.128.23"]
          }
        }
      }
      ''';
      final peers = TailscaleDiscovery.parseTailscaleStatusJson(sample);
      expect(peers.length, 2);
      expect(peers.first.hostName, 'win-laptop');
      expect(peers.first.ipv4, '100.64.10.20');
      expect(peers.first.platform, DevicePlatform.windows);
      expect(peers.first.online, isTrue);
      expect(peers.first.relay, 'tx-cn');
      expect(peers.last.platform, DevicePlatform.ios);
    });
  });

  group('End-to-End LinkDropServer & LinkDropClient', () {
    late Directory tempRoot;
    late Directory saveDir;
    late LinkDropServer server;
    late LinkDropClient client;
    late int boundPort;
    final receivedClipboards = <ClipboardEntry>[];
    final pairedPeers = <PeerDevice>[];
    final completedFiles = <Map<String, Object?>>[];
    final receivedOffers = <IncomingFileOffer>[];
    var permissionsBySender = <String, DevicePermissions>{};
    var imageMuteUntilMs = 0;

    setUp(() async {
      tempRoot = await Directory.systemTemp.createTemp('linkdrop_test_');
      saveDir = Directory(p.join(tempRoot.path, 'received'));
      receivedClipboards.clear();
      pairedPeers.clear();
      completedFiles.clear();
      receivedOffers.clear();
      imageMuteUntilMs = 0;
      permissionsBySender = {
        'sender-ok': const DevicePermissions(
          allowReceiveFiles: true,
          receiveClipboard: true,
        ),
        'sender-blocked': const DevicePermissions(
          allowReceiveFiles: false,
          receiveClipboard: false,
        ),
      };

      server = LinkDropServer(
        configProvider: () => LinkDropServerConfig(
          deviceId: 'receiver-pc',
          deviceName: 'Test Linux PC',
          platform: DevicePlatform.linux,
          token: 'top-secret-token',
          saveDirectory: saveDir.path,
          port: 0,
          imageMuteUntilMs: imageMuteUntilMs,
        ),
        permissionLookup: (senderId) =>
            permissionsBySender[senderId] ?? const DevicePermissions(),
        onFileOfferReceived: (offer) {
          receivedOffers.add(offer);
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
        }) {
          completedFiles.add({
            'fileName': fileName,
            'mimeType': mimeType,
            'clipKind': clipKind,
            'savedPath': savedPath,
            'localCachePath': localCachePath,
            'sha256Hex': sha256Hex,
          });
        },
        onClipboardReceived: (entry) {
          receivedClipboards.add(entry);
        },
        onPeerPaired: (peer) {
          pairedPeers.add(peer);
        },
      );
      boundPort = await server.start(bindAddress: '127.0.0.1', port: 0);
      client = LinkDropClient();
    });

    tearDown(() async {
      await server.stop();
      if (await tempRoot.exists()) {
        await tempRoot.delete(recursive: true);
      }
    });

    test('probes online server info', () async {
      final peer = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );
      final probe = await client.probe(peer);
      expect(probe.online, isTrue);
      expect(probe.remoteInfo?['deviceName'], 'Test Linux PC');
    });

    test('streams file upload, enforces token & per-device permissions',
        () async {
      final srcFile = File(p.join(tempRoot.path, 'hello_中文.txt'));
      final content = List.generate(4096, (i) => 'LinkDrop line $i\n').join();
      await srcFile.writeAsString(content);

      final peerOk = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );

      // 1. Authorized upload succeeds and preserves exact contents.
      final okRes = await client.sendFile(
        target: peerOk,
        senderId: 'sender-ok',
        senderName: 'Android Phone',
        filePath: srcFile.path,
        fileName: 'hello_中文.txt',
      );
      expect(okRes.ok, isTrue, reason: okRes.error);
      expect(okRes.savedPath, isNotNull);
      expect(await File(okRes.savedPath!).readAsString(), content);

      // 2. Wrong token gets 401 rejected.
      final badTokenRes = await client.sendFile(
        target: peerOk.copyWith(token: 'wrong-token'),
        senderId: 'sender-ok',
        senderName: 'Android Phone',
        filePath: srcFile.path,
        fileName: 'hello_中文.txt',
      );
      expect(badTokenRes.ok, isFalse);
      expect(badTokenRes.error, contains('401'));

      // 3. Disallowed sender gets 403 rejected.
      final blockedRes = await client.sendFile(
        target: peerOk,
        senderId: 'sender-blocked',
        senderName: 'Blocked Phone',
        filePath: srcFile.path,
        fileName: 'hello_中文.txt',
      );
      expect(blockedRes.ok, isFalse);
      expect(blockedRes.error, contains('403'));
    });

    test('syncs clipboard with permission check and self-origin loop guard',
        () async {
      final peer = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );

      // Allowed sender pushes clipboard.
      final entry = ClipboardEntry.create(
        originDeviceId: 'sender-ok',
        originDeviceName: 'Android Phone',
        text: 'https://tailscale.com',
      );
      final res = await client.sendClipboard(target: peer, entry: entry);
      expect(res.ok, isTrue);
      expect(receivedClipboards.length, 1);
      expect(receivedClipboards.first.text, 'https://tailscale.com');

      // Blocked sender is rejected with 403.
      final blocked = ClipboardEntry.create(
        originDeviceId: 'sender-blocked',
        originDeviceName: 'Blocked',
        text: 'secret',
      );
      final resBlocked =
          await client.sendClipboard(target: peer, entry: blocked);
      expect(resBlocked.ok, isFalse);
      expect(receivedClipboards.length, 1);

      // Self-origin entry is silently ignored to prevent loops.
      final selfEcho = ClipboardEntry.create(
        originDeviceId: 'receiver-pc',
        originDeviceName: 'Test Linux PC',
        text: 'echo',
      );
      final resSelf = await client.sendClipboard(target: peer, entry: selfEcho);
      expect(resSelf.ok, isTrue);
      expect(receivedClipboards.length, 1);
    });

    test('supports authorized reverse pairing via /api/v1/pair', () async {
      final peer = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );

      final res = await client.pairWith(
        target: peer,
        selfId: 'android-1',
        selfName: 'My Android',
        selfHost: '100.64.10.30',
        selfPort: 53320,
        selfToken: 'phone-token',
        selfPlatform: DevicePlatform.android,
      );
      expect(res.ok, isTrue);
      expect(pairedPeers.length, 1);
      expect(pairedPeers.first.host, '100.64.10.30');
      expect(pairedPeers.first.token, 'phone-token');
      expect(pairedPeers.first.permissions.sendClipboard, isTrue);
      expect(pairedPeers.first.permissions.receiveClipboard, isTrue);
    });

    test(
        'propagates clipKind=clipboard_image, local preview path, and sha256Hex in onFileCompleted',
        () async {
      // Minimal valid 1x1 PNG bytes
      const pngBytes = <int>[
        0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
        0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
        0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4,
        0x89, 0x00, 0x00, 0x00, 0x0A, 0x49, 0x44, 0x41,
        0x54, 0x78, 0x9C, 0x63, 0x00, 0x01, 0x00, 0x00,
        0x05, 0x00, 0x01, 0x0D, 0x0A, 0x2D, 0xB4, 0x00,
        0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE,
        0x42, 0x60, 0x82,
      ];
      final imgFile = File(p.join(tempRoot.path, 'clip_shot.png'));
      await imgFile.writeAsBytes(pngBytes);
      final expectedSha = sha256.convert(pngBytes).toString();

      final peer = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );

      final res = await client.sendFile(
        target: peer,
        senderId: 'sender-ok',
        senderName: 'Linux PC',
        filePath: imgFile.path,
        fileName: 'clip_shot.png',
        mimeType: 'image/png',
        clipKind: 'clipboard_image',
      );
      expect(res.ok, isTrue, reason: res.error);
      expect(completedFiles.length, 1);
      final ev = completedFiles.first;
      expect(ev['clipKind'], 'clipboard_image');
      expect(ev['sha256Hex'], expectedSha);
      final previewPath = ev['localCachePath'] as String?;
      expect(previewPath, isNotNull);
      expect(await File(previewPath!).exists(), isTrue);

      final sig1 = await RichClipboardService.computeFileListSignature([imgFile.path]);
      final sig2 = await RichClipboardService.computeFileListSignature([imgFile.path]);
      expect(sig1, sig2);
      expect(sig1.length, 64);

      try {
        await File(previewPath).delete();
      } catch (_) {}
    });

    test('supports metadata-only file offer and authenticated pull download',
        () async {
      final srcFile = File(p.join(tempRoot.path, 'offer_doc.pdf'));
      final payload = List.generate(2048, (i) => 'Offer line $i\n').join();
      await srcFile.writeAsString(payload);
      final expectedSha = sha256.convert(await srcFile.readAsBytes()).toString();

      final offerId = server.registerOutgoingOffer(
        filePath: srcFile.path,
        fileName: 'offer_doc.pdf',
        mimeType: 'application/pdf',
      );
      final peer = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );
      final offer = IncomingFileOffer(
        offerId: offerId,
        senderId: 'sender-ok',
        senderName: 'Linux PC',
        senderHost: '127.0.0.1',
        senderPort: boundPort,
        senderToken: 'top-secret-token',
        fileName: 'offer_doc.pdf',
        fileSize: await srcFile.length(),
        mimeType: 'application/pdf',
        clipKind: 'clipboard_file',
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );

      final sendRes = await client.sendFileOffer(target: peer, offer: offer);
      expect(sendRes.ok, isTrue, reason: sendRes.error);
      expect(receivedOffers.length, 1);
      expect(receivedOffers.first.fileName, 'offer_doc.pdf');

      final pulledPath = p.join(tempRoot.path, 'pulled_offer_doc.pdf');
      final dl = await client.downloadFileOffer(
        offer: receivedOffers.first,
        destPath: pulledPath,
      );
      expect(dl.ok, isTrue, reason: dl.error);
      expect(dl.sha256Hex, expectedSha);
      expect(await File(pulledPath).readAsString(), payload);
    });

    test('ignores clipboard_image when imageMuteUntilMs is active', () async {
      imageMuteUntilMs =
          DateTime.now().add(const Duration(minutes: 30)).millisecondsSinceEpoch;
      final imgFile = File(p.join(tempRoot.path, 'muted_shot.png'));
      await imgFile.writeAsBytes(const [1, 2, 3, 4, 5, 6, 7, 8]);

      final peer = PeerDevice(
        id: 'receiver-pc',
        name: 'Test Linux PC',
        host: '127.0.0.1',
        port: boundPort,
        token: 'top-secret-token',
      );

      final res = await client.sendFile(
        target: peer,
        senderId: 'sender-ok',
        senderName: 'Linux PC',
        filePath: imgFile.path,
        fileName: 'muted_shot.png',
        mimeType: 'image/png',
        clipKind: 'clipboard_image',
      );
      expect(res.ok, isTrue);
      expect(res.ignoredReason, 'image_muted');
      expect(completedFiles, isEmpty);
    });
  });

  group('ClipboardSyncService anti-loop protection', () {
    test('copyLocallyWithoutBroadcast & applyRemoteClipboard never echo back',
        () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      var mockClipboardText = '';
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          final args = call.arguments as Map<dynamic, dynamic>;
          mockClipboardText = (args['text'] as String?) ?? '';
          return null;
        }
        if (call.method == 'Clipboard.getData') {
          return <String, dynamic>{'text': mockClipboardText};
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null);
        HttpOverrides.global = null;
      });

      final emitted = <String>[];
      final svc = ClipboardSyncService(
        pollInterval: const Duration(hours: 1),
        onLocalClipboardChanged: (text, _) async {
          emitted.add(text);
        },
      );
      svc.start();
      addTearDown(svc.dispose);

      // 1. In-app copy of received item must never trigger outgoing broadcast.
      await svc.copyLocallyWithoutBroadcast('/Downloads/LinkDrop/from_phone.pdf');
      expect(mockClipboardText, '/Downloads/LinkDrop/from_phone.pdf');
      await svc.pollNow();
      expect(emitted, isEmpty);

      // 2. Incoming remote clipboard must never echo back.
      final remote = ClipboardEntry.create(
        originDeviceId: 'phone-1',
        originDeviceName: 'Xiaomi 14',
        text: 'hello from phone',
        isIncoming: true,
      );
      await svc.applyRemoteClipboard(remote);
      expect(mockClipboardText, 'hello from phone');
      await svc.pollNow();
      expect(emitted, isEmpty);

      // 3. Genuine external user copy MUST still broadcast once.
      mockClipboardText = 'genuine new local copy';
      await svc.pollNow();
      await svc.pollNow();
      expect(emitted, ['genuine new local copy']);

      // 4. Pausing in background & resuming preserves _lastSeenHash and pushes new copy.
      svc.setBackgroundPaused(true);
      mockClipboardText = 'copied in another app';
      svc.setBackgroundPaused(false);
      await svc.pollNow();
      expect(emitted, ['genuine new local copy', 'copied in another app']);

      // 5. Device-local Android content:// URIs (e.g. MediaStore image clips) must never broadcast.
      mockClipboardText = 'content://media/external/images/media/1000052558';
      await svc.pollNow();
      expect(emitted, ['genuine new local copy', 'copied in another app']);
    });

    test('RichClipboardService.computeFileSha256 matches file digest',
        () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_sha_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final f = File(p.join(dir.path, 'sample.txt'));
      await f.writeAsString('anti-loop test payload');
      final expected = sha256.convert(await f.readAsBytes()).toString();
      expect(await RichClipboardService.computeFileSha256(f.path), expected);
    });
  });

  group('Security hardening (Console CSRF/DNS-rebinding & CORS & Peer host binding)', () {
    test('LinkDropSecurity.generateSecureToken & constantTimeEquals', () {
      final t1 = LinkDropSecurity.generateSecureToken(length: 24);
      final t2 = LinkDropSecurity.generateSecureToken(length: 24);
      expect(t1.length, 24);
      expect(t1, isNot(t2));
      expect(LinkDropSecurity.constantTimeEquals(t1, t1), isTrue);
      expect(LinkDropSecurity.constantTimeEquals(t1, t2), isFalse);
      expect(LinkDropSecurity.constantTimeEquals('abc', 'abcd'), isFalse);
    });

    test('isSafeConsoleRequest blocks DNS rebinding, cross-origin CSRF, and remote IPs', () {
      const secret = 'session-secret-token-123';
      // Valid localhost request with matching Host, Origin, Sec-Fetch-Site, and token.
      expect(
        LinkDropSecurity.isSafeConsoleRequest(
          remoteAddress: '127.0.0.1',
          port: 53320,
          hostHeader: '127.0.0.1:53320',
          originHeader: 'http://127.0.0.1:53320',
          secFetchSite: 'same-origin',
          providedConsoleToken: secret,
          expectedConsoleToken: secret,
        ),
        isTrue,
      );
      // Reject non-loopback remote IP.
      expect(
        LinkDropSecurity.isSafeConsoleRequest(
          remoteAddress: '100.64.1.2',
          port: 53320,
          hostHeader: '127.0.0.1:53320',
          providedConsoleToken: secret,
          expectedConsoleToken: secret,
        ),
        isFalse,
      );
      // Reject DNS rebinding Host header.
      expect(
        LinkDropSecurity.isSafeConsoleRequest(
          remoteAddress: '127.0.0.1',
          port: 53320,
          hostHeader: 'evil.example:53320',
          providedConsoleToken: secret,
          expectedConsoleToken: secret,
        ),
        isFalse,
      );
      // Reject malicious website Origin header.
      expect(
        LinkDropSecurity.isSafeConsoleRequest(
          remoteAddress: '127.0.0.1',
          port: 53320,
          hostHeader: '127.0.0.1:53320',
          originHeader: 'https://evil.example',
          providedConsoleToken: secret,
          expectedConsoleToken: secret,
        ),
        isFalse,
      );
      // Reject cross-site Sec-Fetch-Site.
      expect(
        LinkDropSecurity.isSafeConsoleRequest(
          remoteAddress: '127.0.0.1',
          port: 53320,
          hostHeader: '127.0.0.1:53320',
          secFetchSite: 'cross-site',
          providedConsoleToken: secret,
          expectedConsoleToken: secret,
        ),
        isFalse,
      );
      // Reject missing or wrong X-Console-Token.
      expect(
        LinkDropSecurity.isSafeConsoleRequest(
          remoteAddress: '127.0.0.1',
          port: 53320,
          hostHeader: '127.0.0.1:53320',
          originHeader: 'http://127.0.0.1:53320',
          secFetchSite: 'same-origin',
          providedConsoleToken: 'wrong-token',
          expectedConsoleToken: secret,
        ),
        isFalse,
      );
    });

    test('LinkDropServer omits wildcard CORS and binds permissions to remote host', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_sec_srv_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final secServer = LinkDropServer(
        configProvider: () => LinkDropServerConfig(
          deviceId: 'sec-host',
          deviceName: 'Sec Host',
          platform: DevicePlatform.linux,
          token: 'strong-secret-token-99',
          saveDirectory: dir.path,
          port: 0,
        ),
        permissionLookup: (_) => const DevicePermissions(),
        peerPermissionLookup: (senderId, remoteHost) {
          // Simulate blocking requests originating from 127.0.0.1 even if senderId is spoofed.
          if (remoteHost == '127.0.0.1') {
            return const DevicePermissions(
              allowReceiveFiles: false,
              receiveClipboard: false,
            );
          }
          return const DevicePermissions();
        },
      );
      final port = await secServer.start(bindAddress: '127.0.0.1', port: 0);
      addTearDown(secServer.stop);

      // 1. Verify Access-Control-Allow-Origin is NOT present on /api/v1/info.
      final httpClient = HttpClient();
      addTearDown(() => httpClient.close(force: true));
      final req = await httpClient.getUrl(Uri.parse('http://127.0.0.1:$port/api/v1/info'));
      final resp = await req.close();
      await resp.drain<void>();
      expect(resp.statusCode, 200);
      expect(resp.headers.value('access-control-allow-origin'), isNull);

      // 2. Verify blocked host cannot bypass clipboard block by spoofing a brand-new senderId.
      final ldClient = LinkDropClient();
      final res = await ldClient.sendClipboard(
        target: PeerDevice(
          id: 'sec-host',
          name: 'Sec Host',
          host: '127.0.0.1',
          port: port,
          token: 'strong-secret-token-99',
        ),
        entry: ClipboardEntry.create(
          originDeviceId: 'brand-new-spoofed-id',
          originDeviceName: 'Spoofer',
          text: 'should be blocked',
          isIncoming: false,
        ),
      );
      expect(res.ok, isFalse);
      expect(res.error, contains('disabled'));
    });

    test('ReverseWsManager enables PC -> Phone clipboard, file offer, and image pull over outbound WS', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_rws_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final shotFile = File(p.join(dir.path, 'shot.png'));
      final shotBytes = <int>[137, 80, 78, 71, 13, 10, 26, 10, 1, 2, 3, 4];
      await shotFile.writeAsBytes(shotBytes);

      final connectedCompleter = Completer<void>();
      final pcServer = LinkDropServer(
        configProvider: () => LinkDropServerConfig(
          deviceId: 'pc-host',
          deviceName: 'Linux PC',
          platform: DevicePlatform.linux,
          token: 'rws-secret-token-2026',
          saveDirectory: dir.path,
          port: 0,
        ),
        permissionLookup: (_) => const DevicePermissions(),
        onPeerWsConnectionChanged: (peerId, connected) {
          if (peerId == 'phone-behind-clash' &&
              connected &&
              !connectedCompleter.isCompleted) {
            connectedCompleter.complete();
          }
        },
      );
      final port = await pcServer.start(bindAddress: '127.0.0.1', port: 0);
      addTearDown(pcServer.stop);

      final gotClip = Completer<ClipboardEntry>();
      final gotOffer = Completer<IncomingFileOffer>();
      final gotImage = Completer<IncomingFileOffer>();

      final phoneWs = ReverseWsManager(
        selfIdProvider: () => 'phone-behind-clash',
        selfNameProvider: () => 'Xiaomi 14',
        selfPlatformProvider: () => DevicePlatform.android,
        onClipboard: (_, entry) async {
          if (!gotClip.isCompleted) gotClip.complete(entry);
        },
        onFileOffer: (_, offer) async {
          if (!gotOffer.isCompleted) gotOffer.complete(offer);
        },
        onImagePush: (_, offer) async {
          if (!gotImage.isCompleted) gotImage.complete(offer);
        },
      );
      addTearDown(phoneWs.dispose);

      phoneWs.syncPeers([
        PeerDevice(
          id: 'pc-host',
          name: 'Linux PC',
          host: '127.0.0.1',
          port: port,
          token: 'rws-secret-token-2026',
          platform: DevicePlatform.linux,
        ),
      ]);

      await connectedCompleter.future.timeout(const Duration(seconds: 5));
      expect(pcServer.isPeerConnectedViaWs('phone-behind-clash'), isTrue);

      // 1. Reverse clipboard push
      final clip = ClipboardEntry.create(
        originDeviceId: 'pc-host',
        originDeviceName: 'Linux PC',
        text: 'hello over reverse ws',
        isIncoming: false,
      );
      expect(
        pcServer.sendWsEventToPeer('phone-behind-clash', {
          'type': 'clipboard',
          'payload': clip.toJson(),
        }),
        isTrue,
      );
      final rxClip = await gotClip.future.timeout(const Duration(seconds: 5));
      expect(rxClip.text, 'hello over reverse ws');

      // 2. Reverse file offer push
      final fileOfferId = pcServer.registerOutgoingOffer(
        filePath: shotFile.path,
        fileName: 'report.pdf',
        mimeType: 'application/pdf',
      );
      final fileOffer = IncomingFileOffer(
        offerId: fileOfferId,
        senderId: 'pc-host',
        senderName: 'Linux PC',
        senderHost: '10.99.99.99', // Intentionally wrong IP to prove client overrides with WS peer.host!
        senderPort: 9999,
        senderToken: '',
        fileName: 'report.pdf',
        fileSize: shotBytes.length,
        mimeType: 'application/pdf',
        clipKind: 'clipboard_file',
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );
      expect(
        pcServer.sendWsEventToPeer('phone-behind-clash', {
          'type': 'file_offer',
          'payload': fileOffer.toJson(),
        }),
        isTrue,
      );
      final rxOffer = await gotOffer.future.timeout(const Duration(seconds: 5));
      expect(rxOffer.fileName, 'report.pdf');
      expect(rxOffer.senderHost, '127.0.0.1');
      expect(rxOffer.senderPort, port);

      // 3. Reverse image push + outbound pull download
      final imgOfferId = pcServer.registerOutgoingOffer(
        filePath: shotFile.path,
        fileName: 'shot.png',
        mimeType: 'image/png',
      );
      final imgOffer = IncomingFileOffer(
        offerId: imgOfferId,
        senderId: 'pc-host',
        senderName: 'Linux PC',
        senderHost: '127.0.0.1',
        senderPort: port,
        senderToken: 'rws-secret-token-2026',
        fileName: 'shot.png',
        fileSize: shotBytes.length,
        mimeType: 'image/png',
        clipKind: 'clipboard_image',
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );
      expect(
        pcServer.sendWsEventToPeer('phone-behind-clash', {
          'type': 'image_push',
          'payload': imgOffer.toJson(),
        }),
        isTrue,
      );
      final rxImg = await gotImage.future.timeout(const Duration(seconds: 5));
      final dest = p.join(dir.path, 'pulled_shot.png');
      final dl = await LinkDropClient().downloadFileOffer(
        offer: rxImg,
        destPath: dest,
      );
      expect(dl.ok, isTrue, reason: dl.error);
      expect(await File(dest).readAsBytes(), shotBytes);
    });
  });

  group('Saved file openability & display path formatting', () {
    test('isOpenableSavedPath accepts local paths & content URIs and rejects status text', () {
      expect(AppController.isOpenableSavedPath(null), isFalse);
      expect(AppController.isOpenableSavedPath(''), isFalse);
      expect(AppController.isOpenableSavedPath('已推送通知到 Xiaomi 14，等待确认接收'), isFalse);
      expect(AppController.isOpenableSavedPath('已发送接收询问'), isFalse);
      expect(
        AppController.isOpenableSavedPath('content://media/external/downloads/42'),
        isTrue,
      );
      expect(
        AppController.isOpenableSavedPath('/home/ros/Downloads/LinkDrop/test.pdf'),
        isTrue,
      );
      expect(
        AppController.isOpenableSavedPath(r'C:\Users\Alice\Downloads\test.pdf'),
        isTrue,
      );
    });

    test('formatDisplayPath renders friendly Android Download/Gallery locations', () {
      final ctrl = AppController();
      expect(
        ctrl.formatDisplayPath(
          'content://media/external/downloads/128',
          fileName: 'report.pdf',
        ),
        '下载/LinkDrop/report.pdf',
      );
      expect(
        ctrl.formatDisplayPath(
          'content://media/external/downloads/128',
        ),
        '下载/LinkDrop',
      );
      expect(
        ctrl.formatDisplayPath(
          'content://media/external/images/media/99',
          fileName: 'shot.png',
        ),
        '相册/LinkDrop/shot.png',
      );
      expect(
        ctrl.formatDisplayPath('/home/ros/Downloads/LinkDrop/a.zip'),
        '/home/ros/Downloads/LinkDrop/a.zip',
      );
    });

    test('duplicate auto-send suppression blocks identical screenshot re-broadcasts', () {
      final ctrl = AppController();
      const shotA = RichClipboardSnapshot(
        kind: RichClipboardKind.image,
        signature: 'sha-shot-a',
        imagePath: '/tmp/a.png',
      );
      const shotB = RichClipboardSnapshot(
        kind: RichClipboardKind.image,
        signature: 'sha-shot-b',
        imagePath: '/tmp/b.png',
      );
      expect(ctrl.checkAndRecordAutoSendForTest(shotA, nowMs: 1000), isTrue);
      // Same screenshot signature 2.8s later must be suppressed.
      expect(ctrl.checkAndRecordAutoSendForTest(shotA, nowMs: 3800), isFalse);
      // Different screenshot immediately allowed.
      expect(ctrl.checkAndRecordAutoSendForTest(shotB, nowMs: 4000), isTrue);
      // ShotA still suppressed within 5-minute window even after shotB intervened.
      expect(ctrl.checkAndRecordAutoSendForTest(shotA, nowMs: 5400), isFalse);
    });

    test('TransferRecord.isImageFile separates photos from regular files', () {
      TransferRecord mk(String name) => TransferRecord(
            id: name,
            fileName: name,
            peerName: 'Peer',
            direction: TransferDirection.receiving,
            totalBytes: 100,
            createdAtMs: 1,
          );
      expect(mk('screenshot_123.png').isImageFile, isTrue);
      expect(mk('MVIMG_20261223.JPG').isImageFile, isTrue);
      expect(mk('photo.heic').isImageFile, isTrue);
      expect(mk('report.pdf').isImageFile, isFalse);
      expect(mk('archive.zip').isImageFile, isFalse);
      expect(mk('config.yaml').isImageFile, isFalse);
    });

    test('deleted notification refs mark receiving TransferRecords as deleted & deleteTransferRecord removes received file safely', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_del_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final rxFile = File(p.join(dir.path, 'received.pdf'));
      await rxFile.writeAsString('temp pdf');
      final txFile = File(p.join(dir.path, 'my_original.pdf'));
      await txFile.writeAsString('do not delete');

      final ctrl = AppController();
      const shotUri = 'content://media/external/images/media/9001';
      ctrl.seedTransferForTest(
        const TransferRecord(
          id: 'tx-shot',
          fileName: 'screenshot_1.png',
          peerName: 'Linux PC',
          direction: TransferDirection.receiving,
          totalBytes: 1024,
          status: TransferStatus.completed,
          savedPath: shotUri,
          createdAtMs: 1,
        ),
      );
      ctrl.seedTransferForTest(
        TransferRecord(
          id: 'tx-rx-file',
          fileName: 'received.pdf',
          peerName: 'Linux PC',
          direction: TransferDirection.receiving,
          totalBytes: 8,
          status: TransferStatus.completed,
          savedPath: rxFile.path,
          createdAtMs: 2,
        ),
      );
      ctrl.seedTransferForTest(
        TransferRecord(
          id: 'tx-send-file',
          fileName: 'my_original.pdf',
          peerName: 'Phone',
          direction: TransferDirection.sending,
          totalBytes: 13,
          status: TransferStatus.completed,
          savedPath: txFile.path,
          createdAtMs: 3,
        ),
      );

      // 1. Notification / Gallery delete marks transfer record as deleted.
      expect(ctrl.markTransfersDeletedForTest([shotUri]), isTrue);
      final shotRec = ctrl.transfers.firstWhere((t) => t.id == 'tx-shot');
      expect(shotRec.status, TransferStatus.deleted);

      // 2. Swiping/deleting received file deletes local file and removes record.
      final rxRec = ctrl.transfers.firstWhere((t) => t.id == 'tx-rx-file');
      final deletedRx = await ctrl.deleteTransferRecord(rxRec);
      expect(deletedRx, isTrue);
      expect(await rxFile.exists(), isFalse);
      expect(ctrl.transfers.any((t) => t.id == 'tx-rx-file'), isFalse);

      // 3. Swiping/deleting a SENDING record must NEVER delete the user's original file.
      final txRec = ctrl.transfers.firstWhere((t) => t.id == 'tx-send-file');
      final deletedTx = await ctrl.deleteTransferRecord(txRec);
      expect(deletedTx, isFalse);
      expect(await txFile.exists(), isTrue);
      expect(ctrl.transfers.any((t) => t.id == 'tx-send-file'), isFalse);
    });

    test('TailscaleDiscovery excludes Clash tun0 172.19.0.1 and prioritizes Tailscale > WLAN > cellular', () {
      // Android running Clash Meta: tun0=172.19.0.1, rmnet_data1=10.218.114.21, wlan0=10.5.16.49
      final androidClash = TailscaleDiscovery.sortAndFilterLocalIps([
        (ifaceName: 'tun0', ip: '172.19.0.1'),
        (ifaceName: 'rmnet_data1', ip: '10.218.114.21'),
        (ifaceName: 'wlan0', ip: '10.5.16.49'),
        (ifaceName: 'docker0', ip: '172.17.0.1'),
        (ifaceName: 'Mihomo', ip: '198.18.0.1'),
      ]);
      expect(androidClash, ['10.5.16.49', '10.218.114.21']);

      // Real Tailscale on tun0/tailscale0 must ALWAYS stay first!
      final withTailscale = TailscaleDiscovery.sortAndFilterLocalIps([
        (ifaceName: 'wlan0', ip: '192.168.1.50'),
        (ifaceName: 'tun0', ip: '100.64.0.42'),
        (ifaceName: 'tun1', ip: '172.19.0.1'),
      ]);
      expect(withTailscale, ['100.64.0.42', '192.168.1.50']);
      expect(TailscaleDiscovery.isVirtualTunnelIp('172.19.0.1'), isTrue);
      expect(TailscaleDiscovery.isVirtualTunnelIp('10.5.16.49'), isFalse);
    });

    test('HubConfig builds and parses linkdrop://hub URIs', () {
      final uri = HubConfig.buildHubUri(
        host: '100.64.0.10',
        port: 53320,
        token: 'HubSecretToken123456',
        name: 'my-hub',
      );
      expect(uri, startsWith('linkdrop://hub?'));
      final parsed = HubConfig.parseHubUri(uri);
      expect(parsed, isNotNull);
      expect(parsed!.host, '100.64.0.10');
      expect(parsed.port, 53320);
      expect(parsed.token, 'HubSecretToken123456');
      expect(parsed.name, 'my-hub');
      expect(HubConfig.parseHubUri('linkdrop://pair?host=1.2.3.4'), isNull);
    });

    test('Hub Auto-Relay discovers two phones and relays clipboard + file end-to-end', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_hub_e2e_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      const hubToken = 'hub-relay-strong-secret-2026';
      final hubServer = LinkDropServer(
        configProvider: () => LinkDropServerConfig(
          deviceId: 'hub-vps',
          deviceName: 'Test Hub',
          platform: DevicePlatform.linux,
          token: hubToken,
          saveDirectory: dir.path,
          port: 0,
        ),
        permissionLookup: (_) => const DevicePermissions(),
      );
      final port = await hubServer.start(bindAddress: '127.0.0.1', port: 0);
      addTearDown(hubServer.stop);

      final hubCfg = HubConfig(
        host: '127.0.0.1',
        port: port,
        token: hubToken,
        name: 'Test Hub',
      );

      final phoneASeesB = Completer<void>();
      final phoneBSeesA = Completer<void>();
      final phoneBGotClip = Completer<ClipboardEntry>();
      final phoneBGotOffer = Completer<IncomingFileOffer>();

      final phoneA = ReverseWsManager(
        selfIdProvider: () => 'phone-a',
        selfNameProvider: () => 'Xiaomi 14',
        selfPlatformProvider: () => DevicePlatform.android,
        onClipboard: (_, _) async {},
        onFileOffer: (_, _) async {},
        onImagePush: (_, _) async {},
        onHubPeersChanged: (_, peers) {
          if (peers.any((p) => p.id == 'phone-b') && !phoneASeesB.isCompleted) {
            phoneASeesB.complete();
          }
        },
      );
      addTearDown(phoneA.dispose);

      final phoneB = ReverseWsManager(
        selfIdProvider: () => 'phone-b',
        selfNameProvider: () => 'Xiaomi 10 Pro',
        selfPlatformProvider: () => DevicePlatform.android,
        onClipboard: (_, entry) async {
          if (!phoneBGotClip.isCompleted) phoneBGotClip.complete(entry);
        },
        onFileOffer: (_, offer) async {
          if (!phoneBGotOffer.isCompleted) phoneBGotOffer.complete(offer);
        },
        onImagePush: (_, _) async {},
        onHubPeersChanged: (_, peers) {
          if (peers.any((p) => p.id == 'phone-a') && !phoneBSeesA.isCompleted) {
            phoneBSeesA.complete();
          }
        },
      );
      addTearDown(phoneB.dispose);

      phoneA.syncPeers([hubCfg.toHubPeer()]);
      phoneB.syncPeers([hubCfg.toHubPeer()]);

      await Future.wait([
        phoneASeesB.future.timeout(const Duration(seconds: 5)),
        phoneBSeesA.future.timeout(const Duration(seconds: 5)),
      ]);

      final client = LinkDropClient();
      final hubProbe = await client.probeHub(hubCfg);
      expect(hubProbe.ok, isTrue);
      expect(hubProbe.hubName, 'Test Hub');

      // 1. Phone A -> Hub -> Phone B clipboard text relay
      final clip = ClipboardEntry.create(
        originDeviceId: 'phone-a',
        originDeviceName: 'Xiaomi 14',
        text: 'phone-to-phone via hub!',
        isIncoming: false,
      );
      final clipRes = await client.sendRelayClipboard(
        hub: hubCfg,
        targetId: 'phone-b',
        entry: clip,
      );
      expect(clipRes.ok, isTrue);
      final rxClip = await phoneBGotClip.future.timeout(const Duration(seconds: 5));
      expect(rxClip.text, 'phone-to-phone via hub!');
      expect(rxClip.originDeviceId, 'phone-a');

      // 2. Phone A -> Hub -> Phone B photo/file relay (byte-exact motion photo bytes)
      final srcPhoto = File(p.join(dir.path, 'MVIMG_2026.jpg'));
      final payloadBytes = List<int>.generate(16384, (i) => (i * 31 + 7) & 0xff);
      await srcPhoto.writeAsBytes(payloadBytes);

      final uploadRes = await client.sendRelayFile(
        hub: hubCfg,
        targetId: 'phone-b',
        senderId: 'phone-a',
        senderName: 'Xiaomi 14',
        filePath: srcPhoto.path,
        fileName: 'MVIMG_2026.jpg',
        mimeType: 'image/jpeg',
        clipKind: 'file',
      );
      expect(uploadRes.ok, isTrue);

      final rxOffer = await phoneBGotOffer.future.timeout(const Duration(seconds: 5));
      expect(rxOffer.fileName, 'MVIMG_2026.jpg');
      expect(rxOffer.senderHost, '127.0.0.1');
      expect(rxOffer.senderPort, port);

      final dstPhoto = File(p.join(dir.path, 'downloaded_MVIMG_2026.jpg'));
      final dlRes = await client.downloadFileOffer(
        offer: rxOffer,
        destPath: dstPhoto.path,
      );
      expect(dlRes.ok, isTrue);
      expect(dlRes.bytesReceived, payloadBytes.length);
      expect(await dstPhoto.readAsBytes(), payloadBytes);
    });

    test('RichClipboardService recovers file copies stripped to plain text by RustDesk', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_rclip_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });
      final pdf = File(p.join(dir.path, 'report_2026.pdf'));
      await pdf.writeAsBytes([0x25, 0x50, 0x44, 0x46, 0x2d]);

      final svc = RichClipboardService();

      // 1. Native text/uri-list file copy signature
      final directSnap = await svc.parseReaderJsonForTest({
        'kind': 'files',
        'files': [pdf.path],
      });
      expect(directSnap.kind, RichClipboardKind.files);

      // 2. RustDesk strips text/uri-list and leaves plain local path + dyn.com.rustdesk.owner
      final rustDeskSnap = await svc.parseReaderJsonForTest({
        'kind': 'text',
        'text': pdf.path,
        'targets': ['UTF8_STRING', 'text/plain;charset=utf-8', 'dyn.com.rustdesk.owner'],
      });
      expect(rustDeskSnap.kind, RichClipboardKind.files);
      expect(rustDeskSnap.filePaths, [pdf.path]);
      expect(rustDeskSnap.signature, directSnap.signature);

      // 3. Plain path copied in a terminal (no remote clipboard owner) stays text
      final terminalSnap = await svc.parseReaderJsonForTest({
        'kind': 'text',
        'text': pdf.path,
        'targets': ['UTF8_STRING', 'text/plain'],
      });
      expect(terminalSnap.kind, RichClipboardKind.text);
      expect(terminalSnap.text, pdf.path);

      // 4. Normal text even with RustDesk owner stays text
      final normalRustDeskText = await svc.parseReaderJsonForTest({
        'kind': 'text',
        'text': 'hello from rustdesk',
        'targets': ['UTF8_STRING', 'dyn.com.rustdesk.owner'],
      });
      expect(normalRustDeskText.kind, RichClipboardKind.text);

      // 5. Explicit file:// URI pointing to existing local file recovers as files
      final uriSnap = await svc.parseReaderJsonForTest({
        'kind': 'text',
        'text': Uri.file(pdf.path).toString(),
        'targets': ['UTF8_STRING'],
      });
      expect(uriSnap.kind, RichClipboardKind.files);
      expect(uriSnap.filePaths, [pdf.path]);
    });

    test('TransferRecord formats transfer speed/ETA and TransferSpeedTracker computes smooth & average bps', () {
      expect(TransferRecord.formatSpeed(0), '');
      expect(TransferRecord.formatSpeed(512), '512 B/s');
      expect(TransferRecord.formatSpeed(256 * 1024), '256.0 KB/s');
      expect(TransferRecord.formatSpeed(12.5 * 1024 * 1024), '12.5 MB/s');
      expect(TransferRecord.formatSpeed(1.25 * 1024 * 1024 * 1024), '1.25 GB/s');

      expect(TransferRecord.formatEta(0, 1024), '');
      expect(TransferRecord.formatEta(500, 1000), '< 1s');
      expect(TransferRecord.formatEta(10 * 1024 * 1024, 2 * 1024 * 1024), '5s');
      expect(TransferRecord.formatEta(125 * 1024, 1024), '2m 5s');

      final tracker = TransferSpeedTracker(startedAtMs: 1000);
      // 1 MB in 500ms => 2 MB/s
      final s1 = tracker.recordProgress(1024 * 1024, nowMs: 1500);
      expect(s1, closeTo(2 * 1024 * 1024, 1024));
      // +2 MB in next 500ms => instant 4 MB/s, EMA 0.65*2 + 0.35*4 = 2.7 MB/s
      final s2 = tracker.recordProgress(3 * 1024 * 1024, nowMs: 2000);
      expect(s2, closeTo(2.7 * 1024 * 1024, 2048));
      // Complete 4 MB total in 2000ms => average 2 MB/s
      final done = tracker.finish(4 * 1024 * 1024, nowMs: 3000);
      expect(done.durationMs, 2000);
      expect(done.averageBps, closeTo(2 * 1024 * 1024, 1024));
    });
  });

  group('Audit Plan-A Hardening', () {
    test('direct HTTP /api/v1/files/offer binds download host/port to paired peer and blocks SSRF', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_ssrf_test_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final receivedOffers = <IncomingFileOffer>[];
      final pairedSender = PeerDevice(
        id: 'paired-pc',
        name: 'Paired PC',
        host: '100.64.0.88',
        port: 53320,
        token: 'paired-peer-token',
        platform: DevicePlatform.linux,
      );

      final srv = LinkDropServer(
        configProvider: () => LinkDropServerConfig(
          deviceId: 'rx-phone',
          deviceName: 'Phone',
          platform: DevicePlatform.android,
          token: 'rx-token-1234',
          saveDirectory: dir.path,
          port: 0,
        ),
        permissionLookup: (_) => const DevicePermissions(),
        offerSourceLookup: (senderId, remoteHost) =>
            senderId == pairedSender.id ? pairedSender : null,
        onFileOfferReceived: (offer) {
          receivedOffers.add(offer);
        },
      );
      final port = await srv.start(bindAddress: '127.0.0.1', port: 0);
      addTearDown(srv.stop);

      final client = LinkDropClient();
      final target = PeerDevice(
        id: 'rx-phone',
        name: 'Phone',
        host: '127.0.0.1',
        port: port,
        token: 'rx-token-1234',
      );

      // Sender tries to redirect download toward cloud metadata / internal router.
      final forgedOffer = IncomingFileOffer(
        offerId: 'offer-ssrf-1',
        senderId: 'paired-pc',
        senderName: 'Paired PC',
        senderHost: '169.254.169.254',
        senderPort: 80,
        senderToken: 'forged-token',
        fileName: 'secret.txt',
        fileSize: 64,
        mimeType: 'text/plain',
        timestampMs: DateTime.now().millisecondsSinceEpoch,
      );
      final res = await client.sendFileOffer(target: target, offer: forgedOffer);
      expect(res.ok, isTrue, reason: res.error);
      expect(receivedOffers.length, 1);
      expect(receivedOffers.first.senderHost, '100.64.0.88');
      expect(receivedOffers.first.senderPort, 53320);
      expect(receivedOffers.first.senderToken, 'paired-peer-token');
    });

    test('downloadFileOffer blocks HTTP redirects, enforces maxDownloadBytes, and enforces idleTimeout', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_dl_guard_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      var redirectTargetHit = false;
      final fakeSrv = await HttpServer.bind('127.0.0.1', 0);
      addTearDown(() => fakeSrv.close(force: true));

      fakeSrv.listen((req) async {
        if (req.uri.path == '/api/v1/files/offer/redirect-me') {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set('location', 'http://127.0.0.1:${fakeSrv.port}/secret');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/secret') {
          redirectTargetHit = true;
          req.response.write('INTERNAL_SECRET');
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/v1/files/offer/too-big') {
          req.response.statusCode = 200;
          // Stream without Content-Length (chunked) to verify actual byte cap.
          req.response.add(List<int>.filled(2048, 65));
          await req.response.close();
          return;
        }
        if (req.uri.path == '/api/v1/files/offer/stalled') {
          req.response.statusCode = 200;
          req.response.add(const [1, 2, 3, 4]);
          await req.response.flush();
          // Intentionally never close until client times out.
          await Future<void>.delayed(const Duration(seconds: 5));
          try {
            await req.response.close();
          } catch (_) {}
          return;
        }
        req.response.statusCode = 404;
        await req.response.close();
      });

      final client = LinkDropClient();

      // 1. Redirect is rejected and redirect target is never fetched.
      final redirDest = p.join(dir.path, 'redir.bin');
      final redirRes = await client.downloadFileOffer(
        offer: IncomingFileOffer(
          offerId: 'redirect-me',
          senderId: 's1',
          senderName: 'S1',
          senderHost: '127.0.0.1',
          senderPort: fakeSrv.port,
          senderToken: '',
          fileName: 'redir.bin',
          fileSize: 16,
          timestampMs: 1,
        ),
        destPath: redirDest,
      );
      expect(redirRes.ok, isFalse);
      expect(redirRes.error, contains('重定向'));
      expect(redirectTargetHit, isFalse);
      expect(await File(redirDest).exists(), isFalse);

      // 2. Oversized chunked stream is aborted and partial file is removed.
      final bigDest = p.join(dir.path, 'big.bin');
      final bigRes = await client.downloadFileOffer(
        offer: IncomingFileOffer(
          offerId: 'too-big',
          senderId: 's1',
          senderName: 'S1',
          senderHost: '127.0.0.1',
          senderPort: fakeSrv.port,
          senderToken: '',
          fileName: 'big.bin',
          fileSize: 100,
          timestampMs: 1,
        ),
        destPath: bigDest,
        maxDownloadBytes: 512,
      );
      expect(bigRes.ok, isFalse);
      expect(bigRes.error, contains('最大接收限制'));
      expect(await File(bigDest).exists(), isFalse);

      // 3. Stalled stream aborts cleanly on idleTimeout and cleans up partial file.
      final stallDest = p.join(dir.path, 'stall.bin');
      final stallRes = await client.downloadFileOffer(
        offer: IncomingFileOffer(
          offerId: 'stalled',
          senderId: 's1',
          senderName: 'S1',
          senderHost: '127.0.0.1',
          senderPort: fakeSrv.port,
          senderToken: '',
          fileName: 'stall.bin',
          fileSize: 100,
          timestampMs: 1,
        ),
        destPath: stallDest,
        idleTimeout: const Duration(milliseconds: 250),
      );
      expect(stallRes.ok, isFalse);
      expect(stallRes.error, contains('超时'));
      expect(await File(stallDest).exists(), isFalse);
    });

    test('direct upload enforces confirmBeforeReceiveFile (409 offer_required) & maxUploadFileBytes (413)', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_upload_guard_');
      final saveDir = Directory(p.join(dir.path, 'saved'));
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      var confirmEnabled = true;
      final srv = LinkDropServer(
        configProvider: () => LinkDropServerConfig(
          deviceId: 'rx-android',
          deviceName: 'Android',
          platform: DevicePlatform.android,
          token: 'android-secret-tok',
          saveDirectory: saveDir.path,
          port: 0,
          confirmBeforeReceiveFile: confirmEnabled,
        ),
        permissionLookup: (_) => const DevicePermissions(),
        maxUploadFileBytes: 1024,
      );
      final port = await srv.start(bindAddress: '127.0.0.1', port: 0);
      addTearDown(srv.stop);

      final smallFile = File(p.join(dir.path, 'doc.pdf'));
      await smallFile.writeAsBytes(List<int>.filled(256, 42));
      final bigFile = File(p.join(dir.path, 'huge.bin'));
      await bigFile.writeAsBytes(List<int>.filled(2048, 99));

      final target = PeerDevice(
        id: 'rx-android',
        name: 'Android',
        host: '127.0.0.1',
        port: port,
        token: 'android-secret-tok',
      );
      final client = LinkDropClient();

      // 1. Ordinary file rejected with 409 offer_required while confirmBeforeReceiveFile is ON.
      final blockedFileRes = await client.sendFile(
        target: target,
        senderId: 'pc-1',
        senderName: 'PC',
        filePath: smallFile.path,
        fileName: 'doc.pdf',
        clipKind: 'file',
      );
      expect(blockedFileRes.ok, isFalse);
      expect(blockedFileRes.offerRequired, isTrue);
      expect(blockedFileRes.error, contains('409'));
      expect(await saveDir.exists(), isFalse);

      // 2. Clipboard screenshot (`clipboard_image`) is still accepted directly.
      final shotRes = await client.sendFile(
        target: target,
        senderId: 'pc-1',
        senderName: 'PC',
        filePath: smallFile.path,
        fileName: 'shot.png',
        mimeType: 'image/png',
        clipKind: 'clipboard_image',
      );
      expect(shotRes.ok, isTrue, reason: shotRes.error);

      // 3. Turning off confirmBeforeReceiveFile allows direct upload, but still enforces maxUploadFileBytes (413).
      confirmEnabled = false;
      final tooBigRes = await client.sendFile(
        target: target,
        senderId: 'pc-1',
        senderName: 'PC',
        filePath: bigFile.path,
        fileName: 'huge.bin',
        clipKind: 'file',
      );
      expect(tooBigRes.ok, isFalse);
      expect(tooBigRes.error, contains('413'));
      expect(
        await File(p.join(saveDir.path, 'huge.bin')).exists(),
        isFalse,
      );
    });

    test('allocateUniqueFile atomically allocates distinct paths under concurrent same-name calls', () async {
      final dir = await Directory.systemTemp.createTemp('linkdrop_alloc_race_');
      addTearDown(() async {
        if (await dir.exists()) await dir.delete(recursive: true);
      });

      final files = await Future.wait(
        List.generate(
          20,
          (_) => LinkDropServer.allocateUniqueFile(dir, 'duplicate.png'),
        ),
      );
      final paths = files.map((f) => f.path).toSet();
      expect(paths.length, 20);
      for (final f in files) {
        expect(await f.exists(), isTrue);
      }
    });

    test('Hub auto-discovered new peers default sendClipboard to false and preserve existing paired peers', () {
      final ctrl = AppController();
      final existingPeer = PeerDevice(
        id: 'my-pc',
        name: 'My PC',
        host: '100.64.0.2',
        port: 53320,
        token: 'tok',
        permissions: const DevicePermissions(sendClipboard: true),
      );

      final defaultSettings = AppSettings(
        deviceId: 'self-1',
        deviceName: 'Self',
        token: 'self-tok',
        port: 53320,
        saveDirectory: '/tmp',
        hubHost: '100.64.0.10',
        hubPort: 53320,
        hubToken: 'hub-tok',
      );
      expect(defaultSettings.autoSendClipboardToHubPeers, isFalse);

      final mergedDefault = ctrl.simulateHubPeersForTest(
        testSettings: defaultSettings,
        existingDevices: [existingPeer],
        incomingHubPeers: const [
          HubPeerInfo(id: 'my-pc', name: 'My PC', platform: DevicePlatform.linux),
          HubPeerInfo(
            id: 'new-hub-peer',
            name: 'Stranger Phone',
            platform: DevicePlatform.android,
          ),
        ],
      );
      final pcAfter = mergedDefault.firstWhere((d) => d.id == 'my-pc');
      final newPeerAfter =
          mergedDefault.firstWhere((d) => d.id == 'new-hub-peer');
      expect(pcAfter.permissions.sendClipboard, isTrue);
      expect(newPeerAfter.permissions.sendClipboard, isFalse);
      expect(newPeerAfter.permissions.receiveClipboard, isTrue);

      // When user explicitly enables autoSendClipboardToHubPeers, new peers inherit true.
      final mergedOptIn = ctrl.simulateHubPeersForTest(
        testSettings: defaultSettings.copyWith(
          autoSendClipboardToHubPeers: true,
        ),
        existingDevices: const [],
        incomingHubPeers: const [
          HubPeerInfo(
            id: 'trusted-peer',
            name: 'Trusted Pad',
            platform: DevicePlatform.android,
          ),
        ],
      );
      expect(mergedOptIn.single.permissions.sendClipboard, isTrue);
    });

    test('Android FileProvider file_paths.xml declares open_out cache path', () async {
      final xmlFile = File('android/app/src/main/res/xml/file_paths.xml');
      expect(await xmlFile.exists(), isTrue);
      final xml = await xmlFile.readAsString();
      expect(xml, contains('name="open_out"'));
      expect(xml, contains('path="open_out/"'));
    });

    test('auto-clipboard file sync limit is 500 MB', () {
      expect(AppController.maxAutoClipFileBytes, 500 * 1024 * 1024);
    });

    test('RichClipboardService skips password-manager and concealed clipboard markers', () async {
      final svc = RichClipboardService();

      expect(
        RichClipboardService.hasSensitiveClipboardTargets(const [
          'UTF8_STRING',
          'org.nspasteboard.ConcealedType',
        ]),
        isTrue,
      );
      expect(
        RichClipboardService.hasSensitiveClipboardTargets(const [
          'Text',
          'ExcludeClipboardContentFromMonitorProcessing',
        ]),
        isTrue,
      );
      expect(
        RichClipboardService.hasSensitiveClipboardTargets(const [
          'Clipboard Viewer Ignore',
        ]),
        isTrue,
      );
      expect(
        RichClipboardService.hasSensitiveClipboardTargets(const [
          'UTF8_STRING',
          'text/plain;charset=utf-8',
        ]),
        isFalse,
      );

      final sensitiveFlagSnap = await svc.parseReaderJsonForTest(const {
        'kind': 'text',
        'text': 'super-secret-password',
        'sensitive': true,
      });
      expect(sensitiveFlagSnap.kind, RichClipboardKind.empty);

      final concealedTargetSnap = await svc.parseReaderJsonForTest(const {
        'kind': 'text',
        'text': 'super-secret-password',
        'targets': ['UTF8_STRING', 'org.nspasteboard.ConcealedType'],
      });
      expect(concealedTargetSnap.kind, RichClipboardKind.empty);

      final normalSnap = await svc.parseReaderJsonForTest(const {
        'kind': 'text',
        'text': 'hello linkdrop',
        'targets': ['UTF8_STRING'],
      });
      expect(normalSnap.kind, RichClipboardKind.text);
      expect(normalSnap.text, 'hello linkdrop');
    });

    test('Android saved-file opening is restricted to non-exported OpenSavedFileActivity', () async {
      final manifest =
          await File('android/app/src/main/AndroidManifest.xml').readAsString();
      expect(manifest, contains('android:name=".OpenSavedFileActivity"'));
      final openBlock = RegExp(
        r'<activity[^>]*android:name="\.OpenSavedFileActivity"[^>]*/>',
        dotAll: true,
      ).firstMatch(manifest);
      expect(openBlock, isNotNull);
      expect(openBlock!.group(0), contains('android:exported="false"'));

      final mainKt = await File(
        'android/app/src/main/kotlin/dev/linkdrop/linkdrop/MainActivity.kt',
      ).readAsString();
      expect(mainKt, isNot(contains('ACTION_OPEN_SAVED_FILE')));
    });

    test('CLI server does not log plaintext clipboard payloads', () async {
      final cli = await File('bin/linkdrop_server.dart').readAsString();
      expect(cli, isNot(contains(r'${entry.text}')));
      expect(cli, isNot(contains('text.substring(0, 60)')));
    });
  });
}
