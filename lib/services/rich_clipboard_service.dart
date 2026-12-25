import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

enum RichClipboardKind { empty, text, image, files }

class RichClipboardSnapshot {
  const RichClipboardSnapshot({
    required this.kind,
    required this.signature,
    this.text,
    this.imagePath,
    this.imageMimeType = 'image/png',
    this.filePaths = const [],
  });

  static const empty = RichClipboardSnapshot(
    kind: RichClipboardKind.empty,
    signature: '',
  );

  final RichClipboardKind kind;
  final String signature;
  final String? text;
  final String? imagePath;
  final String imageMimeType;
  final List<String> filePaths;

  /// Pure content-based deduplication key (never depends on volatile OS clocks).
  String get pollKey => signature;
}

/// Cross-platform desktop Rich Clipboard engine supporting:
/// - Plain text (UTF-8)
/// - Copied screenshots / images (PNG / JPEG)
/// - Copied files from File Manager (text/uri-list on Linux, CF_HDROP on Windows, POSIX file on macOS)
///
/// Linux uses native GTK3 + GdkPixbuf via Python3 ctypes (zero extra apt/pip packages needed)
/// or wl-paste/wl-copy on Wayland. Windows uses built-in PowerShell WinForms Clipboard.
/// macOS uses pbcopy/pbpaste + osascript.
class RichClipboardService {
  RichClipboardService() {
    _backend = _detectBackend();
  }

  late final String _backend;
  Process? _linuxOwnerProcess;

  String get backendName => _backend;
  bool get isSupported => _backend != 'none';

  bool _hasCmd(String cmd) {
    try {
      final res = Process.runSync(
        Platform.isWindows ? 'where' : 'which',
        [cmd],
      );
      return res.exitCode == 0;
    } catch (_) {
      return false;
    }
  }

  String _detectBackend() {
    if (Platform.isWindows) return 'windows-powershell';
    if (Platform.isMacOS) return 'macos-osascript';
    if (Platform.isLinux) {
      if ((Platform.environment['WAYLAND_DISPLAY'] ?? '').isNotEmpty &&
          _hasCmd('wl-paste') &&
          _hasCmd('wl-copy')) {
        return 'linux-wayland';
      }
      if (_hasCmd('python3')) return 'linux-gtk3';
    }
    return 'none';
  }

  Map<String, String> get _displayEnv {
    final env = Map<String, String>.from(Platform.environment);
    if (Platform.isLinux &&
        (env['DISPLAY'] == null || env['DISPLAY']!.isEmpty) &&
        (env['WAYLAND_DISPLAY'] == null || env['WAYLAND_DISPLAY']!.isEmpty)) {
      env['DISPLAY'] = ':0';
    }
    return env;
  }

  Future<Directory> _stagingDir() async {
    final dir = Directory(p.join(Directory.systemTemp.path, 'linkdrop_clip'));
    if (!await dir.exists()) await dir.create(recursive: true);
    return dir;
  }

  Future<RichClipboardSnapshot> readSnapshot() async {
    if (!isSupported) return RichClipboardSnapshot.empty;
    try {
      switch (_backend) {
        case 'linux-gtk3':
          return await _readLinuxGtk3();
        case 'linux-wayland':
          return await _readLinuxWayland();
        case 'windows-powershell':
          return await _readWindowsPowerShell();
        case 'macos-osascript':
          return await _readMacOs();
      }
    } catch (_) {}
    return RichClipboardSnapshot.empty;
  }

  Future<bool> writeText(String text) async {
    if (!isSupported) return false;
    try {
      switch (_backend) {
        case 'linux-gtk3':
          return await _spawnLinuxGtk3Owner('text', text);
        case 'linux-wayland':
          final proc = await Process.start(
            'wl-copy',
            const [],
            environment: _displayEnv,
          );
          proc.stdin.write(text);
          await proc.stdin.close();
          return await proc.exitCode == 0;
        case 'windows-powershell':
          final b64 = base64Encode(utf8.encode(text));
          final r = await Process.run('powershell', [
            '-NoProfile',
            '-STA',
            '-Command',
            'Add-Type -AssemblyName System.Windows.Forms; '
                '[System.Windows.Forms.Clipboard]::SetText('
                '[System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("$b64")))',
          ]);
          return r.exitCode == 0;
        case 'macos-osascript':
          final proc = await Process.start('pbcopy', const []);
          proc.stdin.write(text);
          await proc.stdin.close();
          return await proc.exitCode == 0;
      }
    } catch (_) {}
    return false;
  }

