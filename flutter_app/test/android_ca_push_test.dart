import 'dart:async';

import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/device.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:adb_tool/widgets/android_ca_push_section.dart';
import 'package:adb_tool/widgets/device_proxy_dialog.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeAdbCaApiClient extends ApiClient {
  final List<Device> fakeDevices;

  _FakeAdbCaApiClient({required this.fakeDevices})
      : super('http://127.0.0.1:9876');

  @override
  Future<bool> isReady() async => true;

  @override
  Future<List<Device>> getDevices() async => fakeDevices;

  AdbCaStatus statusToReturn = const AdbCaStatus(
    installed: false,
    location: 'none',
    subjectHash: '9a5ba575',
    userId: '0',
    sdkInt: 34,
  );
  int pushCalls = 0;
  int statusCalls = 0;
  Future<AdbCaStatus>? statusResponse;
  String? lastPushedSerial;
  bool? lastOpenSettings;

  @override
  Future<String> getAdbProxyStatus(String serial) async => '127.0.0.1:8899';

  @override
  Future<AdbCaStatus> getAdbCaStatus(String serial) async {
    statusCalls++;
    final pending = statusResponse;
    if (pending != null) return pending;
    return statusToReturn;
  }

  @override
  Future<AdbCaPushResult> pushAdbCaCert(
    String serial, {
    bool openSettings = true,
  }) async {
    pushCalls++;
    lastPushedSerial = serial;
    lastOpenSettings = openSettings;
    return AdbCaPushResult(
      ok: true,
      remotePath: '/sdcard/Download/adb_tool_ca.crt',
      fileName: 'adb_tool_ca.crt',
      subjectHash: '9a5ba575',
      sdkInt: 34,
      settingsOpened: true,
      openedAction: 'android.settings.SECURITY_SETTINGS',
      caStatus: statusToReturn,
    );
  }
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

  testWidgets(
    'AndroidCaPushSection displays CA status pill, pushes CA over ADB, and updates after refresh',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final deviceProvider = DeviceProvider(db: db);
      final api = _FakeAdbCaApiClient(
        fakeDevices: [
          Device(
            serial: 'PIXEL_001',
            state: 'device',
            model: 'Pixel 8',
            platform: 'android',
            transport: 'usb',
          ),
        ],
      );
      await deviceProvider.refresh(api);
      addTearDown(() async {
        deviceProvider.dispose();
        await db.close();
      });

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider<DeviceProvider>.value(value: deviceProvider),
          ],
          child: const MaterialApp(
            home: Scaffold(body: AndroidCaPushSection()),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('android_ca_push_section')), findsOneWidget);
      expect(find.text(tr('networkProxy.adbCaNotInstalled')), findsOneWidget);

      await tester.tap(
        find.byKey(const ValueKey('ca_guide_push_android_PIXEL_001')),
      );
      await tester.pumpAndSettle();

      expect(api.pushCalls, 1);
      expect(api.lastPushedSerial, 'PIXEL_001');
      expect(api.lastOpenSettings, isTrue);
      expect(find.byKey(const ValueKey('android_ca_push_notice')), findsOneWidget);

      // Simulate user finishing installation on phone, then clicking Refresh
      api.statusToReturn = const AdbCaStatus(
        installed: true,
        location: 'user',
        subjectHash: '9a5ba575',
        userId: '0',
        sdkInt: 34,
      );
      await tester.tap(
        find.byKey(const ValueKey('android_ca_push_refresh_btn')),
      );
      await tester.pumpAndSettle();

      expect(find.text(tr('networkProxy.adbCaInstalledUser')), findsOneWidget);
    },
  );

  testWidgets(
    'changing the active CA fingerprint discards an older status response',
    (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final provider = DeviceProvider(db: db);
      final fingerprint = ValueNotifier('old-ca');
      final oldStatus = Completer<AdbCaStatus>();
      final newStatus = Completer<AdbCaStatus>();
      final api = _FakeAdbCaApiClient(fakeDevices: [
        Device(
          serial: 'SER_A',
          state: 'device',
          model: 'Pixel',
          platform: 'android',
          transport: 'usb',
        ),
      ])..statusResponse = oldStatus.future;
      await provider.refresh(api);
      addTearDown(() async {
        fingerprint.dispose();
        provider.dispose();
        await db.close();
      });

      await tester.pumpWidget(MultiProvider(
        providers: [
          Provider<ApiClient>.value(value: api),
          ChangeNotifierProvider<DeviceProvider>.value(value: provider),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<String>(
              valueListenable: fingerprint,
              builder: (context, value, child) =>
                  AndroidCaPushSection(key: ValueKey(value)),
            ),
          ),
        ),
      ));
      expect(api.statusCalls, 1);

      api.statusResponse = newStatus.future;
      fingerprint.value = 'new-ca';
      await tester.pump();
      expect(api.statusCalls, 2);
      newStatus.complete(const AdbCaStatus(location: 'none'));
      await tester.pumpAndSettle();

      oldStatus.complete(const AdbCaStatus(installed: true, location: 'user'));
      await tester.pumpAndSettle();
      expect(find.text(tr('networkProxy.adbCaNotInstalled')), findsOneWidget);
      expect(find.text(tr('networkProxy.adbCaInstalledUser')), findsNothing);
    },
  );

  testWidgets(
    'DeviceProxyDialog shows CA status pill and one-click ADB CA push button on each device row',
    (tester) async {
      tester.view.physicalSize = const Size(1280, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final deviceProvider = DeviceProvider(db: db);
      final pendingCA = Completer<AdbCaStatus>();
      final api = _FakeAdbCaApiClient(
        fakeDevices: [
          Device(
            serial: 'SER_A',
            state: 'device',
            model: 'Galaxy S24',
            platform: 'android',
            transport: 'usb',
          ),
        ],
      )..statusResponse = pendingCA.future;
      await deviceProvider.refresh(api);
      addTearDown(() async {
        deviceProvider.dispose();
        await db.close();
      });

      Map<String, String>? proxies;
      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider<DeviceProvider>.value(value: deviceProvider),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DeviceProxyDialog(
                running: true,
                port: 8899,
                selectedIp: '192.168.1.10',
                lanIps: const ['192.168.1.10'],
                initialProxies: const {},
                onProxiesChanged: (value) => proxies = value,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(proxies, {'SER_A': '127.0.0.1:8899'});
      pendingCA.complete(api.statusToReturn);
      await tester.pumpAndSettle();

      expect(find.text(tr('networkProxy.adbCaNotInstalled')), findsOneWidget);
      await tester.tap(
        find.byKey(const ValueKey('device_proxy_push_ca_SER_A')),
      );
      await tester.pumpAndSettle();

      expect(api.pushCalls, 1);
      expect(api.lastPushedSerial, 'SER_A');
      expect(find.byKey(const ValueKey('device_proxy_ca_notice')), findsOneWidget);
    },
  );
}
