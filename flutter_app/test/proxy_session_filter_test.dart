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

    test('groups and filters by client source (USB, Wi-Fi IP, Local, Replay)',
        () {
      const multiDeviceSessions = [
        ProxySession(
          id: 'u1',
          timestamp: 1,
          method: 'GET',
          url: 'https://api.example.com/a',
          host: 'api.example.com',
          path: '/a',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 10,
          reqHeaders: {},
          reqBody: '',
          reqSize: 0,
          respHeaders: {},
          respBody: '',
          respSize: 0,
          isMocked: false,
          clientIP: '127.0.0.1:50001',
          clientId: 'usb:SER_1',
          clientName: 'Pixel 8',
        ),
        ProxySession(
          id: 'w1',
          timestamp: 2,
          method: 'GET',
          url: 'https://api.example.com/b',
          host: 'api.example.com',
          path: '/b',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 12,
          reqHeaders: {},
          reqBody: '',
          reqSize: 0,
          respHeaders: {},
          respBody: '',
          respSize: 0,
          isMocked: false,
          clientIP: '192.168.1.55:51001',
        ),
        ProxySession(
          id: 'w2',
          timestamp: 3,
          method: 'POST',
          url: 'https://api.example.com/c',
          host: 'api.example.com',
          path: '/c',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 15,
          reqHeaders: {},
          reqBody: '',
          reqSize: 0,
          respHeaders: {},
          respBody: '',
          respSize: 0,
          isMocked: false,
          clientIP: '192.168.1.55:59999',
        ),
        ProxySession(
          id: 'l1',
          timestamp: 4,
          method: 'GET',
          url: 'https://www.example.com/',
          host: 'www.example.com',
          path: '/',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 20,
          reqHeaders: {},
          reqBody: '',
          reqSize: 0,
          respHeaders: {},
          respBody: '',
          respSize: 0,
          isMocked: false,
          clientIP: '127.0.0.1:61234',
        ),
      ];

      final options = collectClientSourceOptions(
        multiDeviceSessions,
        wifiIpLabels: const {'192.168.1.55': 'Xiaomi 14'},
        localLabel: 'Local PC',
      );
      expect(options.length, 3);
      // Same Wi-Fi IP with two different ephemeral ports should merge into 1 option with count 2
      expect(options.first.id, 'ip:192.168.1.55');
      expect(options.first.count, 2);
      expect(options.first.label, 'Xiaomi 14 (192.168.1.55)');

      final onlyPixel = filterProxySessions(
        multiDeviceSessions,
        const ProxySessionFilterConfig(clientFilter: 'usb:SER_1'),
      );
      expect(onlyPixel.map((e) => e.id).toList(), ['u1']);

      final byDeviceQuery = filterProxySessions(
        multiDeviceSessions,
        const ProxySessionFilterConfig(
          query: 'device:xiaomi',
          wifiIpLabels: {'192.168.1.55': 'Xiaomi 14'},
        ),
      );
      expect(byDeviceQuery.map((e) => e.id).toList(), ['w1', 'w2']);

      final byLocalizedLabel = filterProxySessions(
        multiDeviceSessions,
        const ProxySessionFilterConfig(
          query: 'device:本机',
          localLabel: '本机',
        ),
      );
      expect(byLocalizedLabel.map((e) => e.id).toList(), ['l1']);

      final byMultiDeviceOr = filterProxySessions(
        multiDeviceSessions,
        const ProxySessionFilterConfig(
          query: 'device:pixel,local',
        ),
      );
      expect(byMultiDeviceOr.map((e) => e.id).toList(), ['u1', 'l1']);

      expect(
        formatClientFilterFallbackLabel('usb:SER_1'),
        'SER_1',
      );
      expect(
        formatClientFilterFallbackLabel(
          'ip:192.168.1.55',
          wifiIpLabels: const {'192.168.1.55': 'Xiaomi 14'},
        ),
        'Xiaomi 14 (192.168.1.55)',
      );
      expect(
        formatClientFilterFallbackLabel('local', localLabel: '本机'),
        '本机',
      );
    });

    test('supports body/req/resp/header search, searchBody toggle, and duration filtering', () {
      const richSessions = [
        ProxySession(
          id: 'fast_order',
          timestamp: 1,
          method: 'POST',
          url: 'https://api.shop.com/v1/checkout',
          host: 'api.shop.com',
          path: '/v1/checkout',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 180,
          reqHeaders: {'Authorization': 'Bearer tok_abc', 'X-Trace': 'tr-001'},
          reqBody: '{"orderId":"ORD_9981"}',
          reqSize: 22,
          respHeaders: {'Content-Type': 'application/json'},
          respBody: '{"code":5001,"msg":"库存不足"}',
          respSize: 32,
          isMocked: false,
          clientIP: '127.0.0.1',
        ),
        ProxySession(
          id: 'slow_img',
          timestamp: 2,
          method: 'GET',
          url: 'https://cdn.shop.com/banner.png',
          host: 'cdn.shop.com',
          path: '/banner.png',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 1450,
          reqHeaders: {},
          reqBody: '',
          reqSize: 0,
          respHeaders: {'Content-Type': 'image/png'},
          respBody: 'ORD_9981_BASE64_SHOULD_NOT_MATCH',
          respBodyEncoding: 'base64',
          respSize: 102400,
          isMocked: false,
          clientIP: '127.0.0.1',
        ),
        ProxySession(
          id: 'very_slow_api',
          timestamp: 3,
          method: 'GET',
          url: 'https://api.shop.com/v1/report',
          host: 'api.shop.com',
          path: '/v1/report',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 3600,
          reqHeaders: {'X-Env': 'staging'},
          reqBody: '',
          reqSize: 0,
          respHeaders: {'X-Cache': 'MISS'},
          respBody: '{"rows":120}',
          respSize: 12,
          isMocked: false,
          clientIP: '127.0.0.1',
        ),
      ];

      // Latency tier classification
      expect(sessionLatencyTier(180), SessionLatencyTier.normal);
      expect(sessionLatencyTier(1450), SessionLatencyTier.slow);
      expect(sessionLatencyTier(3600), SessionLatencyTier.verySlow);

      // Plain keyword with searchBody=false does NOT match body text
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'ord_9981'),
        ),
        isEmpty,
      );

      // Plain keyword with searchBody=true matches req/resp body & skips base64 image
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'ord_9981', searchBody: true),
        ).map((e) => e.id).toList(),
        ['fast_order'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: '库存不足', searchBody: true),
        ).map((e) => e.id).toList(),
        ['fast_order'],
      );

      // Structured body / req / resp / header tokens work even with searchBody=false
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'req:ord_9981'),
        ).map((e) => e.id).toList(),
        ['fast_order'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'resp:rows'),
        ).map((e) => e.id).toList(),
        ['very_slow_api'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'body:ord_9981'),
        ).map((e) => e.id).toList(),
        ['fast_order'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'header:x-cache=miss'),
        ).map((e) => e.id).toList(),
        ['very_slow_api'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'header:tok_abc'),
        ).map((e) => e.id).toList(),
        ['fast_order'],
      );

      // Duration expressions (ms:>1000, ms:1000..2000, ms:<500, slow:3s)
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'ms:>1000'),
        ).map((e) => e.id).toList(),
        ['slow_img', 'very_slow_api'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'ms:1000..2000'),
        ).map((e) => e.id).toList(),
        ['slow_img'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'ms:<500'),
        ).map((e) => e.id).toList(),
        ['fast_order'],
      );
      expect(
        filterProxySessions(
          richSessions,
          const ProxySessionFilterConfig(query: 'slow:3s'),
        ).map((e) => e.id).toList(),
        ['very_slow_api'],
      );

      // Overflow / non-finite duration expressions must never throw
      for (final expr in const [
        'ms:1e309s',
        'ms:1e308s',
        'ms:-1e308s',
        'ms:nans',
        'ms:infinitys',
        'ms:-infinitys',
        'ms:1e20s',
        'ms:>=1e308s',
        'ms:0s..1e308s',
      ]) {
        expect(
          () => filterProxySessions(
            richSessions,
            ProxySessionFilterConfig(query: expr),
          ),
          returnsNormally,
          reason: 'expression "$expr" must not throw',
        );
        expect(
          filterProxySessions(
            richSessions,
            ProxySessionFilterConfig(query: expr),
          ),
          isEmpty,
          reason: 'invalid/non-finite expression "$expr" should match nothing',
        );
      }
    });
  });
}
