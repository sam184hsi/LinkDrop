import 'dart:ui';

import 'package:flutter/services.dart';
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
          if (isWide) {
            return _DesktopShell(
              controller: widget.controller,
              selectedIndex: _selectedIndex,
              destinations: _destinations,
              onSelected: (i) => setState(() => _selectedIndex = i),
              content: AnimatedSwitcher(
                duration: const Duration(milliseconds: 200),
                switchInCurve: Curves.easeOutCubic,
                transitionBuilder: (child, anim) {
                  return FadeTransition(
                    opacity: anim,
                    child: SlideTransition(
                      position: Tween<Offset>(
                        begin: const Offset(0, 0.015),
                        end: Offset.zero,
                      ).animate(anim),
                      child: child,
                    ),
                  );
                },
                child: pages[_selectedIndex],
              ),
            );
          }

          return Scaffold(
            extendBody: true,
            body: AnimatedSwitcher(
              duration: const Duration(milliseconds: 200),
              switchInCurve: Curves.easeOutCubic,
              transitionBuilder: (child, anim) {
                return FadeTransition(
                  opacity: anim,
                  child: SlideTransition(
                    position: Tween<Offset>(
                      begin: const Offset(0, 0.02),
                      end: Offset.zero,
                    ).animate(anim),
                    child: child,
                  ),
                );
              },
              child: pages[_selectedIndex],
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
    required this.content,
  });

  final AppController controller;
  final int selectedIndex;
  final List<({IconData icon, IconData selectedIcon, String label})>
      destinations;
  final ValueChanged<int> onSelected;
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
                            width: 34,
                            height: 34,
                            decoration: BoxDecoration(
                              color: c.accent,
                              borderRadius: BorderRadius.circular(10),
                            ),
                            child: const Icon(
                              Icons.bolt_rounded,
                              color: Colors.white,
                              size: 20,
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
                                await Clipboard.setData(
                                  ClipboardData(text: controller.myPairingUri),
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
                child: content,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
