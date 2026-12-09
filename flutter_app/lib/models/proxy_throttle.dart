class ProxyThrottleProfile {
  final bool enabled;
  final String preset;
  final int minDelayMs;
  final int maxDelayMs;
  final int downloadKbps;
  final int uploadKbps;
  final int dropRatePct;
  final String dropMode;
  final String targetClientId;
  final String hostPattern;

  const ProxyThrottleProfile({
    this.enabled = false,
    this.preset = 'off',
    this.minDelayMs = 0,
    this.maxDelayMs = 0,
    this.downloadKbps = 0,
    this.uploadKbps = 0,
    this.dropRatePct = 0,
    this.dropMode = 'drop',
    this.targetClientId = '',
    this.hostPattern = '',
  });

  factory ProxyThrottleProfile.fromJson(Map<String, dynamic> json) {
    return ProxyThrottleProfile(
      enabled: json['enabled'] == true,
      preset: json['preset']?.toString() ?? 'off',
      minDelayMs: (json['minDelayMs'] as num?)?.toInt() ?? 0,
      maxDelayMs: (json['maxDelayMs'] as num?)?.toInt() ?? 0,
      downloadKbps: (json['downloadKbps'] as num?)?.toInt() ?? 0,
      uploadKbps: (json['uploadKbps'] as num?)?.toInt() ?? 0,
      dropRatePct: (json['dropRatePct'] as num?)?.toInt() ?? 0,
      dropMode: json['dropMode']?.toString() ?? 'drop',
      targetClientId: json['targetClientId']?.toString() ?? '',
      hostPattern: json['hostPattern']?.toString() ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'preset': preset,
        'minDelayMs': minDelayMs,
        'maxDelayMs': maxDelayMs,
        'downloadKbps': downloadKbps,
        'uploadKbps': uploadKbps,
        'dropRatePct': dropRatePct,
        'dropMode': dropMode,
        'targetClientId': targetClientId,
        'hostPattern': hostPattern,
      };

  ProxyThrottleProfile copyWith({
    bool? enabled,
    String? preset,
    int? minDelayMs,
    int? maxDelayMs,
    int? downloadKbps,
    int? uploadKbps,
    int? dropRatePct,
    String? dropMode,
    String? targetClientId,
    String? hostPattern,
  }) {
    return ProxyThrottleProfile(
      enabled: enabled ?? this.enabled,
      preset: preset ?? this.preset,
      minDelayMs: minDelayMs ?? this.minDelayMs,
      maxDelayMs: maxDelayMs ?? this.maxDelayMs,
      downloadKbps: downloadKbps ?? this.downloadKbps,
      uploadKbps: uploadKbps ?? this.uploadKbps,
      dropRatePct: dropRatePct ?? this.dropRatePct,
      dropMode: dropMode ?? this.dropMode,
      targetClientId: targetClientId ?? this.targetClientId,
      hostPattern: hostPattern ?? this.hostPattern,
    );
  }

  /// Built-in weak-network preset templates.
  static ProxyThrottleProfile forPreset(
    String presetId, {
    String targetClientId = '',
    String hostPattern = '',
  }) {
    switch (presetId) {
      case 'slow_fixed':
        return ProxyThrottleProfile(
          enabled: true,
          preset: 'slow_fixed',
          minDelayMs: 1000,
          maxDelayMs: 1000,
          downloadKbps: 0,
          uploadKbps: 0,
          dropRatePct: 0,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
        );
      case '3g':
        return ProxyThrottleProfile(
          enabled: true,
          preset: '3g',
          minDelayMs: 300,
          maxDelayMs: 800,
          downloadKbps: 200,
          uploadKbps: 100,
          dropRatePct: 0,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
        );
      case '2g':
        return ProxyThrottleProfile(
          enabled: true,
          preset: '2g',
          minDelayMs: 800,
          maxDelayMs: 2500,
          downloadKbps: 50,
          uploadKbps: 25,
          dropRatePct: 0,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
        );
      case 'elevator':
        return ProxyThrottleProfile(
          enabled: true,
          preset: 'elevator',
          minDelayMs: 500,
          maxDelayMs: 3000,
          downloadKbps: 100,
          uploadKbps: 50,
          dropRatePct: 15,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
        );
      case 'offline':
        return ProxyThrottleProfile(
          enabled: true,
          preset: 'offline',
          minDelayMs: 0,
          maxDelayMs: 0,
          downloadKbps: 0,
          uploadKbps: 0,
          dropRatePct: 100,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
        );
      default:
        return ProxyThrottleProfile(
          enabled: false,
          preset: 'off',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
        );
    }
  }

  /// Concise summary shown on toolbar badge and warning banner when active.
  String formatCompactSummary({String offlineLabel = 'Offline'}) {
    if (!enabled) return '';
    if (dropRatePct >= 100) {
      return offlineLabel;
    }
    final parts = <String>[];
    if (maxDelayMs > 0) {
      if (minDelayMs == maxDelayMs) {
        parts.add('${minDelayMs}ms');
      } else {
        parts.add('$minDelayMs~${maxDelayMs}ms');
      }
    }
    if (downloadKbps > 0) {
      parts.add('↓${downloadKbps}KB/s');
    }
    if (uploadKbps > 0) {
      parts.add('↑${uploadKbps}KB/s');
    }
    if (dropRatePct > 0) {
      parts.add('$dropRatePct%');
    }
    return parts.join(' · ');
  }
}
