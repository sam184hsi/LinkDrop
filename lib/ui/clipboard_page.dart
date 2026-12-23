import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../models/clipboard_item.dart';
import '../state/app_controller.dart';
import 'theme/app_theme.dart';
import 'widgets/glass_components.dart';

class ClipboardPage extends StatefulWidget {
  const ClipboardPage({super.key, required this.controller});

  final AppController controller;

  @override
  State<ClipboardPage> createState() => _ClipboardPageState();
}

class _ClipboardPageState extends State<ClipboardPage> {
  final _manualCtrl = TextEditingController();
  bool _pushing = false;

  @override
  void dispose() {
    _manualCtrl.dispose();
    super.dispose();
  }

  void _showReport(ClipboardPushReport report) {
    if (!mounted) return;
    String msg;
    if (report.clipboardEmpty) {
      msg = '剪贴板为空，请先复制文字、截图或直接输入发送';
    } else if (report.targetCount == 0 && report.lastError != null) {
      msg = report.lastError!;
    } else if (report.targetCount == 0) {
      msg = '请先在下方打开至少一台设备的「发出」开关';
    } else if (report.failCount == 0) {
      msg = '已推送${report.kindLabel ?? '剪贴板'}给 ${report.okCount} 台设备';
    } else {
      msg =
          '成功 ${report.okCount}，失败 ${report.failCount}（${report.lastError ?? "连接失败"}）';
    }
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _pushSystemClipboard() async {
    if (_pushing) return;
    setState(() => _pushing = true);
    try {
      final report = await widget.controller.pushCurrentClipboardNow();
      _showReport(report);
    } finally {
      if (mounted) setState(() => _pushing = false);
    }
  }

  Future<void> _pushManualText() async {
    final text = _manualCtrl.text;
    if (text.trim().isEmpty || _pushing) return;
    setState(() => _pushing = true);
    try {
      final report = await widget.controller.pushManualClipboardText(text);
      if (report.okCount > 0) _manualCtrl.clear();
      _showReport(report);
    } finally {
      if (mounted) setState(() => _pushing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final settings = widget.controller.settings;
    final devices = widget.controller.devices;
    final history = widget.controller.clipboardHistory;
    final pendingOffers = widget.controller.pendingFileOffers;
    final isMuted = widget.controller.isImageReceiveMuted;
    final syncErr = widget.controller.lastSyncError;

    final thumbCacheWidth =
        (MediaQuery.sizeOf(context).width * MediaQuery.devicePixelRatioOf(context))
            .round()
            .clamp(360, 960);

    return Scaffold(
      appBar: AppBar(
        title: const Text('剪贴板'),
        actions: [
          if (history.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: GlassButton(
                label: '清空',
                primary: false,
                compact: true,
                onTap: widget.controller.clearClipboardHistory,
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
          if (syncErr != null) ...[
            GlassCard(
              padding: const EdgeInsets.fromLTRB(14, 12, 8, 12),
              child: Row(
                children: [
                  Icon(Icons.error_outline_rounded, color: c.danger, size: 20),
                  const SizedBox(width: 10),
                  Expanded(
                    child: Text(
                      syncErr,
                      style: TextStyle(
                        fontSize: 12.5,
                        height: 1.4,
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                  IconButton(
                    icon: Icon(
                      Icons.close_rounded,
                      size: 18,
                      color: c.textSecondary,
                    ),
                    onPressed: widget.controller.clearLastSyncError,
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (isMuted) ...[
            GlassCard(
              padding: const EdgeInsets.all(14),
              child: Row(
                children: [
                  Container(
                    width: 38,
                    height: 38,
                    decoration: BoxDecoration(
                      color: c.warning.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(11),
                    ),
                    child: Icon(
                      Icons.notifications_paused_rounded,
                      size: 20,
                      color: c.warning,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '已暂停接收电脑截图',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: c.textPrimary,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          _formatMuteUntil(settings.imageMuteUntilMs),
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
                  GlassButton(
                    label: '取消限制',
                    compact: true,
                    onTap: () async {
                      await widget.controller.clearImageReceiveMute();
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已恢复接收电脑截图')),
                        );
                      }
                    },
                  ),
                ],
              ),
            ),
            const SizedBox(height: 12),
          ],
          if (pendingOffers.isNotEmpty) ...[
            SectionHeading(
              '待确认接收的文件',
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
                      onTap: () => widget.controller.acceptFileOffer(offer.offerId),
                    ),
                    const SizedBox(width: 6),
                    GlassButton(
                      label: '忽略',
                      primary: false,
                      compact: true,
                      onTap: () =>
                          widget.controller.declineFileOffer(offer.offerId),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 10),
          ],
          SizedBox(
            width: double.infinity,
            child: GlassButton(
              label: '一键推送本机剪贴板',
              icon: Icons.content_paste_go_rounded,
              loading: _pushing,
              onTap: _pushSystemClipboard,
            ),
          ),
          const SizedBox(height: 12),
          GlassCard(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                TextField(
                  controller: _manualCtrl,
                  maxLines: 3,
                  minLines: 1,
                  decoration: const InputDecoration(
                    hintText: '输入或粘贴文字，直接发送到已开启设备...',
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '支持文字、截图/图片及复制的文件（电脑端 ≤50MB）',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 11.5, color: c.textTertiary),
                      ),
                    ),
                    const SizedBox(width: 8),
                    GlassButton(
                      label: '发送',
                      icon: Icons.send_rounded,
                      primary: false,
                      compact: true,
                      loading: _pushing,
                      onTap: _pushManualText,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 20),
          if (devices.isNotEmpty) ...[
            const SectionHeading('按设备同步权限'),
            GlassCard(
              padding: const EdgeInsets.symmetric(vertical: 4),
              child: Column(
                children: [
                  for (var i = 0; i < devices.length; i++) ...[
                    if (i > 0) const Divider(),
                    Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 11,
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  devices[i].name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 14,
                                    color: c.textPrimary,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  devices[i].host,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11.5,
                                    fontFamily: 'monospace',
                                    color: c.textSecondary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          PillToggle(
                            label: '发出',
                            selected: devices[i].permissions.sendClipboard,
                            onChanged: (v) =>
                                widget.controller.updateDevicePermissions(
                              devices[i].id,
                              devices[i].permissions.copyWith(sendClipboard: v),
                            ),
                          ),
                          const SizedBox(width: 6),
                          PillToggle(
                            label: '接收',
                            selected: devices[i].permissions.receiveClipboard,
                            onChanged: (v) =>
                                widget.controller.updateDevicePermissions(
                              devices[i].id,
                              devices[i]
                                  .permissions
                                  .copyWith(receiveClipboard: v),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(height: 20),
          ],
          const SectionHeading('全局策略'),
          GlassCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                SwitchListTile(
                  title: const Text('接收远程剪贴板'),
                  subtitle: const Text('收到推送时写入本机剪贴板'),
                  value: settings.globalAcceptClipboard,
                  onChanged: (v) => widget.controller.updateSettings(
                    settings.copyWith(globalAcceptClipboard: v),
                  ),
                ),
                const Divider(),
                SwitchListTile(
                  title: const Text('前台 / 本机复制自动推送'),
                  subtitle: Text(
                    Platform.isAndroid
                        ? '切回 LinkDrop 前台自动推；在任意应用选中文字点「推给电脑」或点通知栏/快捷磁贴也可秒推'
                        : '支持文字、截图/图片与文件，电脑实时同步',
                  ),
                  value: settings.autoMonitorClipboard,
                  onChanged: (v) => widget.controller.updateSettings(
                    settings.copyWith(autoMonitorClipboard: v),
                  ),
                ),
                if (Platform.isAndroid) ...[
                  const Divider(),
                  SwitchListTile(
                    title: const Text('收到文件前先通知栏询问'),
                    subtitle: const Text('电脑复制或发来文件时先询问，点击接收再下载，避免误传'),
                    value: settings.confirmBeforeReceiveFile,
                    onChanged: (v) => widget.controller.updateSettings(
                      settings.copyWith(confirmBeforeReceiveFile: v),
                    ),
                  ),
                  const Divider(),
                  ListTile(
                    title: const Text('截图免打扰（暂停接收截图）'),
                    subtitle: Text(
                      isMuted
                          ? _formatMuteUntil(settings.imageMuteUntilMs)
                          : '正常接收电脑截图 · 也可在弹窗删除按钮中快速暂停',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        QuietBadge(
                          text: isMuted ? '已暂停' : '开启中',
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right_rounded,
                          color: c.textTertiary,
                        ),
                      ],
                    ),
                    onTap: () => _showImageMuteSheet(context),
                  ),
                  const Divider(),
                  SwitchListTile(
                    title: const Text('截图分享后自动删除'),
                    subtitle: const Text('点弹窗或卡片的分享箭头发出后，自动清理相册临时截图'),
                    value: settings.deleteImageAfterShare,
                    onChanged: (v) => widget.controller.updateSettings(
                      settings.copyWith(deleteImageAfterShare: v),
                    ),
                  ),
                  const Divider(),
                  ListTile(
                    title: const Text('临时截图保留上限'),
                    subtitle: Text(
                      settings.maxTempImages > 0
                          ? '最多保留最近 ${settings.maxTempImages} 张，超出自动删最早的（当前 ${widget.controller.trackedTempImageCount} 张）'
                          : '不限制数量（当前 ${widget.controller.trackedTempImageCount} 张）',
                    ),
                    trailing: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        QuietBadge(
                          text: settings.maxTempImages > 0
                              ? '${settings.maxTempImages} 张'
                              : '不限',
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.chevron_right_rounded,
                          color: c.textTertiary,
                        ),
                      ],
                    ),
                    onTap: () => _showTempImageLimitSheet(context),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 22),
          SectionHeading(
            '同步记录',
            trailing: Text(
              '左滑可删除 · ${history.length}',
              style: TextStyle(fontSize: 11.5, color: c.textTertiary),
            ),
          ),
                ],
              ),
            ),
          ),
          if (history.isEmpty)
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 112),
              sliver: SliverToBoxAdapter(
                child: GlassCard(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Center(
                    child: Text(
                      '暂无同步记录',
                      style: TextStyle(color: c.textSecondary),
                    ),
                  ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(18, 0, 18, 112),
              sliver: SliverList.builder(
                itemCount: history.length,
                itemBuilder: (context, index) => RepaintBoundary(
                  child: _buildHistoryCard(
                    context,
                    c,
                    history[index],
                    thumbCacheWidth,
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _copyHistoryItem(
    BuildContext context,
    ClipboardEntry item,
    String? imgPath,
    bool hasImageFile,
  ) async {
    if (hasImageFile && imgPath != null) {
      final ok = await widget.controller.copyImageToClipboard(
        imgPath,
        existingUri: item.savedPath,
        sha256Hex: item.sha256Hex,
        originDeviceId: item.isIncoming ? item.originDeviceId : null,
        originDeviceName: item.isIncoming ? item.originDeviceName : null,
      );
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(ok ? '已复制图片到剪贴板' : '复制图片失败')),
        );
      }
      return;
    }
    if (item.isFile && item.savedPath != null) {
      final copiedFile = await widget.controller.copyFilesToClipboard(
        [item.savedPath!],
        originDeviceId: item.isIncoming ? item.originDeviceId : null,
        originDeviceName: item.isIncoming ? item.originDeviceName : null,
      );
      if (!copiedFile) {
        final fallbackText = widget.controller.formatDisplayPath(
          item.savedPath,
          fileName: item.fileName,
        );
        await widget.controller.copyTextToLocalClipboard(
          fallbackText.isNotEmpty ? fallbackText : item.savedPath!,
        );
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              copiedFile
                  ? '已复制文件到剪贴板，可直接粘贴'
                  : '已复制文件位置（点击「打开」或「分享」可直接使用）',
            ),
          ),
        );
      }
      return;
    }
    await widget.controller.copyTextToLocalClipboard(item.text);
    if (context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已复制到剪贴板')),
      );
    }
  }

  Future<void> _openHistoryFile(
    BuildContext context,
    ClipboardEntry item, {
    String? fallbackPath,
  }) async {
    final target = AppController.isOpenableSavedPath(item.savedPath)
        ? item.savedPath
        : fallbackPath;
    final ok = await widget.controller.openSavedFile(
      target,
      fileName: item.fileName,
      mimeType: item.isImage ? item.contentType : null,
    );
    if (!ok && context.mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('无法打开该文件，可能已被移动或系统暂无可用应用')),
      );
    }
  }

  Future<void> _deleteHistoryItem(
    BuildContext context,
    ClipboardEntry item,
  ) async {
    final messenger = ScaffoldMessenger.maybeOf(context);
    final deletedFile = await widget.controller.deleteClipboardEntry(item);
    messenger?.showSnackBar(
      SnackBar(
        content: Text(
          item.isImage
              ? '已删除截图'
              : (deletedFile ? '已删除本地文件与记录' : '已删除记录'),
        ),
      ),
    );
  }

  Widget _buildHistoryCard(
    BuildContext context,
    AppColors c,
    ClipboardEntry item,
    int thumbCacheWidth,
  ) {
    final dt = DateTime.fromMillisecondsSinceEpoch(item.timestampMs);
    final timeStr =
        '${dt.hour.toString().padLeft(2, '0')}:${dt.minute.toString().padLeft(2, '0')}:${dt.second.toString().padLeft(2, '0')}';
    final tint = item.isIncoming ? c.online : c.accent;
    final imgPath = item.localImagePath;
    final hasImageFile = item.isImage && imgPath != null && imgPath.isNotEmpty;
    final canOpenFile =
        item.isFile && AppController.isOpenableSavedPath(item.savedPath);
    final canOpenImage = hasImageFile &&
        AppController.isOpenableSavedPath(item.savedPath ?? imgPath);
    final displayFilePath = item.isFile && item.savedPath != null
        ? widget.controller.formatDisplayPath(
            item.savedPath,
            fileName: item.fileName,
          )
        : '';
    final isFriendlyFilePath = displayFilePath.startsWith('下载/') ||
        displayFilePath.startsWith('相册/') ||
        displayFilePath.startsWith('系统媒体库') ||
        displayFilePath.startsWith('已选目录');

    final leadingIcon = item.isImage
        ? Icons.image_outlined
        : (item.isFile
            ? Icons.insert_drive_file_outlined
            : (item.isIncoming
                ? Icons.south_west_rounded
                : Icons.north_east_rounded));

    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: Dismissible(
        key: ValueKey('clip-${item.id}'),
        direction: DismissDirection.endToStart,
        onDismissed: (_) => _deleteHistoryItem(context, item),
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
                item.isImage
                    ? '删除截图'
                    : (item.isIncoming && item.isFile ? '删除文件' : '删除记录'),
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: c.danger,
                ),
              ),
            ],
          ),
        ),
        child: GlassCard(
          radius: 18,
          padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Container(
                    width: 32,
                    height: 32,
                    decoration: BoxDecoration(
                      color: tint.withValues(alpha: 0.14),
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(
                      leadingIcon,
                      size: 16,
                      color: tint,
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (hasImageFile) ...[
                          GestureDetector(
                            onTap: () =>
                                _showImagePreview(context, item, imgPath),
                            child: ClipRRect(
                              borderRadius: BorderRadius.circular(12),
                              child: Container(
                                decoration: BoxDecoration(
                                  border: Border.all(color: c.border),
                                  borderRadius: BorderRadius.circular(12),
                                ),
                                child: Image.file(
                                  File(imgPath),
                                  height: 140,
                                  width: double.infinity,
                                  fit: BoxFit.cover,
                                  cacheWidth: thumbCacheWidth,
                                  filterQuality: FilterQuality.medium,
                                  gaplessPlayback: true,
                                  errorBuilder: (_, _, _) => Padding(
                                    padding: const EdgeInsets.all(12),
                                    child: Text(
                                      item.fileName ?? item.text,
                                      style: TextStyle(color: c.textSecondary),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                      const SizedBox(height: 6),
                      Text(
                        item.fileName ?? item.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                      if (item.isKept) ...[
                        const SizedBox(height: 2),
                        Text(
                          '已永久保存到相册 · 不受数量上限与分享删除影响',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            fontWeight: FontWeight.w500,
                            color: c.online,
                          ),
                        ),
                      ] else if (item.savedPath
                              ?.startsWith('content://media/') ==
                          true) ...[
                        const SizedBox(height: 2),
                        Text(
                          '临时存入相册 · 微信点「+」可直接发（点保存永久保留）',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 11,
                            color: c.textSecondary,
                          ),
                        ),
                      ],
                    ] else if (item.isFile) ...[
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: canOpenFile
                            ? () => _openHistoryFile(context, item)
                            : null,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              item.fileName ?? item.text,
                              maxLines: 2,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: 13.5,
                                fontWeight: FontWeight.w600,
                                color: c.textPrimary,
                              ),
                            ),
                            if (displayFilePath.isNotEmpty) ...[
                              const SizedBox(height: 3),
                              Row(
                                children: [
                                  Icon(
                                    Icons.folder_outlined,
                                    size: 13,
                                    color: c.textTertiary,
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      displayFilePath,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 11.5,
                                        fontFamily: isFriendlyFilePath
                                            ? null
                                            : 'monospace',
                                        color: c.textSecondary,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ],
                          ],
                        ),
                      ),
                    ] else
                      GestureDetector(
                        behavior: HitTestBehavior.opaque,
                        onTap: () => _copyHistoryItem(
                          context,
                          item,
                          imgPath,
                          hasImageFile,
                        ),
                        child: Text(
                          item.text,
                          maxLines: 4,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontSize: 13.5,
                            height: 1.45,
                            color: c.textPrimary,
                          ),
                        ),
                      ),
                    const SizedBox(height: 4),
                    Text(
                      '${item.isIncoming ? "来自" : "发自"} ${item.originDeviceName} · $timeStr',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11.5,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          const SizedBox(height: 9),
          Padding(
            padding: const EdgeInsets.only(left: 44),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                if (hasImageFile) ...[
                  if (Platform.isAndroid)
                    _CardActionChip(
                      icon: Icons.shortcut_rounded,
                      label: '分享',
                      emphasized: true,
                      onTap: () async {
                        final ok =
                            await widget.controller.shareClipboardEntry(item);
                        if (!ok && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('无法调起系统分享')),
                          );
                        }
                      },
                    ),
                  if (canOpenImage)
                    _CardActionChip(
                      icon: Icons.open_in_new_rounded,
                      label: '打开',
                      emphasized: !Platform.isAndroid,
                      onTap: () => _openHistoryFile(
                        context,
                        item,
                        fallbackPath: imgPath,
                      ),
                    ),
                  if (Platform.isAndroid)
                    _CardActionChip(
                      icon: item.isKept
                          ? Icons.download_done_rounded
                          : Icons.download_rounded,
                      label: item.isKept ? '已保存' : '保存',
                      success: true,
                      onTap: item.isKept
                          ? null
                          : () async {
                              await widget.controller.keepClipboardEntry(item);
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content:
                                        Text('已永久保存到相册（不受上限与分享删除影响）'),
                                  ),
                                );
                              }
                            },
                    ),
                  _CardActionChip(
                    icon: Icons.delete_outline_rounded,
                    label: '删除',
                    danger: true,
                    onTap: () => _deleteHistoryItem(context, item),
                  ),
                ] else if (item.isFile) ...[
                  if (canOpenFile)
                    _CardActionChip(
                      icon: Icons.open_in_new_rounded,
                      label: '打开',
                      emphasized: true,
                      onTap: () => _openHistoryFile(context, item),
                    ),
                  if (Platform.isAndroid && canOpenFile)
                    _CardActionChip(
                      icon: Icons.shortcut_rounded,
                      label: '分享',
                      onTap: () async {
                        final ok =
                            await widget.controller.shareClipboardEntry(item);
                        if (!ok && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('无法调起系统分享')),
                          );
                        }
                      },
                    ),
                  if (!Platform.isAndroid && canOpenFile)
                    _CardActionChip(
                      icon: Icons.folder_open_rounded,
                      label: '所在目录',
                      onTap: () async {
                        final ok = await widget.controller
                            .openContainingFolder(item.savedPath);
                        if (!ok && context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('无法打开所在文件夹')),
                          );
                        }
                      },
                    ),
                  _CardActionChip(
                    icon: Icons.copy_rounded,
                    label: '复制',
                    onTap: () =>
                        _copyHistoryItem(context, item, imgPath, hasImageFile),
                  ),
                  _CardActionChip(
                    icon: Icons.delete_outline_rounded,
                    label: '删除',
                    danger: true,
                    onTap: () => _deleteHistoryItem(context, item),
                  ),
                ] else ...[
                  _CardActionChip(
                    icon: Icons.copy_rounded,
                    label: '复制',
                    emphasized: true,
                    onTap: () =>
                        _copyHistoryItem(context, item, imgPath, hasImageFile),
                  ),
                  _CardActionChip(
                    icon: Icons.delete_outline_rounded,
                    label: '删除',
                    danger: true,
                    onTap: () => _deleteHistoryItem(context, item),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    ),
    ),
    );
  }

  String _formatMuteUntil(int untilMs) {
    final now = DateTime.now();
    final target = DateTime.fromMillisecondsSinceEpoch(untilMs);
    final diff = target.difference(now);
    final hm =
        '${target.hour.toString().padLeft(2, '0')}:${target.minute.toString().padLeft(2, '0')}';
    final dayPrefix = target.day == now.day ? '' : '明日 ';
    if (diff.inMinutes < 1) return '即将恢复接收（$dayPrefix$hm）';
    if (diff.inHours >= 1) {
      final h = diff.inHours;
      final m = diff.inMinutes % 60;
      return '还剩 $h 小时${m > 0 ? ' $m 分钟' : ''} · $dayPrefix$hm 自动恢复';
    }
    return '还剩 ${diff.inMinutes} 分钟 · $dayPrefix$hm 自动恢复';
  }

  void _showImageMuteSheet(BuildContext context) {
    final c = AppColors.of(context);
    final isMuted = widget.controller.isImageReceiveMuted;
    const options = [
      ('10 分钟', Duration(minutes: 10)),
      ('30 分钟', Duration(minutes: 30)),
      ('60 分钟', Duration(minutes: 60)),
      ('一天 (24h)', Duration(hours: 24)),
    ];
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
        child: GlassCard(
          enableBlur: true,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '截图接收免打扰',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                isMuted
                    ? _formatMuteUntil(widget.controller.settings.imageMuteUntilMs)
                    : '暂停期间电脑截图将不会发送到手机，文字和文件不受影响',
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: options.map((opt) {
                  return PillToggle(
                    label: opt.$1,
                    selected: false,
                    onChanged: (_) async {
                      await widget.controller.muteImageReceiveFor(opt.$2);
                      if (ctx.mounted) Navigator.pop(ctx);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(content: Text('${opt.$1}内不再接收电脑截图')),
                        );
                      }
                    },
                  );
                }).toList(),
              ),
              if (isMuted) ...[
                const SizedBox(height: 14),
                const Divider(),
                const SizedBox(height: 8),
                GlassButton(
                  label: '立即恢复接收电脑截图',
                  icon: Icons.notifications_active_outlined,
                  compact: true,
                  onTap: () async {
                    await widget.controller.clearImageReceiveMute();
                    if (ctx.mounted) Navigator.pop(ctx);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('已取消限制，恢复接收电脑截图')),
                      );
                    }
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  void _showTempImageLimitSheet(BuildContext context) {
    final c = AppColors.of(context);
    final current = widget.controller.settings.maxTempImages;
    const options = [5, 10, 20, 50, 0];
    showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
        child: GlassCard(
          enableBlur: true,
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '临时截图保留上限',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '仅清理 LinkDrop 同步到相册的临时截图，不会动你原本的照片',
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: options.map((n) {
                  final selected = current == n;
                  final label = n == 0 ? '不限制' : '保留 $n 张';
                  return PillToggle(
                    label: label,
                    selected: selected,
                    onChanged: (_) async {
                      await widget.controller.updateSettings(
                        widget.controller.settings.copyWith(maxTempImages: n),
                      );
                      if (ctx.mounted) Navigator.pop(ctx);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          SnackBar(
                            content: Text(
                              n == 0 ? '已设为不限制保留数量' : '已设为最多保留最近 $n 张临时截图',
                            ),
                          ),
                        );
                      }
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 14),
              const Divider(),
              const SizedBox(height: 8),
              GlassButton(
                label: '立即清空已保存的临时截图（${widget.controller.trackedTempImageCount} 张）',
                icon: Icons.delete_sweep_outlined,
                primary: false,
                compact: true,
                onTap: () async {
                  final deleted = await widget.controller.clearAllTempImages();
                  if (ctx.mounted) Navigator.pop(ctx);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('已清理 $deleted 张临时截图')),
                    );
                  }
                },
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _showImagePreview(
    BuildContext context,
    ClipboardEntry item,
    String path,
  ) {
    final c = AppColors.of(context);
    showDialog<void>(
      context: context,
      builder: (ctx) => Dialog(
        backgroundColor: Colors.transparent,
        insetPadding: const EdgeInsets.all(18),
        child: GlassCard(
          enableBlur: true,
          padding: const EdgeInsets.all(12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ClipRRect(
                borderRadius: BorderRadius.circular(14),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 460),
                  child: Image.file(File(path), fit: BoxFit.contain),
                ),
              ),
              const SizedBox(height: 10),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      item.fileName ?? '截图预览',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(fontSize: 13),
                    ),
                  ),
                  if (Platform.isAndroid) ...[
                    GlassButton(
                      label: '分享',
                      icon: Icons.shortcut_rounded,
                      compact: true,
                      onTap: () async {
                        if (ctx.mounted) Navigator.pop(ctx);
                        await widget.controller.shareClipboardEntry(item);
                      },
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      icon: Icon(
                        item.isKept
                            ? Icons.download_done_rounded
                            : Icons.download_rounded,
                        size: 20,
                        color: c.online,
                      ),
                      tooltip: item.isKept ? '已永久保存' : '永久保存',
                      onPressed: item.isKept
                          ? null
                          : () async {
                              await widget.controller.keepClipboardEntry(item);
                              if (ctx.mounted) Navigator.pop(ctx);
                              if (context.mounted) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(
                                    content: Text('已永久保存到相册（不受上限与分享删除影响）'),
                                  ),
                                );
                              }
                            },
                    ),
                  ],
                  IconButton(
                    icon: Icon(
                      Icons.open_in_new_rounded,
                      size: 19,
                      color: c.textSecondary,
                    ),
                    tooltip: '系统应用打开',
                    onPressed: () async {
                      if (ctx.mounted) Navigator.pop(ctx);
                      await _openHistoryFile(context, item, fallbackPath: path);
                    },
                  ),
                  if (!Platform.isAndroid)
                    IconButton(
                      icon: Icon(Icons.copy_rounded, size: 19, color: c.textSecondary),
                      tooltip: '复制图片',
                      onPressed: () async {
                        final ok = await widget.controller.copyImageToClipboard(
                          path,
                          existingUri: item.savedPath,
                          sha256Hex: item.sha256Hex,
                          originDeviceId:
                              item.isIncoming ? item.originDeviceId : null,
                          originDeviceName:
                              item.isIncoming ? item.originDeviceName : null,
                        );
                        if (ctx.mounted) Navigator.pop(ctx);
                        if (context.mounted) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text(
                                ok ? '已写入系统图片剪贴板' : '复制失败',
                              ),
                            ),
                          );
                        }
                      },
                    ),
                  IconButton(
                    icon: Icon(Icons.delete_outline_rounded, size: 20, color: c.danger),
                    tooltip: '删除截图',
                    onPressed: () async {
                      if (ctx.mounted) Navigator.pop(ctx);
                      await widget.controller.deleteClipboardEntry(item);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已删除临时截图')),
                        );
                      }
                    },
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _CardActionChip extends StatelessWidget {
  const _CardActionChip({
    required this.icon,
    required this.label,
    required this.onTap,
    this.emphasized = false,
    this.success = false,
    this.danger = false,
  });

  final IconData icon;
  final String label;
  final VoidCallback? onTap;
  final bool emphasized;
  final bool success;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final enabled = onTap != null;

    Color fg = c.textPrimary;
    Color bg = c.glassSubtleFill;
    Color border = c.border;

    if (emphasized) {
      fg = c.accent;
      bg = c.accent.withValues(alpha: 0.13);
      border = c.accent.withValues(alpha: 0.30);
    } else if (success) {
      fg = c.online;
      bg = c.online.withValues(alpha: 0.12);
      border = c.online.withValues(alpha: 0.28);
    } else if (danger) {
      fg = c.danger;
      bg = c.danger.withValues(alpha: 0.10);
      border = c.danger.withValues(alpha: 0.25);
    }

    if (!enabled) {
      fg = fg.withValues(alpha: 0.65);
    }

    return TactileTap(
      enabled: enabled,
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: border, width: 0.8),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 14, color: fg),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
