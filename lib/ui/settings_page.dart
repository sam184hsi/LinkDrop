import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models/device.dart';
import '../services/storage_service.dart';
import '../state/app_controller.dart';
import 'theme/app_theme.dart';
import 'widgets/glass_components.dart';

class SettingsPage extends StatelessWidget {
  const SettingsPage({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final s = controller.settings;

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 6, 18, 112),
        children: [
          const SectionHeading('本机配对码'),
          GlassCard(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: c.accentSoft,
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        Icons.qr_code_2_rounded,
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
                            s.deviceName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 15,
                              color: c.textPrimary,
                            ),
                          ),
                          Text(
                            controller.localIps.isNotEmpty
                                ? controller.localIps.join(' · ')
                                : '127.0.0.1',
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
                  ],
                ),
                const SizedBox(height: 12),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: c.glassSubtleFill,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: c.border, width: 0.8),
                  ),
                  child: SelectableText(
                    controller.myPairingUri,
                    style: TextStyle(
                      fontFamily: 'monospace',
                      fontSize: 11.5,
                      color: c.textSecondary,
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: GlassButton(
                        label: '复制配对链接',
                        icon: Icons.copy_rounded,
                        compact: true,
                        onTap: () async {
                          await controller.copyTextToLocalClipboard(
                            controller.myPairingUri,
                          );
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已复制配对链接')),
                            );
                          }
                        },
                      ),
                    ),
                    const SizedBox(width: 8),
                    GlassButton(
                      label: '刷新 IP',
                      icon: Icons.refresh_rounded,
                      primary: false,
                      compact: true,
                      onTap: controller.refreshLocalIps,
                    ),
                  ],
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          const SectionHeading('身份与网络'),
          GlassCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                ListTile(
                  leading: Icon(Icons.badge_outlined, color: c.textSecondary),
                  title: const Text('设备名称'),
                  subtitle: Text(
                    s.deviceName,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  trailing: Icon(
                    Icons.chevron_right_rounded,
                    color: c.textTertiary,
                  ),
                  onTap: () => _editTextDialog(
                    context,
                    title: '修改设备名称',
                    initial: s.deviceName,
                    onSave: (val) => controller.updateSettings(
                      s.copyWith(deviceName: val),
                    ),
                  ),
                ),
                const Divider(),
                ListTile(
                  leading: Icon(Icons.lan_outlined, color: c.textSecondary),
                  title: const Text('监听端口'),
                  subtitle: Text('TCP ${s.port}'),
                  trailing: Icon(
                    Icons.chevron_right_rounded,
                    color: c.textTertiary,
                  ),
                  onTap: () => _editTextDialog(
                    context,
                    title: '修改监听端口',
                    initial: s.port.toString(),
                    keyboardType: TextInputType.number,
                    onSave: (val) {
                      final p = int.tryParse(val);
                      if (p != null && p >= 1024 && p <= 65535) {
                        controller.updateSettings(
                          s.copyWith(port: p),
                          shouldRestartServer: true,
                        );
                      }
                    },
                  ),
                ),
                const Divider(),
                ListTile(
                  leading: Icon(Icons.key_outlined, color: c.textSecondary),
                  title: const Text('配对口令'),
                  subtitle: Text(
                    s.token,
                    style: const TextStyle(fontFamily: 'monospace'),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        icon: Icon(
                          Icons.autorenew_rounded,
                          size: 20,
                          color: c.textSecondary,
                        ),
                        tooltip: '重新生成',
                        onPressed: () => controller.updateSettings(
                          s.copyWith(
                            token: StorageService.generateRandomToken(),
                          ),
                        ),
                      ),
                      IconButton(
                        icon: Icon(
                          Icons.edit_outlined,
                          size: 20,
                          color: c.textSecondary,
                        ),
                        tooltip: '自定义',
                        onPressed: () => _editTextDialog(
                          context,
                          title: '自定义配对口令',
                          initial: s.token,
                          onSave: (val) => controller.updateSettings(
                            s.copyWith(token: val),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(height: 22),
          const SectionHeading('中转 Hub（跨网 / 双手机互传）'),
          GlassCard(
            padding: const EdgeInsets.all(15),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Container(
                      width: 36,
                      height: 36,
                      decoration: BoxDecoration(
                        color: controller.hubConnected
                            ? c.onlineSoft
                            : c.glassSubtleFill,
                        borderRadius: BorderRadius.circular(11),
                      ),
                      child: Icon(
                        Icons.hub_rounded,
                        size: 19,
                        color: controller.hubConnected
                            ? c.online
                            : c.textSecondary,
                      ),
                    ),
                    const SizedBox(width: 11),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              LivePulseDot(
                                active: controller.hubConnected,
                                size: 6.5,
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  s.hasHub ? s.hubConfig.name : '未配置中转 Hub',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontWeight: FontWeight.w600,
                                    fontSize: 14.5,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 2),
                          Text(
                            s.hasHub
                                ? (controller.hubConnected
                                    ? '${s.hubHost}:${s.hubPort}'
                                        '${controller.hubLatencyMs != null ? ' · ${controller.hubLatencyMs}ms' : ''}'
                                        ' · ${controller.hubOnlinePeerCount} 台在线'
                                    : (controller.hubError ??
                                        '${s.hubHost}:${s.hubPort} · 连接中...'))
                                : '直连不通时（如校园网隔离/5G/双 Clash 手机）自动经 Hub 中转并发现设备',
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: controller.hubConnected
                                  ? c.online
                                  : c.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Row(
                  children: [
                    Expanded(
                      child: GlassButton(
                        label: s.hasHub ? '修改 Hub' : '配置 Hub',
                        icon: Icons.settings_ethernet_rounded,
                        compact: true,
                        onTap: () => _editHubDialog(context),
                      ),
                    ),
                    if (s.hasHub) ...[
                      const SizedBox(width: 8),
                      GlassButton(
                        label: '复制链接',
                        icon: Icons.copy_rounded,
                        primary: false,
                        compact: true,
                        onTap: () async {
                          await controller.copyTextToLocalClipboard(
                            s.hubConfig.toHubUri(),
                          );
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(
                                content: Text('已复制 Hub 链接，可直接粘贴到另一台设备'),
                              ),
                            );
                          }
                        },
                      ),
                      const SizedBox(width: 8),
                      IconButton(
                        tooltip: '清除 Hub',
                        icon: Icon(
                          Icons.link_off_rounded,
                          size: 20,
                          color: c.danger,
                        ),
                        onPressed: () async {
                          await controller.updateHubConfig(null);
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已断开并清除中转 Hub')),
                            );
                          }
                        },
                      ),
                    ],
                  ],
                ),
                if (s.hasHub) ...[
                  const SizedBox(height: 10),
                  const Divider(),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    title: const Text(
                      '自动向 Hub 新设备同步剪贴板',
                      style: TextStyle(fontSize: 13.5),
                    ),
                    subtitle: const Text(
                      '关闭更安全：新加入 Hub 的设备需在「设备」页手动开启「剪贴板发出」后才同步',
                      style: TextStyle(fontSize: 11.5),
                    ),
                    value: s.autoSendClipboardToHubPeers,
                    onChanged: (v) => controller.updateSettings(
                      s.copyWith(autoSendClipboardToHubPeers: v),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 22),
          const SectionHeading('存储与后台保活'),
          GlassCard(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Column(
              children: [
                if (Platform.isAndroid)
                  ListTile(
                    leading: Icon(
                      Icons.folder_outlined,
                      color: c.textSecondary,
                    ),
                    title: const Text('保存目录（SAF）'),
                    subtitle: Text(
                      s.safDisplayName != null
                          ? s.safDisplayName!
                          : '默认存至 Download/LinkDrop（可另选其他目录）',
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: GlassButton(
                      label: '选择',
                      primary: false,
                      compact: true,
                      onTap: () async {
                        final picked =
                            await controller.pickAndroidSafDirectory();
                        if (context.mounted && picked != null) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(
                              content: Text('已授权保存到：${picked.displayName}'),
                            ),
                          );
                        }
                      },
                    ),
                  )
                else
                  ListTile(
                    leading: Icon(
                      Icons.folder_outlined,
                      color: c.textSecondary,
                    ),
                    title: const Text('保存目录'),
                    subtitle: Text(
                      s.saveDirectory,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    trailing: GlassButton(
                      label: '更改',
                      primary: false,
                      compact: true,
                      onTap: () async {
                        final uri = await FilePicker.pickDirectory();
                        final dir = uri == null
                            ? null
                            : (uri.scheme == 'file'
                                ? uri.toFilePath()
                                : uri.toString());
                        if (dir != null && dir.isNotEmpty) {
                          await controller.updateSettings(
                            s.copyWith(saveDirectory: dir),
                          );
                        }
                      },
                    ),
                  ),
                const Divider(),
                SwitchListTile(
                  title: const Text('允许接收文件'),
                  value: s.globalAcceptFiles,
                  onChanged: (v) => controller.updateSettings(
                    s.copyWith(globalAcceptFiles: v),
                  ),
                ),
                if (Platform.isAndroid) ...[
                  const Divider(),
                  SwitchListTile(
                    title: const Text('收到文件前在通知栏询问'),
                    subtitle: const Text('电脑复制或发送文件时先询问，点击接收再下载'),
                    value: s.confirmBeforeReceiveFile,
                    onChanged: (v) => controller.updateSettings(
                      s.copyWith(confirmBeforeReceiveFile: v),
                    ),
                  ),
                  const Divider(),
                  ListTile(
                    leading: Icon(
                      controller.isImageReceiveMuted
                          ? Icons.notifications_paused_rounded
                          : Icons.notifications_active_outlined,
                      color: controller.isImageReceiveMuted
                          ? c.warning
                          : c.textSecondary,
                    ),
                    title: const Text('电脑截图免打扰'),
                    subtitle: Text(
                      controller.isImageReceiveMuted
                          ? _formatMuteUntil(s.imageMuteUntilMs)
                          : '正常接收电脑截图（点此可暂停 10/30/60 分钟或一天）',
                    ),
                    trailing: controller.isImageReceiveMuted
                        ? GlassButton(
                            label: '取消限制',
                            compact: true,
                            onTap: controller.clearImageReceiveMute,
                          )
                        : const QuietBadge(text: '开启中'),
                    onTap: () => _pickImageMute(context),
                  ),
                  const Divider(),
                  SwitchListTile(
                    title: const Text('后台常驻接收服务'),
                    subtitle: const Text('通知栏挂起防杀后台，点击通知即可推送剪贴板'),
                    value: s.keepAliveInBackground,
                    onChanged: (v) => controller.updateSettings(
                      s.copyWith(keepAliveInBackground: v),
                    ),
                  ),
                  const Divider(),
                  SwitchListTile(
                    title: const Text('分享发送后自动返回'),
                    subtitle: const Text('在相册分享传完后自动回到原应用'),
                    value: s.autoReturnAfterQuickShare,
                    onChanged: (v) => controller.updateSettings(
                      s.copyWith(autoReturnAfterQuickShare: v),
                    ),
                  ),
                  const Divider(),
                  SwitchListTile(
                    title: const Text('收到截图分享后自动删除'),
                    subtitle: const Text('点击弹窗分享箭头发出后自动清理相册中的临时截图'),
                    value: s.deleteImageAfterShare,
                    onChanged: (v) => controller.updateSettings(
                      s.copyWith(deleteImageAfterShare: v),
                    ),
                  ),
                  const Divider(),
                  ListTile(
                    leading: Icon(
                      Icons.auto_delete_outlined,
                      color: c.textSecondary,
                    ),
                    title: const Text('临时截图保留上限'),
                    subtitle: Text(
                      s.maxTempImages > 0
                          ? '保留最近 ${s.maxTempImages} 张，超出自动清理最早的（当前 ${controller.trackedTempImageCount} 张）'
                          : '不限制数量（当前 ${controller.trackedTempImageCount} 张）',
                    ),
                    trailing: QuietBadge(
                      text: s.maxTempImages > 0 ? '${s.maxTempImages} 张' : '不限',
                    ),
                    onTap: () => _pickTempImageLimit(context),
                  ),
                ],
              ],
            ),
          ),
        ],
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
      return '还剩 ${diff.inHours} 小时 · $dayPrefix$hm 自动恢复';
    }
    return '还剩 ${diff.inMinutes} 分钟 · $dayPrefix$hm 自动恢复';
  }

  Future<void> _pickImageMute(BuildContext context) async {
    final c = AppColors.of(context);
    final isMuted = controller.isImageReceiveMuted;
    const options = [
      ('10 分钟', Duration(minutes: 10)),
      ('30 分钟', Duration(minutes: 30)),
      ('60 分钟', Duration(minutes: 60)),
      ('一天 (24h)', Duration(hours: 24)),
    ];
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
        child: GlassCard(
          padding: const EdgeInsets.fromLTRB(16, 16, 16, 12),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '暂停接收电脑截图',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  color: c.textPrimary,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                '期间不会接收电脑截图，可随时在此或「剪贴板」页取消限制',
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
                      await controller.muteImageReceiveFor(opt.$2);
                      if (ctx.mounted) Navigator.pop(ctx);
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
                    await controller.clearImageReceiveMute();
                    if (ctx.mounted) Navigator.pop(ctx);
                  },
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _pickTempImageLimit(BuildContext context) async {
    final c = AppColors.of(context);
    final s = controller.settings;
    const options = [5, 10, 20, 50, 0];
    await showModalBottomSheet<void>(
      context: context,
      backgroundColor: Colors.transparent,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.fromLTRB(14, 0, 14, 20),
        child: GlassCard(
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
                '超出上限时自动删除最早接收的临时截图（仅限 LinkDrop 接收的图片）',
                style: TextStyle(fontSize: 12, color: c.textSecondary),
              ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: options.map((n) {
                  return PillToggle(
                    label: n == 0 ? '不限制' : '保留 $n 张',
                    selected: s.maxTempImages == n,
                    onChanged: (_) async {
                      await controller.updateSettings(
                        s.copyWith(maxTempImages: n),
                      );
                      if (ctx.mounted) Navigator.pop(ctx);
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 14),
              const Divider(),
              const SizedBox(height: 8),
              GlassButton(
                label: '立即清空全部临时截图（${controller.trackedTempImageCount} 张）',
                icon: Icons.delete_sweep_outlined,
                primary: false,
                compact: true,
                onTap: () async {
                  final count = await controller.clearAllTempImages();
                  if (ctx.mounted) Navigator.pop(ctx);
                  if (context.mounted) {
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(content: Text('已清理 $count 张临时截图')),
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

  Future<void> _editHubDialog(BuildContext context) async {
    final current = controller.settings.hubConfig;
    final uriCtrl = TextEditingController();
    final nameCtrl = TextEditingController(
      text: current.isConfigured ? current.name : 'LinkDrop Hub',
    );
    final hostCtrl = TextEditingController(text: current.host);
    final portCtrl = TextEditingController(text: current.port.toString());
    final tokenCtrl = TextEditingController(text: current.token);

    await showDialog<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setState) => AlertDialog(
          title: const Text('配置中转 Hub'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: uriCtrl,
                  decoration: InputDecoration(
                    labelText: '一键粘贴链接 (linkdrop://hub?...)',
                    suffixIcon: IconButton(
                      icon: const Icon(Icons.paste_rounded, size: 19),
                      tooltip: '粘贴并解析',
                      onPressed: () async {
                        final data =
                            await Clipboard.getData(Clipboard.kTextPlain);
                        final raw = data?.text?.trim() ?? '';
                        uriCtrl.text = raw;
                        final parsed = HubConfig.parseHubUri(raw);
                        if (parsed != null) {
                          setState(() {
                            nameCtrl.text = parsed.name;
                            hostCtrl.text = parsed.host;
                            portCtrl.text = parsed.port.toString();
                            tokenCtrl.text = parsed.token;
                          });
                        }
                      },
                    ),
                  ),
                  onChanged: (val) {
                    final parsed = HubConfig.parseHubUri(val);
                    if (parsed != null) {
                      setState(() {
                        nameCtrl.text = parsed.name;
                        hostCtrl.text = parsed.host;
                        portCtrl.text = parsed.port.toString();
                        tokenCtrl.text = parsed.token;
                      });
                    }
                  },
                ),
                const SizedBox(height: 12),
                const Divider(),
                const SizedBox(height: 10),
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: 'Hub 名称'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: hostCtrl,
                  decoration: const InputDecoration(
                    labelText: 'Hub 地址（如 Tailscale IP）',
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: portCtrl,
                  keyboardType: TextInputType.number,
                  decoration: const InputDecoration(labelText: '端口'),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: tokenCtrl,
                  decoration: const InputDecoration(labelText: 'Hub 口令'),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            GlassButton(
              label: '保存并连接',
              compact: true,
              onTap: () async {
                final host = hostCtrl.text.trim();
                if (host.isEmpty) return;
                final port = int.tryParse(portCtrl.text.trim()) ?? 53320;
                final cfg = HubConfig(
                  host: host,
                  port: port,
                  token: tokenCtrl.text.trim(),
                  name: nameCtrl.text.trim().isEmpty
                      ? host
                      : nameCtrl.text.trim(),
                );
                if (ctx.mounted) Navigator.pop(ctx);
                final res = await controller.updateHubConfig(cfg);
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(
                        res.ok
                            ? '中转 Hub 已连接（${res.latencyMs ?? 0}ms）'
                            : '已保存 Hub，连接待重试：${res.error ?? "请确认 Tailscale 已开启"}',
                      ),
                    ),
                  );
                }
              },
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _editTextDialog(
    BuildContext context, {
    required String title,
    required String initial,
    required ValueChanged<String> onSave,
    TextInputType? keyboardType,
  }) async {
    final ctrl = TextEditingController(text: initial);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(title),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          keyboardType: keyboardType,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: const Text('取消'),
          ),
          GlassButton(
            label: '保存',
            compact: true,
            onTap: () => Navigator.pop(ctx, ctrl.text.trim()),
          ),
        ],
      ),
    );
    if (res != null && res.isNotEmpty) {
      onSave(res);
    }
  }
}
