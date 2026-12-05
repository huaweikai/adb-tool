import 'dart:io';

import 'package:flutter/material.dart';

/// App-wide spacing tokens — the only source of truth for padding/margin.
/// All widgets must use these constants; hard-coded spacing values are
/// forbidden unless there is a very strong justification documented inline.
class AppSpacing {
  const AppSpacing._();

  static const double xs = 4.0;
  static const double sm = 8.0;
  static const double md = 12.0;
  static const double lg = 16.0;
  static const double xl = 24.0;
  static const double xxl = 32.0;
  static const double xxxl = 48.0;
}

/// Border radius tokens.
class AppRadius {
  const AppRadius._();

  static const double xs = 4.0;
  static const double sm = 6.0;
  static const double md = 8.0;
  static const double lg = 12.0;
  static const double xl = 16.0;
  static const double full = 9999.0;
}

/// Font size tokens.
class AppFontSize {
  const AppFontSize._();

  static const double xs = 9.0;
  static const double sm = 10.0;
  static const double md = 11.0;
  static const double body = 12.0;
  static const double subtitle = 13.0;
  static const double title = 14.0;
  static const double headline = 16.0;
  static const double large = 20.0;
  static const double metric = 28.0;
}

/// Platform-aware monospace font family for code, JSON, IPs, and logs.
class AppFontFamily {
  const AppFontFamily._();

  static String get mono {
    if (Platform.isMacOS) return 'SF Mono';
    if (Platform.isWindows) return 'Consolas';
    return 'monospace';
  }

  static List<String> get monoFallback => const [
        'JetBrains Mono',
        'Cascadia Code',
        'Consolas',
        'SF Mono',
        'Menlo',
        'monospace',
      ];
}

/// Duration tokens for animations.
class AppDuration {
  const AppDuration._();

  static const Duration instant = Duration.zero;
  static const Duration fast = Duration(milliseconds: 150);
  static const Duration normal = Duration(milliseconds: 300);
  static const Duration slow = Duration(milliseconds: 500);
}

/// Semantic elevation levels.
class AppElevation {
  const AppElevation._();

  static const double background = 0;
  static const double surface = 1;
  static const double card = 2;
  static const double elevated = 3;
  static const double dialog = 6;
  static const double popover = 12;
}

/// Semantic developer-tool colors (surfaces, borders, status, JSON syntax).
@immutable
class AppSemanticColors extends ThemeExtension<AppSemanticColors> {
  final Color surfaceElevated;
  final Color surfaceSubtle;
  final Color borderSubtle;
  final Color success;
  final Color warning;
  final Color info;
  final Color danger;
  final Color jsonKey;
  final Color jsonString;
  final Color jsonNumber;
  final Color jsonBool;

  const AppSemanticColors({
    required this.surfaceElevated,
    required this.surfaceSubtle,
    required this.borderSubtle,
    required this.success,
    required this.warning,
    required this.info,
    required this.danger,
    required this.jsonKey,
    required this.jsonString,
    required this.jsonNumber,
    required this.jsonBool,
  });

  static const dark = AppSemanticColors(
    surfaceElevated: Color(0xFF161B22),
    surfaceSubtle: Color(0xFF1C2128),
    borderSubtle: Color(0xFF30363D),
    success: Color(0xFF3FB950),
    warning: Color(0xFFD29922),
    info: Color(0xFF58A6FF),
    danger: Color(0xFFF85149),
    jsonKey: Color(0xFF79C0FF),
    jsonString: Color(0xFFA5D6FF),
    jsonNumber: Color(0xFF7EE787),
    jsonBool: Color(0xFFFFA657),
  );

  static const light = AppSemanticColors(
    surfaceElevated: Color(0xFFFFFFFF),
    surfaceSubtle: Color(0xFFF6F8FA),
    borderSubtle: Color(0xFFD0D7DE),
    success: Color(0xFF1A7F37),
    warning: Color(0xFF9A6700),
    info: Color(0xFF0969DA),
    danger: Color(0xFFCF222E),
    jsonKey: Color(0xFF0550AE),
    jsonString: Color(0xFF0A3069),
    jsonNumber: Color(0xFF116329),
    jsonBool: Color(0xFF953800),
  );

  static AppSemanticColors of(BuildContext context) {
    return Theme.of(context).extension<AppSemanticColors>() ??
        (Theme.of(context).brightness == Brightness.dark ? dark : light);
  }

  @override
  AppSemanticColors copyWith({
    Color? surfaceElevated,
    Color? surfaceSubtle,
    Color? borderSubtle,
    Color? success,
    Color? warning,
    Color? info,
    Color? danger,
    Color? jsonKey,
    Color? jsonString,
    Color? jsonNumber,
    Color? jsonBool,
  }) {
    return AppSemanticColors(
      surfaceElevated: surfaceElevated ?? this.surfaceElevated,
      surfaceSubtle: surfaceSubtle ?? this.surfaceSubtle,
      borderSubtle: borderSubtle ?? this.borderSubtle,
      success: success ?? this.success,
      warning: warning ?? this.warning,
      info: info ?? this.info,
      danger: danger ?? this.danger,
      jsonKey: jsonKey ?? this.jsonKey,
      jsonString: jsonString ?? this.jsonString,
      jsonNumber: jsonNumber ?? this.jsonNumber,
      jsonBool: jsonBool ?? this.jsonBool,
    );
  }

  @override
  AppSemanticColors lerp(ThemeExtension<AppSemanticColors>? other, double t) {
    if (other is! AppSemanticColors) return this;
    return AppSemanticColors(
      surfaceElevated: Color.lerp(surfaceElevated, other.surfaceElevated, t)!,
      surfaceSubtle: Color.lerp(surfaceSubtle, other.surfaceSubtle, t)!,
      borderSubtle: Color.lerp(borderSubtle, other.borderSubtle, t)!,
      success: Color.lerp(success, other.success, t)!,
      warning: Color.lerp(warning, other.warning, t)!,
      info: Color.lerp(info, other.info, t)!,
      danger: Color.lerp(danger, other.danger, t)!,
      jsonKey: Color.lerp(jsonKey, other.jsonKey, t)!,
      jsonString: Color.lerp(jsonString, other.jsonString, t)!,
      jsonNumber: Color.lerp(jsonNumber, other.jsonNumber, t)!,
      jsonBool: Color.lerp(jsonBool, other.jsonBool, t)!,
    );
  }
}
