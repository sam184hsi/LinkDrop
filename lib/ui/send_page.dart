import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:material_ui/material_ui.dart';

import '../models/device.dart';
import '../models/transfer_record.dart';
import '../state/app_controller.dart';
import 'theme/app_theme.dart';
import 'widgets/glass_components.dart';

enum _TransferFilter { all, files, photos }

class SendPage extends StatefulWidget {
  const SendPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<SendPage> createState() => _SendPageState();
}

class _SendPageState extends State<SendPage> {
  String? _selectedDeviceId;
  bool _sending = false;
  _TransferFilter _filter = _TransferFilter.all;

  PeerDevice? _resolveTarget(List<PeerDevice> devices) {
    if (devices.isEmpty) return null;
    if (_selectedDeviceId != null) {
      for (final d in devices) {
        if (d.id == _selectedDeviceId) return d;
      }
    }
    return devices.first;
  }

  Future<void> _showDevicePicker(
    BuildContext context,
    List<PeerDevice> devices,
    PeerDevice? current,
  ) async {
    final c = AppColors.of(context);
    final picked = await showModalBottomSheet<String>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        return SafeArea(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 0, 18, 18),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '选择目标设备',
                  style: TextStyle(
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                    color: c.textPrimary,
                  ),
                ),
                const SizedBox(height: 12),
                Flexible(
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: devices.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 8),
                    itemBuilder: (_, i) {
                      final d = devices[i];
                      final isSel = d.id == current?.id;
                      return TactileTap(
                        onTap: () => Navigator.pop(ctx, d.id),
                        child: Container(
                          padding: const EdgeInsets.all(13),
                          decoration: BoxDecoration(
                            color: isSel ? c.accentSoft : c.glassSubtleFill,
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(
                              color: isSel
                                  ? c.accent.withValues(alpha: 0.35)
                                  : c.border,
                            ),
                          ),
                          child: Row(
                            children: [
                              PlatformIconWell(
                                platform: d.platform,
                                active: d.isOnline,
                                size: 40,
                              ),
                              const SizedBox(width: 12),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    Text(
                                      d.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      d.isDirectOnline
                                          ? '${d.host}:${d.port}'
                                          : (d.isHubReachable
                                              ? '通过 Hub 中转 · 在线'
                                              : (d.host.isNotEmpty
                                                  ? '${d.host}:${d.port}'
                                                  : 'Hub 设备')),
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 12,
                                        color: c.textSecondary,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              if (isSel)
                                Icon(
                                  Icons.check_circle_rounded,
                                  color: c.accent,
                                  size: 20,
                                ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ],
            ),
          ),
        );
      },
    );
    if (picked != null && mounted) {
      setState(() => _selectedDeviceId = picked);
    }
  }

