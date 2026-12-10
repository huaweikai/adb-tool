class ProxyUpstreamEndpoint {
  final String scheme; // 'http' | 'https' | 'socks5'
  final String host;
  final int port;
  final String username;
  final String password;

  const ProxyUpstreamEndpoint({
    this.scheme = 'http',
    this.host = '',
    this.port = 0,
    this.username = '',
    this.password = '',
  });

  factory ProxyUpstreamEndpoint.fromJson(Map<String, dynamic> json) {
    final rawScheme = (json['scheme']?.toString().trim().toLowerCase() ?? '');
    final scheme =
        (rawScheme == 'https' || rawScheme == 'socks5') ? rawScheme : 'http';
    return ProxyUpstreamEndpoint(
      scheme: scheme,
      host: json['host']?.toString().trim() ?? '',
      port: (json['port'] as num?)?.toInt() ?? 0,
      username: json['username']?.toString() ?? '',
      password: json['password']?.toString() ?? '',
    );
  }

  Map<String, dynamic> toJson() => {
        'scheme': scheme,
        'host': host.trim(),
        'port': port,
        if (username.trim().isNotEmpty) 'username': username.trim(),
        if (password.isNotEmpty) 'password': password,
      };

  bool get isValid => host.trim().isNotEmpty && port > 0;

  String get displayAddress {
    final h = host.trim();
    if (h.isEmpty || port <= 0) return '';
    final formattedHost = h.contains(':') && !h.startsWith('[') ? '[$h]' : h;
    return '$scheme://$formattedHost:$port';
  }

  String get compactLabel {
    final h = host.trim();
    if (h.isEmpty || port <= 0) return '';
    final shortHost = (h == '127.0.0.1' || h.toLowerCase() == 'localhost')
        ? '127.0.0.1'
        : h;
    final prefix = scheme == 'http' ? '' : '$scheme://';
    return '$prefix$shortHost:$port';
  }
}

class ProxyUpstreamConfig {
  final bool enabled;
  final String scheme; // 'http' | 'https' | 'socks5'
  final String host;
  final int port;
  final ProxyUpstreamEndpoint? httpEndpoint;
  final ProxyUpstreamEndpoint? httpsEndpoint;
  final String username;
  final String password;
  final String bypassHosts;
  final bool bypassLocal;
  final bool autoChained;

  const ProxyUpstreamConfig({
    this.enabled = false,
    this.scheme = 'http',
    this.host = '',
    this.port = 0,
    this.httpEndpoint,
    this.httpsEndpoint,
    this.username = '',
    this.password = '',
    this.bypassHosts = '',
    this.bypassLocal = true,
    this.autoChained = false,
  });

  factory ProxyUpstreamConfig.fromJson(Map<String, dynamic> json) {
    final rawScheme = (json['scheme']?.toString().trim().toLowerCase() ?? '');
    final scheme =
        (rawScheme == 'https' || rawScheme == 'socks5') ? rawScheme : 'http';
    final rawHttp = json['httpEndpoint'];
    final rawHttps = json['httpsEndpoint'];
    return ProxyUpstreamConfig(
      enabled: json['enabled'] == true,
      scheme: scheme,
      host: json['host']?.toString().trim() ?? '',
      port: (json['port'] as num?)?.toInt() ?? 0,
      httpEndpoint: rawHttp is Map<String, dynamic>
          ? ProxyUpstreamEndpoint.fromJson(rawHttp)
          : null,
      httpsEndpoint: rawHttps is Map<String, dynamic>
          ? ProxyUpstreamEndpoint.fromJson(rawHttps)
          : null,
      username: json['username']?.toString() ?? '',
      password: json['password']?.toString() ?? '',
      bypassHosts: json['bypassHosts']?.toString() ?? '',
      bypassLocal: json['bypassLocal'] != false,
      autoChained: json['autoChained'] == true,
    );
  }

  Map<String, dynamic> toJson() => {
        'enabled': enabled,
        'scheme': scheme,
        'host': host.trim(),
        'port': port,
        if (httpEndpoint != null && httpEndpoint!.isValid)
          'httpEndpoint': httpEndpoint!.toJson(),
        if (httpsEndpoint != null && httpsEndpoint!.isValid)
          'httpsEndpoint': httpsEndpoint!.toJson(),
        if (username.trim().isNotEmpty) 'username': username.trim(),
        if (password.isNotEmpty) 'password': password,
        if (bypassHosts.trim().isNotEmpty) 'bypassHosts': bypassHosts.trim(),
        'bypassLocal': bypassLocal,
        'autoChained': autoChained,
      };

