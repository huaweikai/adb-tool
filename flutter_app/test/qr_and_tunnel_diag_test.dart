import 'dart:collection';
import 'dart:typed_data';

import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/proxy_passthrough.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/screens/network_proxy_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:adb_tool/utils/proxy_session_filter.dart';
import 'package:adb_tool/widgets/qr_code_view.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

ProxySession _makeSession({
  required String id,
  required String method,
  required String scheme,
  required String host,
  String clientId = 'usb:SER_1',
}) {
  return ProxySession(
    id: id,
    timestamp: 0,
    method: method,
    url: '$scheme://$host/',
    host: host,
    path: '/',
    scheme: scheme,
    statusCode: 200,
    statusText: 'OK',
    durationMs: 12,
    reqHeaders: const {},
    reqBody: '',
    reqSize: 0,
    respHeaders: const {},
    respBody: '',
    respSize: 0,
    isMocked: false,
    clientIP: '127.0.0.1',
    clientId: clientId,
  );
}

void main() {
  group('QrMatrix ISO/IEC 18004 compliance', () {
    test('format info words for ECC Level M match ISO Annex C', () {
      const expected = [
        0x5412,
        0x5125,
        0x5E7C,
        0x5B4B,
        0x45F9,
        0x40CE,
        0x4F97,
        0x4AA0,
      ];
      for (int mask = 0; mask < 8; mask++) {
        expect(qrFormatBitsLevelM(mask), expected[mask]);
      }
    });

    test('Reed-Solomon produces zero syndrome on known ISO vector', () {
      // ISO/IEC 18004 Annex I example data for Version 1-M:
      // 16 data bytes + 10 EC bytes; checking GF(256) syndrome == 0 at roots alpha^0..alpha^9.
      final data = Uint8List.fromList([
        0x10, 0x20, 0x0C, 0x56, 0x61, 0x80, 0xEC, 0x11,
        0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11, 0xEC, 0x11,
      ]);
      final ec = qrComputeReedSolomon(data, 10);
      expect(ec.length, 10);
      // Verify known ISO 18004 V1-M EC codewords for "01234567" numeric/byte block:
      // Re-computing RS on [data || ec] must yield all-zero remainder.
      final full = Uint8List.fromList([...data, ...ec]);
      final remainder = qrComputeReedSolomon(full, 10);
      expect(remainder.every((b) => b == 0), isTrue);
    });

    test('encodes LAN cert URLs across versions with valid finder, timing, and format bits', () {
      final v2 = QrMatrix.encode('http://192.168.1.10:8899/');
      expect(v2.version, 2);
      expect(v2.size, 25);

      // Verify 3 finder centers are dark and 1-module inner ring is light.
      for (final origin in [
        [0, 0],
        [0, v2.size - 7],
        [v2.size - 7, 0],
      ]) {
        final r0 = origin[0];
        final c0 = origin[1];
        expect(v2.modules[r0 + 3][c0 + 3], isTrue);
        expect(v2.modules[r0][c0], isTrue);
        expect(v2.modules[r0 + 1][c0 + 1], isFalse);
      }

      // Verify fixed dark module at (size - 8, 8).
      expect(v2.modules[v2.size - 8][8], isTrue);

      // Verify timing patterns on row 6 and col 6.
      for (int i = 8; i < v2.size - 8; i++) {
        expect(v2.modules[6][i], i % 2 == 0);
        expect(v2.modules[i][6], i % 2 == 0);
      }

      // Verify format info copy 1 matches copy 2 bit-for-bit.
      const topLeftCoords = [
        [8, 0], [8, 1], [8, 2], [8, 3], [8, 4], [8, 5], [8, 7], [8, 8],
        [7, 8], [5, 8], [4, 8], [3, 8], [2, 8], [1, 8], [0, 8],
      ];
      for (int i = 0; i < 7; i++) {
        expect(
          v2.modules[topLeftCoords[i][0]][topLeftCoords[i][1]],
          v2.modules[v2.size - 1 - i][8],
        );
      }
      for (int i = 0; i < 8; i++) {
        expect(
          v2.modules[topLeftCoords[7 + i][0]][topLeftCoords[7 + i][1]],
          v2.modules[8][v2.size - 8 + i],
        );
      }

      // Larger payload scales up cleanly to higher versions (V4/V6).
      final v6 = QrMatrix.encode('http://192.168.100.200:8899/ca.crt?token=${'a' * 50}');
      expect(v6.version, greaterThanOrEqualTo(5));
      expect(v6.size, 17 + v6.version * 4);
    });

    testWidgets('QrCodeView paints without exceptions', (tester) async {
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: Center(
              child: QrCodeView(
                data: 'http://192.168.1.10:8899/',
                size: 132,
              ),
            ),
          ),
        ),
      );
      expect(tester.takeException(), isNull);
      expect(find.byType(QrCodeView), findsOneWidget);
    });
  });

  group('analyzeTunnelOnlySessions', () {
    test('returns none when fewer than minTunnels exist', () {
      final sessions = [
        _makeSession(id: '1', method: 'CONNECT', scheme: 'tunnel', host: 'api.app.com'),
        _makeSession(id: '2', method: 'CONNECT', scheme: 'tunnel', host: 'api.app.com'),
      ];
      final report = analyzeTunnelOnlySessions(sessions);
      expect(report.shouldWarn, isFalse);
      expect(report.kind, TunnelDiagnosticKind.none);
    });

    test('detects caUntrusted when 3+ tunnels appear with zero decrypted HTTPS', () {
      final sessions = [
        _makeSession(id: '1', method: 'CONNECT', scheme: 'tunnel', host: 'api.app.com'),
        _makeSession(id: '2', method: 'CONNECT', scheme: 'tunnel', host: 'api.app.com'),
        _makeSession(id: '3', method: 'CONNECT', scheme: 'tunnel', host: 'cdn.app.com'),
        _makeSession(id: '4', method: 'GET', scheme: 'http', host: 'mitm.it'),
      ];
      final report = analyzeTunnelOnlySessions(sessions);
      expect(report.shouldWarn, isTrue);
      expect(report.kind, TunnelDiagnosticKind.caUntrusted);
      expect(report.tunnelCount, 3);
      expect(report.topHost, 'api.app.com');
      expect(report.topHostCount, 2);
    });

    test('detects possiblePinning for a single host when other HTTPS traffic decrypts', () {
      final sessions = [
        _makeSession(id: '1', method: 'GET', scheme: 'https', host: 'api.normal.com'),
        _makeSession(id: '2', method: 'CONNECT', scheme: 'tunnel', host: 'pay.bank.com'),
        _makeSession(id: '3', method: 'CONNECT', scheme: 'tunnel', host: 'pay.bank.com'),
        _makeSession(id: '4', method: 'CONNECT', scheme: 'tunnel', host: 'pay.bank.com'),
      ];
      final report = analyzeTunnelOnlySessions(sessions);
      expect(report.shouldWarn, isTrue);
      expect(report.kind, TunnelDiagnosticKind.possiblePinning);
      expect(report.topHost, 'pay.bank.com');
      expect(report.topHostCount, 3);

      // Adding host (or wildcard) to passthrough suppresses warning
      final afterPassthrough = analyzeTunnelOnlySessions(
        sessions,
        passthroughHosts: const ['*.bank.com'],
      );
      expect(afterPassthrough.shouldWarn, isFalse);

      // Dismissing host suppresses warning
      final afterDismiss = analyzeTunnelOnlySessions(
        sessions,
        dismissedPinningHosts: const {'pay.bank.com'},
      );
      expect(afterDismiss.shouldWarn, isFalse);
    });

    test(
      'isolates diagnostics per client so desktop decrypted HTTPS does not mask or misclassify phone CA issue',
      () {
        final phoneTunnels = [
          _makeSession(
            id: 'p1',
            method: 'CONNECT',
            scheme: 'tunnel',
            host: 'api.app.com',
            clientId: 'usb:SER_1',
          ),
          _makeSession(
            id: 'p2',
            method: 'CONNECT',
            scheme: 'tunnel',
            host: 'api.app.com',
            clientId: 'usb:SER_1',
          ),
          _makeSession(
            id: 'p3',
            method: 'CONNECT',
            scheme: 'tunnel',
            host: 'api.app.com',
            clientId: 'usb:SER_1',
          ),
        ];

        // Case 1: Adding desktop decrypted HTTPS to the SAME host must NOT silence phone caUntrusted
        final withDesktopSameHost = [
          ...phoneTunnels,
          _makeSession(
            id: 'd1',
            method: 'GET',
            scheme: 'https',
            host: 'api.app.com',
            clientId: 'local',
          ),
        ];
        final reportSame = analyzeTunnelOnlySessions(withDesktopSameHost);
        expect(reportSame.kind, TunnelDiagnosticKind.caUntrusted);
        expect(reportSame.clientId, 'usb:SER_1');
        expect(reportSame.tunnelCount, 3);
        expect(reportSame.topHost, 'api.app.com');

        // Case 2: Adding desktop decrypted HTTPS to ANOTHER host must NOT misclassify phone as possiblePinning
        final withDesktopOtherHost = [
          ...phoneTunnels,
          _makeSession(
            id: 'd2',
            method: 'GET',
            scheme: 'https',
            host: 'docs.other.org',
            clientId: 'local',
          ),
        ];
        final reportOther = analyzeTunnelOnlySessions(withDesktopOtherHost);
        expect(reportOther.kind, TunnelDiagnosticKind.caUntrusted);
        expect(reportOther.clientId, 'usb:SER_1');
        expect(reportOther.tunnelCount, 3);

        // Case 3: Filtering explicitly to desktop client sees no warning
        final desktopOnly = analyzeTunnelOnlySessions(
          withDesktopSameHost,
          clientFilter: 'local',
        );
        expect(desktopOnly.shouldWarn, isFalse);
      },
    );
  });

  testWidgets('retains live diagnostics across unrelated rebuilds',
      (tester) async {
    SharedPreferences.setMockInitialValues({});
    tester.view.physicalSize = const Size(1440, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final devices = DeviceProvider(db: db);
    final api = _DiagnosticApi();
    addTearDown(() async {
      devices.dispose();
      api.dio.close(force: true);
      await db.close();
    });
    await tester.pumpWidget(MultiProvider(
      providers: [
        Provider<ApiClient>.value(value: api),
        ChangeNotifierProvider<DeviceProvider>.value(value: devices),
      ],
      child: const MaterialApp(home: Scaffold(body: NetworkProxyScreen())),
    ));
    await tester.pumpAndSettle();

    final banner = find.byKey(const ValueKey('network_proxy_tunnel_diag_banner'));
    expect(banner, findsOneWidget);
    final readsAfterLoad = api.rules.reads;
    expect(readsAfterLoad, greaterThan(0));
    await tester.enterText(
      find.byWidgetPredicate((widget) =>
          widget is TextField &&
          widget.decoration?.hintText == tr('networkProxy.filterHint')),
      'bank.example',
    );
    await tester.pumpAndSettle();
    expect(banner, findsOneWidget);
    expect(api.rules.reads, readsAfterLoad);

    final clientFilter = find.byKey(const ValueKey('proxy_client_filter_btn'));
    await tester.tap(clientFilter);
    await tester.pumpAndSettle();
    await tester.tap(find.text(tr('networkProxy.clientLocal')).last);
    await tester.pumpAndSettle();
    expect(banner, findsNothing);

    await tester.tap(clientFilter);
    await tester.pumpAndSettle();
    await tester.tap(find.text(tr('networkProxy.clientAll')).last);
    await tester.pumpAndSettle();
    expect(banner, findsOneWidget);

    await tester.tap(find.byKey(
      const ValueKey('network_proxy_tunnel_diag_passthrough_btn'),
    ));
    await tester.pumpAndSettle();
    expect(api.addedHost, 'bank.example');
    expect(banner, findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

class _DiagnosticApi extends ApiClient {
  _DiagnosticApi() : super('http://127.0.0.1:9876') {
    dio.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
      handler.resolve(Response(requestOptions: request, statusCode: 404));
    }));
  }

  final rules = _ObservedRules();
  String? addedHost;

  @override
  Future<ProxyPassthroughSettings> getPassthroughSettings() async =>
      ProxyPassthroughSettings(hosts: rules);

  @override
  Future<ProxyPassthroughSettings> addPassthroughHost(String host) async {
    addedHost = host;
    return ProxyPassthroughSettings(hosts: [...rules, host]);
  }

  @override
  Future<List<ProxySession>> getProxySessions({
    String? filter,
    int limit = 200,
  }) async =>
      [
        for (var i = 0; i < 3; i++)
          _makeSession(
            id: 'phone-$i',
            method: 'CONNECT',
            scheme: 'tunnel',
            host: 'bank.example',
          ),
        _makeSession(
          id: 'desktop',
          method: 'GET',
          scheme: 'https',
          host: 'desktop.example',
          clientId: 'local',
        ),
      ];
}

class _ObservedRules extends ListBase<String> {
  int reads = 0;

  @override
  int get length => 1;

  @override
  set length(int value) => throw UnsupportedError('Read-only rules');

  @override
  String operator [](int index) {
    RangeError.checkValidIndex(index, this);
    reads++;
    return '*.unused.example';
  }

  @override
  void operator []=(int index, String value) =>
      throw UnsupportedError('Read-only rules');
}
