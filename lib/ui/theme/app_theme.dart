import 'package:material_ui/material_ui.dart';

/// Restrained, tactile neutral palette inspired by modern native desktop & iOS design:
/// warm graphite in dark mode, frosted alabaster in light mode — zero neon gradients.
class AppColors {
  AppColors._(this.isDark);

  factory AppColors.of(BuildContext context) =>
      AppColors._(Theme.of(context).brightness == Brightness.dark);

  final bool isDark;

  Color get canvas => isDark ? const Color(0xFF0C0C0E) : const Color(0xFFF2F2F6);
  Color get ambientOrbA => isDark
      ? const Color(0xFF2B3548).withValues(alpha: 0.42)
      : const Color(0xFFDCE6F7).withValues(alpha: 0.85);
  Color get ambientOrbB => isDark
      ? const Color(0xFF29242E).withValues(alpha: 0.36)
      : const Color(0xFFEBE4F0).withValues(alpha: 0.72);

  Color get glassFill => isDark
      ? const Color(0xFF1A1A1F).withValues(alpha: 0.72)
      : Colors.white.withValues(alpha: 0.76);
  Color get glassStrongFill => isDark
      ? const Color(0xFF222228).withValues(alpha: 0.84)
      : Colors.white.withValues(alpha: 0.88);
  Color get glassSubtleFill => isDark
      ? Colors.white.withValues(alpha: 0.05)
      : Colors.black.withValues(alpha: 0.035);

  Color get border => isDark
      ? Colors.white.withValues(alpha: 0.09)
      : Colors.black.withValues(alpha: 0.065);
  Color get borderStrong => isDark
      ? Colors.white.withValues(alpha: 0.14)
      : Colors.black.withValues(alpha: 0.10);

  Color get textPrimary =>
      isDark ? const Color(0xFFF4F4F6) : const Color(0xFF141417);
  Color get textSecondary =>
      isDark ? const Color(0xFF8E8E98) : const Color(0xFF6B6B75);
  Color get textTertiary =>
      isDark ? const Color(0xFF62626C) : const Color(0xFF9A9AA4);

  Color get accent =>
      isDark ? const Color(0xFF3B82F6) : const Color(0xFF2563EB);
  Color get accentSoft => accent.withValues(alpha: isDark ? 0.16 : 0.10);

  Color get online => const Color(0xFF30D158);
  Color get onlineSoft => online.withValues(alpha: isDark ? 0.16 : 0.12);
  Color get danger =>
      isDark ? const Color(0xFFFF5F57) : const Color(0xFFDC2626);
  Color get warning => const Color(0xFFF59E0B);

  List<BoxShadow> get softShadow => isDark
      ? [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.32),
            blurRadius: 24,
            offset: const Offset(0, 10),
          ),
        ]
      : [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.055),
            blurRadius: 26,
            offset: const Offset(0, 10),
          ),
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.025),
            blurRadius: 6,
            offset: const Offset(0, 2),
          ),
        ];
}

class AppTheme {
  static ThemeData build(Brightness brightness) {
    final isDark = brightness == Brightness.dark;
    final palette = AppColors._(isDark);

    final colorScheme = ColorScheme(
      brightness: brightness,
      primary: palette.accent,
      onPrimary: Colors.white,
      secondary: palette.textSecondary,
      onSecondary: Colors.white,
      error: palette.danger,
      onError: Colors.white,
      surface: palette.canvas,
      onSurface: palette.textPrimary,
      surfaceContainerHighest:
          isDark ? const Color(0xFF25252B) : const Color(0xFFE7E7EE),
      onSurfaceVariant: palette.textSecondary,
      outline: palette.borderStrong,
    );

    return ThemeData(
      useMaterial3: true,
      brightness: brightness,
      colorScheme: colorScheme,
      scaffoldBackgroundColor: Colors.transparent,
      splashFactory: NoSplash.splashFactory,
      highlightColor: Colors.transparent,
      appBarTheme: AppBarTheme(
        backgroundColor: Colors.transparent,
        surfaceTintColor: Colors.transparent,
        elevation: 0,
        scrolledUnderElevation: 0,
        titleTextStyle: TextStyle(
          fontSize: 22,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.5,
          color: palette.textPrimary,
        ),
        iconTheme: IconThemeData(color: palette.textPrimary, size: 21),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: isDark ? const Color(0xFF1A1A20) : Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(24),
          side: BorderSide(color: palette.border),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: isDark ? const Color(0xFF18181D) : Colors.white,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(26)),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        filled: true,
        fillColor: palette.glassSubtleFill,
        hintStyle: TextStyle(color: palette.textTertiary, fontSize: 13.5),
        labelStyle: TextStyle(color: palette.textSecondary, fontSize: 13.5),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: palette.border),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: palette.border),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(14),
          borderSide: BorderSide(color: palette.accent, width: 1.4),
        ),
        contentPadding:
            const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      ),
      dividerTheme: DividerThemeData(
        color: palette.border,
        thickness: 0.8,
        space: 1,
      ),
      switchTheme: SwitchThemeData(
        thumbColor: WidgetStateProperty.resolveWith((states) {
          return Colors.white;
        }),
        trackColor: WidgetStateProperty.resolveWith((states) {
          if (states.contains(WidgetState.selected)) return palette.accent;
          return isDark
              ? Colors.white.withValues(alpha: 0.14)
              : Colors.black.withValues(alpha: 0.12);
        }),
        trackOutlineColor: WidgetStateProperty.all(Colors.transparent),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor:
            isDark ? const Color(0xFF26262E) : const Color(0xFF1C1C22),
        contentTextStyle: const TextStyle(
          color: Colors.white,
          fontSize: 13.5,
          fontWeight: FontWeight.w500,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(14)),
      ),
    );
  }
}
