import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/device.dart';
import 'package:adb_tool/models/mock_rule.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/screens/network_proxy_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:adb_tool/widgets/device_proxy_dialog.dart';
import 'package:dio/dio.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _SetProxyCall {
  final String serial;
  final String host;
  final int port;
  final bool useReverse;

  const _SetProxyCall({
    required this.serial,
    required this.host,
    required this.port,
    required this.useReverse,
  });
}

class _FakeProxyApiClient extends ApiClient {
  final List<Device> fakeDevices;
  final Map<String, String> proxyBySerial;
  final List<_SetProxyCall> setCalls = [];
  final List<String> clearCalls = [];
  final List<String> restartCalls = [];
  final Set<String> deniedProxyWrites = {};
  int stopCalls = 0;
  String restartPackageResult = 'com.shop.demo';
  ProxyServerStatus status;

  _FakeProxyApiClient({
    required this.fakeDevices,
    Map<String, String>? initialProxies,
    ProxyServerStatus? status,
  })  : proxyBySerial = Map<String, String>.from(initialProxies ?? const {}),
        status = status ??
            const ProxyServerStatus(
              running: true,
              port: 8899,
              lanIps: ['192.168.1.10'],
              sessionCount: 0,
              ruleCount: 0,
            ),
        super('http://127.0.0.1:9876');

  @override
  Future<bool> isReady() async => true;

  @override
  Future<List<Device>> getDevices() async => fakeDevices;

  @override
  Future<ProxyServerStatus> getProxyStatus() async => status;

  @override
  Future<bool> stopProxy() async {
    stopCalls++;
    return true;
  }

  @override
  Future<List<MockRule>> getMockRules() async => const [];

  @override
  Future<List<ProxySession>> getProxySessions({
    String? filter,
    int limit = 200,
  }) async =>
      const [];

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

  @override
  Future<String> getAdbProxyStatus(String serial) async {
    return proxyBySerial[serial] ?? '';
  }

  @override
  Future<AdbCaStatus> getAdbCaStatus(String serial) async {
    return const AdbCaStatus(location: 'unknown');
  }

  @override
  Future<String> restartAdbForegroundApp(
    String serial, {
    String? packageName,
  }) async {
    restartCalls.add(serial);
    return packageName ?? restartPackageResult;
  }

  @override
  Future<bool> setAdbProxy(
    String serial,
    String host,
    int port, {
    bool useReverse = false,
    String? deviceName,
  }) async {
    setCalls.add(
      _SetProxyCall(
        serial: serial,
        host: host,
        port: port,
        useReverse: useReverse,
      ),
    );
    if (deniedProxyWrites.contains(serial)) {
      throw const AdbProxyPermissionException();
    }
    proxyBySerial[serial] = '$host:$port';
    return true;
  }

  @override
  Future<bool> clearAdbProxy(String serial) async {
    clearCalls.add(serial);
    if (deniedProxyWrites.contains(serial)) {
      throw const AdbProxyPermissionException();
    }
    proxyBySerial[serial] = '';
    return true;
  }
}

