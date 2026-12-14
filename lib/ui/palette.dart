import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';

extension WorkspaceColors on BuildContext {
  Palette get palette => Theme.of(this).brightness == Brightness.dark
      ? Palette.dark
      : Palette.light;
}

enum Palette {
  light,
  dark;

  bool get isDark => this == dark;
  Color get panel => isDark ? const Color(0xFF272729) : Colors.white;
  Color get background =>
      isDark ? const Color(0xFF19191B) : const Color(0xFFF7F7F7);
  Color get ink => isDark ? const Color(0xFFF2F2F3) : const Color(0xFF252525);
  Color get muted => isDark ? const Color(0xFFB9B9BF) : const Color(0xFF6A6A6C);
  Color get line => isDark ? const Color(0xFF424246) : const Color(0xFFDEDEDF);
  Color get control =>
      isDark ? const Color(0xFFE3E3E7) : const Color(0xFF373739);
  Color get amber => isDark ? const Color(0xFFEAC28A) : const Color(0xFF705832);
  Color get red => isDark ? const Color(0xFFFF968D) : const Color(0xFFAE4D45);
  Color get sidebar =>
      isDark ? const Color(0xFF202022) : const Color(0xFFF0F0F1);

  Color get surface =>
      isDark ? const Color(0xFF242426) : const Color(0xFFFCFCFC);
  Color get selection =>
      isDark ? const Color(0xFF404044) : const Color(0xFFDDDDDF);
  static const canvas = Color(0xFF202020);

  static final theme = light._build();
  static final darkTheme = dark._build();

  ThemeData _build() => ThemeData(
    useMaterial3: true,
    scaffoldBackgroundColor: background,
    colorScheme:
        ColorScheme.fromSeed(
          seedColor: control,
          brightness: isDark ? Brightness.dark : Brightness.light,
          dynamicSchemeVariant: DynamicSchemeVariant.monochrome,
        ).copyWith(
          primary: control,
          onPrimary: isDark ? background : Colors.white,
          surface: panel,
          surfaceContainerHigh: panel,
          onSurfaceVariant: muted,
          onSurface: ink,
          outlineVariant: line,
        ),
    fontFamily: switch (defaultTargetPlatform) {
      TargetPlatform.macOS => '.AppleSystemUIFont',
      TargetPlatform.windows => 'Segoe UI',
      _ => null,
    },
    fontFamilyFallback: const [
      'PingFang SC',
      'Microsoft YaHei',
      'Noto Sans CJK SC',
      'sans-serif',
    ],
    textTheme: TextTheme(
      bodyMedium: TextStyle(fontSize: 14, color: ink),
      bodySmall: TextStyle(fontSize: 12, color: muted),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: panel,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      titleTextStyle: TextStyle(
        fontSize: 18,
        fontWeight: FontWeight.w600,
        color: ink,
      ),
    ),
    dividerTheme: DividerThemeData(color: line, thickness: 1, space: 1),
    visualDensity: VisualDensity.compact,
    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
    iconButtonTheme: IconButtonThemeData(
      style: IconButton.styleFrom(
        iconSize: 17,
        minimumSize: const Size(32, 32),
        padding: const EdgeInsets.all(6),
        foregroundColor: ink,
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(foregroundColor: ink),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        textStyle: const TextStyle(
          fontSize: 13,
          fontWeight: FontWeight.w600,
          fontFamilyFallback: ['PingFang SC', 'Microsoft YaHei', 'sans-serif'],
        ),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        side: BorderSide(color: line),
        foregroundColor: ink,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
      ),
    ),
    inputDecorationTheme: InputDecorationTheme(
      isDense: true,
      filled: true,
      fillColor: background,
      contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(8),
        borderSide: BorderSide.none,
      ),
      hintStyle: TextStyle(fontSize: 13, color: muted),
    ),
    tooltipTheme: const TooltipThemeData(
      waitDuration: Duration(milliseconds: 500),
    ),
    splashFactory: NoSplash.splashFactory,
  );
}
