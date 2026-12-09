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
  final bool onlyMocked;
  final bool hideTunnels;
  final bool onlyErrors;
  final bool hideStaticAssets;
  final Set<String> focusedHosts;
  final Set<String> ignoredHosts;

  const ProxySessionFilterConfig({
    this.query = '',
    this.onlyMocked = false,
    this.hideTunnels = false,
    this.onlyErrors = false,
    this.hideStaticAssets = false,
    this.focusedHosts = const {},
    this.ignoredHosts = const {},
  });
}

List<ProxySession> filterProxySessions(
  List<ProxySession> sessions,
  ProxySessionFilterConfig config,
) {
  final q = config.query.trim().toLowerCase();
  final hasFocus = config.focusedHosts.isNotEmpty;
  final hasIgnore = config.ignoredHosts.isNotEmpty;

  return sessions.where((s) {
    if (config.onlyMocked && !s.isMocked) return false;
    if (config.hideTunnels && s.method.toUpperCase() == 'CONNECT') return false;
    if (config.onlyErrors && !isErrorSession(s)) return false;
    if (config.hideStaticAssets && isStaticAssetSession(s)) return false;

    if (hasFocus || hasIgnore) {
      final host = extractSessionHost(s);
      if (hasFocus && !config.focusedHosts.contains(host)) return false;
      if (hasIgnore && config.ignoredHosts.contains(host)) return false;
    }

    if (q.isEmpty) return true;
    return s.url.toLowerCase().contains(q) ||
        s.host.toLowerCase().contains(q) ||
        s.method.toLowerCase().contains(q) ||
        s.statusCode.toString().contains(q) ||
        (s.matchedRule?.toLowerCase().contains(q) ?? false);
  }).toList();
}
