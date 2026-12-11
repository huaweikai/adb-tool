import '../models/proxy_session.dart';

const Set<String> _staticExtensions = {
  '.png',
  '.jpg',
  '.jpeg',
  '.gif',
  '.webp',
  '.svg',
  '.ico',
  '.bmp',
  '.avif',
  '.heic',
  '.css',
  '.js',
  '.mjs',
  '.map',
  '.woff',
  '.woff2',
  '.ttf',
  '.otf',
  '.eot',
  '.mp4',
  '.webm',
  '.mp3',
  '.m4a',
  '.ogg',
};

/// Extracts the normalized lowercase hostname (without port) for a [ProxySession].
String extractSessionHost(ProxySession session) {
  String raw = session.host.trim();
  if (raw.isEmpty) {
    final uri = Uri.tryParse(session.url);
    raw = uri?.host.trim() ?? '';
  }
  if (raw.isEmpty) return '';
  // Strip port if present (ignoring bracketed IPv6 literals without trailing port)
  if (raw.startsWith('[')) {
    final endBracket = raw.indexOf(']');
    if (endBracket > 0) {
      return raw.substring(1, endBracket).toLowerCase();
    }
  } else {
    final colonIdx = raw.indexOf(':');
    if (colonIdx > 0) {
      raw = raw.substring(0, colonIdx);
    }
  }
  return raw.toLowerCase();
}

/// Returns true if the session represents an HTTP error (4xx/5xx) or proxy/connect error.
bool isErrorSession(ProxySession session) {
  if (session.statusCode >= 400) return true;
  if (session.statusCode == 0 &&
      session.statusText.toLowerCase().contains('error')) {
    return true;
  }
  return false;
}

/// Returns true if the session appears to be a static asset (image, font, CSS, JS, media).
bool isStaticAssetSession(ProxySession session) {
  if (session.method.toUpperCase() == 'CONNECT') return false;

  String contentType = '';
  for (final entry in session.responseHeaders.entries) {
    if (entry.key.toLowerCase() == 'content-type') {
      contentType = entry.value.toLowerCase();
      break;
    }
  }
  if (contentType.isNotEmpty) {
    if (contentType.startsWith('image/') ||
        contentType.startsWith('font/') ||
        contentType.startsWith('audio/') ||
        contentType.startsWith('video/') ||
        contentType.contains('text/css') ||
        contentType.contains('javascript') ||
        contentType.contains('application/font') ||
        contentType.contains('application/x-font')) {
      return true;
    }
    if (contentType.contains('application/json') ||
        contentType.contains('application/xml') ||
        contentType.contains('text/xml') ||
        contentType.contains('application/grpc')) {
      return false;
    }
  }

  final uri = Uri.tryParse(session.url);
  final path = (uri?.path ?? session.path).toLowerCase();
  final dotIdx = path.lastIndexOf('.');
  if (dotIdx >= 0 && dotIdx < path.length - 1) {
    final ext = path.substring(dotIdx);
    if (_staticExtensions.contains(ext)) {
      return true;
    }
  }
  return false;
}

/// Extracts the raw IP address (without ephemeral TCP port) from a `clientIP` string.
String extractClientIpHost(String rawClientIp) {
  final s = rawClientIp.trim();
  if (s.isEmpty) return '';
  if (s.startsWith('[')) {
    final end = s.indexOf(']');
    if (end > 1) return s.substring(1, end);
  }
  final colon = s.lastIndexOf(':');
  // Strip `:port` for IPv4 or host:port (avoid splitting bare IPv6 without brackets)
  if (colon > 0 && s.indexOf(':') == colon) {
    return s.substring(0, colon);
  }
  return s;
}

/// Returns a stable source identifier for grouping and filtering requests by origin:
/// - `"usb:<serial>"` for per-device USB reverse relays
/// - `"local"` for local desktop browser/apps (127.0.0.1 / ::1)
/// - `"replay"` for replayed requests
/// - `"ip:<lanIp>"` for Wi-Fi / LAN mobile devices (without ephemeral port)
String resolveSessionClientId(ProxySession session) {
  final explicit = session.clientId.trim();
  if (explicit.isNotEmpty) return explicit;

  final raw = session.clientIP.trim();
  if (raw.isEmpty) return '';
  final lower = raw.toLowerCase();
  if (lower == 'replay') return 'replay';
  if (lower == 'har import') return 'har';

  final ip = extractClientIpHost(raw).toLowerCase();
  if (ip == '127.0.0.1' || ip == '::1' || ip == 'localhost') {
    return 'local';
  }
  return 'ip:$ip';
}

