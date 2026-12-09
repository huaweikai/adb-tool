import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/models/device.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/providers/mirror_state_provider.dart';
import 'package:adb_tool/providers/scrcpy_record_state_provider.dart';
import 'package:adb_tool/providers/scrcpy_settings_provider.dart';
import 'package:adb_tool/screens/screen_mirror_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';

class _FakeScrcpyApiClient extends ApiClient {
  final List<Device> fakeDevices;
  int scrcpyStatusCalls = 0;
  int scrcpyRecordingStatusCalls = 0;
  ScrcpyStatus nextMirrorStatus = ScrcpyStatus.stopped;
  ScrcpyRecordStatus nextRecordStatus = ScrcpyRecordStatus.stopped;

  _FakeScrcpyApiClient({required this.fakeDevices})
      : super('http://127.0.0.1:9876');

  @override
  Future<bool> isReady() async => true;

  @override
  Future<List<Device>> getDevices() async => fakeDevices;

  @override
  Future<ScrcpyStatus> scrcpyStatus({String? serial}) async {
    scrcpyStatusCalls++;
    return nextMirrorStatus;
  }

  @override
  Future<ScrcpyRecordStatus> scrcpyRecordingStatus({String? serial}) async {
    scrcpyRecordingStatusCalls++;
    return nextRecordStatus;
  }
}

void main() {
  test('MirrorStateProvider & ScrcpyRecordStateProvider skip refresh when offline',
      () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    final api = _FakeScrcpyApiClient(fakeDevices: const []);
    final devices = DeviceProvider(db: db);
    addTearDown(devices.dispose);
    await devices.refresh(api);

    final mirror = MirrorStateProvider(api, devices);
    addTearDown(mirror.dispose);
    final record = ScrcpyRecordStateProvider(api, devices);
    addTearDown(record.dispose);

    await mirror.refresh('EMULATOR36X6X11X0');
    await record.refresh(serial: 'EMULATOR36X6X11X0');

    expect(api.scrcpyStatusCalls, 0);
    expect(api.scrcpyRecordingStatusCalls, 0);
  });

  testWidgets(
      'ScreenMirrorScreen skips offline polls and does not throw after deactivate/unmount',
      (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);

    final onlineDevice = Device(
      serial: 'emulator-5554',
      hardwareSerial: 'EMULATOR36X6X11X0',
      state: 'device',
      model: 'Pixel_8',
      brand: 'google',
    );
    final api = _FakeScrcpyApiClient(fakeDevices: [onlineDevice]);
    final devices = DeviceProvider(db: db);
    addTearDown(devices.dispose);
    await devices.refresh(api);

    final mirror = MirrorStateProvider(api, devices);
    addTearDown(mirror.dispose);
    final record = ScrcpyRecordStateProvider(api, devices);
    addTearDown(record.dispose);
    final settings = ScrcpySettingsProvider(db: db);
    addTearDown(settings.dispose);
    final locale = LocaleProvider();
    addTearDown(locale.dispose);

    Widget buildHost({required bool showMirror}) {
      return MultiProvider(
        providers: [
          Provider<ApiClient>.value(value: api),
          ChangeNotifierProvider<DeviceProvider>.value(value: devices),
          ChangeNotifierProvider<MirrorStateProvider>.value(value: mirror),
          ChangeNotifierProvider<ScrcpyRecordStateProvider>.value(
            value: record,
          ),
          ChangeNotifierProvider<ScrcpySettingsProvider>.value(
            value: settings,
          ),
          ChangeNotifierProvider<LocaleProvider>.value(value: locale),
          Provider<DeviceSerialScope>.value(
            value: const DeviceSerialScope('EMULATOR36X6X11X0'),
          ),
          Provider<DeviceScreenActiveScope>.value(
            value: const DeviceScreenActiveScope(true),
          ),
        ],
        child: MaterialApp(
          home: Scaffold(
            body: showMirror ? const ScreenMirrorScreen() : const SizedBox(),
          ),
        ),
      );
    }

    await tester.pumpWidget(buildHost(showMirror: true));
    await tester.pump();
    final initialCalls = api.scrcpyStatusCalls;
    expect(initialCalls, greaterThan(0));

    // Device goes offline while ScreenMirrorScreen is still mounted.
    api.fakeDevices.clear();
    await devices.refresh(api);
    await tester.pump(const Duration(seconds: 3));

    // Poll ticks must skip offline device instead of triggering DeviceOfflineException.
    expect(api.scrcpyStatusCalls, initialCalls);
    expect(api.scrcpyRecordingStatusCalls, 0);

    // Unmount ScreenMirrorScreen while timer had been active; advancing time
    // must never trigger "Looking up a deactivated widget's ancestor is unsafe".
    await tester.pumpWidget(buildHost(showMirror: false));
    await tester.pump(const Duration(seconds: 4));

    expect(tester.takeException(), isNull);
  });
}