  Future<bool> writeImage(String imagePath) async {
    if (!isSupported || !await File(imagePath).exists()) return false;
    try {
      switch (_backend) {
        case 'linux-gtk3':
          return await _spawnLinuxGtk3Owner('image', imagePath);
        case 'linux-wayland':
          final bytes = await File(imagePath).readAsBytes();
          final proc = await Process.start(
            'wl-copy',
            const ['--type', 'image/png'],
            environment: _displayEnv,
          );
          proc.stdin.add(bytes);
          await proc.stdin.close();
          return await proc.exitCode == 0;
        case 'windows-powershell':
          final b64Path = base64Encode(utf8.encode(imagePath));
          final r = await Process.run('powershell', [
            '-NoProfile',
            '-STA',
            '-Command',
            'Add-Type -AssemblyName System.Windows.Forms; '
                'Add-Type -AssemblyName System.Drawing; '
                '\$p = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("$b64Path")); '
                '\$img = [System.Drawing.Image]::FromFile(\$p); '
                '[System.Windows.Forms.Clipboard]::SetImage(\$img); '
                '\$img.Dispose()',
          ]);
          return r.exitCode == 0;
        case 'macos-osascript':
          final escaped = imagePath.replaceAll('"', '\\"');
          final r = await Process.run('osascript', [
            '-e',
            'set the clipboard to (read (POSIX file "$escaped") as «class PNGf»)',
          ]);
          return r.exitCode == 0;
      }
    } catch (_) {}
    return false;
  }

  Future<bool> writeFiles(List<String> paths) async {
    final existing = <String>[];
    for (final path in paths) {
      if (await File(path).exists()) existing.add(path);
    }
    if (!isSupported || existing.isEmpty) return false;
    try {
      switch (_backend) {
        case 'linux-gtk3':
          return await _spawnLinuxGtk3Owner('files', jsonEncode(existing));
        case 'linux-wayland':
          final uris = existing.map((f) => Uri.file(f).toString()).join('\r\n');
          final proc = await Process.start(
            'wl-copy',
            const ['--type', 'text/uri-list'],
            environment: _displayEnv,
          );
          proc.stdin.write('$uris\r\n');
          await proc.stdin.close();
          return await proc.exitCode == 0;
        case 'windows-powershell':
          final b64Json = base64Encode(utf8.encode(jsonEncode(existing)));
          final r = await Process.run('powershell', [
            '-NoProfile',
            '-STA',
            '-Command',
            'Add-Type -AssemblyName System.Windows.Forms; '
                '\$arr = ConvertFrom-Json ([System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("$b64Json"))); '
                '\$col = New-Object System.Collections.Specialized.StringCollection; '
                'foreach (\$f in \$arr) { [void]\$col.Add(\$f) }; '
                '[System.Windows.Forms.Clipboard]::SetFileDropList(\$col)',
          ]);
          return r.exitCode == 0;
        case 'macos-osascript':
          final first = existing.first.replaceAll('"', '\\"');
          final r = await Process.run('osascript', [
            '-e',
            'set the clipboard to (POSIX file "$first")',
          ]);
          return r.exitCode == 0;
      }
    } catch (_) {}
    return false;
  }

  static Future<String> computeFileListSignature(List<String> paths) async {
    final parts = <String>[];
    for (final fp in paths) {
      try {
        final stat = await File(fp).stat();
        parts.add('$fp|${stat.size}|${stat.modified.millisecondsSinceEpoch}');
      } catch (_) {
        parts.add(fp);
      }
    }
    parts.sort();
    return sha256.convert(utf8.encode('files:${parts.join('\n')}')).toString();
  }