/// Source kind for choosing icons in the UI.
enum ClientSourceKind { usb, wifi, local, replay, other }

ClientSourceKind clientSourceKindForId(String clientId) {
  if (clientId.startsWith('usb:')) return ClientSourceKind.usb;
  if (clientId.startsWith('ip:')) return ClientSourceKind.wifi;
  if (clientId == 'local') return ClientSourceKind.local;
  if (clientId == 'replay') return ClientSourceKind.replay;
  return ClientSourceKind.other;
}

/// Returns a human-friendly source label for a session.
/// [wifiIpLabels] optionally maps LAN IPs (e.g. from wireless ADB devices) to device names.
String resolveSessionClientLabel(
  ProxySession session, {
  Map<String, String> wifiIpLabels = const {},
  String localLabel = 'Local',
  String replayLabel = 'Replay',
}) {
  final id = resolveSessionClientId(session);
  if (id.isEmpty) return '';
  if (id == 'local') return localLabel;
  if (id == 'replay') return replayLabel;
  if (id == 'har') return 'HAR';

  if (id.startsWith('usb:')) {
    if (session.clientName.trim().isNotEmpty) {
      return session.clientName.trim();
    }
    return id.substring(4);
  }

  if (id.startsWith('ip:')) {
    final ip = id.substring(3);
    final mapped = wifiIpLabels[ip];
    if (mapped != null && mapped.isNotEmpty) {
      return '$mapped ($ip)';
    }
    if (session.clientName.trim().isNotEmpty && session.clientName.trim() != ip) {
      return '${session.clientName.trim()} ($ip)';
    }
    return ip;
  }

  return session.clientName.trim().isNotEmpty
      ? session.clientName.trim()
      : session.clientIP;
}

/// Formats a user-friendly fallback label for an active [_clientFilter] ID when
/// no session from that source is currently present in the buffer.
String formatClientFilterFallbackLabel(
  String clientId, {
  Map<String, String> wifiIpLabels = const {},
  String localLabel = 'Local',
  String replayLabel = 'Replay',
}) {
  final id = clientId.trim();
  if (id.isEmpty) return '';
  if (id == 'local') return localLabel;
  if (id == 'replay') return replayLabel;
  if (id == 'har') return 'HAR';
  if (id.startsWith('usb:')) return id.substring(4);
  if (id.startsWith('ip:')) {
    final ip = id.substring(3);
    final mapped = wifiIpLabels[ip];
    if (mapped != null && mapped.isNotEmpty) {
      return '$mapped ($ip)';
    }
    return ip;
  }
  return id;
}

class ClientSourceOption {
  final String id;
  final String label;
  final int count;
  final ClientSourceKind kind;

  const ClientSourceOption({
    required this.id,
    required this.label,
    required this.count,
    required this.kind,
  });
}

/// Aggregates distinct request sources from [sessions] with counts, sorted by count descending.
List<ClientSourceOption> collectClientSourceOptions(
  List<ProxySession> sessions, {
  Map<String, String> wifiIpLabels = const {},
  String localLabel = 'Local',
  String replayLabel = 'Replay',
}) {
  final counts = <String, int>{};
  final labels = <String, String>{};
  for (final s in sessions) {
    final id = resolveSessionClientId(s);
    if (id.isEmpty) continue;
    counts[id] = (counts[id] ?? 0) + 1;
    labels.putIfAbsent(
      id,
      () => resolveSessionClientLabel(
        s,
        wifiIpLabels: wifiIpLabels,
        localLabel: localLabel,
        replayLabel: replayLabel,
      ),
    );
  }
  final list = counts.entries
      .map(
        (e) => ClientSourceOption(
          id: e.key,
          label: labels[e.key] ?? e.key,
          count: e.value,
          kind: clientSourceKindForId(e.key),
        ),
      )
      .toList();
  list.sort((a, b) {
    final cmp = b.count.compareTo(a.count);
    if (cmp != 0) return cmp;
    return a.label.compareTo(b.label);
  });
  return list;
}

