import 'package:material_ui/material_ui.dart';

import '../models/device.dart';
import '../models/transfer_record.dart';
import '../state/app_controller.dart';
import 'theme/app_theme.dart';
import 'widgets/glass_components.dart';

class QuickShareScreen extends StatefulWidget {
  const QuickShareScreen({
    super.key,
    required this.controller,
    required this.payload,
  });

  final AppController controller;
  final IncomingSharePayload payload;

  @override
  State<QuickShareScreen> createState() => _QuickShareScreenState();
}

class _QuickShareScreenState extends State<QuickShareScreen> {
  String? _sendingToDeviceId;
  String? _statusMessage;
  bool _isError = false;

  Future<void> _sendTo(PeerDevice device) async {
    if (_sendingToDeviceId != null) return;
    setState(() {
      _sendingToDeviceId = device.id;
      _statusMessage = '正在发送到 ${device.name}...';
      _isError = false;
    });

    final res = await widget.controller.sendSharePayloadTo(
      device,
      widget.payload,
    );

    if (!mounted) return;
    if (res.failed == 0) {
      setState(() {
        _sendingToDeviceId = null;
        _statusMessage = '已发送 ${res.succeeded} 项到 ${device.name}';
        _isError = false;
      });
      await Future<void>.delayed(const Duration(milliseconds: 750));
      if (!mounted) return;
      widget.controller.clearPendingShare();
      if (widget.controller.settings.autoReturnAfterQuickShare) {
        await widget.controller.nativeBridge.closeToPreviousApp();
      }
    } else {
      setState(() {
        _sendingToDeviceId = null;
        _statusMessage =
            '成功 ${res.succeeded}，失败 ${res.failed}：${res.lastError ?? "连接失败"}';
        _isError = true;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final payload = widget.payload;

    return AnimatedBuilder(
      animation: widget.controller,
      builder: (context, _) {
        final devices = widget.controller.devices;
        return Scaffold(
          appBar: AppBar(
            title: const Text('快捷发送'),
            leading: IconButton(
              icon: const Icon(Icons.close_rounded),
              tooltip: '关闭并进入主界面',
              onPressed: widget.controller.clearPendingShare,
            ),
            actions: [
              IconButton(
                icon: const Icon(Icons.refresh_rounded),
                onPressed: widget.controller.refreshAllDevices,
              ),
            ],
          ),
          body: ListView(
            padding: const EdgeInsets.fromLTRB(18, 6, 18, 28),
            children: [
              GlassCard(
                padding: const EdgeInsets.all(16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Container(
                          width: 38,
                          height: 38,
                          decoration: BoxDecoration(
                            color: c.accentSoft,
                            borderRadius: BorderRadius.circular(11),
                          ),
                          child: Icon(
                            payload.hasFiles
                                ? Icons.file_present_rounded
                                : Icons.notes_rounded,
                            color: c.accent,
                            size: 20,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            payload.hasFiles
                                ? '待发送 ${payload.files.length} 个文件（${TransferRecord.formatBytes(payload.totalBytes)}）'
                                : '待发送分享文本',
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
                    if (payload.hasText) ...[
                      const SizedBox(height: 10),
                      Text(
                        payload.sharedText!,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(color: c.textSecondary),
                      ),
                    ],
                    if (payload.hasFiles) ...[
                      const SizedBox(height: 10),
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: payload.files.take(6).map((f) {
                          return QuietBadge(
                            text:
                                '${f.name} · ${TransferRecord.formatBytes(f.size)}',
                          );
                        }).toList(),
                      ),
                      if (payload.files.length > 6)
                        Padding(
                          padding: const EdgeInsets.only(top: 6),
                          child: Text(
                            '另有 ${payload.files.length - 6} 个文件...',
                            style: TextStyle(
                              fontSize: 12,
                              color: c.textTertiary,
                            ),
                          ),
                        ),
                    ],
                  ],
                ),
              ),
              if (_statusMessage != null) ...[
                const SizedBox(height: 12),
                GlassCard(
                  radius: 16,
                  padding: const EdgeInsets.all(13),
                  tint: _isError
                      ? c.danger.withValues(alpha: 0.14)
                      : c.accentSoft,
                  child: Row(
                    children: [
                      if (_sendingToDeviceId != null)
                        const SizedBox(
                          width: 17,
                          height: 17,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      else
                        Icon(
                          _isError
                              ? Icons.error_outline
                              : Icons.check_circle_rounded,
                          size: 19,
                          color: _isError ? c.danger : c.online,
                        ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _statusMessage!,
                          style: TextStyle(color: c.textPrimary, fontSize: 13.5),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 22),
              const SectionHeading('选择目标设备'),
              if (devices.isEmpty)
                GlassCard(
                  padding: const EdgeInsets.all(24),
                  child: Column(
                    children: [
                      Icon(
                        Icons.devices_other_rounded,
                        size: 36,
                        color: c.textSecondary,
                      ),
                      const SizedBox(height: 10),
                      const Text('还没有已配对的目标设备'),
                      const SizedBox(height: 12),
                      GlassButton(
                        label: '去添加设备',
                        compact: true,
                        onTap: widget.controller.clearPendingShare,
                      ),
                    ],
                  ),
                )
              else
                ...devices.map((device) {
                  final busy = _sendingToDeviceId == device.id;
                  return TactileTap(
                    enabled: _sendingToDeviceId == null,
                    onTap: () => _sendTo(device),
                    child: GlassCard(
                      radius: 20,
                      padding: const EdgeInsets.all(14),
                      margin: const EdgeInsets.only(bottom: 10),
                      child: Row(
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
                                const SizedBox(height: 2),
                                Text(
                                  '${device.host}:${device.port}'
                                  '${device.isOnline && device.latencyMs != null ? ' · ${device.latencyMs}ms' : ''}',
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
                          const SizedBox(width: 10),
                          if (busy)
                            const SizedBox(
                              width: 20,
                              height: 20,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          else
                            Container(
                              width: 36,
                              height: 36,
                              decoration: BoxDecoration(
                                color: c.accentSoft,
                                borderRadius: BorderRadius.circular(11),
                              ),
                              child: Icon(
                                Icons.send_rounded,
                                size: 18,
                                color: c.accent,
                              ),
                            ),
                        ],
                      ),
                    ),
                  );
                }),
            ],
          ),
        );
      },
    );
  }
}
