import 'dart:convert';
import 'dart:typed_data';

import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/device.dart';
import 'package:adb_tool/models/mock_rule.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/screens/network_proxy_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:adb_tool/widgets/json_body_viewer.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeSessionApiClient extends ApiClient {
  final List<ProxySession> sessions;

  _FakeSessionApiClient(this.sessions) : super('http://127.0.0.1:9876');

  @override
  Future<bool> isReady() async => true;

  @override
  Future<List<Device>> getDevices() async => const [];

  @override
  Future<ProxyServerStatus> getProxyStatus() async => const ProxyServerStatus(
        running: false,
        port: 8899,
        lanIps: ['192.168.1.10'],
        sessionCount: 1,
        ruleCount: 0,
      );

  @override
  Future<List<MockRule>> getMockRules() async => const [];

  @override
  Future<List<ProxySession>> getProxySessions({
    String? filter,
    int limit = 200,
  }) async =>
      sessions;

  @override
  Future<ProxyCaInfo> getProxyCaInfo() async => const ProxyCaInfo(
        id: 'default',
        name: 'Default CA',
        commonName: 'ADB Tool Proxy CA',
        organization: 'ADB Tool',
        notBefore: '2025-01-01',
        notAfter: '2035-01-01',
        sha256Fingerprint: 'AA:BB',
        isCustom: false,
        isDefault: true,
        active: true,
        createdAt: 0,
      );
}

