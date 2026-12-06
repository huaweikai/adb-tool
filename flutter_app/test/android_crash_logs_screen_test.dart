import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/android_crash.dart';
import 'package:adb_tool/providers/android_crash_watcher_provider.dart';
import 'package:adb_tool/providers/device_provider.dart'
    show DeviceSerialScope, DeviceScreenActiveScope;
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/screens/android_crash_logs_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeCrashApiClient extends ApiClient {
  _FakeCrashApiClient({
    List<AndroidCrashRecord>? initialCrashes,
    Map<String, String>? detailContents,
  })  : crashes = List.of(initialCrashes ?? const []),
        detailContents = Map.of(detailContents ?? const {}),
        super('http://127.0.0.1:9876');

  final List<AndroidCrashRecord> crashes;
  final Map<String, String> detailContents;
  bool watcherEnabled = true;
  final List<String> deletedIds = [];

  @override
  Future<AndroidCrashListResult> listAndroidCrashes({String? serial}) async {
    final filtered = serial == null || serial.isEmpty
        ? List<AndroidCrashRecord>.from(crashes)
        : crashes.where((c) => c.matchesDevice(serial)).toList();
    return AndroidCrashListResult(
      crashes: filtered,
      enabled: watcherEnabled,
      watching: watcherEnabled ? ['R5CT70AHPDR'] : const [],
    );
  }

  @override
  Future<AndroidCrashDetail> getAndroidCrashDetail(String id) async {
    final rec = crashes.firstWhere((c) => c.id == id);
    return AndroidCrashDetail(
      crash: rec,
      content: detailContents[id] ?? rec.stackTrace,
    );
  }

  @override
  Future<bool> setAndroidCrashWatcherEnabled(bool enabled) async {
    watcherEnabled = enabled;
    return enabled;
  }

  @override
  Future<void> deleteAndroidCrash(String id) async {
    deletedIds.add(id);
    crashes.removeWhere((c) => c.id == id);
  }

  @override
  Future<int> clearAndroidCrashes({String? serial}) async {
    final before = crashes.length;
    if (serial == null || serial.isEmpty) {
      crashes.clear();
    } else {
      crashes.removeWhere((c) => c.matchesDevice(serial));
    }
    return before - crashes.length;
  }
}

Widget _wrapScreen({
  required _FakeCrashApiClient api,
  required AndroidCrashWatcherProvider watcher,
  String serial = 'R5CT70AHPDR',
}) {
  final locale = LocaleProvider();
  setLang('en');
  return MultiProvider(
    providers: [
      Provider<ApiClient>.value(value: api),
      ChangeNotifierProvider<LocaleProvider>.value(value: locale),
      ChangeNotifierProvider<AndroidCrashWatcherProvider>.value(value: watcher),
      Provider<DeviceSerialScope>.value(value: DeviceSerialScope(serial)),
      Provider<DeviceScreenActiveScope>.value(
        value: const DeviceScreenActiveScope(true),
      ),
    ],
    child: const MaterialApp(
      home: Scaffold(body: AndroidCrashLogsScreen()),
    ),
  );
}