  static Future<String?> computeFileSha256(String path) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final digest = await sha256.bind(file.openRead()).first;
      return digest.toString();
    } catch (_) {
      return null;
    }
  }

  Future<RichClipboardSnapshot> _readLinuxGtk3() async {
    final dir = await _stagingDir();
    final outImg = p.join(dir.path, 'linux_clip_latest.png');
    final r = await Process.run(
      'python3',
      ['-c', _linuxGtk3ReadScript, outImg],
      environment: _displayEnv,
    ).timeout(const Duration(seconds: 3));
    if (r.exitCode != 0) return RichClipboardSnapshot.empty;
    final raw = r.stdout.toString().trim();
    if (raw.isEmpty) return RichClipboardSnapshot.empty;
    final data = jsonDecode(raw) as Map<String, dynamic>;
    return _parseReaderJson(data);
  }

  Future<RichClipboardSnapshot> _readLinuxWayland() async {
    final typesRes = await Process.run(
      'wl-paste',
      const ['--list-types'],
      environment: _displayEnv,
    ).timeout(const Duration(seconds: 2));
    if (typesRes.exitCode != 0) return RichClipboardSnapshot.empty;
    final types = typesRes.stdout
        .toString()
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();

    if (hasSensitiveClipboardTargets(types)) {
      return RichClipboardSnapshot.empty;
    }
    if (types.any((t) => t.toLowerCase() == 'x-kde-passwordmanagerhint')) {
      final hintType = types.firstWhere(
        (t) => t.toLowerCase() == 'x-kde-passwordmanagerhint',
      );
      try {
        final hintRes = await Process.run(
          'wl-paste',
          ['--type', hintType],
          environment: _displayEnv,
        ).timeout(const Duration(seconds: 1));
        final hintVal = hintRes.stdout.toString().trim().toLowerCase();
        if (hintVal != 'no') {
          return RichClipboardSnapshot.empty;
        }
      } catch (_) {
        return RichClipboardSnapshot.empty;
      }
    }

    if (types.contains('text/uri-list')) {
      final res = await Process.run(
        'wl-paste',
        const ['--type', 'text/uri-list'],
        environment: _displayEnv,
      ).timeout(const Duration(seconds: 2));
      if (res.exitCode == 0) {
        final paths = _parseUriList(res.stdout.toString());
        if (paths.isNotEmpty) {
          return RichClipboardSnapshot(
            kind: RichClipboardKind.files,
            signature: await computeFileListSignature(paths),
            filePaths: paths,
          );
        }
      }
    }

    if (types.contains('image/png')) {
      final dir = await _stagingDir();
      final outImg = File(p.join(dir.path, 'wayland_clip_latest.png'));
      final res = await Process.run(
        'wl-paste',
        const ['--type', 'image/png'],
        stdoutEncoding: null,
        environment: _displayEnv,
      ).timeout(const Duration(seconds: 3));
      if (res.exitCode == 0 && res.stdout is List<int>) {
        final bytes = res.stdout as List<int>;
        if (bytes.isNotEmpty) {
          await outImg.writeAsBytes(bytes);
          return RichClipboardSnapshot(
            kind: RichClipboardKind.image,
            signature: sha256.convert(bytes).toString(),
            imagePath: outImg.path,
            imageMimeType: 'image/png',
          );
        }
      }
    }

    if (types.any((t) => t.startsWith('text/plain') || t == 'UTF8_STRING')) {
      final res = await Process.run(
        'wl-paste',
        const ['--no-newline'],
        environment: _displayEnv,
      ).timeout(const Duration(seconds: 2));
      if (res.exitCode == 0) {
        final text = res.stdout.toString();
        if (text.isNotEmpty) {
          final recovered = extractLocalFilePathsFromText(
            text,
            allowPlainAbsolutePaths: _hasRemoteClipboardOwner(types.toList()),
          );
          if (recovered.isNotEmpty) {
            return RichClipboardSnapshot(
              kind: RichClipboardKind.files,
              signature: await computeFileListSignature(recovered),
              filePaths: recovered,
            );
          }
          return RichClipboardSnapshot(
            kind: RichClipboardKind.text,
            signature: sha256.convert(utf8.encode(text)).toString(),
            text: text,
          );
        }
      }
    }
    return RichClipboardSnapshot.empty;
  }

  Future<RichClipboardSnapshot> _readWindowsPowerShell() async {
    final dir = await _stagingDir();
    final outImg = p.join(dir.path, 'win_clip_latest.png');
    final b64Out = base64Encode(utf8.encode(outImg));
    final psScript = '''
Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing
\$outImg = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String("$b64Out"))
\$dataObj = [System.Windows.Forms.Clipboard]::GetDataObject()
if (\$null -ne \$dataObj) {
  foreach (\$fmt in @(\$dataObj.GetFormats())) {
    \$fl = \$fmt.ToLowerInvariant()
    if (\$fl -eq "excludeclipboardcontentfrommonitorprocessing" -or \$fl -eq "clipboard viewer ignore" -or \$fl -eq "org.nspasteboard.concealedtype" -or \$fl -eq "org.nspasteboard.transienttype" -or \$fl -eq "org.nspasteboard.autogeneratedtype") {
      @{ kind = "empty"; sensitive = \$true } | ConvertTo-Json -Compress
      exit 0
    }
    if (\$fl -eq "canincludeinclipboardhistory" -or \$fl -eq "canuploadclipboardcontenttocloud") {
      try {
        \$v = \$dataObj.GetData(\$fmt)
        if (\$v -is [System.IO.MemoryStream] -and \$v.Length -ge 1) {
          \$b = \$v.ToArray()
          if (\$b[0] -eq 0) {
            @{ kind = "empty"; sensitive = \$true } | ConvertTo-Json -Compress
            exit 0
          }
        }
      } catch {}
    }
  }
}
if ([System.Windows.Forms.Clipboard]::ContainsFileDropList()) {
  \$list = @([System.Windows.Forms.Clipboard]::GetFileDropList() | Where-Object { Test-Path -LiteralPath \$_ -PathType Leaf })
  if (\$list.Count -gt 0) {
    @{ kind = "files"; files = \$list } | ConvertTo-Json -Compress
    exit 0
  }
}
if ([System.Windows.Forms.Clipboard]::ContainsImage()) {
  \$img = [System.Windows.Forms.Clipboard]::GetImage()
  if (\$null -ne \$img) {
    \$img.Save(\$outImg, [System.Drawing.Imaging.ImageFormat]::Png)
    \$img.Dispose()
    @{ kind = "image"; imagePath = \$outImg; mimeType = "image/png" } | ConvertTo-Json -Compress
    exit 0
  }
}
if ([System.Windows.Forms.Clipboard]::ContainsText()) {
  \$t = [System.Windows.Forms.Clipboard]::GetText()
  if (-not [string]::IsNullOrEmpty(\$t)) {
    @{ kind = "text"; text = \$t } | ConvertTo-Json -Compress
    exit 0
  }
}
@{ kind = "empty" } | ConvertTo-Json -Compress
''';
    final r = await Process.run(
      'powershell',
      ['-NoProfile', '-STA', '-Command', psScript],
    ).timeout(const Duration(seconds: 4));
    if (r.exitCode != 0) return RichClipboardSnapshot.empty;
    final raw = r.stdout.toString().trim();
    if (raw.isEmpty) return RichClipboardSnapshot.empty;
    return _parseReaderJson(jsonDecode(raw) as Map<String, dynamic>);
  }

  Future<RichClipboardSnapshot> _readMacOs() async {
    try {
      final pbTypes = await Process.run('osascript', [
        '-l',
        'JavaScript',
        '-e',
        'ObjC.import("AppKit"); var t = \$.NSPasteboard.generalPasteboard.types; var out = []; if (t) { for (var i = 0; i < t.count; i++) out.push(ObjC.unwrap(t.objectAtIndex(i))); } out.join("\\n");',
      ]).timeout(const Duration(seconds: 2));
      if (pbTypes.exitCode == 0) {
        final types = pbTypes.stdout
            .toString()
            .split('\n')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty);
        if (hasSensitiveClipboardTargets(types)) {
          return RichClipboardSnapshot.empty;
        }
      }
    } catch (_) {}
    final info = await Process.run('osascript', ['-e', 'clipboard info'])
        .timeout(const Duration(seconds: 2));
    final infoStr = info.stdout.toString();
    if (infoStr.contains('«class PNGf»')) {
      final dir = await _stagingDir();
      final outImg = p.join(dir.path, 'mac_clip_latest.png');
      final escaped = outImg.replaceAll('"', '\\"');
      final res = await Process.run('osascript', [
        '-e',
        'set f to open for access POSIX file "$escaped" with write permission\n'
            'set eof f to 0\n'
            'write (the clipboard as «class PNGf») to f\n'
            'close access f',
      ]).timeout(const Duration(seconds: 3));
      if (res.exitCode == 0 && await File(outImg).exists()) {
        final bytes = await File(outImg).readAsBytes();
        if (bytes.isNotEmpty) {
          return RichClipboardSnapshot(
            kind: RichClipboardKind.image,
            signature: sha256.convert(bytes).toString(),
            imagePath: outImg,
            imageMimeType: 'image/png',
          );
        }
      }
    }
    final txt =
        await Process.run('pbpaste', const []).timeout(const Duration(seconds: 2));
    if (txt.exitCode == 0) {
      final text = txt.stdout.toString();
      if (text.isNotEmpty) {
        return RichClipboardSnapshot(
          kind: RichClipboardKind.text,
          signature: sha256.convert(utf8.encode(text)).toString(),
          text: text,
        );
      }
    }
    return RichClipboardSnapshot.empty;
  }

  static const Set<String> _sensitiveTargetMarkers = {
    'org.nspasteboard.concealedtype',
    'org.nspasteboard.transienttype',
    'org.nspasteboard.autogeneratedtype',
    'excludeclipboardcontentfrommonitorprocessing',
    'clipboard viewer ignore',
    'application/x-password',
    'application/x-keepass',
    'com.agilebits.onepassword',
  };

  /// Returns true when clipboard MIME types / pasteboard formats indicate a
  /// password manager or OS privacy marker (concealed/sensitive content).
  static bool hasSensitiveClipboardTargets(Iterable<String> targets) {
    for (final raw in targets) {
      final t = raw.trim().toLowerCase();
      if (_sensitiveTargetMarkers.contains(t) ||
          t.startsWith('com.agilebits.onepassword')) {
        return true;
      }
    }
    return false;
  }

  static bool _hasRemoteClipboardOwner(List<String> targets) {
    for (final raw in targets) {
      final t = raw.toLowerCase();
      if (t.contains('rustdesk') ||
          t.contains('todesk') ||
          t.contains('anydesk')) {
        return true;
      }
    }
    return false;
  }

  /// Extracts existing local file paths from clipboard text when either:
  /// - Every non-empty line is a `file://` URI pointing to an existing local file, or
  /// - [allowPlainAbsolutePaths] is true (e.g. a remote-desktop clipboard daemon
  ///   such as RustDesk stripped `text/uri-list` and left plain local file paths).
  ///
  /// Uses a strict all-or-nothing rule so normal prose/commands are never
  /// misclassified as file transfers.
  static List<String> extractLocalFilePathsFromText(
    String raw, {
    bool allowPlainAbsolutePaths = false,
  }) {
    final lines = raw
        .split(RegExp(r'[\r\n]+'))
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (lines.isEmpty || lines.length > 32) return const [];

    final out = <String>[];
    for (var line in lines) {
      if (line.startsWith('file://')) {
        try {
          final path = Uri.parse(line).toFilePath();
          if (!File(path).existsSync()) return const [];
          out.add(path);
          continue;
        } catch (_) {
          return const [];
        }
      }
      if (!allowPlainAbsolutePaths) return const [];
      if ((line.startsWith('"') && line.endsWith('"') && line.length > 2) ||
          (line.startsWith("'") && line.endsWith("'") && line.length > 2)) {
        line = line.substring(1, line.length - 1);
      }
      final looksAbsolute =
          line.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(line);
      if (!looksAbsolute || !File(line).existsSync()) {
        return const [];
      }
      out.add(line);
    }
    return out;
  }

  Future<RichClipboardSnapshot> parseReaderJsonForTest(
    Map<String, dynamic> data,
  ) =>
      _parseReaderJson(data);

  Future<RichClipboardSnapshot> _parseReaderJson(
    Map<String, dynamic> data,
  ) async {
    if (data['sensitive'] == true) return RichClipboardSnapshot.empty;
    final rawTargets = (data['targets'] as List?)
            ?.whereType<String>()
            .toList() ??
        const <String>[];
    if (hasSensitiveClipboardTargets(rawTargets)) {
      return RichClipboardSnapshot.empty;
    }
    final kind = data['kind'] as String? ?? 'empty';
    if (kind == 'files') {
      final rawFiles = (data['files'] as List?)?.whereType<String>().toList() ??
          const <String>[];
      final valid = <String>[];
      for (final fp in rawFiles) {
        if (await File(fp).exists()) valid.add(fp);
      }
      if (valid.isEmpty) return RichClipboardSnapshot.empty;
      return RichClipboardSnapshot(
        kind: RichClipboardKind.files,
        signature: await computeFileListSignature(valid),
        filePaths: valid,
      );
    }
    if (kind == 'image') {
      final path = data['imagePath'] as String? ?? '';
      if (path.isEmpty || !await File(path).exists()) {
        return RichClipboardSnapshot.empty;
      }
      final bytes = await File(path).readAsBytes();
      if (bytes.isEmpty) return RichClipboardSnapshot.empty;
      return RichClipboardSnapshot(
        kind: RichClipboardKind.image,
        signature: sha256.convert(bytes).toString(),
        imagePath: path,
        imageMimeType: data['mimeType'] as String? ?? 'image/png',
      );
    }
    if (kind == 'text') {
      final text = data['text'] as String? ?? '';
      if (text.isEmpty) return RichClipboardSnapshot.empty;
      final targets = (data['targets'] as List?)
              ?.whereType<String>()
              .toList() ??
          const <String>[];
      final recoveredFiles = extractLocalFilePathsFromText(
        text,
        allowPlainAbsolutePaths: _hasRemoteClipboardOwner(targets),
      );
      if (recoveredFiles.isNotEmpty) {
        return RichClipboardSnapshot(
          kind: RichClipboardKind.files,
          signature: await computeFileListSignature(recoveredFiles),
          filePaths: recoveredFiles,
        );
      }
      return RichClipboardSnapshot(
        kind: RichClipboardKind.text,
        signature: sha256.convert(utf8.encode(text)).toString(),
        text: text,
      );
    }
    return RichClipboardSnapshot.empty;
  }

  List<String> _parseUriList(String raw) {
    final out = <String>[];
    for (final line in raw.split(RegExp(r'[\r\n]+'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      if (trimmed.startsWith('file://')) {
        try {
          final path = Uri.parse(trimmed).toFilePath();
          if (File(path).existsSync()) out.add(path);
        } catch (_) {}
      }
    }
    return out;
  }

  Future<bool> _spawnLinuxGtk3Owner(String mode, String payload) async {
    _linuxOwnerProcess?.kill();
    final b64 = base64Encode(utf8.encode(payload));
    final proc = await Process.start(
      'python3',
      ['-c', _linuxGtk3WriteScript, mode, b64],
      environment: _displayEnv,
    );
    _linuxOwnerProcess = proc;

    // Wait until the GTK3 process explicitly confirms it owns X11 CLIPBOARD
    // so immediate post-write reads never race with Python/GTK startup.
    final ready = Completer<bool>();
    final sub = proc.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
          (line) {
            if (line.trim() == 'READY' && !ready.isCompleted) {
              ready.complete(true);
            }
          },
          onDone: () {
            if (!ready.isCompleted) ready.complete(false);
          },
          onError: (_) {
            if (!ready.isCompleted) ready.complete(false);
          },
        );
    try {
      return await ready.future.timeout(
        const Duration(milliseconds: 1500),
        onTimeout: () => true,
      );
    } finally {
      unawaited(sub.cancel());
    }
  }

  Future<void> dispose() async {
    _linuxOwnerProcess?.kill();
    _linuxOwnerProcess = null;
  }
}

