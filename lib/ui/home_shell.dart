import 'dart:math' as math;
import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../state/app_controller.dart';
import 'clipboard_page.dart';
import 'devices_page.dart';
import 'quick_share_sheet.dart';
import 'send_page.dart';
import 'settings_page.dart';
import 'theme/app_theme.dart';
import 'widgets/glass_components.dart';

class HomeShell extends StatefulWidget {
  const HomeShell({super.key, required this.controller});

  final AppController controller;

  @override
  State<HomeShell> createState() => _HomeShellState();
}

class _HomeShellState extends State<HomeShell> {
  int _selectedIndex = 0;

  static const _destinations = [
    (
      icon: Icons.devices_outlined,
      selectedIcon: Icons.devices_rounded,
      label: '设备'
    ),
    (
      icon: Icons.north_east_rounded,
      selectedIcon: Icons.send_rounded,
      label: '传输'
    ),
    (
      icon: Icons.content_paste_outlined,
      selectedIcon: Icons.content_paste_rounded,
      label: '剪贴板'
    ),
    (
      icon: Icons.tune_outlined,
      selectedIcon: Icons.tune_rounded,
      label: '设置'
    ),
  ];

  @override
  Widget build(BuildContext context) {
    return AmbientBackdrop(
      child: AnimatedBuilder(
        animation: widget.controller,
        builder: (context, _) {
          if (!widget.controller.initialized) {
            return const Scaffold(
              body: Center(child: CircularProgressIndicator(strokeWidth: 2.2)),
            );
          }

          final pendingShare = widget.controller.pendingShare;
          if (pendingShare != null && !pendingShare.isEmpty) {
            return QuickShareScreen(
              controller: widget.controller,
              payload: pendingShare,
            );
          }

          final pages = [
            DevicesPage(
              key: const ValueKey('devices'),
              controller: widget.controller,
            ),
            SendPage(
              key: const ValueKey('send'),
              controller: widget.controller,
            ),
            ClipboardPage(
              key: const ValueKey('clipboard'),
              controller: widget.controller,
            ),
            SettingsPage(
              key: const ValueKey('settings'),
              controller: widget.controller,
            ),
          ];

          final isWide = MediaQuery.sizeOf(context).width >= 740;
          final syncErr = widget.controller.lastSyncError;
          final bodyStack = IndexedStack(
            index: _selectedIndex,
            children: pages,
          );
          final banner = syncErr == null
              ? null
              : _GlobalSyncNoticeBanner(
                  message: syncErr,
                  onDismiss: widget.controller.clearLastSyncError,
                  onOpenTransfer: syncErr.contains('「传输」') && _selectedIndex != 1
                      ? () {
                          widget.controller.clearLastSyncError();
                          setState(() => _selectedIndex = 1);
                        }
                      : null,
                );
          if (isWide) {
            return _DesktopShell(
              controller: widget.controller,
              selectedIndex: _selectedIndex,
              destinations: _destinations,
              onSelected: (i) => setState(() => _selectedIndex = i),
              banner: banner,
              content: bodyStack,
            );
          }

          return Scaffold(
            extendBody: true,
            body: banner == null
                ? bodyStack
                : Column(
                    children: [
                      SafeArea(
                        bottom: false,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
                          child: banner,
                        ),
                      ),
                      Expanded(child: bodyStack),
                    ],
                  ),
            bottomNavigationBar: FloatingGlassDock(
              selectedIndex: _selectedIndex,
              items: _destinations,
              onSelected: (i) => setState(() => _selectedIndex = i),
            ),
          );
        },
      ),
    );
  }
}

/// Native desktop shell (Linux / Windows / macOS) with frosted glass sidebar.
class _DesktopShell extends StatelessWidget {
  const _DesktopShell({
    required this.controller,
    required this.selectedIndex,
    required this.destinations,
    required this.onSelected,
    this.banner,
    required this.content,
  });

