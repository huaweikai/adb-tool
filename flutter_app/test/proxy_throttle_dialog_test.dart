import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/proxy_throttle.dart';
import 'package:adb_tool/widgets/proxy_throttle_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late String prevLang;

  setUp(() {
    prevLang = currentLang;
    setLang('en');
  });

  tearDown(() {
    setLang(prevLang);
  });

  group('ProxyThrottleProfile', () {
    test('serializes and formats compact summary for presets', () {
      final p3g = ProxyThrottleProfile.forPreset('3g');
      final roundTrip = ProxyThrottleProfile.fromJson(p3g.toJson());
      expect(roundTrip.enabled, isTrue);
      expect(roundTrip.minDelayMs, 300);
      expect(roundTrip.maxDelayMs, 800);
      expect(roundTrip.downloadKbps, 200);
      expect(roundTrip.uploadKbps, 100);
      expect(
        roundTrip.formatCompactSummary(),
        '300~800ms · ↓200KB/s · ↑100KB/s',
      );

      final fixed = ProxyThrottleProfile.forPreset('slow_fixed');
      expect(fixed.formatCompactSummary(), '1000ms');

      final offline = ProxyThrottleProfile.forPreset('offline');
      expect(offline.formatCompactSummary(offlineLabel: 'Offline'), 'Offline');
    });
  });

  group('ProxyThrottleDialog widget', () {
    testWidgets(
      'selects preset, validates delay range, and submits custom profile',
      (tester) async {
        tester.view.physicalSize = const Size(900, 760);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyThrottleProfile? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyThrottleDialog(
                      ctx,
                      initialProfile: const ProxyThrottleProfile(),
                      clientTargets: const [
                        ThrottleClientTargetOption(
                          id: 'usb:SER_1',
                          label: 'Pixel 8',
                        ),
                        ThrottleClientTargetOption(
                          id: 'local',
                          label: 'Local PC',
                        ),
                      ],
                    );
                  },
                  child: const Text('Open'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Open'));
        await tester.pumpAndSettle();

        // Tap 3G preset
        await tester.tap(find.byKey(const ValueKey('throttle_preset_3g')));
        await tester.pumpAndSettle();

        // Enter invalid range (min > max) -> should show validation error
        await tester.enterText(
          find.byKey(const ValueKey('throttle_min_delay_field')),
          '2000',
        );
        await tester.enterText(
          find.byKey(const ValueKey('throttle_max_delay_field')),
          '500',
        );
        await tester.tap(find.byKey(const ValueKey('proxy_throttle_apply_btn')));
        await tester.pumpAndSettle();
        expect(
          find.text('Max delay cannot be smaller than min delay'),
          findsOneWidget,
        );
        expect(result, isNull);

        // Fix max delay and host pattern, then submit
        await tester.enterText(
          find.byKey(const ValueKey('throttle_max_delay_field')),
          '2500',
        );
        await tester.enterText(
          find.byKey(const ValueKey('throttle_down_kbps_field')),
          '120',
        );
        await tester.enterText(
          find.byKey(const ValueKey('throttle_host_pattern_field')),
          '*.example.com',
        );
        await tester.tap(find.byKey(const ValueKey('proxy_throttle_apply_btn')));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.enabled, isTrue);
        expect(result!.preset, 'custom');
        expect(result!.minDelayMs, 2000);
        expect(result!.maxDelayMs, 2500);
        expect(result!.downloadKbps, 120);
        expect(result!.hostPattern, '*.example.com');
      },
    );

    testWidgets('renders cleanly without overflow at narrow 460x640 window',
        (tester) async {
      tester.view.physicalSize = const Size(460, 640);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ProxyThrottleDialog(
              initialProfile: ProxyThrottleProfile.forPreset('elevator'),
              clientTargets: const [
                ThrottleClientTargetOption(id: 'usb:SER_1', label: 'Pixel 8'),
              ],
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });
}
