class ProxyThrottleStats {
  final int matched;
  final int dropped;

  const ProxyThrottleStats({
    this.matched = 0,
    this.dropped = 0,
  });

  factory ProxyThrottleStats.fromJson(Map<String, dynamic> json) {
    return ProxyThrottleStats(
      matched: (json['matched'] as num?)?.toInt() ?? 0,
      dropped: (json['dropped'] as num?)?.toInt() ?? 0,
    );
  }
}

class ProxyThrottleProfile {
  final bool enabled;
  final String preset;
  final int minDelayMs;
  final int maxDelayMs;
  final int downloadKbps;
  final int uploadKbps;
  final bool sharedBandwidth;
  final int dropRatePct;
  final String dropMode;
  final String targetClientId;
  final String hostPattern;
  final String hostMode; // 'include' | 'exclude'

  const ProxyThrottleProfile({
    this.enabled = false,
    this.preset = 'off',
    this.minDelayMs = 0,
    this.maxDelayMs = 0,
    this.downloadKbps = 0,
    this.uploadKbps = 0,
    this.sharedBandwidth = false,
    this.dropRatePct = 0,
    this.dropMode = 'drop',
    this.targetClientId = '',
    this.hostPattern = '',
    this.hostMode = 'include',
  });

  factory ProxyThrottleProfile.fromJson(Map<String, dynamic> json) {
    final rawHostMode = json['hostMode']?.toString().trim().toLowerCase() ?? '';
    return ProxyThrottleProfile(
      enabled: json['enabled'] == true,
      preset: json['preset']?.toString() ?? 'off',
      minDelayMs: (json['minDelayMs'] as num?)?.toInt() ?? 0,
      maxDelayMs: (json['maxDelayMs'] as num?)?.toInt() ?? 0,
      downloadKbps: (json['downloadKbps'] as num?)?.toInt() ?? 0,
      uploadKbps: (json['uploadKbps'] as num?)?.toInt() ?? 0,
      sharedBandwidth: json['sharedBandwidth'] == true,
      dropRatePct: (json['dropRatePct'] as num?)?.toInt() ?? 0,
      dropMode: json['dropMode']?.toString() ?? 'drop',
      targetClientId: json['targetClientId']?.toString() ?? '',
      hostPattern: json['hostPattern']?.toString() ?? '',
      hostMode: rawHostMode == 'exclude' ? 'exclude' : 'include',
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'preset': preset,
        'minDelayMs': minDelayMs,
        'maxDelayMs': maxDelayMs,
        'downloadKbps': downloadKbps,
        'uploadKbps': uploadKbps,
        'sharedBandwidth': sharedBandwidth,
        'dropRatePct': dropRatePct,
        'dropMode': dropMode,
        'targetClientId': targetClientId,
        'hostPattern': hostPattern,
        'hostMode': hostMode,
      };

  ProxyThrottleProfile copyWith({
    bool? enabled,
    String? preset,
    int? minDelayMs,
    int? maxDelayMs,
    int? downloadKbps,
    int? uploadKbps,
    bool? sharedBandwidth,
    int? dropRatePct,
    String? dropMode,
    String? targetClientId,
    String? hostPattern,
    String? hostMode,
  }) {
    return ProxyThrottleProfile(
      enabled: enabled ?? this.enabled,
      preset: preset ?? this.preset,
      minDelayMs: minDelayMs ?? this.minDelayMs,
      maxDelayMs: maxDelayMs ?? this.maxDelayMs,
      downloadKbps: downloadKbps ?? this.downloadKbps,
      uploadKbps: uploadKbps ?? this.uploadKbps,
      sharedBandwidth: sharedBandwidth ?? this.sharedBandwidth,
      dropRatePct: dropRatePct ?? this.dropRatePct,
      dropMode: dropMode ?? this.dropMode,
      targetClientId: targetClientId ?? this.targetClientId,
      hostPattern: hostPattern ?? this.hostPattern,
      hostMode: hostMode ?? this.hostMode,
    );
  }

  /// Built-in weak-network preset templates.
  static ProxyThrottleProfile forPreset(
    String presetId, {
    String targetClientId = '',
    String hostPattern = '',
    String hostMode = 'include',
  }) {
    final normalizedHostMode = hostMode == 'exclude' ? 'exclude' : 'include';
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
          hostMode: normalizedHostMode,
        );
      case '3g':
        return ProxyThrottleProfile(
          enabled: true,
          preset: '3g',
          minDelayMs: 300,
          maxDelayMs: 800,
          downloadKbps: 200,
          uploadKbps: 100,
          sharedBandwidth: true,
          dropRatePct: 0,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
          hostMode: normalizedHostMode,
        );
      case '2g':
        return ProxyThrottleProfile(
          enabled: true,
          preset: '2g',
          minDelayMs: 800,
          maxDelayMs: 2500,
          downloadKbps: 50,
          uploadKbps: 25,
          sharedBandwidth: true,
          dropRatePct: 0,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
          hostMode: normalizedHostMode,
        );
      case 'elevator':
        return ProxyThrottleProfile(
          enabled: true,
          preset: 'elevator',
          minDelayMs: 500,
          maxDelayMs: 3000,
          downloadKbps: 100,
          uploadKbps: 50,
          sharedBandwidth: true,
          dropRatePct: 15,
          dropMode: 'drop',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
          hostMode: normalizedHostMode,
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
          hostMode: normalizedHostMode,
        );
      default:
        return ProxyThrottleProfile(
          enabled: false,
          preset: 'off',
          targetClientId: targetClientId,
          hostPattern: hostPattern,
          hostMode: normalizedHostMode,
        );
    }
  }

  /// Concise summary shown on toolbar badge and warning banner when active.
  String formatCompactSummary({
    String offlineLabel = 'Offline',
    String blackholeLabel = 'Blackhole',
  }) {
    if (!enabled) return '';
    if (dropRatePct >= 100) {
      return dropMode == 'blackhole' ? blackholeLabel : offlineLabel;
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

class CustomThrottlePreset {
  final String id;
  final String name;
  final ProxyThrottleProfile profile;

  const CustomThrottlePreset({
    required this.id,
    required this.name,
    required this.profile,
  });

  factory CustomThrottlePreset.fromJson(Map<String, dynamic> json) {
    final rawProfile = json['profile'];
    final profile = rawProfile is Map<String, dynamic>
        ? ProxyThrottleProfile.fromJson(rawProfile)
        : (rawProfile is Map
            ? ProxyThrottleProfile.fromJson(
                Map<String, dynamic>.from(rawProfile),
              )
            : const ProxyThrottleProfile());
    return CustomThrottlePreset(
      id: json['id']?.toString() ?? '',
      name: json['name']?.toString() ?? '',
      profile: profile,
    );
  }

  Map<String, dynamic> toJson() => {
        'id': id,
        'name': name,
        'profile': profile.toJson(),
      };
}