  Future<void> _pickAndSendFiles(PeerDevice target) async {
    if (_sending) return;
    setState(() => _sending = true);

    var okCount = 0;
    var failCount = 0;
    String? lastError;

    try {
      if (Platform.isAndroid) {
        final picked = await widget.controller.nativeBridge.pickFilesNative();
        if (picked.isEmpty) return;
        for (final f in picked) {
          final res = await widget.controller.sendFileToDevice(
            target: target,
            filePath: f.path,
            fileName: f.name,
            mimeType: f.mimeType,
          );
          if (res.ok) {
            okCount++;
          } else {
            failCount++;
            lastError = res.error;
          }
        }
      } else {
        final files = await FilePicker.pickFiles();
        if (files.isEmpty) return;
        for (final f in files) {
          final path = f.path;
          if (path == null || path.isEmpty) {
            failCount++;
            lastError = '无法读取路径 (${f.name})';
            continue;
          }
          final res = await widget.controller.sendFileToDevice(
            target: target,
            filePath: path,
            fileName: f.name,
          );
          if (res.ok) {
            okCount++;
          } else {
            failCount++;
            lastError = res.error;
          }
        }
      }
    } catch (e) {
      failCount++;
      lastError = e.toString();
    } finally {
      if (mounted) setState(() => _sending = false);
    }

    if (!mounted || (okCount == 0 && failCount == 0)) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          failCount == 0
              ? '已发送 $okCount 个文件到 ${target.name}'
              : '成功 $okCount，失败 $failCount${lastError != null ? '（$lastError）' : ''}',
        ),
      ),
    );
  }

  Future<void> _sendQuickTextDialog(PeerDevice target) async {
    final ctrl = TextEditingController();
    final text = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(
          '发送到 ${target.name}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        content: TextField(
          controller: ctrl,
          maxLines: 5,
          minLines: 2,
          autofocus: true,
          decoration: const InputDecoration(
            hintText: '输入链接、验证码或文字，直达对方剪贴板',
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          GlassButton(
            label: '发送',
            compact: true,
            onTap: () => Navigator.pop(ctx, ctrl.text),
          ),
        ],
      ),
    );
    if (text == null || text.trim().isEmpty) return;
    final res = await widget.controller.pushTextToDevice(target, text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          res.ok
              ? '已推送到 ${target.name} 的剪贴板'
              : '发送失败：${res.error ?? "请确认对方在线"}',
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final devices = widget.controller.devices;
    final target = _resolveTarget(devices);
    final transfers = widget.controller.transfers;
    final pendingOffers = widget.controller.pendingFileOffers;

    final fileCount = transfers.where((t) => !t.isImageFile).length;
    final photoCount = transfers.length - fileCount;
    final filtered = switch (_filter) {
      _TransferFilter.all => transfers,
      _TransferFilter.files =>
        transfers.where((t) => !t.isImageFile).toList(growable: false),
      _TransferFilter.photos =>
        transfers.where((t) => t.isImageFile).toList(growable: false),
    };

    return Scaffold(
      appBar: AppBar(
        title: const Text('传输'),
        actions: [
          if (transfers.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: GlassButton(
                label: '清理',
                primary: false,
                compact: true,
                onTap: widget.controller.clearCompletedTransfers,
              ),
            ),
        ],
      ),
      body: CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(18, 6, 18, 0),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (pendingOffers.isNotEmpty) ...[
                    SectionHeading(
                      '待确认接收',
                      trailing: QuietBadge(text: '${pendingOffers.length}'),
                    ),
                    ...pendingOffers.map(
                      (offer) => GlassCard(
                        radius: 18,
                        padding: const EdgeInsets.all(13),
                        margin: const EdgeInsets.only(bottom: 10),
                        child: Row(
                          children: [
                            Container(
                              width: 38,
                              height: 38,
                              decoration: BoxDecoration(
                                color: c.accentSoft,
                                borderRadius: BorderRadius.circular(11),
                              ),
                              child: Icon(
                                Icons.insert_drive_file_outlined,
                                size: 20,
                                color: c.accent,
                              ),
                            ),
                            const SizedBox(width: 11),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    offer.fileName,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    '${offer.formattedSize} · 来自 ${offer.senderName}',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 11.5,
                                      color: c.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            GlassButton(
                              label: '接收',
                              compact: true,
                              onTap: () =>
                                  widget.controller.acceptFileOffer(offer.offerId),
                            ),
                            const SizedBox(width: 6),
                            GlassButton(
                              label: '忽略',
                              primary: false,
                              compact: true,
                              onTap: () => widget.controller
                                  .declineFileOffer(offer.offerId),
                            ),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                  ],
                  const SectionHeading('目标设备'),
                  if (target == null)
                    GlassCard(
                      child: Row(
                        children: [
                          Container(
                            width: 42,
                            height: 42,
                            decoration: BoxDecoration(
                              color: c.glassSubtleFill,
                              borderRadius: BorderRadius.circular(12),
                            ),
                            child: Icon(
                              Icons.devices_other_rounded,
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(width: 14),
                          Expanded(
                            child: Text(
                              '暂无已配对设备，请先到「设备」页添加电脑或手机。',
                              style: TextStyle(
                                color: c.textSecondary,
                                height: 1.4,
                              ),
                            ),
                          ),
                        ],
                      ),
                    )
                  else ...[
                    TactileTap(
                      onTap: devices.length > 1
                          ? () => _showDevicePicker(context, devices, target)
                          : widget.controller.refreshAllDevices,
                      child: GlassCard(
                        padding: const EdgeInsets.all(14),
                        child: Row(
                          children: [
                            PlatformIconWell(
                              platform: target.platform,
                              active: target.isOnline,
                              size: 44,
                            ),
                            const SizedBox(width: 13),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    target.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15.5,
                                      fontWeight: FontWeight.w600,
                                      color: c.textPrimary,
                                    ),
                                  ),
                                  const SizedBox(height: 3),
                                  Row(
                                    children: [
                                      LivePulseDot(
                                        active: target.isOnline,
                                        size: 7,
                                      ),
                                      const SizedBox(width: 6),
                                      Expanded(
                                        child: Text(
                                          target.isDirectOnline
                                              ? '${target.host}:${target.port}'
                                                  '${target.latencyMs != null ? ' · ${target.latencyMs}ms' : ''}'
                                              : (target.isHubReachable
                                                  ? '通过 Hub 中转 · 在线'
                                                  : (target.host.isNotEmpty
                                                      ? '${target.host}:${target.port}'
                                                      : (target.isOnline
                                                          ? '反向通道 · 在线'
                                                          : 'Hub 设备 · 离线'))),
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: TextStyle(
                                            fontSize: 12,
                                            fontFamily: 'monospace',
                                            color: target.isOnline
                                                ? c.online
                                                : c.textSecondary,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (devices.length > 1)
                              Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 6,
                                ),
                                decoration: BoxDecoration(
                                  color: c.glassSubtleFill,
                                  borderRadius: BorderRadius.circular(10),
                                  border: Border.all(
                                    color: c.border,
                                    width: 0.8,
                                  ),
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Text(
                                      '切换',
                                      style: TextStyle(
                                        fontSize: 12,
                                        fontWeight: FontWeight.w600,
                                        color: c.textPrimary,
                                      ),
                                    ),
                                    Icon(
                                      Icons.unfold_more_rounded,
                                      size: 15,
                                      color: c.textSecondary,
                                    ),
                                  ],
                                ),
                              )
                            else if (target.isTailscale)
                              const QuietBadge(text: 'Tailscale', accent: true),
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        Expanded(
                          child: _BentoActionCard(
                            icon: Icons.upload_file_rounded,
                            loading: _sending,
                            title: _sending ? '发送中...' : '发送文件',
                            subtitle: '照片、视频与文档',
                            emphasized: true,
                            onTap: _sending
                                ? null
                                : () => _pickAndSendFiles(target),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: _BentoActionCard(
                            icon: Icons.notes_rounded,
                            title: '发送文本',
                            subtitle: '直达对方剪贴板',
                            emphasized: false,
                            onTap: () => _sendQuickTextDialog(target),
                          ),
                        ),
                      ],
                    ),
                  ],
                  const SizedBox(height: 24),
                  SectionHeading(
                    '传输记录',
                    trailing: Text(
                      '左滑可删除 · ${filtered.length}',
                      style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                    ),
                  ),
                  _TransferTabBar(
                    selected: _filter,
                    allCount: transfers.length,
                    fileCount: fileCount,
                    photoCount: photoCount,
                    onChanged: (next) => setState(() => _filter = next),
                  ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
          if (filtered.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 112),
              sliver: SliverToBoxAdapter(
                child: GlassCard(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 20,
                    vertical: 30,
                  ),
                  child: Column(
                    children: [
                      Container(
                        width: 48,
                        height: 48,
                        decoration: BoxDecoration(
                          color: c.glassSubtleFill,
                          shape: BoxShape.circle,
                          border: Border.all(color: c.border),
                        ),
                        child: Icon(
                          _filter == _TransferFilter.photos
                              ? Icons.photo_library_outlined
                              : (_filter == _TransferFilter.files
                                  ? Icons.insert_drive_file_outlined
                                  : Icons.swap_vert_rounded),
                          size: 22,
                          color: c.textSecondary,
                        ),
                      ),
                      const SizedBox(height: 12),
                      Text(
                        switch (_filter) {
                          _TransferFilter.all => '暂无传输记录',
                          _TransferFilter.files => '暂无文件传输记录',
                          _TransferFilter.photos => '暂无照片传输记录',
                        },
                        style: TextStyle(
                          fontSize: 14.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      const SizedBox(height: 5),
                      Text(
                        switch (_filter) {
                          _TransferFilter.photos =>
                            '电脑截图或相册分享的照片会归类在这里',
                          _TransferFilter.files =>
                            '电脑发送或复制并确认接收的文档/压缩包会归类在这里',
                          _TransferFilter.all =>
                            '相册点「分享 → LinkDrop」，微信文档点「用其他应用打开」均可秒发',
                        },
                        textAlign: TextAlign.center,
                        style: TextStyle(
                          fontSize: 12.5,
                          height: 1.45,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 112),
              sliver: SliverList.builder(
                itemCount: filtered.length,
                itemBuilder: (context, index) => RepaintBoundary(
                  child: _TransferTile(
                    record: filtered[index],
                    controller: widget.controller,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _TransferTabBar extends StatelessWidget {
  const _TransferTabBar({
    required this.selected,
    required this.allCount,
    required this.fileCount,
    required this.photoCount,
    required this.onChanged,
  });

  final _TransferFilter selected;
  final int allCount;
  final int fileCount;
  final int photoCount;
  final ValueChanged<_TransferFilter> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final tabs = [
      (_TransferFilter.all, '全部', allCount, Icons.layers_outlined),
      (_TransferFilter.files, '文件', fileCount, Icons.description_outlined),
      (_TransferFilter.photos, '照片', photoCount, Icons.photo_outlined),
    ];
    return Container(
      padding: const EdgeInsets.all(4),
      decoration: BoxDecoration(
        color: c.glassFill,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: c.border, width: 0.8),
      ),
      child: Row(
        children: [
          for (final tab in tabs)
            Expanded(
              child: TactileTap(
                pressedScale: 0.97,
                onTap: () => onChanged(tab.$1),
                child: AnimatedContainer(
                  duration: const Duration(milliseconds: 180),
                  curve: Curves.easeOutCubic,
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  decoration: BoxDecoration(
                    color: selected == tab.$1
                        ? c.accentSoft
                        : Colors.transparent,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.center,
                    children: [
                      Icon(
                        tab.$4,
                        size: 15,
                        color: selected == tab.$1 ? c.accent : c.textSecondary,
                      ),
                      const SizedBox(width: 5),
                      Text(
                        '${tab.$2} (${tab.$3})',
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: selected == tab.$1
                              ? FontWeight.w700
                              : FontWeight.w500,
                          color: selected == tab.$1
                              ? c.accent
                              : c.textSecondary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _BentoActionCard extends StatelessWidget {
  const _BentoActionCard({
    required this.icon,
    this.loading = false,
    required this.title,
    required this.subtitle,
    required this.emphasized,
    required this.onTap,
  });

  final IconData icon;
  final bool loading;
  final String title;
  final String subtitle;
  final bool emphasized;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return TactileTap(
      enabled: onTap != null && !loading,
      onTap: onTap,
      child: GlassCard(
        radius: 20,
        padding: const EdgeInsets.all(15),
        tint: emphasized ? c.accent : null,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Container(
              width: 36,
              height: 36,
              decoration: BoxDecoration(
                color: emphasized
                    ? Colors.white.withValues(alpha: 0.18)
                    : c.glassSubtleFill,
                borderRadius: BorderRadius.circular(11),
              ),
              child: Center(
                child: loading
                    ? const SizedBox(
                        width: 17,
                        height: 17,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(
                        icon,
                        size: 20,
                        color: emphasized ? Colors.white : c.textPrimary,
                      ),
              ),
            ),
            const SizedBox(height: 14),
            Text(
              title,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w600,
                color: emphasized ? Colors.white : c.textPrimary,
              ),
            ),
            const SizedBox(height: 2),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(
                fontSize: 12,
                color: emphasized
                    ? Colors.white.withValues(alpha: 0.78)
                    : c.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _TransferTile extends StatelessWidget {
  const _TransferTile({
    required this.record,
    required this.controller,
  });

  final TransferRecord record;
  final AppController controller;

  IconData _fileIcon(String name) {
    final lower = name.toLowerCase();
    if (lower.endsWith('.jpg') ||
        lower.endsWith('.jpeg') ||
        lower.endsWith('.png') ||
        lower.endsWith('.webp') ||
        lower.endsWith('.heic')) {
      return Icons.image_outlined;
    }
    if (lower.endsWith('.mp4') ||
        lower.endsWith('.mov') ||
        lower.endsWith('.mkv')) {
      return Icons.videocam_outlined;
    }
    if (lower.endsWith('.pdf') ||
        lower.endsWith('.doc') ||
        lower.endsWith('.docx') ||
        lower.endsWith('.txt')) {
      return Icons.description_outlined;
    }
    if (lower.endsWith('.zip') ||
        lower.endsWith('.rar') ||
        lower.endsWith('.7z') ||
        lower.endsWith('.tar.gz')) {
      return Icons.folder_zip_outlined;
    }
    return Icons.insert_drive_file_outlined;
  }

  Future<void> _openFile(BuildContext context) async {
    final ok = await controller.openSavedFile(
      record.savedPath,
      fileName: record.fileName,
    );
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法打开该文件，可能已被删除或系统暂无可用应用')),
      );
    }
  }

  Future<void> _deleteRecord(BuildContext context) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final deletedFile = await controller.deleteTransferRecord(
      record,
      deleteLocalFile: true,
    );
    messenger?.showSnackBar(
      SnackBar(
        content: Text(deletedFile ? '已删除本地文件与记录' : '已移除传输记录'),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final isSend = record.direction == TransferDirection.sending;
    final isDeleted = record.status == TransferStatus.deleted;
    final canOpen = !isSend &&
        !isDeleted &&
        record.status == TransferStatus.completed &&
        AppController.isOpenableSavedPath(record.savedPath);
    final displayPath = record.savedPath == null
        ? ''
        : (isSend
            ? record.savedPath!
            : controller.formatDisplayPath(
                record.savedPath,
                fileName: record.fileName,
              ));
    final isFriendlyLocation = !isSend &&
        (displayPath.startsWith('下载/') ||
            displayPath.startsWith('相册/') ||
            displayPath.startsWith('系统媒体库') ||
            displayPath.startsWith('已选目录'));

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Dismissible(
        key: ValueKey('tx-${record.id}'),
        direction: record.status == TransferStatus.transferring
            ? DismissDirection.none
            : DismissDirection.endToStart,
        onDismissed: (_) => _deleteRecord(context),
        background: Container(
          alignment: Alignment.centerRight,
          padding: const EdgeInsets.only(right: 22),
          decoration: BoxDecoration(
            color: c.danger.withValues(alpha: 0.16),
            borderRadius: BorderRadius.circular(18),
            border: Border.all(
              color: c.danger.withValues(alpha: 0.35),
              width: 0.9,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.delete_outline_rounded, size: 19, color: c.danger),
              const SizedBox(width: 6),
              Text(
                (!isSend && !isDeleted && canOpen) ? '删除文件' : '删除记录',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.danger,
                ),
              ),
            ],
          ),
        ),
        child: Opacity(
          opacity: isDeleted ? 0.65 : 1.0,
          child: TactileTap(
            enabled: canOpen,
            onTap: canOpen ? () => _openFile(context) : null,
            child: GlassCard(
              radius: 18,
              padding: const EdgeInsets.all(13),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Container(
                        width: 38,
                        height: 38,
                        decoration: BoxDecoration(
                          color: c.glassSubtleFill,
                          borderRadius: BorderRadius.circular(11),
                          border: Border.all(color: c.border, width: 0.8),
                        ),
                        child: Icon(
                          isDeleted
                              ? Icons.hide_image_outlined
                              : _fileIcon(record.fileName),
                          size: 19,
                          color: isDeleted
                              ? c.textTertiary
                              : (isSend ? c.accent : c.online),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              record.fileName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontWeight: FontWeight.w600,
                                fontSize: 14,
                                color: isDeleted
                                    ? c.textSecondary
                                    : c.textPrimary,
                                decoration: isDeleted
                                    ? TextDecoration.lineThrough
                                    : null,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              '${isSend ? "发往" : "来自"} ${record.peerName} · ${TransferRecord.formatBytes(record.totalBytes)}'
                              '${record.status == TransferStatus.completed && record.formattedSpeed.isNotEmpty ? ' · 均速 ${record.formattedSpeed}' : ''}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 12,
                                color: c.textSecondary,
                              ),
                            ),
                          ],
                        ),
                      ),
                      const SizedBox(width: 8),
                      switch (record.status) {
                        TransferStatus.completed =>
                          const QuietBadge(text: '已完成', success: true),
                        TransferStatus.deleted =>
                          const QuietBadge(text: '已删除'),
                        TransferStatus.failed =>
                          const QuietBadge(text: '失败', danger: true),
                        TransferStatus.transferring => QuietBadge(
                            text:
                                '${(record.progress * 100).toStringAsFixed(0)}%',
                            accent: true,
                          ),
                        _ => const QuietBadge(text: '等待中'),
                      },
                    ],
                  ),
                  if (record.status == TransferStatus.failed &&
                      record.errorMessage != null) ...[
                    const SizedBox(height: 6),
                    Text(
                      record.errorMessage!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 12, color: c.danger),
                    ),
                  ],
                  if (isDeleted) ...[
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        Icon(
                          Icons.info_outline_rounded,
                          size: 13.5,
                          color: c.textTertiary,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            '文件已从本机删除（左滑可移除此记录）',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ] else if (displayPath.isNotEmpty &&
                      (record.status == TransferStatus.completed ||
                          record.status == TransferStatus.pending)) ...[
                    const SizedBox(height: 7),
                    Row(
                      children: [
                        Icon(
                          record.status == TransferStatus.pending
                              ? Icons.schedule_rounded
                              : Icons.folder_outlined,
                          size: 13.5,
                          color: c.textTertiary,
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            displayPath,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontFamily:
                                  (isFriendlyLocation ||
                                          record.status ==
                                              TransferStatus.pending)
                                      ? null
                                      : 'monospace',
                              color: c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (canOpen) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        GlassButton(
                          label: '打开',
                          icon: Icons.open_in_new_rounded,
                          compact: true,
                          onTap: () => _openFile(context),
                        ),
                        const SizedBox(width: 8),
                        if (Platform.isAndroid)
                          GlassButton(
                            label: '分享',
                            icon: Icons.shortcut_rounded,
                            primary: false,
                            compact: true,
                            onTap: () async {
                              final ok = await controller.shareSavedFile(
                                pathOrUri: record.savedPath!,
                                fileName: record.fileName,
                              );
                              if (!ok && context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('无法调起系统分享')),
                                );
                              }
                            },
                          )
                        else
                          GlassButton(
                            label: '所在目录',
                            icon: Icons.folder_open_rounded,
                            primary: false,
                            compact: true,
                            onTap: () async {
                              final ok = await controller.openContainingFolder(
                                record.savedPath,
                              );
                              if (!ok && context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('无法打开所在文件夹')),
                                );
                              }
                            },
                          ),
                        const Spacer(),
                        TactileTap(
                          onTap: () => _deleteRecord(context),
                          child: Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 9,
                              vertical: 6,
                            ),
                            decoration: BoxDecoration(
                              color: c.danger.withValues(alpha: 0.10),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: c.danger.withValues(alpha: 0.25),
                                width: 0.8,
                              ),
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.delete_outline_rounded,
                                  size: 14,
                                  color: c.danger,
                                ),
                                const SizedBox(width: 3),
                                Text(
                                  '删除',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: c.danger,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                  if (record.status == TransferStatus.transferring) ...[
                    const SizedBox(height: 10),
                    ClipRRect(
                      borderRadius: BorderRadius.circular(999),
                      child: LinearProgressIndicator(
                        value: record.progress,
                        minHeight: 4,
                        backgroundColor: c.glassSubtleFill,
                      ),
                    ),
                    const SizedBox(height: 6),
                    Row(
                      children: [
                        Text(
                          record.totalBytes > 0
                              ? '${TransferRecord.formatBytes(record.transferredBytes)} / ${TransferRecord.formatBytes(record.totalBytes)}'
                              : TransferRecord.formatBytes(
                                  record.transferredBytes,
                                ),
                          style: TextStyle(
                            fontSize: 11.5,
                            fontFamily: 'monospace',
                            color: c.textSecondary,
                          ),
                        ),
                        const Spacer(),
                        if (record.formattedSpeed.isNotEmpty) ...[
                          Text(
                            record.formattedSpeed,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontFamily: 'monospace',
                              fontWeight: FontWeight.w600,
                              color: c.accent,
                            ),
                          ),
                          if (record.formattedEta.isNotEmpty) ...[
                            Text(
                              ' · 剩余 ${record.formattedEta}',
                              style: TextStyle(
                                fontSize: 11.5,
                                fontFamily: 'monospace',
                                color: c.textTertiary,
                              ),
                            ),
                          ],
                        ] else
                          Text(
                            '计算速率...',
                            style: TextStyle(
                              fontSize: 11.5,
                              color: c.textTertiary,
                            ),
                          ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