const int slowRequestThresholdMs = 1000;
const int verySlowRequestThresholdMs = 3000;

enum SessionLatencyTier { normal, slow, verySlow }

/// Classifies request latency for visual emphasis in the proxy session list.
SessionLatencyTier sessionLatencyTier(int durationMs) {
  if (durationMs >= verySlowRequestThresholdMs) {
    return SessionLatencyTier.verySlow;
  }
  if (durationMs >= slowRequestThresholdMs) {
    return SessionLatencyTier.slow;
  }
  return SessionLatencyTier.normal;
}

class ProxySessionFilterConfig {
  final String query;
  final String methodFilter;
  final String clientFilter;
  final Map<String, String> wifiIpLabels;
  final String localLabel;
  final String replayLabel;
  final bool onlyMocked;
  final bool hideTunnels;
  final bool onlyErrors;
  final bool hideStaticAssets;
  final bool searchBody;
  final Set<String> focusedHosts;
  final Set<String> ignoredHosts;

  const ProxySessionFilterConfig({
    this.query = '',
    this.methodFilter = '',
    this.clientFilter = '',
    this.wifiIpLabels = const {},
    this.localLabel = 'Local',
    this.replayLabel = 'Replay',
    this.onlyMocked = false,
    this.hideTunnels = false,
    this.onlyErrors = false,
    this.hideStaticAssets = false,
    this.searchBody = false,
    this.focusedHosts = const {},
    this.ignoredHosts = const {},
  });
}

bool _matchesStatusExpr(int statusCode, String expr) {
  final parts = expr.split(',').map((e) => e.trim()).where((e) => e.isNotEmpty);
  for (final part in parts) {
    if (part.length == 3 && part.endsWith('xx')) {
      final prefix = int.tryParse(part[0]);
      if (prefix != null && statusCode ~/ 100 == prefix) {
        return true;
      }
    } else {
      final code = int.tryParse(part);
      if (code != null && statusCode == code) {
        return true;
      }
    }
  }
  return false;
}

bool _matchesDurationExpr(int durationMs, String rawExpr) {
  final expr = rawExpr.trim().toLowerCase();
  if (expr.isEmpty) return false;

  int? parseMs(String s) {
    var v = s.trim();
    if (v.endsWith('ms')) {
      v = v.substring(0, v.length - 2).trim();
      return int.tryParse(v);
    }
    if (v.endsWith('s')) {
      final sec = double.tryParse(v.substring(0, v.length - 1).trim());
      if (sec == null || !sec.isFinite) return null;
      final ms = sec * 1000;
      // Guard against Infinity/NaN (which throw on round()) and out-of-range
      // values beyond JS/int53 safe integer bounds.
      if (!ms.isFinite || ms.abs() > 9007199254740991.0) return null;
      return ms.round();
    }
    return int.tryParse(v);
  }

  if (expr.contains('..')) {
    final parts = expr.split('..');
    if (parts.length == 2) {
      final low = parseMs(parts[0]);
      final high = parseMs(parts[1]);
      if (low != null && high != null) {
        return durationMs >= low && durationMs <= high;
      }
    }
    return false;
  }
  if (expr.startsWith('>=')) {
    final n = parseMs(expr.substring(2));
    return n != null && durationMs >= n;
  }
  if (expr.startsWith('<=')) {
    final n = parseMs(expr.substring(2));
    return n != null && durationMs <= n;
  }
  if (expr.startsWith('>')) {
    final n = parseMs(expr.substring(1));
    return n != null && durationMs > n;
  }
  if (expr.startsWith('<')) {
    final n = parseMs(expr.substring(1));
    return n != null && durationMs < n;
  }
  final n = parseMs(expr);
  return n != null && durationMs >= n;
}

