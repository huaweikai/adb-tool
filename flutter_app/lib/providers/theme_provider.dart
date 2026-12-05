import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';

import '../design/design_tokens.dart';

String get prefsPath {
  final home = Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';
  return '$home/.adb-tool/prefs.json';
}

Map<String, dynamic> _loadPrefs() {
  try {
    final home = Platform.environment['HOME'] ??
        Platform.environment['USERPROFILE'] ??
        '.';
    final legacyFile = File('$home/.adb_tool_prefs.json');
    final newFile = File(prefsPath);
    if (!newFile.existsSync() && legacyFile.existsSync()) {
      newFile.parent.createSync(recursive: true);
      legacyFile.renameSync(newFile.path);
    }
    if (newFile.existsSync()) {
      return json.decode(newFile.readAsStringSync()) as Map<String, dynamic>;
    }
  } catch (_) {}
  return {};
}

void savePrefs(Map<String, dynamic> data) {
  try {
    final file = File(prefsPath);
    file.parent.createSync(recursive: true);
    final existing = _loadPrefs();
    file.writeAsStringSync(json.encode({...existing, ...data}));
  } catch (_) {}
}

const Color _darkScaffoldBg = Color(0xFF0D1117);
const Color _darkCardBg = Color(0xFF161B22);
const Color _darkSurfaceHigh = Color(0xFF1C2128);
const Color _darkDivider = Color(0xFF30363D);

const Color _lightScaffoldBg = Color(0xFFF6F8FA);
const Color _lightCardBg = Color(0xFFFFFFFF);
const Color _lightDivider = Color(0xFFD0D7DE);

const Color _seedAccent = Color(0xFF2F81F7);