const String _linuxGtk3ReadScript = r'''
import ctypes, json, os, sys
from urllib.parse import urlparse, unquote

out_img = sys.argv[1]
gtk = ctypes.CDLL('libgtk-3.so.0')
gdk = ctypes.CDLL('libgdk-3.so.0')
glib = ctypes.CDLL('libglib-2.0.so.0')

glib.g_free.argtypes = [ctypes.c_void_p]
glib.g_free.restype = None

gtk.gtk_init_check.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
gtk.gtk_init_check.restype = ctypes.c_int
if not gtk.gtk_init_check(None, None):
    print(json.dumps({'kind': 'empty'}))
    sys.exit(0)

gdk.gdk_atom_intern.argtypes = [ctypes.c_char_p, ctypes.c_int]
gdk.gdk_atom_intern.restype = ctypes.c_void_p
gdk.gdk_atom_name.argtypes = [ctypes.c_void_p]
gdk.gdk_atom_name.restype = ctypes.c_char_p
gtk.gtk_clipboard_get.argtypes = [ctypes.c_void_p]
gtk.gtk_clipboard_get.restype = ctypes.c_void_p
gtk.gtk_clipboard_wait_for_targets.argtypes = [
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.POINTER(ctypes.c_void_p)),
    ctypes.POINTER(ctypes.c_int),
]
gtk.gtk_clipboard_wait_for_targets.restype = ctypes.c_int
gtk.gtk_clipboard_wait_for_contents.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
gtk.gtk_clipboard_wait_for_contents.restype = ctypes.c_void_p
gtk.gtk_selection_data_get_data_with_length.argtypes = [
    ctypes.c_void_p,
    ctypes.POINTER(ctypes.c_int),
]
gtk.gtk_selection_data_get_data_with_length.restype = ctypes.POINTER(ctypes.c_ubyte)
gtk.gtk_selection_data_free.argtypes = [ctypes.c_void_p]
gtk.gtk_clipboard_wait_for_text.argtypes = [ctypes.c_void_p]
gtk.gtk_clipboard_wait_for_text.restype = ctypes.c_void_p

cb = gtk.gtk_clipboard_get(gdk.gdk_atom_intern(b'CLIPBOARD', 0))
atoms = ctypes.POINTER(ctypes.c_void_p)()
n = ctypes.c_int(0)
if not gtk.gtk_clipboard_wait_for_targets(cb, ctypes.byref(atoms), ctypes.byref(n)):
    print(json.dumps({'kind': 'empty'}))
    sys.exit(0)

targets = []
for i in range(n.value):
    nm = gdk.gdk_atom_name(atoms[i])
    if nm:
        targets.append(nm.decode('utf-8', 'ignore'))
glib.g_free(atoms)
target_set = set(targets)

def read_atom_bytes(atom_name):
    sel = gtk.gtk_clipboard_wait_for_contents(cb, gdk.gdk_atom_intern(atom_name.encode(), 0))
    if not sel:
        return None
    length = ctypes.c_int(0)
    ptr = gtk.gtk_selection_data_get_data_with_length(sel, ctypes.byref(length))
    data = ctypes.string_at(ptr, length.value) if (ptr and length.value > 0) else b''
    gtk.gtk_selection_data_free(sel)
    return data

# 0. Respect password-manager / privacy markers (KeePassXC, Bitwarden, 1Password, Klipper, etc.)
SENSITIVE_TARGETS = {
    'org.nspasteboard.concealedtype',
    'org.nspasteboard.transienttype',
    'org.nspasteboard.autogeneratedtype',
    'excludeclipboardcontentfrommonitorprocessing',
    'clipboard viewer ignore',
    'application/x-password',
    'application/x-keepass',
    'com.agilebits.onepassword',
}
for t in targets:
    tl = t.strip().lower()
    if tl in SENSITIVE_TARGETS or tl.startswith('com.agilebits.onepassword'):
        print(json.dumps({'kind': 'empty', 'sensitive': True}))
        sys.exit(0)
    if tl == 'x-kde-passwordmanagerhint':
        raw_hint = read_atom_bytes(t)
        hint_val = raw_hint.decode('utf-8', 'ignore').strip().lower() if raw_hint else 'secret'
        if hint_val != 'no':
            print(json.dumps({'kind': 'empty', 'sensitive': True}))
            sys.exit(0)

# 1. Copied files (Nautilus / Dolphin / Thunar / VSCode)
files = []
for uri_atom in ('text/uri-list', 'x-special/gnome-copied-files'):
    if uri_atom not in target_set:
        continue
    raw = read_atom_bytes(uri_atom)
    if not raw:
        continue
    for line in raw.decode('utf-8', 'ignore').splitlines():
        line = line.strip()
        if line.startswith('file://'):
            p = unquote(urlparse(line).path)
            if os.path.isfile(p) and p not in files:
                files.append(p)
    if files:
        print(json.dumps({'kind': 'files', 'files': files}))
        sys.exit(0)

# 2. Copied screenshot / image
for mime in ('image/png', 'image/jpeg', 'image/webp'):
    if mime in target_set:
        raw = read_atom_bytes(mime)
        if raw:
            ext = '.png' if mime == 'image/png' else ('.jpg' if mime == 'image/jpeg' else '.webp')
            target_path = out_img[:-4] + ext if out_img.endswith('.png') else out_img
            with open(target_path, 'wb') as f:
                f.write(raw)
            print(json.dumps({'kind': 'image', 'imagePath': target_path, 'mimeType': mime}))
            sys.exit(0)

# 3. Plain text (supports Ctrl+C, website navigator.clipboard.writeText, Electron, terminals)
text = ''
txt_ptr = gtk.gtk_clipboard_wait_for_text(cb)
if txt_ptr:
    raw_c = ctypes.cast(txt_ptr, ctypes.c_char_p).value
    if raw_c:
        text = raw_c.decode('utf-8', 'ignore')
    glib.g_free(txt_ptr)

if not text:
    for text_atom in ('text/plain;charset=utf-8', 'UTF8_STRING', 'text/plain', 'STRING'):
        if text_atom in target_set:
            raw = read_atom_bytes(text_atom)
            if raw:
                text = raw.decode('utf-8', 'ignore')
                if text:
                    break

if text:
    print(json.dumps({'kind': 'text', 'text': text, 'targets': targets}))
    sys.exit(0)

print(json.dumps({'kind': 'empty'}))
''';