  ProxyUpstreamConfig copyWith({
    bool? enabled,
    String? scheme,
    String? host,
    int? port,
    ProxyUpstreamEndpoint? httpEndpoint,
    ProxyUpstreamEndpoint? httpsEndpoint,
    bool clearProtocolEndpoints = false,
    String? username,
    String? password,
    String? bypassHosts,
    bool? bypassLocal,
    bool? autoChained,
  }) {
    return ProxyUpstreamConfig(
      enabled: enabled ?? this.enabled,
      scheme: scheme ?? this.scheme,
      host: host ?? this.host,
      port: port ?? this.port,
      httpEndpoint:
          clearProtocolEndpoints ? null : (httpEndpoint ?? this.httpEndpoint),
      httpsEndpoint:
          clearProtocolEndpoints ? null : (httpsEndpoint ?? this.httpsEndpoint),
      username: username ?? this.username,
      password: password ?? this.password,
      bypassHosts: bypassHosts ?? this.bypassHosts,
      bypassLocal: bypassLocal ?? this.bypassLocal,
      autoChained: autoChained ?? this.autoChained,
    );
  }

  bool get hasProtocolRoutes =>
      (httpEndpoint != null && httpEndpoint!.isValid) ||
      (httpsEndpoint != null && httpsEndpoint!.isValid);

  bool get isConfigured =>
      hasProtocolRoutes || (host.trim().isNotEmpty && port > 0);

  String get displayAddress {
    if (hasProtocolRoutes) {
      final parts = <String>[];
      if (httpEndpoint != null && httpEndpoint!.isValid) {
        parts.add('http=${httpEndpoint!.displayAddress}');
      }
      if (httpsEndpoint != null && httpsEndpoint!.isValid) {
        parts.add('https=${httpsEndpoint!.displayAddress}');
      }
      if (parts.isNotEmpty) return parts.join('; ');
    }
    final h = host.trim();
    if (h.isEmpty || port <= 0) return '';
    final formattedHost = h.contains(':') && !h.startsWith('[') ? '[$h]' : h;
    return '$scheme://$formattedHost:$port';
  }

  String get compactLabel {
    if (hasProtocolRoutes) {
      final parts = <String>[];
      if (httpEndpoint != null && httpEndpoint!.isValid) {
        parts.add(httpEndpoint!.compactLabel);
      }
      if (httpsEndpoint != null && httpsEndpoint!.isValid) {
        final label = httpsEndpoint!.compactLabel;
        if (!parts.contains(label)) parts.add(label);
      }
      if (parts.isNotEmpty) return parts.join(' / ');
    }
    final h = host.trim();
    if (h.isEmpty || port <= 0) return '';
    final shortHost = (h == '127.0.0.1' || h.toLowerCase() == 'localhost')
        ? '127.0.0.1'
        : h;
    final prefix = scheme == 'http' ? '' : '$scheme://';
    return '$prefix$shortHost:$port';
  }
}

class ProxyUpstreamCandidate {
  final String scheme;
  final String host;
  final int port;
  final String source; // 'system_proxy' | 'system_proxy_backup' | 'env' | 'local_port'
  final String label;
  final bool reachable;

  const ProxyUpstreamCandidate({
    required this.scheme,
    required this.host,
    required this.port,
    required this.source,
    required this.label,
    required this.reachable,
  });

  factory ProxyUpstreamCandidate.fromJson(Map<String, dynamic> json) {
    return ProxyUpstreamCandidate(
      scheme: json['scheme']?.toString() ?? 'http',
      host: json['host']?.toString() ?? '',
      port: (json['port'] as num?)?.toInt() ?? 0,
      source: json['source']?.toString() ?? '',
      label: json['label']?.toString() ?? '',
      reachable: json['reachable'] == true,
    );
  }

  String get displayAddress {
    final formattedHost =
        host.contains(':') && !host.startsWith('[') ? '[$host]' : host;
    return '$scheme://$formattedHost:$port';
  }
}

class ProxyUpstreamTestResult {
  final bool reachable;
  final int latencyMs;
  final String error;

  const ProxyUpstreamTestResult({
    required this.reachable,
    this.latencyMs = 0,
    this.error = '',
  });

  factory ProxyUpstreamTestResult.fromJson(Map<String, dynamic> json) {
    return ProxyUpstreamTestResult(
      reachable: json['reachable'] == true,
      latencyMs: (json['latencyMs'] as num?)?.toInt() ?? 0,
      error: json['error']?.toString() ?? '',
    );
  }
}