void main() {
  late String prevLang;

  setUp(() {
    prevLang = currentLang;
    setLang('en');
  });

  tearDown(() {
    setLang(prevLang);
  });

  group('JSON tree parsing & flattening', () {
    test('builds nested JSONPaths and collapses/expands subtrees accurately',
        () {
      final decoded = jsonDecode('''
        {
          "user": {
            "id": 42,
            "name": "Alice"
          },
          "items": [
            {"title": "Book"},
            {"title": "Pen"}
          ],
          "meta-info": true
        }
      ''');

      final parsed = parseJsonTree(decoded);
      expect(parsed.allCollapsiblePaths, containsAll([r'$', r'$.user', r'$.items', r'$.items[0]', r'$.items[1]']));

      final expanded = flattenJsonTree(parsed.root, collapsedPaths: const {});
      expect(
        expanded.rows.any((r) => r.node.path == r'$.user.name'),
        isTrue,
      );
      expect(
        expanded.rows.any((r) => r.node.path == r"$['meta-info']"),
        isTrue,
      );

      final collapsedUser = flattenJsonTree(
        parsed.root,
        collapsedPaths: const {r'$.user'},
      );
      expect(
        collapsedUser.rows.any((r) => r.node.path == r'$.user.name'),
        isFalse,
      );
      expect(
        collapsedUser.rows.any(
          (r) => r.node.path == r'$.user' && r.isCollapsed,
        ),
        isTrue,
      );
    });

    test('search auto-expands collapsed ancestors and supports onlyMatches filter',
        () {
      final decoded = jsonDecode('''
        {
          "profile": {
            "email": "alice@example.com"
          },
          "settings": {
            "theme": "dark"
          }
        }
      ''');
      final parsed = parseJsonTree(decoded);

      // Even though $.profile is collapsed, searching for "alice" reveals it
      final result = flattenJsonTree(
        parsed.root,
        collapsedPaths: const {r'$.profile', r'$.settings'},
        searchQuery: 'ALICE',
      );
      expect(result.matchCount, 1);
      expect(
        result.rows.any((r) => r.node.path == r'$.profile.email' && r.isMatch),
        isTrue,
      );
      // Unrelated $.settings remains collapsed
      expect(
        result.rows.any((r) => r.node.path == r'$.settings.theme'),
        isFalse,
      );

      // With onlyMatches=true, $.settings is omitted completely
      final filtered = flattenJsonTree(
        parsed.root,
        collapsedPaths: const {r'$.profile'},
        searchQuery: 'alice',
        onlyMatches: true,
      );
      expect(
        filtered.rows.any((r) => r.node.path == r'$.settings'),
        isFalse,
      );
      expect(
        filtered.rows.any((r) => r.node.path == r'$.profile.email'),
        isTrue,
      );
    });

    test('large payloads (>150 nodes) default-collapse depth >= 2 containers',
        () {
      final bigList = List.generate(
        60,
        (i) => {'id': i, 'label': 'item_$i', 'nested': {'k': i}},
      );
      final parsed = parseJsonTree({'data': bigList});
      expect(parsed.totalNodes, greaterThan(150));
      expect(parsed.defaultCollapsedPaths, contains(r'$.data[0]'));
      expect(parsed.defaultCollapsedPaths, isNot(contains(r'$')));
      expect(parsed.defaultCollapsedPaths, isNot(contains(r'$.data')));
    });

    test('tryParseFormBody parses URL-encoded payloads and ignores JSON', () {
      final entries = tryParseFormBody(
        'grant_type=refresh_token&scope=read+write&redirect=https%3A%2F%2Fapp.test',
        contentType: 'application/x-www-form-urlencoded; charset=utf-8',
      );
      expect(entries, isNotNull);
      expect(entries!.length, 3);
      expect(entries[1].key, 'scope');
      expect(entries[1].value, 'read write');
      expect(entries[2].value, 'https://app.test');

      expect(tryParseFormBody('{"a": 1}'), isNull);
      expect(tryParseFormBody('eyJhbGciOiJIUzI1NiJ9=='), isNull);
      expect(tryParseFormBody('Error: status=500'), isNull);
    });
  });

  group('JsonBodyViewer widget', () {
    testWidgets('folds/unfolds JSON nodes, searches collapsed nodes, and switches modes',
        (tester) async {
      setLang('en');
      const body = '{"user":{"name":"Alice","age":30},"tags":["vip","beta"]}';

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: EdgeInsets.all(12),
              child: JsonBodyViewer(
                rawBody: body,
                contentType: 'application/json',
                title: 'Body',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Starts in Tree mode with nested values visible
      expect(find.textContaining('Alice', findRichText: true), findsOneWidget);
      expect(find.textContaining('vip', findRichText: true), findsOneWidget);

      // Collapse $.user node
      await tester.tap(find.byKey(const ValueKey(r'json_toggle_$.user')));
      await tester.pumpAndSettle();

      // Nested "age" row is hidden while collapsed preview still shows summary
      expect(find.textContaining('"age"', findRichText: true), findsNothing);

      // Searching for "30" auto-expands $.user and shows match count
      await tester.enterText(
        find.byKey(const ValueKey('json_body_search')),
        '30',
      );
      await tester.pumpAndSettle();

      expect(find.text('1 matches'), findsOneWidget);
      expect(find.textContaining('"age"', findRichText: true), findsOneWidget);

      // Manually collapsing $.user while search is active still collapses it
      await tester.tap(find.byKey(const ValueKey(r'json_toggle_$.user')));
      await tester.pumpAndSettle();
      expect(find.textContaining('"age"', findRichText: true), findsNothing);

      // Tapping again expands it during search
      await tester.tap(find.byKey(const ValueKey(r'json_toggle_$.user')));
      await tester.pumpAndSettle();
      expect(find.textContaining('"age"', findRichText: true), findsOneWidget);

      // Clear search -> returns to collapsed state, then Expand All restores
      await tester.enterText(
        find.byKey(const ValueKey('json_body_search')),
        '',
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('"age"', findRichText: true), findsNothing);

      await tester.tap(find.byKey(const ValueKey('json_expand_all')));
      await tester.pumpAndSettle();
      expect(find.textContaining('"age"', findRichText: true), findsOneWidget);

      // Collapse All hides child nodes while keeping top-level keys visible
      await tester.tap(find.byKey(const ValueKey('json_collapse_all')));
      await tester.pumpAndSettle();
      expect(find.textContaining('"age"', findRichText: true), findsNothing);
      expect(find.textContaining('"user"', findRichText: true), findsOneWidget);

      // Switch to Pretty and Raw modes
      await tester.tap(find.byKey(const ValueKey('body_mode_pretty')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('json_expand_all')), findsNothing);

      await tester.tap(find.byKey(const ValueKey('body_mode_raw')));
      await tester.pumpAndSettle();
      expect(find.text(body), findsOneWidget);
    });

    testWidgets('renders form-urlencoded body as key-value table with raw fallback',
        (tester) async {
      setLang('en');
      const formBody = 'username=alice&token=xyz%20123';

      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Padding(
              padding: EdgeInsets.all(12),
              child: JsonBodyViewer(
                rawBody: formBody,
                contentType: 'application/x-www-form-urlencoded',
                title: 'Body',
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('username'), findsOneWidget);
      expect(find.text('xyz 123'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('body_mode_raw')));
      await tester.pumpAndSettle();
      expect(find.text(formBody), findsOneWidget);
    });

    testWidgets(
        'switching sessionKey resets search state while keeping preferred JSON mode',
        (tester) async {
      setLang('en');
      String sessionKey = 's1';
      String body = '{"a":1,"secret":"hello"}';
      late StateSetter outerSetState;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: StatefulBuilder(
              builder: (ctx, setOuter) {
                outerSetState = setOuter;
                return Padding(
                  padding: const EdgeInsets.all(12),
                  child: JsonBodyViewer(
                    sessionKey: sessionKey,
                    rawBody: body,
                    contentType: 'application/json',
                    title: 'Body',
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Switch to Pretty mode and enter a search query
      await tester.tap(find.byKey(const ValueKey('body_mode_pretty')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('json_body_search')),
        'hello',
      );
      await tester.pumpAndSettle();
      expect(find.text('1 matches'), findsOneWidget);

      // Switch to a different captured session
      outerSetState(() {
        sessionKey = 's2';
        body = '{"other":"world"}';
      });
      await tester.pumpAndSettle();

      // Search is cleared (no stale 'No match'), and Pretty mode is preserved
      expect(find.text('No match'), findsNothing);
      expect(find.byKey(const ValueKey('json_expand_all')), findsNothing);
      expect(find.textContaining('"other"', findRichText: true), findsOneWidget);
    });
  });

  group('NetworkProxyScreen inspector integration', () {
    testWidgets('selecting a session shows status header and collapsible JSON tree',
        (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final provider = DeviceProvider(db: db);
      final locale = LocaleProvider();
      setLang('en');
      addTearDown(() async {
        provider.dispose();
        locale.dispose();
        await db.close();
      });

      final session = ProxySession(
        id: 'sess_1',
        timestamp: DateTime(2026, 12, 8, 20, 0).millisecondsSinceEpoch,
        method: 'POST',
        url: 'https://api.example.com/v1/orders?page=1',
        host: 'api.example.com',
        path: '/v1/orders',
        scheme: 'https',
        statusCode: 200,
        statusText: 'OK',
        durationMs: 86,
        reqHeaders: const {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer secret',
        },
        reqBody: '{"sku":"A100","qty":2}',
        reqSize: 22,
        respHeaders: const {'Content-Type': 'application/json'},
        respBody: '{"code":0,"data":{"orderId":"ORD-99","paid":true}}',
        respSize: 50,
        isMocked: false,
        clientIP: '127.0.0.1',
      );
      final api = _FakeSessionApiClient([session]);

      await tester.binding.setSurfaceSize(const Size(1280, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider<DeviceProvider>.value(value: provider),
            ChangeNotifierProvider<LocaleProvider>.value(value: locale),
            Provider<DeviceScreenActiveScope>.value(
              value: const DeviceScreenActiveScope(true),
            ),
          ],
          child: const MaterialApp(
            home: Scaffold(body: NetworkProxyScreen()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Empty state before selecting a request
      expect(
        find.text('Select a request on the left to inspect details'),
        findsOneWidget,
      );

      // Select the session
      await tester.tap(find.text('/v1/orders'));
      await tester.pumpAndSettle();

      // Upgraded header shows status pill & timing
      expect(find.text('200 OK'), findsOneWidget);
      expect(find.text('86 ms'), findsOneWidget);

      // Response JSON tree is rendered and collapsible
      expect(find.textContaining('ORD-99', findRichText: true), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey(r'json_toggle_$.data')));
      await tester.pumpAndSettle();
      expect(find.textContaining('"paid"', findRichText: true), findsNothing);

      // Switch to Request tab -> shows JSON tree for request body
      await tester.tap(find.text('Request'));
      await tester.pumpAndSettle();
      expect(find.textContaining('A100', findRichText: true), findsOneWidget);
    });

    testWidgets(
        'renders cleanly without overflow at narrow window widths (420px & 680px)',
        (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final provider = DeviceProvider(db: db);
      final locale = LocaleProvider();
      setLang('en');
      addTearDown(() async {
        provider.dispose();
        locale.dispose();
        await db.close();
      });

      final session = ProxySession(
        id: 'sess_narrow',
        timestamp: DateTime(2026, 12, 8, 22, 0).millisecondsSinceEpoch,
        method: 'POST',
        url: 'https://api.example.com/v1/very/long/endpoint/path?foo=bar&token=abc',
        host: 'api.example.com',
        path: '/v1/very/long/endpoint/path',
        scheme: 'https',
        statusCode: 200,
        statusText: 'OK',
        durationMs: 123,
        reqHeaders: const {
          'Content-Type': 'application/json',
          'Authorization': 'Bearer very-long-token-value',
        },
        reqBody: '{"sku":"A100","nested":{"deep":{"flag":true}}}',
        reqSize: 48,
        respHeaders: const {'Content-Type': 'application/json'},
        respBody: '{"code":0,"data":{"orderId":"ORD-99","paid":true}}',
        respSize: 50,
        isMocked: true,
        matchedRule: 'Patch: /v1/very/long/endpoint/path',
        clientIP: '127.0.0.1:54321',
      );
      final api = _FakeSessionApiClient([session]);

      for (final size in const [Size(420, 620), Size(680, 560)]) {
        await tester.binding.setSurfaceSize(size);
        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider<ApiClient>.value(value: api),
              ChangeNotifierProvider<DeviceProvider>.value(value: provider),
              ChangeNotifierProvider<LocaleProvider>.value(value: locale),
              Provider<DeviceScreenActiveScope>.value(
                value: const DeviceScreenActiveScope(true),
              ),
            ],
            child: const MaterialApp(
              home: Scaffold(body: NetworkProxyScreen()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        // Select session and exercise Response, Request, and Overview tabs
        await tester.tap(find.text('/v1/very/long/endpoint/path'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(find.text('Request'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Request'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);

        await tester.ensureVisible(find.text('Overview'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Overview'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }

      await tester.binding.setSurfaceSize(null);
    });

    testWidgets('renders base64 PNG image preview and switches to Base64 view',
        (tester) async {
      // Minimal 1x1 transparent PNG encoded as base64
      const pngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==';

      Uint8List? savedBytes;
      String? savedExt;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SizedBox(
              width: 600,
              height: 400,
              child: JsonBodyViewer(
                sessionKey: 'qr_png',
                rawBody: pngBase64,
                bodyEncoding: 'base64',
                contentType: 'image/png',
                onSaveImage: (bytes, ext) {
                  savedBytes = bytes;
                  savedExt = ext;
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('json_body_image_preview')), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
      expect(find.textContaining('PNG'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('json_body_save_image')));
      await tester.pumpAndSettle();
      expect(savedBytes, isNotNull);
      expect(savedExt, 'png');

      // Switch to Base64 raw view
      await tester.tap(find.byKey(const ValueKey('body_mode_raw')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('json_body_image_preview')), findsNothing);
      expect(find.textContaining('iVBORw0KGgo'), findsOneWidget);
    });
  });
}
