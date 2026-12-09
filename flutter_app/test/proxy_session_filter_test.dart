import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/utils/proxy_session_filter.dart';
import 'package:flutter_test/flutter_test.dart';

ProxySession _makeSession({
  String id = '1',
  String method = 'GET',
  String url = 'https://api.example.com/v1/users',
  String host = 'api.example.com',
  String path = '/v1/users',
  int statusCode = 200,
  String statusText = 'OK',
  bool isMocked = false,
  String? matchedRule,
  Map<String, String> respHeaders = const {},
}) {
  return ProxySession(
    id: id,
    timestamp: 1700000000000,
    method: method,
    url: url,
    host: host,
    path: path,
    scheme: 'https',
    statusCode: statusCode,
    statusText: statusText,
    durationMs: 42,
    reqHeaders: const {},
    reqBody: '',
    reqSize: 0,
    respHeaders: respHeaders,
    respBody: '',
    respSize: 0,
    isMocked: isMocked,
    matchedRule: matchedRule,
    clientIP: '127.0.0.1:50000',
  );
}

void main() {
  group('extractSessionHost', () {
    test('normalizes host with port and uppercase', () {
      final s = _makeSession(host: 'API.Example.COM:443');
      expect(extractSessionHost(s), 'api.example.com');
    });

    test('falls back to URL host when host field is empty', () {
      final s = _makeSession(
        host: '',
        url: 'https://cdn.example.com/assets/logo.png',
      );
      expect(extractSessionHost(s), 'cdn.example.com');
    });
  });

  group('isStaticAssetSession', () {
    test('detects image and script responses by Content-Type', () {
      expect(
        isStaticAssetSession(
          _makeSession(
            url: 'https://api.example.com/avatar',
            respHeaders: const {'Content-Type': 'image/webp'},
          ),
        ),
        isTrue,
      );
      expect(
        isStaticAssetSession(
          _makeSession(
            url: 'https://api.example.com/bundle',
            respHeaders: const {'Content-Type': 'application/javascript'},
          ),
        ),
        isTrue,
      );
    });

    test('detects static assets by path extension when Content-Type missing', () {
      expect(
        isStaticAssetSession(
          _makeSession(url: 'https://cdn.example.com/img/banner.jpg?v=2'),
        ),
        isTrue,
      );
    });

    test('does not classify JSON API or CONNECT tunnels as static assets', () {
      expect(
        isStaticAssetSession(
          _makeSession(
            url: 'https://api.example.com/v1/feed',
            respHeaders: const {'Content-Type': 'application/json; charset=utf-8'},
          ),
        ),
        isFalse,
      );
      expect(
        isStaticAssetSession(
          _makeSession(
            method: 'CONNECT',
            url: 'tunnel://cdn.example.com',
          ),
        ),
        isFalse,
      );
    });
  });

  group('filterProxySessions', () {
    final sessions = [
      _makeSession(
        id: 'ok',
        host: 'api.example.com',
        url: 'https://api.example.com/v1/home',
        statusCode: 200,
        respHeaders: const {'Content-Type': 'application/json'},
      ),
      _makeSession(
        id: 'err',
        host: 'api.example.com',
        url: 'https://api.example.com/v1/order',
        method: 'POST',
        statusCode: 500,
        statusText: 'Internal Server Error',
        isMocked: true,
        matchedRule: 'Order Failure',
      ),
      _makeSession(
        id: 'img',
        host: 'cdn.example.com',
        url: 'https://cdn.example.com/pic.png',
        statusCode: 200,
        respHeaders: const {'Content-Type': 'image/png'},
      ),
      _makeSession(
        id: 'track',
        host: 'metrics.thirdparty.com',
        url: 'https://metrics.thirdparty.com/log',
        statusCode: 204,
      ),
      _makeSession(
        id: 'tunnel',
        method: 'CONNECT',
        host: 'pay.bank.com',
        url: 'tunnel://pay.bank.com',
        statusCode: 200,
      ),
    ];

    test('filters onlyErrors', () {
      final res = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(onlyErrors: true),
      );
      expect(res.map((e) => e.id).toList(), ['err']);
    });

    test('hides static assets and tunnels', () {
      final res = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(
          hideStaticAssets: true,
          hideTunnels: true,
        ),
      );
      expect(res.map((e) => e.id).toList(), ['ok', 'err', 'track']);
    });

    test('supports focusedHosts and ignoredHosts', () {
      final focused = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(focusedHosts: {'api.example.com'}),
      );
      expect(focused.map((e) => e.id).toList(), ['ok', 'err']);

      final ignored = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(
          ignoredHosts: {'metrics.thirdparty.com', 'cdn.example.com'},
        ),
      );
      expect(ignored.map((e) => e.id).toList(), ['ok', 'err', 'tunnel']);
    });

    test('matches query against matchedRule name', () {
      final res = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(query: 'order failure'),
      );
      expect(res.map((e) => e.id).toList(), ['err']);
    });

    test('plain keyword "get" matches URL/host only, not HTTP method', () {
      final extra = [
        _makeSession(
          id: 'get_home',
          method: 'GET',
          url: 'https://api.example.com/v1/home',
        ),
        _makeSession(
          id: 'post_get_user',
          method: 'POST',
          url: 'https://api.example.com/v1/getUser',
        ),
      ];
      final byKeyword = filterProxySessions(
        extra,
        const ProxySessionFilterConfig(query: 'get'),
      );
      expect(byKeyword.map((e) => e.id).toList(), ['post_get_user']);

      final byMethodDropdown = filterProxySessions(
        extra,
        const ProxySessionFilterConfig(methodFilter: 'GET'),
      );
      expect(byMethodDropdown.map((e) => e.id).toList(), ['get_home']);
    });

    test('supports structured tokens: method:, status:, host:, and -exclude',
        () {
      final byMethod = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(query: 'method:post'),
      );
      expect(byMethod.map((e) => e.id).toList(), ['err']);

      final byStatusClass = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(query: 'status:5xx'),
      );
      expect(byStatusClass.map((e) => e.id).toList(), ['err']);

      final byHostAndExclude = filterProxySessions(
        sessions,
        const ProxySessionFilterConfig(query: 'host:api.example.com -order'),
      );
      expect(byHostAndExclude.map((e) => e.id).toList(), ['ok']);
    });
  });
}
