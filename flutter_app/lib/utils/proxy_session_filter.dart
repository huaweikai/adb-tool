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

class ProxySessionFilterConfig {
  final String query;
  final String methodFilter;
  final bool onlyMocked;
  final bool hideTunnels;
  final bool onlyErrors;
  final bool hideStaticAssets;
  final Set<String> focusedHosts;
  final Set<String> ignoredHosts;

  const ProxySessionFilterConfig({
    this.query = '',
    this.methodFilter = '',
    this.onlyMocked = false,
    this.hideTunnels = false,
    this.onlyErrors = false,
    this.hideStaticAssets = false,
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

bool _matchesSingleToken(ProxySession s, String rawToken) {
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
      default:
        matched = _matchesPlainKeyword(s, token);
    }
  } else {
    matched = _matchesPlainKeyword(s, token);
  }

  return negate ? !matched : matched;
}

bool _matchesPlainKeyword(ProxySession s, String keyword) {
  if (s.url.toLowerCase().contains(keyword) ||
      s.host.toLowerCase().contains(keyword) ||
      (s.matchedRule?.toLowerCase().contains(keyword) ?? false)) {
    return true;
  }
  // Allow plain 3-digit numbers like "404" or "500" to match statusCode too,
  // while keeping text keywords like "get" strictly matched against URL/host/rule
  // so typing "get" does not accidentally match every GET request.
  if (keyword.length == 3 && int.tryParse(keyword) != null) {
    return s.statusCode.toString() == keyword;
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
  final hasFocus = config.focusedHosts.isNotEmpty;
  final hasIgnore = config.ignoredHosts.isNotEmpty;

  return sessions.where((s) {
    if (methodFilter.isNotEmpty && s.method.toUpperCase() != methodFilter) {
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
      if (!_matchesSingleToken(s, token)) return false;
    }
    return true;
  }).toList();
}