  final AppController controller;
  final int selectedIndex;
  final List<({IconData icon, IconData selectedIcon, String label})>
      destinations;
  final ValueChanged<int> onSelected;
  final Widget? banner;
  final Widget content;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Scaffold(
      body: Row(
        children: [
          ClipRect(
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: 28, sigmaY: 28),
              child: Container(
                width: 232,
                decoration: BoxDecoration(
                  color: c.glassFill,
                  border: Border(right: BorderSide(color: c.border, width: 0.9)),
                ),
                padding: const EdgeInsets.fromLTRB(14, 20, 14, 16),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Row(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              gradient: const LinearGradient(
                                begin: Alignment.topCenter,
                                end: Alignment.bottomCenter,
                                colors: [
                                  Color(0xFF232732),
                                  Color(0xFF171A21),
                                  Color(0xFF101218),
                                ],
                              ),
                              borderRadius: BorderRadius.circular(10),
                              border: Border.all(
                                color: Colors.white.withValues(alpha: 0.12),
                                width: 0.8,
                              ),
                              boxShadow: [
                                BoxShadow(
                                  color: Colors.black.withValues(alpha: 0.18),
                                  blurRadius: 8,
                                  offset: const Offset(0, 3),
                                ),
                              ],
                            ),
                            child: CustomPaint(
                              painter: _LinkDropBrandMarkPainter(),
                            ),
                          ),
                          const SizedBox(width: 10),
                          Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                'LinkDrop',
                                style: TextStyle(
                                  fontSize: 16,
                                  fontWeight: FontWeight.w700,
                                  letterSpacing: -0.3,
                                  color: c.textPrimary,
                                ),
                              ),
                              Text(
                                '跨端直连',
                                style: TextStyle(
                                  fontSize: 11,
                                  color: c.textTertiary,
                                ),
                              ),
                            ],
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(height: 22),
                    for (var i = 0; i < destinations.length; i++)
                      Padding(
                        padding: const EdgeInsets.only(bottom: 4),
                        child: TactileTap(
                          pressedScale: 0.98,
                          onTap: () => onSelected(i),
                          child: AnimatedContainer(
                            duration: const Duration(milliseconds: 180),
                            curve: Curves.easeOutCubic,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 11,
                            ),
                            decoration: BoxDecoration(
                              color: selectedIndex == i
                                  ? c.accentSoft
                                  : Colors.transparent,
                              borderRadius: BorderRadius.circular(13),
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  selectedIndex == i
                                      ? destinations[i].selectedIcon
                                      : destinations[i].icon,
                                  size: 19,
                                  color: selectedIndex == i
                                      ? c.accent
                                      : c.textSecondary,
                                ),
                                const SizedBox(width: 11),
                                Text(
                                  destinations[i].label,
                                  style: TextStyle(
                                    fontSize: 14,
                                    fontWeight: selectedIndex == i
                                        ? FontWeight.w600
                                        : FontWeight.w500,
                                    color: selectedIndex == i
                                        ? c.accent
                                        : c.textPrimary,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ),
                      ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.all(12),
                      decoration: BoxDecoration(
                        color: c.glassSubtleFill,
                        borderRadius: BorderRadius.circular(15),
                        border: Border.all(color: c.border, width: 0.8),
                      ),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Row(
                            children: [
                              LivePulseDot(active: controller.serverRunning),
                              const SizedBox(width: 7),
                              Expanded(
                                child: Text(
                                  controller.serverRunning ? '服务运行中' : '未启动',
                                  style: TextStyle(
                                    fontSize: 12,
                                    fontWeight: FontWeight.w600,
                                    color: c.textPrimary,
                                  ),
                                ),
                              ),
                            ],
                          ),
                          const SizedBox(height: 4),
                          Text(
                            '${controller.preferredLocalIp}:${controller.boundPort ?? controller.settings.port}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 11.5,
                              fontFamily: 'monospace',
                              color: c.textSecondary,
                            ),
                          ),
                          const SizedBox(height: 10),
                          SizedBox(
                            width: double.infinity,
                            child: GlassButton(
                              label: '复制配对码',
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
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
          Expanded(
            child: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 920),
                child: banner == null
                    ? content
                    : Column(
                        children: [
                          Padding(
                            padding: const EdgeInsets.fromLTRB(18, 14, 18, 2),
                            child: banner!,
                          ),
                          Expanded(child: content),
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

class _GlobalSyncNoticeBanner extends StatelessWidget {
  const _GlobalSyncNoticeBanner({
    required this.message,
    required this.onDismiss,
    this.onOpenTransfer,
  });

  final String message;
  final VoidCallback onDismiss;
  final VoidCallback? onOpenTransfer;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final isLimitWarning = message.contains('自动同步上限');
    final accentColor = isLimitWarning ? c.warning : c.danger;
    return GlassCard(
      padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
      child: Row(
        children: [
          Icon(
            isLimitWarning
                ? Icons.info_outline_rounded
                : Icons.error_outline_rounded,
            color: accentColor,
            size: 20,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontSize: 12.5,
                height: 1.4,
                color: c.textPrimary,
              ),
            ),
          ),
          if (onOpenTransfer != null) ...[
            const SizedBox(width: 8),
            GlassButton(
              label: '去传输',
              primary: false,
              compact: true,
              onTap: onOpenTransfer,
            ),
          ],
          IconButton(
            icon: Icon(
              Icons.close_rounded,
              size: 18,
              color: c.textSecondary,
            ),
            tooltip: '关闭提示',
            onPressed: onDismiss,
          ),
        ],
      ),
    );
  }
}

class _LinkDropBrandMarkPainter extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final s = size.width / 1024.0;
    canvas.save();
    canvas.translate(size.width / 2, size.height / 2);
    canvas.rotate(-math.pi / 4);
    canvas.translate(-512 * s, -512 * s);

    final silverPaint = Paint()
      ..shader = LinearGradient(
        colors: const [Color(0xFFFFFFFF), Color(0xFFC8D2E1)],
      ).createShader(Rect.fromLTWH(240 * s, 280 * s, 540 * s, 260 * s))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 76 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final bluePaint = Paint()
      ..shader = LinearGradient(
        colors: const [Color(0xFF3574F7), Color(0xFF79B8FF)],
      ).createShader(Rect.fromLTWH(240 * s, 480 * s, 540 * s, 260 * s))
      ..style = PaintingStyle.stroke
      ..strokeWidth = 76 * s
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    final upper = Path()
      ..moveTo(272 * s, 414 * s)
      ..lineTo(716 * s, 414 * s)
      ..moveTo(606 * s, 304 * s)
      ..lineTo(728 * s, 414 * s)
      ..lineTo(606 * s, 524 * s);
    canvas.drawPath(upper, silverPaint);

    final lower = Path()
      ..moveTo(752 * s, 610 * s)
      ..lineTo(308 * s, 610 * s)
      ..moveTo(418 * s, 500 * s)
      ..lineTo(296 * s, 610 * s)
      ..lineTo(418 * s, 720 * s);
    canvas.drawPath(lower, bluePaint);

    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant CustomPainter oldDelegate) => false;
}
