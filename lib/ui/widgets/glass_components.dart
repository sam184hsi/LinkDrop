import 'dart:ui';

import 'package:material_ui/material_ui.dart';

import '../../models/device.dart';
import '../theme/app_theme.dart';

/// Soft atmospheric background behind the whole app so BackdropFilter glass cards
/// and the floating dock genuinely refract gentle light without garish gradients.
class AmbientBackdrop extends StatelessWidget {
  const AmbientBackdrop({super.key, required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Container(
      color: c.canvas,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Positioned(
            top: -120,
            right: -90,
            child: IgnorePointer(
              child: Container(
                width: 340,
                height: 340,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      c.ambientOrbA,
                      c.ambientOrbA.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            bottom: -140,
            left: -100,
            child: IgnorePointer(
              child: Container(
                width: 360,
                height: 360,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  gradient: RadialGradient(
                    colors: [
                      c.ambientOrbB,
                      c.ambientOrbB.withValues(alpha: 0),
                    ],
                  ),
                ),
              ),
            ),
          ),
          child,
        ],
      ),
    );
  }
}

/// Translucent glass container with concentric border radius & hairline rim.
/// Live GPU `BackdropFilter` is opt-in (`enableBlur: true`, used for floating
/// chrome like the dock/dialogs) so scrolling lists stay locked at 120 FPS.
class GlassCard extends StatelessWidget {
  const GlassCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(16),
    this.radius = 22,
    this.blur = 22,
    this.enableBlur = false,
    this.strong = false,
    this.tint,
    this.margin,
  });

  final Widget child;
  final EdgeInsetsGeometry padding;
  final double radius;
  final double blur;
  final bool enableBlur;
  final bool strong;
  final Color? tint;
  final EdgeInsetsGeometry? margin;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final fill = tint ?? (strong ? c.glassStrongFill : c.glassFill);

    final inner = Container(
      padding: padding,
      decoration: BoxDecoration(
        color: fill,
        borderRadius: BorderRadius.circular(radius),
        border: Border.all(color: c.border, width: 0.9),
      ),
      child: child,
    );

    final Widget content = enableBlur && blur > 0
        ? ClipRRect(
            borderRadius: BorderRadius.circular(radius),
            child: BackdropFilter(
              filter: ImageFilter.blur(sigmaX: blur, sigmaY: blur),
              child: inner,
            ),
          )
        : inner;

    return Container(
      margin: margin,
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(radius),
        boxShadow: c.softShadow,
      ),
      child: content,
    );
  }
}

/// Tactile pressable wrapper with crisp spring scale feedback (0.97) instead of clunky ripples.
class TactileTap extends StatefulWidget {
  const TactileTap({
    super.key,
    required this.child,
    required this.onTap,
    this.pressedScale = 0.97,
    this.enabled = true,
  });

  final Widget child;
  final VoidCallback? onTap;
  final double pressedScale;
  final bool enabled;

  @override
  State<TactileTap> createState() => _TactileTapState();
}

class _TactileTapState extends State<TactileTap> {
  bool _pressed = false;

  void _setPressed(bool v) {
    if (!widget.enabled || widget.onTap == null) return;
    if (_pressed != v) setState(() => _pressed = v);
  }

