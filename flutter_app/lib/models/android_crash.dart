enum AndroidCrashKind {
  crash,
  anr,
  native;

  static AndroidCrashKind fromWire(String? raw) {
    switch (raw?.toLowerCase()) {
      case 'anr':
        return AndroidCrashKind.anr;
      case 'native':
        return AndroidCrashKind.native;
      default:
        return AndroidCrashKind.crash;
    }
  }

  String get badgeLabel {
    switch (this) {
      case AndroidCrashKind.crash:
        return 'CRASH';
      case AndroidCrashKind.anr:
        return 'ANR';
      case AndroidCrashKind.native:
        return 'NATIVE';
    }
  }
}

class AndroidCrashRecord {
  final String id;
  final String serial;
  final String adbSerial;
  final AndroidCrashKind type;
  final String packageName;
  final String summary;
  final String stackTrace;
  final String logFile;
  final DateTime detectedAt;

  const AndroidCrashRecord({
    required this.id,
    required this.serial,
    this.adbSerial = '',
    required this.type,
    required this.packageName,
    required this.summary,
    required this.stackTrace,
    required this.logFile,
    required this.detectedAt,
  });

  factory AndroidCrashRecord.fromJson(Map<String, dynamic> json) {
    return AndroidCrashRecord(
      id: json['id']?.toString() ?? '',
      serial: json['serial']?.toString() ?? '',
      adbSerial: json['adbSerial']?.toString() ?? '',
      type: AndroidCrashKind.fromWire(json['type']?.toString()),
      packageName: json['package']?.toString() ?? '',
      summary: json['summary']?.toString() ?? '',
      stackTrace: json['stackTrace']?.toString() ?? '',
      logFile: json['logFile']?.toString() ?? '',
      detectedAt: DateTime.tryParse(json['detectedAt']?.toString() ?? '')
              ?.toLocal() ??
          DateTime.now(),
    );
  }

  bool matchesDevice(String targetSerial) {
    if (targetSerial.isEmpty) return true;
    return serial == targetSerial || adbSerial == targetSerial;
  }

  static final _appFrameRe = RegExp(r'\bat\s+([a-zA-Z0-9_.$]+)\(([^()]+)\)');

  /// Extracts the first `File.java:123` / `File.kt:45` frame belonging to
  /// [packageName] from [stackTrace], making it easy to spot the exact
  /// offending line in app code at a glance.
  String? get primaryAppFrame {
    if (packageName.isEmpty || stackTrace.isEmpty) return null;
    for (final line in stackTrace.split('\n')) {
      final m = _appFrameRe.firstMatch(line);
      if (m == null) continue;
      final symbol = m.group(1) ?? '';
      final location = m.group(2) ?? '';
      if (symbol.startsWith(packageName) &&
          location.isNotEmpty &&
          location != 'Unknown Source' &&
          location != 'Native Method') {
        return location;
      }
    }
    return null;
  }
}

class AndroidCrashDetail {
  final AndroidCrashRecord crash;
  final String content;
  final String logPath;

  const AndroidCrashDetail({
    required this.crash,
    required this.content,
    this.logPath = '',
  });
}

class AndroidCrashListResult {
  final List<AndroidCrashRecord> crashes;
  final bool enabled;
  final List<String> watching;
  final String storageDir;

  const AndroidCrashListResult({
    required this.crashes,
    required this.enabled,
    required this.watching,
    this.storageDir = '',
  });
}