bool _matchesHeaders(ProxySession s, String needle) {
  if (needle.isEmpty) return false;
  final eqIdx = needle.indexOf('=');
  if (eqIdx > 0 && eqIdx < needle.length - 1) {
    final kNeedle = needle.substring(0, eqIdx).trim();
    final vNeedle = needle.substring(eqIdx + 1).trim();
    bool checkMap(Map<String, String> headers) {
      for (final e in headers.entries) {
        if (e.key.toLowerCase().contains(kNeedle) &&
            e.value.toLowerCase().contains(vNeedle)) {
          return true;
        }
      }
      return false;
    }

    return checkMap(s.reqHeaders) || checkMap(s.respHeaders);
  }
  bool containsAny(Map<String, String> headers) {
    for (final e in headers.entries) {
      if (e.key.toLowerCase().contains(needle) ||
          e.value.toLowerCase().contains(needle)) {
        return true;
      }
    }
    return false;
  }

  return containsAny(s.reqHeaders) || containsAny(s.respHeaders);
}

bool _matchesTextBody(String body, String needle) {
  return body.isNotEmpty && body.toLowerCase().contains(needle);
}

bool _matchesSingleToken(
  ProxySession s,
  String rawToken,
  ProxySessionFilterConfig config,
) {
  bool negate = false;
  var token = rawToken;
  if (token.startsWith('-') && token.length > 1) {
    negate = true;
    token = token.substring(1);
  }

  bool matched;
  final colonIdx = token.indexOf(':');
  if (colonIdx > 0 && colonIdx < token.length - 1) {
    final prefix = token.substring(0, colonIdx);
    final value = token.substring(colonIdx + 1);
    switch (prefix) {
      case 'method':
      case 'm':
        final allowed = value
            .split(',')
            .map((e) => e.trim().toUpperCase())
            .where((e) => e.isNotEmpty)
            .toSet();
        matched = allowed.contains(s.method.toUpperCase());
        break;
      case 'status':
      case 's':
        matched = _matchesStatusExpr(s.statusCode, value);
        break;
      case 'host':
      case 'domain':
      case 'h':
        final host = extractSessionHost(s);
        matched = host.contains(value);
        break;
      case 'client':
      case 'device':
      case 'from':
        final cid = resolveSessionClientId(s).toLowerCase();
        final cname = resolveSessionClientLabel(
          s,
          wifiIpLabels: config.wifiIpLabels,
          localLabel: config.localLabel,
          replayLabel: config.replayLabel,
        ).toLowerCase();
        final rawIp = s.clientIP.toLowerCase();
        final terms = value
            .split(',')
            .map((e) => e.trim())
            .where((e) => e.isNotEmpty);
        matched = terms.any(
          (term) =>
              cid.contains(term) || cname.contains(term) || rawIp.contains(term),
        );
        break;
      case 'body':
      case 'b':
        matched = _matchesTextBody(s.reqBody, value) ||
            (!s.isBase64Response && _matchesTextBody(s.respBody, value));
        break;
      case 'req':
      case 'reqbody':
        matched = _matchesTextBody(s.reqBody, value);
        break;
      case 'resp':
      case 'res':
      case 'respbody':
        matched = !s.isBase64Response && _matchesTextBody(s.respBody, value);
        break;
      case 'header':
      case 'hdr':
        matched = _matchesHeaders(s, value);
        break;
      case 'ms':
      case 'duration':
      case 'time':
      case 'slow':
        matched = _matchesDurationExpr(s.durationMs, value);
        break;
      default:
        matched = _matchesPlainKeyword(
          s,
          token,
          searchBody: config.searchBody,
        );
    }
  } else {
    matched = _matchesPlainKeyword(
      s,
      token,
      searchBody: config.searchBody,
    );
  }

  return negate ? !matched : matched;
}

bool _matchesPlainKeyword(
  ProxySession s,
  String keyword, {
  bool searchBody = false,
}) {
  if (s.url.toLowerCase().contains(keyword) ||
      s.host.toLowerCase().contains(keyword) ||
      (s.matchedRule?.toLowerCase().contains(keyword) ?? false)) {
    return true;
  }
  // Allow plain 3-digit numbers like "404" or "500" to match statusCode too,
  // while keeping text keywords like "get" strictly matched against URL/host/rule
  // so typing "get" does not accidentally match every GET request.
  if (keyword.length == 3 && int.tryParse(keyword) != null) {
    if (s.statusCode.toString() == keyword) {
      return true;
    }
  }
  if (searchBody) {
    if (_matchesTextBody(s.reqBody, keyword) ||
        (!s.isBase64Response && _matchesTextBody(s.respBody, keyword)) ||
        _matchesHeaders(s, keyword)) {
      return true;
    }
  }
  return false;
}