const String _linuxGtk3WriteScript = r'''
import base64, ctypes, json, sys
from urllib.parse import quote

mode = sys.argv[1]
payload = base64.b64decode(sys.argv[2]).decode('utf-8')

gtk = ctypes.CDLL('libgtk-3.so.0')
gdk = ctypes.CDLL('libgdk-3.so.0')
pixbuf_lib = ctypes.CDLL('libgdk_pixbuf-2.0.so.0')

gtk.gtk_init_check.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
gtk.gtk_init_check.restype = ctypes.c_int
if not gtk.gtk_init_check(None, None):
    sys.exit(1)

gdk.gdk_atom_intern.argtypes = [ctypes.c_char_p, ctypes.c_int]
gdk.gdk_atom_intern.restype = ctypes.c_void_p
gtk.gtk_clipboard_get.argtypes = [ctypes.c_void_p]
gtk.gtk_clipboard_get.restype = ctypes.c_void_p

cb = gtk.gtk_clipboard_get(gdk.gdk_atom_intern(b'CLIPBOARD', 0))
gdk.gdk_display_get_default.restype = ctypes.c_void_p
gdk.gdk_display_sync.argtypes = [ctypes.c_void_p]
gtk.gtk_events_pending.restype = ctypes.c_int
gtk.gtk_main_iteration_do.argtypes = [ctypes.c_int]
gtk.gtk_main_iteration_do.restype = ctypes.c_int

def flush_and_signal():
    disp = gdk.gdk_display_get_default()
    if disp:
        gdk.gdk_display_sync(disp)
    while gtk.gtk_events_pending():
        gtk.gtk_main_iteration_do(0)
    if disp:
        gdk.gdk_display_sync(disp)
    print('READY', flush=True)

if mode == 'text':
    gtk.gtk_clipboard_set_text.argtypes = [ctypes.c_void_p, ctypes.c_char_p, ctypes.c_int]
    raw = payload.encode('utf-8')
    gtk.gtk_clipboard_set_text(cb, raw, len(raw))
    flush_and_signal()
    gtk.gtk_main()
elif mode == 'image':
    pixbuf_lib.gdk_pixbuf_new_from_file.argtypes = [ctypes.c_char_p, ctypes.c_void_p]
    pixbuf_lib.gdk_pixbuf_new_from_file.restype = ctypes.c_void_p
    gtk.gtk_clipboard_set_image.argtypes = [ctypes.c_void_p, ctypes.c_void_p]
    pb = pixbuf_lib.gdk_pixbuf_new_from_file(payload.encode('utf-8'), None)
    if not pb:
        sys.exit(2)
    gtk.gtk_clipboard_set_image(cb, pb)
    flush_and_signal()
    gtk.gtk_main()
elif mode == 'files':
    paths = json.loads(payload)
    uris = ['file://' + quote(p) for p in paths]
    uri_bytes = ('\r\n'.join(uris) + '\r\n').encode('utf-8')
    gnome_bytes = ('copy\n' + '\n'.join(uris)).encode('utf-8')
    text_bytes = ('\n'.join(paths)).encode('utf-8')

    class GtkTargetEntry(ctypes.Structure):
        _fields_ = [('target', ctypes.c_char_p), ('flags', ctypes.c_uint), ('info', ctypes.c_uint)]

    entries = (GtkTargetEntry * 3)(
        GtkTargetEntry(b'x-special/gnome-copied-files', 0, 1),
        GtkTargetEntry(b'text/uri-list', 0, 2),
        GtkTargetEntry(b'UTF8_STRING', 0, 3),
    )

    GET_CB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_uint, ctypes.c_void_p)
    CLEAR_CB = ctypes.CFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p)

    gtk.gtk_selection_data_set.argtypes = [
        ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int, ctypes.c_char_p, ctypes.c_int
    ]
    gtk.gtk_clipboard_set_with_data.argtypes = [
        ctypes.c_void_p, ctypes.POINTER(GtkTargetEntry), ctypes.c_uint, GET_CB, CLEAR_CB, ctypes.c_void_p
    ]
    gtk.gtk_clipboard_set_with_data.restype = ctypes.c_int

    def on_get(clipboard, sel_data, info, user_data):
        if info == 1:
            atom = gdk.gdk_atom_intern(b'x-special/gnome-copied-files', 0)
            gtk.gtk_selection_data_set(sel_data, atom, 8, gnome_bytes, len(gnome_bytes))
        elif info == 2:
            atom = gdk.gdk_atom_intern(b'text/uri-list', 0)
            gtk.gtk_selection_data_set(sel_data, atom, 8, uri_bytes, len(uri_bytes))
        else:
            atom = gdk.gdk_atom_intern(b'UTF8_STRING', 0)
            gtk.gtk_selection_data_set(sel_data, atom, 8, text_bytes, len(text_bytes))

    def on_clear(clipboard, user_data):
        gtk.gtk_main_quit()

    cb_get = GET_CB(on_get)
    cb_clear = CLEAR_CB(on_clear)
    gtk.gtk_clipboard_set_with_data(cb, entries, 3, cb_get, cb_clear, None)
    flush_and_signal()
    gtk.gtk_main()
''';
