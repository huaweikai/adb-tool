import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/proxy_session.dart';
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
      expect(p3g.sharedBandwidth, isTrue);

      const blackhole = ProxyThrottleProfile(
        enabled: true,
        preset: 'custom',
        dropRatePct: 100,
        dropMode: 'blackhole',
        hostMode: 'exclude',
        hostPattern: '*.cdn.test',
      );
      final bhRoundTrip = ProxyThrottleProfile.fromJson(blackhole.toJson());
      expect(bhRoundTrip.dropMode, 'blackhole');
      expect(bhRoundTrip.hostMode, 'exclude');
      expect(
        bhRoundTrip.formatCompactSummary(blackholeLabel: 'Blackhole'),
        'Blackhole',
      );

      final stats = ProxyThrottleStats.fromJson({'matched': 12, 'dropped': 3});
      expect(stats.matched, 12);
      expect(stats.dropped, 3);

      final custom = CustomThrottlePreset(
        id: 'cp_1',
        name: 'Overseas',
        profile: bhRoundTrip,
      );
      final customRT = CustomThrottlePreset.fromJson(custom.toJson());
      expect(customRT.id, 'cp_1');
      expect(customRT.name, 'Overseas');
      expect(customRT.profile.hostMode, 'exclude');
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

    testWidgets(
      'auto-selects 3G when enabling from blank, blocks empty enabled submit, and supports Turn Off',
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
                      clientTargets: const [],
                    );
                  },
                  child: const Text('OpenBlank'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenBlank'));
        await tester.pumpAndSettle();

        // Turning switch ON from blank auto-selects 3G preset
        await tester.tap(
          find.byKey(const ValueKey('proxy_throttle_enable_switch')),
        );
        await tester.pumpAndSettle();

        // Zeroing all parameters while enabled should show validation error
        await tester.enterText(
          find.byKey(const ValueKey('throttle_min_delay_field')),
          '0',
        );
        await tester.enterText(
          find.byKey(const ValueKey('throttle_max_delay_field')),
          '0',
        );
        await tester.enterText(
          find.byKey(const ValueKey('throttle_down_kbps_field')),
          '0',
        );
        await tester.enterText(
          find.byKey(const ValueKey('throttle_up_kbps_field')),
          '0',
        );
        await tester.tap(find.byKey(const ValueKey('proxy_throttle_apply_btn')));
        await tester.pumpAndSettle();
        expect(
          find.text(tr('networkProxy.throttleEmptyConfig')),
          findsOneWidget,
        );
        expect(result, isNull);

        // Selecting 3G again submits cleanly
        await tester.tap(find.byKey(const ValueKey('throttle_preset_3g')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('proxy_throttle_apply_btn')));
        await tester.pumpAndSettle();
        expect(result, isNotNull);
        expect(result!.enabled, isTrue);
        expect(result!.preset, '3g');

        // Reopen with enabled profile + unknown saved clientId -> Turn Off disables
        ProxyThrottleProfile? disabledResult;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    disabledResult = await showProxyThrottleDialog(
                      ctx,
                      initialProfile: ProxyThrottleProfile.forPreset(
                        'elevator',
                        targetClientId: 'usb:DISCONNECTED_SER',
                      ),
                      clientTargets: const [],
                    );
                  },
                  child: const Text('OpenActive'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenActive'));
        await tester.pumpAndSettle();
        expect(find.text('usb:DISCONNECTED_SER'), findsOneWidget);

        await tester.tap(find.text(tr('networkProxy.throttleDisableNow')));
        await tester.pumpAndSettle();
        expect(disabledResult, isNotNull);
        expect(disabledResult!.enabled, isFalse);
        expect(disabledResult!.preset, 'off');
      },
    );

    testWidgets(
      'supports blackhole mode, shared bandwidth, exclude host mode, and custom presets',
      (tester) async {
        tester.view.physicalSize = const Size(900, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyThrottleProfile? result;
        final savedPresets = <CustomThrottlePreset>[];
        final deletedIds = <String>[];

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyThrottleDialog(
                      ctx,
                      initialProfile: ProxyThrottleProfile.forPreset('elevator'),
                      clientTargets: const [],
                      customPresets: [
                        CustomThrottlePreset(
                          id: 'cp_existing',
                          name: 'Saved 2G',
                          profile: ProxyThrottleProfile.forPreset('2g'),
                        ),
                      ],
                      onSaveCustomPreset: savedPresets.add,
                      onDeleteCustomPreset: deletedIds.add,
                    );
                  },
                  child: const Text('OpenAdvanced'),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('OpenAdvanced'));
        await tester.pumpAndSettle();

        // Existing custom preset renders
        expect(find.text('Saved 2G'), findsOneWidget);

        // Select Blackhole drop mode and Exclude host mode
        await tester.ensureVisible(
          find.byKey(const ValueKey('throttle_drop_mode_blackhole')),
        );
        await tester.tap(
          find.byKey(const ValueKey('throttle_drop_mode_blackhole')),
        );
        await tester.pumpAndSettle();

        await tester.ensureVisible(
          find.byKey(const ValueKey('throttle_host_mode_exclude')),
        );
        await tester.tap(
          find.byKey(const ValueKey('throttle_host_mode_exclude')),
        );
        await tester.pumpAndSettle();

        await tester.enterText(
          find.byKey(const ValueKey('throttle_host_pattern_field')),
          '*.analytics.local',
        );

        // Save current settings as a custom preset
        await tester.ensureVisible(
          find.byKey(const ValueKey('throttle_save_custom_preset_btn')),
        );
        await tester.tap(
          find.byKey(const ValueKey('throttle_save_custom_preset_btn')),
        );
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('throttle_custom_preset_name_field')),
          'QA Blackhole',
        );
        await tester.tap(
          find.byKey(const ValueKey('throttle_custom_preset_save_confirm_btn')),
        );
        await tester.pumpAndSettle();
        expect(savedPresets.length, 1);
        expect(savedPresets.first.name, 'QA Blackhole');
        expect(savedPresets.first.profile.dropMode, 'blackhole');
        expect(savedPresets.first.profile.hostMode, 'exclude');

        // Apply dialog
        await tester.tap(find.byKey(const ValueKey('proxy_throttle_apply_btn')));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.dropMode, 'blackhole');
        expect(result!.hostMode, 'exclude');
        expect(result!.sharedBandwidth, isTrue);
        expect(result!.hostPattern, '*.analytics.local');
        expect(deletedIds, isEmpty);
      },
    );
  });

  group('ProxySession.isThrottled', () {
    test('identifies throttled sessions without conflating pure mock rules', () {
      ProxySession buildSession({
        required bool isMocked,
        String? matchedRule,
      }) {
        return ProxySession(
          id: '1',
          timestamp: 0,
          method: 'GET',
          url: 'https://example.com',
          host: 'example.com',
          path: '/',
          scheme: 'https',
          statusCode: 200,
          statusText: 'OK',
          durationMs: 10,
          reqHeaders: const {},
          reqBody: '',
          reqSize: 0,
          respHeaders: const {},
          respBody: '',
          respSize: 0,
          isMocked: isMocked,
          matchedRule: matchedRule,
          clientIP: '127.0.0.1',
        );
      }

      expect(
        buildSession(isMocked: false, matchedRule: 'Throttle (Drop)').isThrottled,
        isTrue,
      );
      expect(
        buildSession(isMocked: true, matchedRule: 'Rewrite A, Throttle (3G)')
            .isThrottled,
        isTrue,
      );
      expect(
        buildSession(isMocked: true, matchedRule: 'My Mock Rule').isThrottled,
        isFalse,
      );
      expect(buildSession(isMocked: false).isThrottled, isFalse);
    });
  });
}