List<ProxySession> filterProxySessions(
  List<ProxySession> sessions,
  ProxySessionFilterConfig config,
) {
  final tokens = config.query
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList();
  final methodFilter = config.methodFilter.trim().toUpperCase();
  final clientFilter = config.clientFilter.trim();
  final hasFocus = config.focusedHosts.isNotEmpty;
  final hasIgnore = config.ignoredHosts.isNotEmpty;

  return sessions.where((s) {
    if (methodFilter.isNotEmpty && s.method.toUpperCase() != methodFilter) {
      return false;
    }
    if (clientFilter.isNotEmpty && resolveSessionClientId(s) != clientFilter) {
      return false;
    }
    if (config.onlyMocked && !s.isMocked) return false;
    if (config.hideTunnels && s.method.toUpperCase() == 'CONNECT') return false;
    if (config.onlyErrors && !isErrorSession(s)) return false;
    if (config.hideStaticAssets && isStaticAssetSession(s)) return false;

    if (hasFocus || hasIgnore) {
      final host = extractSessionHost(s);
      if (hasFocus && !config.focusedHosts.contains(host)) return false;
      if (hasIgnore && config.ignoredHosts.contains(host)) return false;
    }

    if (tokens.isEmpty) return true;
    for (final token in tokens) {
      if (!_matchesSingleToken(s, token, config)) return false;
    }
    return true;
  }).toList();
}

enum TunnelDiagnosticKind { none, caUntrusted, possiblePinning }

class TunnelDiagnosticReport {
  final TunnelDiagnosticKind kind;
  final int tunnelCount;
  final String topHost;
  final int topHostCount;
  final String clientId;

  const TunnelDiagnosticReport({
    this.kind = TunnelDiagnosticKind.none,
    this.tunnelCount = 0,
    this.topHost = '',
    this.topHostCount = 0,
    this.clientId = '',
  });

  bool get shouldWarn => kind != TunnelDiagnosticKind.none;
}

class _TunnelClientStats {
  int totalTunnels = 0;
  int totalDecryptedHttps = 0;
  final Map<String, int> tunnelsByHost = {};
  final Set<String> decryptedHttpsHosts = {};
}

bool _isHigherPriorityDiag(
  TunnelDiagnosticReport candidate,
  TunnelDiagnosticReport? current,
) {
  if (current == null) return true;
  if (candidate.tunnelCount != current.tunnelCount) {
    return candidate.tunnelCount > current.tunnelCount;
  }
  final candIsMobile =
      candidate.clientId.isNotEmpty && candidate.clientId != 'local';
  final currIsMobile =
      current.clientId.isNotEmpty && current.clientId != 'local';
  return candIsMobile && !currIsMobile;
}

/// Matches exact hosts, wildcard suffixes and the global wildcard.
class PassthroughHostMatcher {
  PassthroughHostMatcher(Iterable<String> rules) {
    for (final rule in rules) {
      final pattern = rule.trim().toLowerCase();
      if (pattern == '*') {
        _matchAll = true;
        break;
      }
      if (pattern.startsWith('*.')) {
        if (pattern.length > 2) _wildcardSuffixes.add(pattern.substring(2));
      } else if (pattern.isNotEmpty) {
        _exactHosts.add(pattern);
      }
    }
  }

  final Set<String> _exactHosts = {};
  final Set<String> _wildcardSuffixes = {};
  bool _matchAll = false;

  bool matches(String host) {
    final normalized = host.trim().toLowerCase();
    if (normalized.isEmpty) return false;
    if (_matchAll || _exactHosts.contains(normalized)) return true;
    if (_wildcardSuffixes.isEmpty) return false;
    if (_wildcardSuffixes.contains(normalized)) return true;
    for (var dot = normalized.indexOf('.');
        dot != -1;
        dot = normalized.indexOf('.', dot + 1)) {
      if (_wildcardSuffixes.contains(normalized.substring(dot + 1))) {
        return true;
      }
    }
    return false;
  }
}