void main() {
  setUp(() {
    setLang('en');
  });

  test('AndroidCrashRecord parses wire JSON and matches serial or adbSerial',
      () {
    final rec = AndroidCrashRecord.fromJson({
      'id': 'c1',
      'serial': 'R5CT70AHPDR',
      'adbSerial': '192.168.1.20:5555',
      'type': 'anr',
      'package': 'com.example.shop',
      'summary': 'ANR in com.example.shop',
      'stackTrace':
          'FATAL EXCEPTION: main\n\tat com.example.shop.CartActivity.pay(CartActivity.kt:88)',
      'logFile': '20261206_anr.log',
      'detectedAt': '2026-12-06T12:00:00Z',
    });

    expect(rec.type, AndroidCrashKind.anr);
    expect(rec.type.badgeLabel, 'ANR');
    expect(rec.primaryAppFrame, 'CartActivity.kt:88');
    expect(rec.matchesDevice('R5CT70AHPDR'), isTrue);
    expect(rec.matchesDevice('192.168.1.20:5555'), isTrue);
    expect(rec.matchesDevice('other-device'), isFalse);
  });

  testWidgets('renders empty state and toggles auto-watch + toast chips',
      (tester) async {
    tester.view.physicalSize = const Size(900, 600);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final api = _FakeCrashApiClient();
    final watcher = AndroidCrashWatcherProvider(api);
    addTearDown(watcher.dispose);
    await watcher.refresh();

    await tester.pumpWidget(_wrapScreen(api: api, watcher: watcher));
    await tester.pumpAndSettle();

    expect(find.text('No crash logs captured yet'), findsOneWidget);
    expect(watcher.enabled, isTrue);
    expect(watcher.toastEnabled, isTrue);

    await tester.tap(find.text('Auto Watch'));
    await tester.pumpAndSettle();
    expect(watcher.enabled, isFalse);
    expect(api.watcherEnabled, isFalse);

    await tester.tap(find.text('Crash Toast'));
    await tester.pumpAndSettle();
    expect(watcher.toastEnabled, isFalse);
  });

  testWidgets('renders crash list, inspects detail log, and deletes crash',
      (tester) async {
    tester.view.physicalSize = const Size(1100, 700);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);

    final crash1 = AndroidCrashRecord(
      id: 'crash-1',
      serial: 'R5CT70AHPDR',
      type: AndroidCrashKind.crash,
      packageName: 'com.demo.alpha',
      summary: 'java.lang.NullPointerException: boom',
      stackTrace:
          'FATAL EXCEPTION: main\njava.lang.NullPointerException: boom\n\tat com.demo.alpha.MainActivity.onClick(MainActivity.java:99)',
      logFile: '20261206_crash_alpha.log',
      detectedAt: DateTime(2026, 12, 6, 18, 30, 0),
    );
    final crash2 = AndroidCrashRecord(
      id: 'crash-2',
      serial: 'R5CT70AHPDR',
      type: AndroidCrashKind.native,
      packageName: 'com.demo.nativeapp',
      summary: 'Fatal signal 11 (SIGSEGV)',
      stackTrace: 'Fatal signal 11 (SIGSEGV), code 1',
      logFile: '20261206_native.log',
      detectedAt: DateTime(2026, 12, 6, 18, 35, 0),
    );

    final api = _FakeCrashApiClient(
      initialCrashes: [crash1, crash2],
      detailContents: {
        'crash-1':
            '=== Full Disk Log Alpha ===\njava.lang.NullPointerException: boom\n--- Recent Logcat Context ---\nI Demo: tapped button',
        'crash-2': '=== Full Disk Log Native ===\nFatal signal 11 (SIGSEGV)',
      },
    );
    final watcher = AndroidCrashWatcherProvider(api);
    addTearDown(watcher.dispose);
    await watcher.refresh();

    await tester.pumpWidget(_wrapScreen(api: api, watcher: watcher));
    await tester.pumpAndSettle();

    expect(find.text('CRASH'), findsWidgets);
    expect(find.text('NATIVE'), findsOneWidget);
    expect(find.text('MainActivity.java:99'), findsWidgets);
    expect(find.textContaining('=== Full Disk Log Alpha ==='), findsOneWidget);
    expect(find.text('Includes recent Logcat context'), findsOneWidget);

    // Switch to Stack Trace only tab.
    await tester.tap(find.text('Stack Trace'));
    await tester.pumpAndSettle();
    expect(find.textContaining('=== Full Disk Log Alpha ==='), findsNothing);
    expect(find.textContaining('MainActivity.java:99'), findsWidgets);

    // Switch back to Full Log + Context tab.
    await tester.tap(find.text('Full Log + Context'));
    await tester.pumpAndSettle();

    // Filter by NATIVE kind pill.
    await tester.tap(find.text('NATIVE 1'));
    await tester.pumpAndSettle();
    expect(find.text('com.demo.alpha'), findsNothing);
    expect(find.text('com.demo.nativeapp'), findsWidgets);
    expect(find.textContaining('=== Full Disk Log Native ==='), findsOneWidget);

    // Clear filter back to All.
    await tester.tap(find.text('All 2'));
    await tester.pumpAndSettle();

    // Switch to the second record and delete via confirmation dialog.
    await tester.tap(find.text('com.demo.nativeapp').first);
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(Icons.delete_outline));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
    await tester.pumpAndSettle();

    expect(api.deletedIds, ['crash-2']);
    expect(find.text('com.demo.nativeapp'), findsNothing);
    expect(find.textContaining('=== Full Disk Log Alpha ==='), findsOneWidget);
  });
}