Future<DeviceProvider> _createProviderWithDevices(
  AppDatabase db,
  List<Device> devices,
) async {
  final provider = DeviceProvider(db: db);
  final api = _FakeProxyApiClient(fakeDevices: devices);
  await provider.refresh(api);
  return provider;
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

  group('Helper functions', () {
    test('ADB proxy API recognizes structured and legacy permission failures',
        () async {
      final api = ApiClient('http://127.0.0.1:9876');
      addTearDown(() => api.dio.close(force: true));
      api.dio.interceptors.add(InterceptorsWrapper(onRequest: (request, handler) {
        if (request.data['serial'] == 'offline') {
          handler.resolve(Response(
            requestOptions: request,
            statusCode: 500,
            data: {'ok': false, 'data': null, 'error': 'adb: device offline'},
          ));
          return;
        }
        final setting = request.path.endsWith('/set');
        handler.resolve(Response(
          requestOptions: request,
          statusCode: setting ? 500 : 403,
          data: {
            'ok': false,
            'data': setting
                ? null
                : const <String, dynamic>{
                    'code': 'adb_proxy_secure_settings_denied',
                  },
            'error': setting
                ? 'Permission denial: requires android.permission.WRITE_SECURE_SETTINGS'
                : 'Android denied permission to change the device proxy',
          },
        ));
      }));
      await expectLater(
        api.setAdbProxy('device', '192.168.1.10', 8899),
        throwsA(isA<AdbProxyPermissionException>()),
      );
      await expectLater(api.clearAdbProxy('device'),
          throwsA(isA<AdbProxyPermissionException>()));
      await expectLater(
        api.setAdbProxy('offline', '192.168.1.10', 8899),
        throwsA(isA<Exception>()
            .having((error) => error.toString(), 'message',
                'Exception: adb: device offline')),
      );
    });

    test('isAdbProxyActive filters empty, :0, and null', () {
      expect(isAdbProxyActive(null), isFalse);
      expect(isAdbProxyActive(''), isFalse);
      expect(isAdbProxyActive('  '), isFalse);
      expect(isAdbProxyActive(':0'), isFalse);
      expect(isAdbProxyActive('null'), isFalse);
      expect(isAdbProxyActive('127.0.0.1:8899'), isTrue);
      expect(isAdbProxyActive('192.168.1.10:8899'), isTrue);
    });

    test('doesProxyMatchServer matches loopback and LAN IPs on active port', () {
      expect(
        doesProxyMatchServer(
          '127.0.0.1:8899',
          port: 8899,
          lanIps: const ['192.168.1.10'],
        ),
        isTrue,
      );
      expect(
        doesProxyMatchServer(
          '192.168.1.10:8899',
          port: 8899,
          lanIps: const ['192.168.1.10'],
        ),
        isTrue,
      );
      expect(
        doesProxyMatchServer(
          '10.0.0.5:9999',
          port: 8899,
          lanIps: const ['192.168.1.10'],
        ),
        isFalse,
      );
    });

    test(
        'collectOnlineAndroidProxyTargets deduplicates dual-transport Android and skips iOS/offline',
        () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);

      final provider = await _createProviderWithDevices(db, const [
        Device(
          serial: '192.168.1.50:5555',
          hardwareSerial: 'HW_PIXEL',
          state: 'device',
          model: 'Pixel 8',
          platform: 'android',
        ),
        Device(
          serial: 'HW_PIXEL',
          hardwareSerial: 'HW_PIXEL',
          state: 'device',
          model: 'Pixel 8',
          platform: 'android',
        ),
        Device(
          serial: '192.168.1.60:5555',
          hardwareSerial: 'HW_S24',
          state: 'device',
          model: 'Galaxy S24',
          platform: 'android',
        ),
        Device(
          serial: 'OFFLINE_DEV',
          hardwareSerial: 'OFFLINE_DEV',
          state: 'offline',
          model: 'Offline Phone',
          platform: 'android',
        ),
        Device(
          serial: 'ios:00008110',
          hardwareSerial: 'ios:00008110',
          state: 'device',
          model: 'iPhone 15',
          platform: 'ios',
        ),
      ]);
      addTearDown(provider.dispose);

      final targets = collectOnlineAndroidProxyTargets(provider);
      expect(targets.length, 2);

      final pixel = targets.firstWhere((t) => t.stableSerial == 'HW_PIXEL');
      expect(pixel.displayName, 'Pixel 8');
      expect(pixel.hasUsb, isTrue);
      expect(pixel.hasWifi, isTrue);
      expect(pixel.preferredAdbSerial, 'HW_PIXEL');

      final s24 = targets.firstWhere((t) => t.stableSerial == 'HW_S24');
      expect(s24.displayName, 'Galaxy S24');
      expect(s24.hasUsb, isFalse);
      expect(s24.hasWifi, isTrue);
      expect(s24.preferredAdbSerial, '192.168.1.60:5555');
    });
  });

  group('DeviceProxyDialog widget', () {
    testWidgets('toggles USB and Wi-Fi devices independently and supports bulk actions',
        (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final locale = LocaleProvider();
      setLang('en');
      addTearDown(() async {
        locale.dispose();
        await db.close();
      });

      const devices = [
        Device(
          serial: 'USB_PIXEL',
          hardwareSerial: 'USB_PIXEL',
          state: 'device',
          model: 'Pixel 8',
          platform: 'android',
        ),
        Device(
          serial: '192.168.1.60:5555',
          hardwareSerial: 'WIFI_S24',
          state: 'device',
          model: 'Galaxy S24',
          platform: 'android',
        ),
      ];
      final provider = await _createProviderWithDevices(db, devices);
      addTearDown(provider.dispose);

      final api = _FakeProxyApiClient(
        fakeDevices: devices,
        initialProxies: {
          'USB_PIXEL': '',
          'WIFI_S24': '192.168.1.10:8899',
        },
      );
      Map<String, String> latestProxies = {};

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider<DeviceProvider>.value(value: provider),
            ChangeNotifierProvider<LocaleProvider>.value(value: locale),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DeviceProxyDialog(
                running: true,
                port: 8899,
                selectedIp: '192.168.1.10',
                lanIps: const ['192.168.1.10'],
                initialProxies: const {},
                onProxiesChanged: (m) => latestProxies = m,
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // Shows both devices and 1/2 active summary
      expect(find.text('Pixel 8'), findsOneWidget);
      expect(find.text('Galaxy S24'), findsOneWidget);
      expect(find.text('1/2 active'), findsOneWidget);
      expect(find.text('Device Proxy: 192.168.1.10:8899'), findsOneWidget);

      // Toggle USB device ON -> uses 127.0.0.1 with useReverse: true
      await tester.tap(find.byKey(const ValueKey('device_proxy_switch_USB_PIXEL')));
      await tester.pumpAndSettle();

      expect(api.setCalls.length, 1);
      expect(api.setCalls.first.serial, 'USB_PIXEL');
      expect(api.setCalls.first.host, '127.0.0.1');
      expect(api.setCalls.first.port, 8899);
      expect(api.setCalls.first.useReverse, isTrue);
      expect(find.text('2/2 active'), findsOneWidget);
      expect(latestProxies['USB_PIXEL'], '127.0.0.1:8899');

      // Tap one-click Restart Foreground App icon for Pixel 8
      await tester.tap(
        find.byKey(const ValueKey('device_proxy_restart_app_USB_PIXEL')),
      );
      await tester.pumpAndSettle();
      expect(api.restartCalls, ['USB_PIXEL']);
      expect(find.text('Restarted com.shop.demo on Pixel 8'), findsOneWidget);

      // Bulk Clear All -> clears both devices
      await tester.tap(find.text('Clear All'));
      await tester.pumpAndSettle();

      expect(api.clearCalls, containsAll(['USB_PIXEL', 'WIFI_S24']));
      expect(find.text('0/2 active'), findsOneWidget);

      api.setCalls.clear();
      api.deniedProxyWrites.add('USB_PIXEL');
      await tester.tap(find.byKey(const ValueKey('device_proxy_switch_USB_PIXEL')));
      await tester.pumpAndSettle();
      final permissionHint = find.textContaining(
        'USB debugging (Security settings)',
      );
      expect(permissionHint, findsOneWidget);
      expect(api.setCalls.map((call) => call.useReverse), [true]);
      expect(find.text('0/2 active'), findsOneWidget);

      // Bulk Enable All -> USB uses reverse, Wi-Fi uses LAN IP
      api.deniedProxyWrites.clear();
      api.setCalls.clear();
      await tester.tap(find.text('Enable All'));
      await tester.pumpAndSettle();

      expect(api.setCalls.length, 2);
      final wifiCall =
          api.setCalls.firstWhere((c) => c.serial == 'WIFI_S24');
      expect(wifiCall.host, '192.168.1.10');
      expect(wifiCall.useReverse, isFalse);
      expect(find.text('2/2 active'), findsOneWidget);

      api.deniedProxyWrites.add('USB_PIXEL');
      await tester.tap(find.text('Clear All'));
      await tester.pumpAndSettle();
      expect(permissionHint, findsOneWidget);
      expect(find.text('1/2 active'), findsOneWidget);
    });

    testWidgets(
        'disables enabling when server is stopped while still allowing clearing active proxy',
        (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final locale = LocaleProvider();
      setLang('en');
      addTearDown(() async {
        locale.dispose();
        await db.close();
      });

      const devices = [
        Device(
          serial: 'DEV_OFF',
          hardwareSerial: 'DEV_OFF',
          state: 'device',
          model: 'Pixel Off',
          platform: 'android',
        ),
        Device(
          serial: 'DEV_ON',
          hardwareSerial: 'DEV_ON',
          state: 'device',
          model: 'Pixel On',
          platform: 'android',
        ),
      ];
      final provider = await _createProviderWithDevices(db, devices);
      addTearDown(provider.dispose);

      final api = _FakeProxyApiClient(
        fakeDevices: devices,
        initialProxies: {
          'DEV_OFF': '',
          'DEV_ON': '127.0.0.1:8899',
        },
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider<DeviceProvider>.value(value: provider),
            ChangeNotifierProvider<LocaleProvider>.value(value: locale),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DeviceProxyDialog(
                running: false,
                port: 8899,
                selectedIp: '192.168.1.10',
                lanIps: const ['192.168.1.10'],
                initialProxies: const {},
                onProxiesChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final offSwitch = tester.widget<Switch>(
        find.byKey(const ValueKey('device_proxy_switch_DEV_OFF')),
      );
      expect(offSwitch.onChanged, isNull);

      final onSwitch = tester.widget<Switch>(
        find.byKey(const ValueKey('device_proxy_switch_DEV_ON')),
      );
      expect(onSwitch.onChanged, isNotNull);

      // Turning off an already-active device still works when capture is stopped
      await tester.tap(find.byKey(const ValueKey('device_proxy_switch_DEV_ON')));
      await tester.pumpAndSettle();

      expect(api.clearCalls, ['DEV_ON']);
      expect(find.text('0/2 active'), findsOneWidget);
    });

    testWidgets('shows Other Proxy badge and Use Current button for mismatched proxy',
        (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final locale = LocaleProvider();
      setLang('en');
      addTearDown(() async {
        locale.dispose();
        await db.close();
      });

      const devices = [
        Device(
          serial: 'DEV_OTHER',
          hardwareSerial: 'DEV_OTHER',
          state: 'device',
          model: 'Pixel Other',
          platform: 'android',
        ),
      ];
      final provider = await _createProviderWithDevices(db, devices);
      addTearDown(provider.dispose);

      final api = _FakeProxyApiClient(
        fakeDevices: devices,
        initialProxies: {'DEV_OTHER': '10.0.0.99:9999'},
      );

      await tester.pumpWidget(
        MultiProvider(
          providers: [
            Provider<ApiClient>.value(value: api),
            ChangeNotifierProvider<DeviceProvider>.value(value: provider),
            ChangeNotifierProvider<LocaleProvider>.value(value: locale),
          ],
          child: MaterialApp(
            home: Scaffold(
              body: DeviceProxyDialog(
                running: true,
                port: 8899,
                selectedIp: '192.168.1.10',
                lanIps: const ['192.168.1.10'],
                initialProxies: const {},
                onProxiesChanged: (_) {},
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Other Proxy'), findsOneWidget);
      expect(find.text('Use Current'), findsOneWidget);

      await tester.tap(find.text('Use Current'));
      await tester.pumpAndSettle();

      expect(api.setCalls.length, 1);
      expect(api.setCalls.first.host, '127.0.0.1');
      expect(api.setCalls.first.port, 8899);
      expect(find.text('Proxy On'), findsOneWidget);
      expect(find.text('Use Current'), findsNothing);
    });
  });

  group('NetworkProxyScreen toolbar integration', () {
    testWidgets('toolbar reflects active device name and count as proxies change',
        (tester) async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final locale = LocaleProvider();
      setLang('en');
      addTearDown(() async {
        locale.dispose();
        await db.close();
      });

      const devices = [
        Device(
          serial: 'USB_1',
          hardwareSerial: 'USB_1',
          state: 'device',
          model: 'Pixel 8',
          platform: 'android',
        ),
        Device(
          serial: 'USB_2',
          hardwareSerial: 'USB_2',
          state: 'device',
          model: 'OnePlus 12',
          platform: 'android',
        ),
      ];
      final provider = await _createProviderWithDevices(db, devices);
      addTearDown(provider.dispose);

      final api = _FakeProxyApiClient(
        fakeDevices: devices,
        initialProxies: {
          'USB_1': '127.0.0.1:8899',
          'USB_2': '',
        },
      );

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

      // Toolbar clearly shows which single device has proxy active
      expect(find.text('Device Proxy: Pixel 8'), findsOneWidget);

      api.deniedProxyWrites.add('USB_1');
      final stopButton = find.text(tr('networkProxy.stop'));
      await tester.tap(stopButton);
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.stopAndClearProxies')));
      await tester.pumpAndSettle();
      expect(find.textContaining('USB debugging (Security settings)'),
          findsOneWidget);
      expect(api.stopCalls, 0);
      expect(stopButton, findsOneWidget);
      expect(find.text('Device Proxy: Pixel 8'), findsOneWidget);
      api.deniedProxyWrites.clear();

      // Click toolbar button -> opens DeviceProxyDialog
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_device_proxy_btn')),
      );
      await tester.pumpAndSettle();

      expect(find.text('Device Proxy Management'), findsOneWidget);
      expect(find.text('Pixel 8'), findsOneWidget);
      expect(find.text('OnePlus 12'), findsOneWidget);

      // Turn OFF Pixel 8 inside dialog -> toolbar updates to neutral 'Device Proxy'
      await tester.tap(find.byKey(const ValueKey('device_proxy_switch_USB_1')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Close'));
      await tester.pumpAndSettle();

      expect(find.text('Device Proxy'), findsOneWidget);
      expect(find.text('Device Proxy: Pixel 8'), findsNothing);
    });

    test('collectTargetsUsingCurrentProxy only matches current server targets',
        () {
      const targets = [
        AndroidProxyTarget(
          stableSerial: 'USB_1',
          displayName: 'Pixel 8',
          preferredAdbSerial: 'USB_1',
          hasUsb: true,
          hasWifi: false,
        ),
        AndroidProxyTarget(
          stableSerial: 'WIFI_1',
          displayName: 'Xiaomi 14',
          preferredAdbSerial: '192.168.1.99:5555',
          hasUsb: false,
          hasWifi: true,
        ),
        AndroidProxyTarget(
          stableSerial: 'USB_2',
          displayName: 'OnePlus 12',
          preferredAdbSerial: 'USB_2',
          hasUsb: true,
          hasWifi: false,
        ),
      ];

      final matched = collectTargetsUsingCurrentProxy(
        targets: targets,
        deviceProxies: const {
          'USB_1': '127.0.0.1:8899',
          'WIFI_1': '192.168.1.10:8899',
          'USB_2': '10.0.0.5:8888', // other proxy
        },
        port: 8899,
        lanIps: const ['192.168.1.10'],
      );

      expect(matched.map((e) => e.stableSerial).toList(), ['USB_1', 'WIFI_1']);
    });

    test(
        'collectWifiDeviceIpLabels resolves model/alias via stable hardware serial for wireless ADB devices',
        () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final provider = await _createProviderWithDevices(
        db,
        [
          Device(
            serial: '192.168.1.55:5555',
            hardwareSerial: 'HW_XIAOMI_14',
            state: 'device',
            model: 'Xiaomi 14',
            brand: 'Xiaomi',
            transport: 'wifi',
          ),
          Device(
            serial: 'USB_SER_1',
            hardwareSerial: 'USB_SER_1',
            state: 'device',
            model: 'Pixel 8',
            brand: 'Google',
            transport: 'usb',
          ),
        ],
      );
      addTearDown(provider.dispose);

      final labels = collectWifiDeviceIpLabels(provider);
      expect(labels, {'192.168.1.55': 'Xiaomi 14'});
    });
  });
}