/// Inspects captured [sessions] per client/device origin to detect two common
/// mobile HTTPS capture issues without cross-client interference:
/// 1. [TunnelDiagnosticKind.caUntrusted]: a client origin has [minTunnels]+
///    CONNECT tunnels with zero decrypted HTTPS requests (that device likely has
///    not trusted the proxy CA).
/// 2. [TunnelDiagnosticKind.possiblePinning]: other HTTPS hosts from the same
///    client origin decrypt fine, but a specific non-passthrough host shows
///    [minTunnels]+ tunnels and zero decrypted HTTPS traffic (strong SSL Pinning
///    signal).
TunnelDiagnosticReport analyzeTunnelOnlySessions(
  List<ProxySession> sessions, {
  int minTunnels = 3,
  Iterable<String> passthroughHosts = const [],
  bool decryptSelected = false,
  Set<String> dismissedPinningHosts = const {},
  String clientFilter = '',
}) {
  if (sessions.isEmpty) return const TunnelDiagnosticReport();

  final passthrough = PassthroughHostMatcher(passthroughHosts);
  final normalizedClientFilter = clientFilter.trim();
  final byClient = <String, _TunnelClientStats>{};

  for (final s in sessions) {
    final cid = resolveSessionClientId(s);
    if (cid == 'replay' || cid == 'har') continue;
    if (normalizedClientFilter.isNotEmpty && cid != normalizedClientFilter) {
      continue;
    }

    final host = extractSessionHost(s);
    if (host == 'mitm.it' || host == 'adb.tool') continue;

    if (passthrough.matches(host) != decryptSelected) continue;

    final stats = byClient.putIfAbsent(cid, _TunnelClientStats.new);
    final isTunnel = s.method.toUpperCase() == 'CONNECT' ||
        s.scheme.toLowerCase() == 'tunnel';
    if (isTunnel) {
      stats.totalTunnels++;
      if (host.isNotEmpty) {
        stats.tunnelsByHost[host] = (stats.tunnelsByHost[host] ?? 0) + 1;
      }
    } else if (s.scheme.toLowerCase() == 'https') {
      stats.totalDecryptedHttps++;
      if (host.isNotEmpty) {
        stats.decryptedHttpsHosts.add(host);
      }
    }
  }

  TunnelDiagnosticReport? bestCaReport;
  TunnelDiagnosticReport? bestPinReport;

  byClient.forEach((cid, stats) {
    if (stats.totalDecryptedHttps == 0 && stats.totalTunnels >= minTunnels) {
      String bestHost = '';
      int bestCount = 0;
      stats.tunnelsByHost.forEach((host, count) {
        if (stats.decryptedHttpsHosts.contains(host)) return;
        if (count > bestCount) {
          bestHost = host;
          bestCount = count;
        }
      });
      final candidate = TunnelDiagnosticReport(
        kind: TunnelDiagnosticKind.caUntrusted,
        tunnelCount: stats.totalTunnels,
        topHost: bestHost,
        topHostCount: bestCount,
        clientId: cid,
      );
      if (_isHigherPriorityDiag(candidate, bestCaReport)) {
        bestCaReport = candidate;
      }
      return;
    }

    // Per-host SSL Pinning detection when other hosts from the SAME client decrypt normally.
    String bestPinHost = '';
    int bestPinCount = 0;
    stats.tunnelsByHost.forEach((host, count) {
      if (stats.decryptedHttpsHosts.contains(host)) return;
      if (dismissedPinningHosts.contains(host)) return;
      if (count >= minTunnels && count > bestPinCount) {
        bestPinHost = host;
        bestPinCount = count;
      }
    });
    if (bestPinHost.isNotEmpty) {
      final candidate = TunnelDiagnosticReport(
        kind: TunnelDiagnosticKind.possiblePinning,
        tunnelCount: bestPinCount,
        topHost: bestPinHost,
        topHostCount: bestPinCount,
        clientId: cid,
      );
      if (_isHigherPriorityDiag(candidate, bestPinReport)) {
        bestPinReport = candidate;
      }
    }
  });

  return bestCaReport ?? bestPinReport ?? const TunnelDiagnosticReport();
}