  @override
  Widget build(BuildContext context) {
    return MouseRegion(
      cursor: (widget.enabled && widget.onTap != null)
          ? SystemMouseCursors.click
          : SystemMouseCursors.basic,
      child: GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTapDown: (_) => _setPressed(true),
        onTapUp: (_) => _setPressed(false),
        onTapCancel: () => _setPressed(false),
        onTap: widget.enabled ? widget.onTap : null,
        child: AnimatedScale(
          scale: _pressed ? widget.pressedScale : 1.0,
          duration: const Duration(milliseconds: 120),
          curve: Curves.easeOutCubic,
          child: AnimatedOpacity(
            opacity: _pressed ? 0.86 : 1.0,
            duration: const Duration(milliseconds: 120),
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// Subtle breathing green status dot for live devices & active services.
class LivePulseDot extends StatefulWidget {
  const LivePulseDot({
    super.key,
    required this.active,
    this.size = 8,
  });

  final bool active;
  final double size;

  @override
  State<LivePulseDot> createState() => _LivePulseDotState();
}

class _LivePulseDotState extends State<LivePulseDot>
    with SingleTickerProviderStateMixin {
  late final AnimationController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 2200),
    );
    if (widget.active) _ctrl.repeat(reverse: true);
  }

  @override
  void didUpdateWidget(covariant LivePulseDot oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !_ctrl.isAnimating) {
      _ctrl.repeat(reverse: true);
    } else if (!widget.active && _ctrl.isAnimating) {
      _ctrl.stop();
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    if (!widget.active) {
      return Container(
        width: widget.size,
        height: widget.size,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: c.textTertiary.withValues(alpha: 0.45),
        ),
      );
    }
    return RepaintBoundary(
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (_, _) {
          final glow = 0.20 + (_ctrl.value * 0.28);
          return Container(
            width: widget.size,
            height: widget.size,
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: c.online,
              boxShadow: [
                BoxShadow(
                  color: c.online.withValues(alpha: glow),
                  blurRadius: 7,
                  spreadRadius: 1.5,
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

/// Quiet concentric platform icon tile.
class PlatformIconWell extends StatelessWidget {
  const PlatformIconWell({
    super.key,
    required this.platform,
    this.active = false,
    this.size = 42,
  });

  final DevicePlatform platform;
  final bool active;
  final double size;

  static IconData iconFor(DevicePlatform platform) {
    return switch (platform) {
      DevicePlatform.android => Icons.smartphone_rounded,
      DevicePlatform.ios => Icons.phone_iphone_rounded,
      DevicePlatform.windows => Icons.desktop_windows_rounded,
      DevicePlatform.macos => Icons.laptop_mac_rounded,
      DevicePlatform.linux => Icons.terminal_rounded,
      DevicePlatform.unknown => Icons.devices_rounded,
    };
  }

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Container(
      width: size,
      height: size,
      decoration: BoxDecoration(
        color: active ? c.accentSoft : c.glassSubtleFill,
        borderRadius: BorderRadius.circular(size * 0.30),
        border: Border.all(
          color: active ? c.accent.withValues(alpha: 0.22) : c.border,
          width: 0.8,
        ),
      ),
      child: Icon(
        iconFor(platform),
        size: size * 0.48,
        color: active ? c.accent : c.textSecondary,
      ),
    );
  }
}

/// Refined animated pill toggle replacing clunky stock Material FilterChips.
class PillToggle extends StatelessWidget {
  const PillToggle({
    super.key,
    required this.label,
    required this.selected,
    required this.onChanged,
  });

  final String label;
  final bool selected;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return TactileTap(
      pressedScale: 0.94,
      onTap: () => onChanged(!selected),
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 180),
        curve: Curves.easeOutCubic,
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
        decoration: BoxDecoration(
          color: selected ? c.accent : c.glassSubtleFill,
          borderRadius: BorderRadius.circular(999),
          border: Border.all(
            color: selected ? c.accent : c.border,
            width: 0.8,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            AnimatedContainer(
              duration: const Duration(milliseconds: 180),
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                shape: BoxShape.circle,
                color: selected ? Colors.white : c.textTertiary,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              label,
              style: TextStyle(
                fontSize: 12,
                fontWeight: FontWeight.w600,
                color: selected ? Colors.white : c.textSecondary,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Quiet capsule pill button (primary or subtle glass).
class GlassButton extends StatelessWidget {
  const GlassButton({
    super.key,
    required this.label,
    required this.onTap,
    this.icon,
    this.primary = true,
    this.loading = false,
    this.compact = false,
  });

  final String label;
  final VoidCallback? onTap;
  final IconData? icon;
  final bool primary;
  final bool loading;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final disabled = onTap == null || loading;
    return TactileTap(
      enabled: !disabled,
      onTap: onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 160),
        padding: EdgeInsets.symmetric(
          horizontal: compact ? 13 : 18,
          vertical: compact ? 8 : 13,
        ),
        decoration: BoxDecoration(
          color: primary
              ? (disabled ? c.accent.withValues(alpha: 0.45) : c.accent)
              : c.glassSubtleFill,
          borderRadius: BorderRadius.circular(compact ? 11 : 14),
          border: primary ? null : Border.all(color: c.border, width: 0.9),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (loading)
              SizedBox(
                width: 15,
                height: 15,
                child: CircularProgressIndicator(
                  strokeWidth: 2,
                  color: primary ? Colors.white : c.textPrimary,
                ),
              )
            else if (icon != null)
              Icon(
                icon,
                size: compact ? 15 : 18,
                color: primary ? Colors.white : c.textPrimary,
              ),
            if (icon != null || loading) const SizedBox(width: 7),
            Flexible(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: compact ? 12.5 : 14,
                  fontWeight: FontWeight.w600,
                  color: primary ? Colors.white : c.textPrimary,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Small muted uppercase-feeling section label.
class SectionHeading extends StatelessWidget {
  const SectionHeading(this.title, {super.key, this.trailing});

  final String title;
  final Widget? trailing;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return Padding(
      padding: const EdgeInsets.only(left: 4, right: 4, bottom: 8),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: 12.5,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.2,
              color: c.textSecondary,
            ),
          ),
          if (trailing != null) ...[
            const Spacer(),
            trailing!,
          ],
        ],
      ),
    );
  }
}

/// Subtle badge tag with quiet tint.
class QuietBadge extends StatelessWidget {
  const QuietBadge({
    super.key,
    required this.text,
    this.accent = false,
    this.success = false,
    this.danger = false,
  });

  final String text;
  final bool accent;
  final bool success;
  final bool danger;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    final Color bg;
    final Color fg;
    if (danger) {
      bg = c.danger.withValues(alpha: 0.14);
      fg = c.danger;
    } else if (success) {
      bg = c.onlineSoft;
      fg = c.online;
    } else if (accent) {
      bg = c.accentSoft;
      fg = c.accent;
    } else {
      bg = c.glassSubtleFill;
      fg = c.textSecondary;
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(8),
      ),
      child: Text(
        text,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: TextStyle(
          fontSize: 11,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
    );
  }
}

/// Floating frosted-glass bottom dock for mobile screens with sliding active pill.
class FloatingGlassDock extends StatelessWidget {
  const FloatingGlassDock({
    super.key,
    required this.selectedIndex,
    required this.items,
    required this.onSelected,
  });

  final int selectedIndex;
  final List<({IconData icon, IconData selectedIcon, String label})> items;
  final ValueChanged<int> onSelected;

  @override
  Widget build(BuildContext context) {
    final c = AppColors.of(context);
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
        child: GlassCard(
          radius: 30,
          blur: 24,
          enableBlur: true,
          strong: true,
          padding: const EdgeInsets.all(6),
          child: SizedBox(
            height: 52,
            child: LayoutBuilder(
              builder: (context, constraints) {
                final slotWidth = constraints.maxWidth / items.length;
                return Stack(
                  children: [
                    AnimatedPositioned(
                      duration: const Duration(milliseconds: 260),
                      curve: Curves.easeOutCubic,
                      left: selectedIndex * slotWidth,
                      top: 0,
                      bottom: 0,
                      width: slotWidth,
                      child: Container(
                        decoration: BoxDecoration(
                          color: c.accentSoft,
                          borderRadius: BorderRadius.circular(24),
                        ),
                      ),
                    ),
                    Row(
                      children: [
                        for (var i = 0; i < items.length; i++)
                          Expanded(
                            child: TactileTap(
                              pressedScale: 0.94,
                              onTap: () => onSelected(i),
                              child: Column(
                                mainAxisAlignment: MainAxisAlignment.center,
                                children: [
                                  AnimatedScale(
                                    scale: selectedIndex == i ? 1.08 : 1.0,
                                    duration: const Duration(milliseconds: 200),
                                    curve: Curves.easeOutCubic,
                                    child: Icon(
                                      selectedIndex == i
                                          ? items[i].selectedIcon
                                          : items[i].icon,
                                      size: 21,
                                      color: selectedIndex == i
                                          ? c.accent
                                          : c.textSecondary,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    items[i].label,
                                    style: TextStyle(
                                      fontSize: 10.5,
                                      fontWeight: selectedIndex == i
                                          ? FontWeight.w700
                                          : FontWeight.w500,
                                      color: selectedIndex == i
                                          ? c.accent
                                          : c.textSecondary,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          ),
                      ],
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
