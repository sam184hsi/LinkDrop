import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../models/device.dart';
import '../state/app_controller.dart';
import 'theme/app_theme.dart';
import 'widgets/glass_components.dart';

class DevicesPage extends StatelessWidget {
  const DevicesPage({super.key, required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final devices = controller.devices;
    final isDesktop =
        Platform.isLinux || Platform.isWindows || Platform.isMacOS;

    return Scaffold(
      appBar: AppBar(
        title: const Text('设备'),
        actions: [
          if (isDesktop)
            IconButton(
              icon: const Icon(Icons.hub_outlined),
              tooltip: '导入本机 Tailscale 设备',
              onPressed: () => _showTailscaleImportDialog(context),
            ),
          IconButton(
            icon: controller.probing
                ? const SizedBox(
                    width: 17,
                    height: 17,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh_rounded),
            tooltip: '探测在线状态',
            onPressed: controller.probing ? null : controller.refreshAllDevices,
          ),
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: GlassButton(
              label: '添加',
              icon: Icons.add_rounded,
              compact: true,
              onTap: () => _showAddDeviceDialog(context),
            ),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(18, 6, 18, 112),
        children: [
          _LocalDeviceHeader(controller: controller),
          if (controller.settings.hasHub) ...[
            const SizedBox(height: 12),
            _HubStatusStrip(controller: controller),
          ],
          const SizedBox(height: 22),
          SectionHeading(
            '已配对设备',
            trailing: QuietBadge(text: '${devices.length}'),
          ),
          if (devices.isEmpty)
            GlassCard(
              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 30),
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
                      Icons.devices_other_rounded,
                      size: 22,
                      color: c.textSecondary,
                    ),
                  ),
                  const SizedBox(height: 12),
                  Text(
                    '暂无已配对设备',
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: FontWeight.w600,
                      color: c.textPrimary,
                    ),
                  ),
                  const SizedBox(height: 5),
                  Text(
                    '复制另一台设备的配对链接，点击右上角「添加」即可双向配对。',
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      fontSize: 12.5,
                      height: 1.45,
                      color: c.textSecondary,
                    ),
                  ),
                  if (isDesktop) ...[
                    const SizedBox(height: 16),
                    GlassButton(
                      label: '导入本机 Tailscale 设备',
                      icon: Icons.hub_outlined,
                      primary: false,
                      compact: true,
                      onTap: () => _showTailscaleImportDialog(context),
                    ),
                  ],
                ],
              ),
            )
          else
            ...devices.map(
              (device) => _DeviceCard(
                device: device,
                controller: controller,
                onEdit: () => _showAddDeviceDialog(context, existing: device),
                onPermissions: () => _showPermissionsSheet(context, device),
              ),
            ),
        ],
      ),
    );
  }

  Future<void> _showTailscaleImportDialog(BuildContext context) async {
    final candidates = await controller.discoverTailscalePeers();
    if (!context.mounted) return;
    await showDialog<void>(
      context: context,
      builder: (ctx) {
        final c = AppColors.of(ctx);
        return AlertDialog(
          title: const Text('导入 Tailscale 设备'),
          content: SizedBox(
            width: 440,
            child: candidates.isEmpty
                ? Text(
                    '未检测到本机 Tailscale 设备。\n请确认已安装并登录 Tailscale。',
                    style: TextStyle(color: c.textSecondary),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    itemCount: candidates.length,
                    separatorBuilder: (_, _) => const Divider(),
                    itemBuilder: (_, i) {
                      final item = candidates[i];
                      return ListTile(
                        dense: true,
                        contentPadding: EdgeInsets.zero,
                        leading: LivePulseDot(active: item.online, size: 8),
                        title: Text(
                          item.hostName,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '${item.ipv4} · ${item.platform.label}',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        trailing: GlassButton(
                          label: '导入',
                          primary: false,
                          compact: true,
                          onTap: () async {
                            await controller.addOrUpdateDevice(
                              PeerDevice(
                                id: item.id,
                                name: item.hostName,
                                host: item.ipv4,
                                port: 53320,
                                token: controller.settings.token,
                                platform: item.platform,
                                isTailscale: true,
                              ),
                            );
                            if (ctx.mounted) {
                              ScaffoldMessenger.of(ctx).showSnackBar(
                                SnackBar(content: Text('已导入 ${item.hostName}')),
                              );
                            }
                          },
                        ),
                      );
                    },
                  ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('完成'),
            ),
          ],
        );
      },
    );
  }

  Future<void> _showAddDeviceDialog(
    BuildContext context, {
    PeerDevice? existing,
  }) async {
    final pairCtrl = TextEditingController();
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final hostCtrl = TextEditingController(text: existing?.host ?? '');
    final portCtrl =
        TextEditingController(text: (existing?.port ?? 53320).toString());
    final tokenCtrl = TextEditingController(text: existing?.token ?? '');
    var platform = existing?.platform ?? DevicePlatform.windows;

    await showDialog<void>(
      context: context,
      builder: (ctx) {
        return StatefulBuilder(
          builder: (ctx, setState) {
            return AlertDialog(
              title: Text(existing == null ? '添加目标设备' : '编辑设备'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (existing == null) ...[
                      TextField(
                        controller: pairCtrl,
                        decoration: InputDecoration(
                          labelText: '粘贴配对链接 (pair:// 或 hub://)',
                          suffixIcon: IconButton(
                            icon: const Icon(Icons.paste_rounded, size: 19),
                            tooltip: '粘贴并解析',
                            onPressed: () async {
                              final data = await Clipboard.getData(
                                Clipboard.kTextPlain,
                              );
                              final raw = data?.text?.trim() ?? '';
                              pairCtrl.text = raw;
                              final hub = HubConfig.parseHubUri(raw);
                              if (hub != null) {
                                final res =
                                    await controller.updateHubConfig(hub);
                                if (ctx.mounted) Navigator.pop(ctx);
                                if (context.mounted) {
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(
                                      content: Text(
                                        res.ok
                                            ? '已连接中转 Hub：${hub.name}（${res.latencyMs ?? 0}ms）'
                                            : '已保存 Hub，连接中：${res.error ?? "请确认 Tailscale 已开启"}',
                                      ),
                                    ),
                                  );
                                }
                                return;
                              }
                              final parsed = PeerDevice.parsePairingUri(raw);
                              if (parsed != null) {
                                setState(() {
                                  nameCtrl.text = parsed.name;
                                  hostCtrl.text = parsed.host;
                                  portCtrl.text = parsed.port.toString();
                                  tokenCtrl.text = parsed.token;
                                  platform = parsed.platform;
                                });
                              }
                            },
                          ),
                        ),
                        onChanged: (val) async {
                          final hub = HubConfig.parseHubUri(val);
                          if (hub != null) {
                            final res = await controller.updateHubConfig(hub);
                            if (ctx.mounted) Navigator.pop(ctx);
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                SnackBar(
                                  content: Text(
                                    res.ok
                                        ? '已连接中转 Hub：${hub.name}（${res.latencyMs ?? 0}ms）'
                                        : '已保存 Hub，连接中：${res.error ?? "请确认 Tailscale 已开启"}',
                                  ),
                                ),
                              );
                            }
                            return;
                          }
                          final parsed = PeerDevice.parsePairingUri(val);
                          if (parsed != null) {
                            setState(() {
                              nameCtrl.text = parsed.name;
                              hostCtrl.text = parsed.host;
                              portCtrl.text = parsed.port.toString();
                              tokenCtrl.text = parsed.token;
                              platform = parsed.platform;
                            });
                          }
                        },
                      ),
                      const SizedBox(height: 14),
                      const Divider(),
                      const SizedBox(height: 12),
                    ],
                    TextField(
                      controller: nameCtrl,
                      decoration: const InputDecoration(labelText: '设备名称'),
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: hostCtrl,
                      decoration: const InputDecoration(
                        labelText: 'Tailscale IP 或局域网 IP',
                      ),
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: TextField(
                            controller: portCtrl,
                            keyboardType: TextInputType.number,
                            decoration: const InputDecoration(labelText: '端口'),
                          ),
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: DropdownButtonFormField<DevicePlatform>(
                            initialValue: platform,
                            isExpanded: true,
                            decoration: const InputDecoration(labelText: '系统'),
                            items: DevicePlatform.values
                                .map(
                                  (p) => DropdownMenuItem(
                                    value: p,
                                    child: Text(
                                      p.label,
                                      overflow: TextOverflow.ellipsis,
                                    ),
                                  ),
                                )
                                .toList(),
                            onChanged: (v) {
                              if (v != null) setState(() => platform = v);
                            },
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 10),
                    TextField(
                      controller: tokenCtrl,
                      decoration: const InputDecoration(labelText: '配对口令'),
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
                  label: '保存',
                  compact: true,
                  onTap: () async {
                    final host = hostCtrl.text.trim();
                    if (host.isEmpty) return;
                    final parsed = PeerDevice.parsePairingUri(pairCtrl.text);
                    final device = PeerDevice(
                      id: existing?.id ??
                          parsed?.id ??
                          'peer-$host-${portCtrl.text.trim()}',
                      name: nameCtrl.text.trim().isEmpty
                          ? host
                          : nameCtrl.text.trim(),
                      host: host,
                      port: int.tryParse(portCtrl.text.trim()) ?? 53320,
                      token: tokenCtrl.text.trim(),
                      platform: platform,
                      permissions:
                          existing?.permissions ?? const DevicePermissions(),
                      isFavorite: existing?.isFavorite ?? false,
                    );
                    await controller.addOrUpdateDevice(device);
                    if (ctx.mounted) Navigator.pop(ctx);
                  },
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _showPermissionsSheet(
    BuildContext context,
    PeerDevice device,
  ) async {
    var perms = device.permissions;
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      builder: (ctx) {
        final c = AppColors.of(ctx);
        return StatefulBuilder(
          builder: (ctx, setState) {
            return SafeArea(
              child: Padding(
                padding: const EdgeInsets.fromLTRB(18, 0, 18, 22),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      device.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 17,
                        fontWeight: FontWeight.w700,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      '独立控制与该设备的共享权限',
                      style: TextStyle(fontSize: 12.5, color: c.textSecondary),
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('允许接收文件'),
                      subtitle: const Text('关闭后拒绝该设备发来的文件'),
                      value: perms.allowReceiveFiles,
                      onChanged: (v) async {
                        setState(
                          () => perms = perms.copyWith(allowReceiveFiles: v),
                        );
                        await controller.updateDevicePermissions(
                          device.id,
                          perms,
                        );
                      },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('向该设备发出剪贴板'),
                      subtitle: const Text('通知栏/磁贴及本机复制时推送'),
                      value: perms.sendClipboard,
                      onChanged: (v) async {
                        setState(
                          () => perms = perms.copyWith(sendClipboard: v),
                        );
                        await controller.updateDevicePermissions(
                          device.id,
                          perms,
                        );
                      },
                    ),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      title: const Text('接收该设备的剪贴板'),
                      subtitle: const Text('同步写入本机系统剪贴板'),
                      value: perms.receiveClipboard,
                      onChanged: (v) async {
                        setState(
                          () => perms = perms.copyWith(receiveClipboard: v),
                        );
                        await controller.updateDevicePermissions(
                          device.id,
                          perms,
                        );
                      },
                    ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }
}

class _LocalDeviceHeader extends StatelessWidget {
  const _LocalDeviceHeader({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final running = controller.serverRunning;

    return GlassCard(
      padding: const EdgeInsets.all(15),
      child: Row(
        children: [
          Container(
            width: 44,
            height: 44,
            decoration: BoxDecoration(
              color: running ? c.onlineSoft : c.danger.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(13),
            ),
            child: Icon(
              running ? Icons.wifi_tethering_rounded : Icons.error_outline,
              color: running ? c.online : c.danger,
              size: 22,
            ),
          ),
          const SizedBox(width: 13),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    LivePulseDot(active: running, size: 7),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        controller.settings.deviceName,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  running
                      ? '${controller.preferredLocalIp}:${controller.boundPort ?? controller.settings.port}'
                      : (controller.serverError ?? '服务未启动'),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 12,
                    fontFamily: 'monospace',
                    color: c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          const SizedBox(width: 8),
          GlassButton(
            label: '配对码',
            icon: Icons.copy_rounded,
            primary: false,
            compact: true,
            onTap: () async {
              await controller.copyTextToLocalClipboard(
                controller.myPairingUri,
              );
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制本机配对链接')),
                );
              }
            },
          ),
        ],
      ),
    );
  }
}

class _HubStatusStrip extends StatelessWidget {
  const _HubStatusStrip({required this.controller});

  final AppController controller;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final hub = controller.settings.hubConfig;
    final ok = controller.hubConnected;
    final sub = ok
        ? '${hub.host}:${hub.port}'
            '${controller.hubLatencyMs != null ? ' · ${controller.hubLatencyMs}ms' : ''}'
            ' · ${controller.hubOnlinePeerCount} 台在线'
        : (controller.hubError ?? '正在连接中转 Hub...');

    return GlassCard(
      radius: 16,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
      child: Row(
        children: [
          Container(
            width: 34,
            height: 34,
            decoration: BoxDecoration(
              color: ok ? c.accentSoft : c.glassSubtleFill,
              borderRadius: BorderRadius.circular(10),
            ),
            child: Icon(
              Icons.hub_rounded,
              size: 18,
              color: ok ? c.accent : c.textSecondary,
            ),
          ),
          const SizedBox(width: 11),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    LivePulseDot(active: ok, size: 6.5),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '中转 Hub · ${hub.name}',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: 13.5,
                          fontWeight: FontWeight.w600,
                          color: c.textPrimary,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 2),
                Text(
                  sub,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: 11.5,
                    fontFamily: 'monospace',
                    color: ok ? c.online : c.textSecondary,
                  ),
                ),
              ],
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: '复制 Hub 链接',
            icon: Icon(Icons.copy_rounded, size: 17, color: c.textSecondary),
            onPressed: () async {
              await controller.copyTextToLocalClipboard(hub.toHubUri());
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制 Hub 中转链接，可在其他设备粘贴')),
                );
              }
            },
          ),
        ],
      ),
    );
  }
}

class _DeviceCard extends StatelessWidget {
  const _DeviceCard({
    required this.device,
    required this.controller,
    required this.onEdit,
    required this.onPermissions,
  });

  final PeerDevice device;
  final AppController controller;
  final VoidCallback onEdit;
  final VoidCallback onPermissions;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final p = device.permissions;
    final clipLabel = (p.sendClipboard && p.receiveClipboard)
        ? '剪贴板双向'
        : (p.sendClipboard
            ? '仅发出剪贴板'
            : (p.receiveClipboard ? '仅收剪贴板' : '剪贴板已关'));

    return GlassCard(
      radius: 20,
      padding: const EdgeInsets.all(14),
      margin: const EdgeInsets.only(bottom: 12),
      child: Column(
        children: [
          Row(
            children: [
              PlatformIconWell(
                platform: device.platform,
                active: device.isOnline,
                size: 42,
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      device.name,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: 15,
                        color: c.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Row(
                      children: [
                        LivePulseDot(active: device.isOnline, size: 6.5),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            device.isDirectOnline
                                ? '${device.host}:${device.port} · ${device.latencyMs ?? 0}ms'
                                : (device.isHubReachable
                                    ? '通过 Hub 中转 · 在线'
                                    : (device.isOnline
                                        ? '${device.host.isNotEmpty ? "${device.host}:${device.port}" : "反向通道"} · 在线'
                                        : '${device.host.isNotEmpty ? "${device.host}:${device.port}" : "Hub 设备"} · 离线')),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontFamily: 'monospace',
                              color:
                                  device.isOnline ? c.online : c.textSecondary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                icon: Icon(
                  device.isFavorite
                      ? Icons.star_rounded
                      : Icons.star_border_rounded,
                  size: 20,
                  color: device.isFavorite ? c.warning : c.textTertiary,
                ),
                onPressed: () => controller.toggleFavorite(device.id),
              ),
              PopupMenuButton<String>(
                padding: EdgeInsets.zero,
                icon: Icon(Icons.more_horiz_rounded, color: c.textSecondary),
                onSelected: (value) async {
                  if (value == 'edit') onEdit();
                  if (value == 'perms') onPermissions();
                  if (value == 'pairback') {
                    final res = await controller.pairBackToDevice(device);
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        SnackBar(
                          content: Text(
                            res.ok
                                ? '已将本机信息同步给 ${device.name}'
                                : '双向同步失败：${res.error ?? "请确认对方在线"}',
                          ),
                        ),
                      );
                    }
                  }
                  if (value == 'delete') {
                    await controller.removeDevice(device.id);
                  }
                },
                itemBuilder: (_) => const [
                  PopupMenuItem(value: 'perms', child: Text('共享权限开关')),
                  PopupMenuItem(
                    value: 'pairback',
                    child: Text('双向配对（同步本机地址）'),
                  ),
                  PopupMenuItem(value: 'edit', child: Text('编辑设备')),
                  PopupMenuItem(value: 'delete', child: Text('删除设备')),
                ],
              ),
            ],
          ),
          const SizedBox(height: 11),
          const Divider(),
          const SizedBox(height: 9),
          Row(
            children: [
              if (device.isHubReachable) ...[
                const QuietBadge(text: 'Hub 中转', accent: true),
                const SizedBox(width: 6),
              ] else if (device.isTailscale) ...[
                const QuietBadge(text: 'Tailscale', accent: true),
                const SizedBox(width: 6),
              ],
              QuietBadge(text: p.allowReceiveFiles ? '可收文件' : '拒收文件'),
              const SizedBox(width: 6),
              Flexible(
                child: QuietBadge(
                  text: clipLabel,
                  success: p.sendClipboard || p.receiveClipboard,
                ),
              ),
              const Spacer(),
              TactileTap(
                onTap: onPermissions,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 3,
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(Icons.tune_rounded, size: 14, color: c.accent),
                      const SizedBox(width: 4),
                      Text(
                        '权限',
                        style: TextStyle(
                          fontSize: 12,
                          fontWeight: FontWeight.w600,
                          color: c.accent,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
