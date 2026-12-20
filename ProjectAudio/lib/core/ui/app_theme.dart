/// ProjectAudio's look: dark-first "listening room" — warm ink surfaces,
/// one amber accent (the colour of a VU meter needle), Space Grotesk for
/// titles and numbers, the platform font for body text.
///
/// Everything visual that more than one screen shares lives here: colour
/// scheme, type scale, shapes and component themes. Screens should read
/// `Theme.of(context)` instead of hard-coding colours, so light/dark and
/// future palette changes stay one-file edits.
library;


import 'package:flutter/material.dart';

import 'motion.dart';

abstract final class AppTheme {
  /// The accent everything is derived from.
  static const seed = Color(0xFFF2A33A);

  /// Titles / numbers. Bundled variable font (assets/fonts, OFL licence).
  static const displayFont = 'SpaceGrotesk';

  /// Corner radii, in one place so cards, sheets and art agree.
  static const radiusS = 8.0;
  static const radiusM = 14.0;
  static const radiusL = 22.0;

  static ThemeData light({required Motion motion}) =>
      _build(Brightness.light, motion);

  static ThemeData dark({required Motion motion}) =>
      _build(Brightness.dark, motion);

  static ColorScheme scheme(Brightness b) {
    final base = ColorScheme.fromSeed(
      seedColor: seed,
      brightness: b,
      dynamicSchemeVariant: DynamicSchemeVariant.fidelity,
    );
    if (b == Brightness.light) {
      // Warm paper instead of the seed's pinkish whites.
      return base.copyWith(
        surface: const Color(0xFFFBF8F3),
        surfaceContainerLowest: const Color(0xFFFFFFFF),
        surfaceContainerLow: const Color(0xFFF6F1EA),
        surfaceContainer: const Color(0xFFF1EBE2),
        surfaceContainerHigh: const Color(0xFFEBE4DA),
        surfaceContainerHighest: const Color(0xFFE4DCD1),
        onSurface: const Color(0xFF1C1914),
        onSurfaceVariant: const Color(0xFF4F4539),
      );
    }
    // Ink: near-black with a hint of warmth, lifted steps for depth.
    return base.copyWith(
      surface: const Color(0xFF0F0E0C),
      surfaceContainerLowest: const Color(0xFF0A0908),
      surfaceContainerLow: const Color(0xFF161412),
      surfaceContainer: const Color(0xFF1B1916),
      surfaceContainerHigh: const Color(0xFF23201C),
      surfaceContainerHighest: const Color(0xFF2C2824),
      onSurface: const Color(0xFFF1ECE4),
      onSurfaceVariant: const Color(0xFFC9BFB2),
      outlineVariant: const Color(0xFF3B352E),
    );
  }

  static TextStyle? _display(TextStyle? s, double weight, {double? spacing}) =>
      s?.copyWith(
        fontFamily: displayFont,
        fontVariations: [FontVariation('wght', weight)],
        fontWeight: FontWeight.values[((weight / 100).round() - 1).clamp(0, 8)],
        letterSpacing: spacing,
      );

  static ThemeData _build(Brightness b, Motion motion) {
    final cs = scheme(b);
    final base = ThemeData(
      colorScheme: cs,
      brightness: b,
      useMaterial3: true,
    );
    final t = base.textTheme;
    final text = t.copyWith(
      displayLarge: _display(t.displayLarge, 600, spacing: -1),
      displayMedium: _display(t.displayMedium, 600, spacing: -0.5),
      displaySmall: _display(t.displaySmall, 600),
      headlineLarge: _display(t.headlineLarge, 650, spacing: -0.5),
      headlineMedium: _display(t.headlineMedium, 650, spacing: -0.25),
      headlineSmall: _display(t.headlineSmall, 650),
      titleLarge: _display(t.titleLarge, 650, spacing: -0.2),
      titleMedium: _display(t.titleMedium, 600),
      labelLarge: t.labelLarge?.copyWith(fontWeight: FontWeight.w600),
    );

    final shapeM = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(radiusM),
    );

    return base.copyWith(
      textTheme: text,
      scaffoldBackgroundColor: cs.surface,
      // Ripples are animations too.
      // InkRipple, not Material 3's default InkSparkle: the sparkle is a
      // fragment shader that stutters on first use on many Android GPUs.
      splashFactory: motion.enabled
          ? InkRipple.splashFactory
          : NoSplash.splashFactory,
      pageTransitionsTheme: motion.enabled
          ? const PageTransitionsTheme()
          : instantPageTransitions,
      appBarTheme: AppBarThemeData(
        backgroundColor: cs.surface,
        surfaceTintColor: Colors.transparent,
        scrolledUnderElevation: 0,
        centerTitle: false,
        titleTextStyle: text.titleLarge?.copyWith(color: cs.onSurface),
      ),
      navigationBarTheme: NavigationBarThemeData(
        height: 68,
        backgroundColor: cs.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        indicatorColor: cs.primary.withValues(alpha: 0.18),
        indicatorShape: const StadiumBorder(),
        labelBehavior: NavigationDestinationLabelBehavior.onlyShowSelected,
        iconTheme: WidgetStateProperty.resolveWith(
          (s) => IconThemeData(
            color: s.contains(WidgetState.selected)
                ? cs.primary
                : cs.onSurfaceVariant,
          ),
        ),
        labelTextStyle: WidgetStateProperty.all(
          text.labelMedium?.copyWith(
            color: cs.primary,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: cs.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        shape: shapeM,
        margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
      ),
      listTileTheme: ListTileThemeData(
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusS + 4),
        ),
        iconColor: cs.onSurfaceVariant,
        contentPadding: const EdgeInsets.symmetric(horizontal: 16),
      ),
      chipTheme: base.chipTheme.copyWith(
        shape: const StadiumBorder(),
        side: BorderSide(color: cs.outlineVariant),
        selectedColor: cs.primary.withValues(alpha: 0.2),
        labelStyle: text.labelLarge,
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: cs.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(radiusL)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: cs.surfaceContainerHigh,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(radiusL),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        backgroundColor: cs.inverseSurface,
        shape: shapeM,
        insetPadding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
      ),
      sliderTheme: base.sliderTheme.copyWith(
        trackHeight: 4,
        inactiveTrackColor: cs.onSurface.withValues(alpha: 0.12),
      ),
      dividerTheme: DividerThemeData(
        color: cs.outlineVariant.withValues(alpha: 0.6),
        thickness: 1,
        space: 1,
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style: SegmentedButton.styleFrom(
          selectedBackgroundColor: cs.primary.withValues(alpha: 0.2),
          selectedForegroundColor: cs.primary,
        ),
      ),
    );
  }
}

/// Section title used in Settings and long lists: a small bold label in the
/// accent colour. (Kept in the given case: screen readers and widget tests
/// see the same text the code says.)
class SectionHeader extends StatelessWidget {
  const SectionHeader(this.title, {super.key, this.padding});

  final String title;
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: padding ?? const EdgeInsets.fromLTRB(20, 24, 20, 8),
      child: Text(
        title,
        style: theme.textTheme.labelLarge?.copyWith(
          color: theme.colorScheme.primary,
          letterSpacing: 0.4,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
  }
}
