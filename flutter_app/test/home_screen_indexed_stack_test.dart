import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/providers/clipboard_history_provider.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/providers/emulator_engine_provider.dart';
import 'package:adb_tool/providers/emulator_image_provider.dart';
import 'package:adb_tool/providers/emulator_instance_provider.dart';
import 'package:adb_tool/providers/emulator_java_provider.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/providers/scrcpy_settings_provider.dart';
import 'package:adb_tool/providers/test_config_provider.dart';
import 'package:adb_tool/providers/test_session_provider.dart';
import 'package:adb_tool/providers/theme_provider.dart';
import 'package:adb_tool/screens/device_status_screen.dart';
import 'package:adb_tool/screens/file_browser_screen.dart';
import 'package:adb_tool/screens/home_screen.dart';
import 'package:adb_tool/screens/network_proxy_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:adb_tool/services/log_stream.dart';
import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

void main() {
  testWidgets(
      'switching cached tabs leaves other pages idle and preserves their state',
      (tester) async {
    final db = await _pumpWorkspace(tester);
    await _tapDevice(tester, 'a');
    await _tapPage(tester, 'a', 'Status');
    expect(find.text('88%'), findsOneWidget);
    final status = find.byType(DeviceStatusScreen, skipOffstage: false);
    final statusState = tester.state(status);

    await _openProxy(tester);
    final proxy = find.byType(NetworkProxyScreen, skipOffstage: false);
    final proxyState = tester.state(proxy);
    await _tapPage(tester, 'a', 'Files');
    expect(find.byType(FileBrowserScreen), findsOneWidget);
    expect(find.byType(DeviceStatusScreen), findsNothing);
    expect(tester.state(status), same(statusState));
    expect(
        tester.element(status).read<DeviceScreenActiveScope>().active, isFalse);

    var hiddenProxyBuilds = 0;
    final previousRebuildCallback = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (element, _) {
      if (element.widget is NetworkProxyScreen) hiddenProxyBuilds++;
    };
    try {
      await _tapPage(tester, 'a', 'Status');
      expect(hiddenProxyBuilds, 0);
    } finally {
      debugOnRebuildDirtyWidget = previousRebuildCallback;
    }
    expect(tester.state(status), same(statusState));
    expect(
        tester.element(status).read<DeviceScreenActiveScope>().active, isTrue);

    await db.savedDevicesDao.updateAllDevicesConnection(<String>{});
    await tester.pump();
    await tester.pump();
    await tester.tap(find.byTooltip(tr('removeDevice')));
    await tester.pump();
    await tester.pump();
    expect(find.byType(DeviceStatusScreen, skipOffstage: false), findsNothing);
    expect(find.byType(NetworkProxyScreen), findsNothing);
    await _openProxy(tester);
    expect(tester.state(proxy), same(proxyState));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('evicting the oldest page keeps shifted cached states',
      (tester) async {
    await _pumpWorkspace(tester, deviceCount: 4);
    await _tapDevice(tester, 'a');
    final oldest = tester.state(find.byType(DeviceStatusScreen));
    await _tapPage(tester, 'a', 'Files');
    final originalFiles = find.byType(FileBrowserScreen, skipOffstage: false);
    final fileState = tester.state(originalFiles);
    await _tapDevice(tester, 'a');
    await _openProxy(tester);
    final proxy = find.byType(NetworkProxyScreen, skipOffstage: false);
    final proxyState = tester.state(proxy);

    for (final device in ['b', 'c', 'd']) {
      await _tapDevice(tester, device);
      await _tapPage(tester, device, 'Status');
      await _tapPage(tester, device, 'Files');
      if (device != 'd') {
        await _tapPage(tester, device, 'Apps');
        await _tapDevice(tester, device);
      }
    }

    expect(oldest.mounted, isFalse);
    expect(fileState.mounted, isTrue);
    expect(tester.state(proxy), same(proxyState));
    await _tapDevice(tester, 'd');
    await _tapDevice(tester, 'a');
    await _tapPage(tester, 'a', 'Files');
    expect(tester.state(find.byType(FileBrowserScreen)), same(fileState));

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

const _devices = {
  'device-a': 'Device A',
  'device-b': 'Device B',
  'device-c': 'Device C',
  'device-d': 'Device D',
};

Future<void> _tapDevice(WidgetTester tester, String device) async {
  final item = find.text(_devices['device-$device']!);
  await tester.ensureVisible(item);
  await tester.tap(item);
  await tester.pump();
}

Future<void> _tapPage(WidgetTester tester, String device, String label) async {
  final item = find.descendant(
    of: find.byKey(ValueKey('device-node:device-$device')),
    matching: find.text(label),
  );
  await tester.ensureVisible(item);
  await tester.tap(item);
  await tester.pump();
  await tester.pump();
}

Future<void> _openProxy(WidgetTester tester) async {
  await tester.tap(find.text(tr('networkProxy.title')).first);
  await tester.pump();
  await tester.pump();
}

Future<AppDatabase> _pumpWorkspace(WidgetTester tester,
    {int deviceCount = 1}) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final previousLanguage = currentLang;
  final localeProvider = LocaleProvider();
  setLang('en');
  addTearDown(() {
    localeProvider.dispose();
    setLang(previousLanguage);
  });
  final db = AppDatabase.forTesting(NativeDatabase.memory());
  final devices = Map.fromEntries(_devices.entries.take(deviceCount));
  final api = ApiClient('http://localhost:9876', dio: _FakeDio(devices));
  final deviceProvider = DeviceProvider(db: db);
  final testConfigProvider = TestConfigProvider(db.testAppConfigsDao);
  final scrcpySettingsProvider = ScrcpySettingsProvider(db: db);
  final clipboardHistoryProvider = ClipboardHistoryProvider(db: db);
  final testSessionProvider = TestSessionProvider(db: db);
  final emulatorEngineProvider = EmulatorEngineProvider(api: api, db: db);
  final emulatorJavaProvider = EmulatorJavaProvider(api: api, db: db);
  final emulatorImageProvider = EmulatorImageProvider(api: api);
  final emulatorInstanceProvider = EmulatorInstanceProvider(api: api);

  addTearDown(() async {
    deviceProvider.dispose();
    testConfigProvider.dispose();
    scrcpySettingsProvider.dispose();
    clipboardHistoryProvider.dispose();
    testSessionProvider.dispose();
    emulatorEngineProvider.dispose();
    emulatorJavaProvider.dispose();
    emulatorImageProvider.dispose();
    emulatorInstanceProvider.dispose();
    await db.close();
  });

  for (final device in devices.entries) {
    await db.into(db.savedDevices).insert(SavedDevicesCompanion.insert(
          serial: device.key,
          model: device.value,
          brand: 'brand',
          sdk: '35',
          isConnected: true,
          firstSeenAt: DateTime(2026),
        ));
  }

  await tester.pumpWidget(
    MultiProvider(
      providers: [
        Provider<AppDatabase>.value(value: db),
        Provider<ApiClient>.value(value: api),
        Provider<LogStreamService>.value(
            value: LogStreamService(deviceProvider)),
        ChangeNotifierProvider<ThemeProvider>(create: (_) => ThemeProvider()),
        ChangeNotifierProvider<LocaleProvider>.value(value: localeProvider),
        ChangeNotifierProvider<DeviceProvider>.value(value: deviceProvider),
        ChangeNotifierProvider<TestConfigProvider>.value(
            value: testConfigProvider),
        ChangeNotifierProvider<ScrcpySettingsProvider>.value(
            value: scrcpySettingsProvider),
        ChangeNotifierProvider<ClipboardHistoryProvider>.value(
            value: clipboardHistoryProvider),
        ChangeNotifierProvider<TestSessionProvider>.value(
            value: testSessionProvider),
        ChangeNotifierProvider<EmulatorEngineProvider>.value(
            value: emulatorEngineProvider),
        ChangeNotifierProvider<EmulatorJavaProvider>.value(
            value: emulatorJavaProvider),
        ChangeNotifierProvider<EmulatorImageProvider>.value(
            value: emulatorImageProvider),
        ChangeNotifierProvider<EmulatorInstanceProvider>.value(
            value: emulatorInstanceProvider),
      ],
      child: const MaterialApp(home: HomeScreen()),
    ),
  );
  await tester.pump();
  await tester.pump();

  return db;
}

class _FakeDio extends DioForNative {
  _FakeDio(this.devices) : super(BaseOptions(baseUrl: 'http://localhost:9876'));

  final Map<String, String> devices;

  @override
  Future<Response<T>> get<T>(
    String path, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Options? options,
    CancelToken? cancelToken,
    ProgressCallback? onReceiveProgress,
  }) async {
    if (path == '/api/adb-path') {
      return _json<T>(path, {'ok': true, 'data': {}});
    }
    if (path == '/api/devices') {
      return _json<T>(path, {
        'ok': true,
        'data': [
          for (final device in devices.entries)
            {
              'serial': device.key,
              'state': 'device',
              'model': device.value,
              'brand': 'brand',
              'sdk': '35',
            },
        ],
      });
    }
    if (path == '/api/device-status') {
      return _json<T>(path, {
        'ok': true,
        'data': {
          'status': {
            'batteryLevel': '88',
            'batteryStatus': 'charging',
            'topProcesses': [],
          }
        },
      });
    }
    if (path == '/api/files') {
      return _json<T>(path, {
        'ok': true,
        'data': {
          'files': [
            {
              'name': 'system',
              'path': '/system',
              'size': 0,
              'isDir': true,
              'permissions': 'drwxr-xr-x',
              'modified': '2026-01-01',
            }
          ],
        },
      });
    }
    return _json<T>(path, {'ok': true, 'data': {}});
  }

  Response<T> _json<T>(String path, Object body) {
    return Response<T>(
      requestOptions: RequestOptions(path: path),
      statusCode: 200,
      data: body as T,
    );
  }
}