ThemeData _buildDesktopTheme({required Brightness brightness}) {
  final isDark = brightness == Brightness.dark;
  final baseScheme = ColorScheme.fromSeed(
    seedColor: _seedAccent,
    brightness: brightness,
  );
  final colorScheme = isDark
      ? baseScheme.copyWith(
          surface: _darkScaffoldBg,
          surfaceContainerLow: _darkCardBg,
          surfaceContainer: _darkCardBg,
          surfaceContainerHigh: _darkSurfaceHigh,
          surfaceContainerHighest: const Color(0xFF21262D),
          outline: _darkDivider,
          outlineVariant: const Color(0xFF21262D),
        )
      : baseScheme.copyWith(
          surface: _lightScaffoldBg,
          surfaceContainerLow: _lightCardBg,
          surfaceContainer: _lightCardBg,
          surfaceContainerHigh: const Color(0xFFF0F3F6),
          surfaceContainerHighest: const Color(0xFFEAEFF4),
          outline: _lightDivider,
          outlineVariant: const Color(0xFFE5EAF0),
        );

  final dividerColor = isDark ? _darkDivider : _lightDivider;
  final cardBg = isDark ? _darkCardBg : _lightCardBg;
  final scaffoldBg = isDark ? _darkScaffoldBg : _lightScaffoldBg;
  final btnShape = RoundedRectangleBorder(
    borderRadius: BorderRadius.circular(AppRadius.sm),
  );

  return ThemeData(
    useMaterial3: true,
    brightness: brightness,
    colorScheme: colorScheme,
    scaffoldBackgroundColor: scaffoldBg,
    cardColor: cardBg,
    dividerColor: dividerColor,
    visualDensity: VisualDensity.compact,
    fontFamily: Platform.isWindows ? 'Microsoft YaHei' : null,
    extensions: [isDark ? AppSemanticColors.dark : AppSemanticColors.light],
    pageTransitionsTheme: const PageTransitionsTheme(
      builders: {
        TargetPlatform.macOS: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.windows: FadeUpwardsPageTransitionsBuilder(),
        TargetPlatform.linux: FadeUpwardsPageTransitionsBuilder(),
      },
    ),
    cardTheme: CardThemeData(
      color: cardBg,
      elevation: 0,
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: dividerColor.withValues(alpha: 0.7)),
      ),
    ),
    dialogTheme: DialogThemeData(
      backgroundColor: isDark ? _darkSurfaceHigh : _lightCardBg,
      elevation: AppElevation.dialog,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.lg),
        side: BorderSide(color: dividerColor),
      ),
    ),
    popupMenuTheme: PopupMenuThemeData(
      color: isDark ? _darkSurfaceHigh : _lightCardBg,
      elevation: 4,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: dividerColor),
      ),
    ),
    elevatedButtonTheme: ElevatedButtonThemeData(
      style: ElevatedButton.styleFrom(
        elevation: 0,
        backgroundColor: colorScheme.primary,
        foregroundColor: colorScheme.onPrimary,
        shape: btnShape,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
    ),
    filledButtonTheme: FilledButtonThemeData(
      style: FilledButton.styleFrom(
        shape: btnShape,
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
    ),
    outlinedButtonTheme: OutlinedButtonThemeData(
      style: OutlinedButton.styleFrom(
        foregroundColor: colorScheme.onSurface,
        shape: btnShape,
        side: BorderSide(color: dividerColor),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
    ),
    textButtonTheme: TextButtonThemeData(
      style: TextButton.styleFrom(
        shape: btnShape,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        textStyle: const TextStyle(fontSize: 13, fontWeight: FontWeight.w500),
      ),
    ),
    chipTheme: ChipThemeData(
      showCheckmark: false,
      backgroundColor: isDark ? _darkSurfaceHigh : _lightCardBg,
      selectedColor: colorScheme.primary.withValues(alpha: isDark ? 0.22 : 0.14),
      checkmarkColor: colorScheme.primary,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      side: WidgetStateBorderSide.resolveWith((states) {
        if (states.contains(WidgetState.selected)) {
          return BorderSide(
            color: colorScheme.primary.withValues(alpha: 0.65),
          );
        }
        return BorderSide(color: dividerColor);
      }),
      labelStyle: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w500,
        color: colorScheme.onSurface,
      ),
      secondaryLabelStyle: TextStyle(
        fontSize: 12,
        fontWeight: FontWeight.w600,
        color: colorScheme.primary,
      ),
    ),
    snackBarTheme: SnackBarThemeData(
      behavior: SnackBarBehavior.floating,
      elevation: 6,
      backgroundColor: isDark ? const Color(0xFF21262D) : const Color(0xFF1F2328),
      contentTextStyle: const TextStyle(color: Colors.white, fontSize: 13),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.md),
        side: BorderSide(color: dividerColor.withValues(alpha: 0.5)),
      ),
    ),
    tooltipTheme: TooltipThemeData(
      waitDuration: const Duration(milliseconds: 350),
      decoration: BoxDecoration(
        color: isDark ? const Color(0xFF21262D) : const Color(0xFF24292F),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: dividerColor.withValues(alpha: 0.5)),
      ),
      textStyle: const TextStyle(color: Colors.white, fontSize: 12),
    ),
    scrollbarTheme: ScrollbarThemeData(
      thumbVisibility: WidgetStateProperty.all(true),
      thickness: WidgetStateProperty.all(6),
      radius: const Radius.circular(AppRadius.xs),
      thumbColor: WidgetStateProperty.resolveWith((states) {
        final alpha = states.contains(WidgetState.hovered) ? 0.55 : 0.28;
        return (isDark ? Colors.white : Colors.black).withValues(alpha: alpha);
      }),
    ),
    inputDecorationTheme: InputDecorationTheme(
      filled: true,
      fillColor: isDark ? _darkScaffoldBg : _lightCardBg,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: dividerColor),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: dividerColor),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        borderSide: BorderSide(color: colorScheme.primary, width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: AppSpacing.md,
      ),
    ),
    dividerTheme: DividerThemeData(
      color: dividerColor,
      thickness: 1,
      indent: AppSpacing.md,
      endIndent: AppSpacing.md,
    ),
  );
}

ThemeData _buildDarkTheme() => _buildDesktopTheme(brightness: Brightness.dark);

ThemeData _buildLightTheme() => _buildDesktopTheme(brightness: Brightness.light);

class ThemeProvider extends ChangeNotifier {
  ThemeMode _themeMode = ThemeMode.dark;

  ThemeProvider() {
    final prefs = _loadPrefs();
    if (prefs.containsKey('dark')) {
      _themeMode = prefs['dark'] == false ? ThemeMode.light : ThemeMode.dark;
    }
  }

  ThemeMode get themeMode => _themeMode;
  bool get isDark => _themeMode == ThemeMode.dark;
  ThemeData get darkTheme => _buildDarkTheme();
  ThemeData get lightTheme => _buildLightTheme();

  void toggle() {
    _themeMode = isDark ? ThemeMode.light : ThemeMode.dark;
    savePrefs({'dark': isDark});
    notifyListeners();
  }
}
