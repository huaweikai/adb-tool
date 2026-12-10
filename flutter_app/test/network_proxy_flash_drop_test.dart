import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/mock_rule.dart';
import 'package:adb_tool/models/proxy_passthrough.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/models/proxy_throttle.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/screens/network_proxy_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeFlashDropApiClient extends ApiClient {
  _FakeFlashDropApiClient({
    required ProxyThrottleProfile initialThrottle,
    this.failRestoreAttempts = 1,
    this.failPresets = const {},
    this.loseOfflineAcknowledgement = false,
  })  : currentThrottle = initialThrottle,
        super('http://127.0.0.1:9876');

  ProxyThrottleProfile currentThrottle;
  int failRestoreAttempts;
  Set<String> failPresets;
  final bool loseOfflineAcknowledgement;
  int setThrottleCalls = 0;
  int failedRestoreCount = 0;
  final List<ProxyThrottleProfile> savedHistory = [];
  var passthroughSettings = const ProxyPassthroughSettings();
  bool proxyRunning = false;
  bool loseCertificateVerificationAcknowledgement = false;

  @override
  Future<ProxyServerStatus> getProxyStatus() async {
    return ProxyServerStatus(
      running: proxyRunning,
      port: 8899,
      lanIps: const ['127.0.0.1'],
      sessionCount: 0,
      ruleCount: 0,
      throttle: currentThrottle,
      throttleStats: const ProxyThrottleStats(),
    );
  }

  @override
  Future<List<MockRule>> getMockRules() async => const [];

  @override
  Future<ProxyPassthroughSettings> getPassthroughSettings() async =>
      passthroughSettings;

  @override
  Future<ProxyPassthroughSettings> setDecryptSelected(bool value) async {
    return passthroughSettings = ProxyPassthroughSettings(
      decryptSelected: value,
      verifyTargetCertificate: passthroughSettings.verifyTargetCertificate,
    );
  }

  @override
  Future<ProxyPassthroughSettings> setVerifyTargetCertificate(bool value) async {
    passthroughSettings = ProxyPassthroughSettings(
      hosts: passthroughSettings.hosts,
      decryptSelected: passthroughSettings.decryptSelected,
      verifyTargetCertificate: value,
    );
    if (loseCertificateVerificationAcknowledgement) {
      throw Exception('lost certificate verification acknowledgement');
    }
    return passthroughSettings;
  }

  @override
  Future<List<ProxySession>> getProxySessions({
    String? filter,
    int limit = 200,
  }) async =>
      const [];

  @override
  Future<SystemProxyStatus> getSystemProxyStatus() async =>
      const SystemProxyStatus();

  @override
  Future<ProxyCaInfo> getProxyCaInfo() async => const ProxyCaInfo(
        id: 'default',
        name: 'Default CA',
        commonName: 'ADB Tool CA',
        organization: 'ADB Tool',
        notBefore: '',
        notAfter: '',
        sha256Fingerprint: '',
        isCustom: false,
        isDefault: true,
        active: true,
        createdAt: 0,
      );

  @override
  Future<ProxyThrottleProfile> setProxyThrottle(
    ProxyThrottleProfile profile,
  ) async {
    setThrottleCalls++;
    if (failPresets.contains(profile.preset)) {
      throw Exception('forced save failure for preset ${profile.preset}');
    }
    final isRestoreCall = profile.preset != 'offline';
    if (isRestoreCall && failedRestoreCount < failRestoreAttempts) {
      failedRestoreCount++;
      throw Exception('transient restore failure #$failedRestoreCount');
    }
    currentThrottle = profile;
    savedHistory.add(profile);
    if (profile.preset == 'offline' && loseOfflineAcknowledgement) {
      throw Exception('offline saved but response lost');
    }
    return profile;
  }
}

Widget _wrapProxyScreen({
  required ApiClient api,
  required DeviceProvider deviceProvider,
  required LocaleProvider localeProvider,
}) {
  return MultiProvider(
    providers: [
      Provider<ApiClient>.value(value: api),
      ChangeNotifierProvider<DeviceProvider>.value(value: deviceProvider),
      ChangeNotifierProvider<LocaleProvider>.value(value: localeProvider),
      Provider<DeviceScreenActiveScope>.value(
        value: const DeviceScreenActiveScope(true),
      ),
    ],
    child: const MaterialApp(
      home: Scaffold(body: NetworkProxyScreen()),
    ),
  );
}

void main() {
  late String prevLang;

  setUp(() {
    prevLang = currentLang;
    setLang('en');
    SharedPreferences.setMockInitialValues(const {});
  });

  tearDown(() {
    setLang(prevLang);
  });

  testWidgets('SSL passthrough dialog scrolls saved rules and switches modes',
      (tester) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final deviceProvider = DeviceProvider(db: db);
    final localeProvider = LocaleProvider();
    final api = _FakeFlashDropApiClient(
      initialThrottle: const ProxyThrottleProfile(),
    )..passthroughSettings = ProxyPassthroughSettings(
        hosts: List.generate(12, (index) => 'api$index.example.com'),
      );
    addTearDown(() async {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
      deviceProvider.dispose();
      localeProvider.dispose();
      await db.close();
    });

    await tester.pumpWidget(_wrapProxyScreen(
      api: api,
      deviceProvider: deviceProvider,
      localeProvider: localeProvider,
    ));
    await tester.pumpAndSettle();
    await tester.tap(find.text('${tr('networkProxy.passthroughBtn')} (12)'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('api0.example.com'), findsOneWidget);
    final verifySwitch = find.widgetWithText(
      SwitchListTile,
      tr('networkProxy.verifyTargetCertificate'),
    );
    expect(tester.widget<SwitchListTile>(verifySwitch).value, isFalse);
    api.loseCertificateVerificationAcknowledgement = true;
    await tester.tap(verifySwitch);
    await tester.pumpAndSettle();
    expect(api.passthroughSettings.verifyTargetCertificate, isTrue);
    expect(tester.widget<SwitchListTile>(verifySwitch).value, isTrue);
    final rules = find.descendant(
      of: find.byType(AlertDialog),
      matching: find.byType(ListView),
    );
    await tester.drag(rules, const Offset(0, -650));
    await tester.pumpAndSettle();
    expect(find.text('api11.example.com').hitTestable(), findsOneWidget);
    expect(find.text(tr('networkProxy.passthroughImport')), findsOneWidget);

    await tester.tap(find.byType(DropdownButton<bool>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(tr('networkProxy.decryptSelectedMode')).last);
    await tester.pumpAndSettle();

    expect(api.passthroughSettings.decryptSelected, isTrue);
    expect(tester.widget<SwitchListTile>(verifySwitch).value, isTrue);
    expect(
      find.text(tr('networkProxy.decryptSelectedEmpty')),
      findsOneWidget,
    );
    await tester.tap(find.text(tr('networkProxy.close')));
    await tester.pumpAndSettle();
    expect(find.text('${tr('networkProxy.decryptHostsBtn')} (0)'), findsOneWidget);

    api.proxyRunning = true;
    await tester.tap(find.text('${tr('networkProxy.decryptHostsBtn')} (0)'));
    await tester.pumpAndSettle();
    expect(tester.widget<SwitchListTile>(verifySwitch).onChanged, isNull);
    expect(find.textContaining(tr('networkProxy.verifyTargetCertificateLocked')), findsOneWidget);
    expect(find.textContaining(tr('networkProxy.verifyTargetCertificateIpLimit')), findsOneWidget);
    await tester.tap(find.text(tr('networkProxy.close')));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'retries flash drop restoration after a transient API failure so proxy does not stay offline',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final deviceProvider = DeviceProvider(db: db);
      final localeProvider = LocaleProvider();
      final initialProfile = ProxyThrottleProfile.forPreset('3g');
      final api = _FakeFlashDropApiClient(
        initialThrottle: initialProfile,
        failRestoreAttempts: 1,
      );

      addTearDown(() async {
        deviceProvider.dispose();
        localeProvider.dispose();
        await db.close();
      });

      await tester.pumpWidget(
        _wrapProxyScreen(
          api: api,
          deviceProvider: deviceProvider,
          localeProvider: localeProvider,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Trigger 5s flash drop from the quick menu
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttleFlashDrop5s')));
      await tester.pumpAndSettle();

      expect(api.currentThrottle.preset, 'offline');
      expect(api.currentThrottle.dropRatePct, 100);

      // Elapse 5 seconds: countdown finishes, first restore attempt fails once
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(api.failedRestoreCount, 1);
      expect(api.currentThrottle.preset, 'offline');

      // Elapse 2 more seconds: automatic retry fires and restores original 3G profile
      await tester.pump(const Duration(seconds: 2));
      await tester.pump();
      expect(api.currentThrottle.preset, '3g');
      expect(api.currentThrottle.dropRatePct, 0);
      expect(api.currentThrottle.enabled, isTrue);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'cancels pending flash drop retry if user manually applies another throttle profile',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final deviceProvider = DeviceProvider(db: db);
      final localeProvider = LocaleProvider();
      final api = _FakeFlashDropApiClient(
        initialThrottle: const ProxyThrottleProfile(),
        failRestoreAttempts: 1,
      );

      addTearDown(() async {
        deviceProvider.dispose();
        localeProvider.dispose();
        await db.close();
      });

      await tester.pumpWidget(
        _wrapProxyScreen(
          api: api,
          deviceProvider: deviceProvider,
          localeProvider: localeProvider,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Start 5s flash drop
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttleFlashDrop5s')));
      await tester.pumpAndSettle();
      expect(api.currentThrottle.preset, 'offline');

      // Countdown ends -> first restore fails -> retry timer scheduled for +1s
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(api.failedRestoreCount, 1);

      // Before retry fires, user manually selects 2G preset
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttlePreset2g')));
      await tester.pumpAndSettle();
      expect(api.currentThrottle.preset, '2g');

      // Advance past retry window: stale flash-drop retry must NOT overwrite 2G
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(api.currentThrottle.preset, '2g');

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'preserves flash drop auto-restore when a manual profile switch during countdown fails',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final deviceProvider = DeviceProvider(db: db);
      final localeProvider = LocaleProvider();
      final api = _FakeFlashDropApiClient(
        initialThrottle: const ProxyThrottleProfile(),
        failRestoreAttempts: 0,
        failPresets: const {'2g'},
      );

      addTearDown(() async {
        deviceProvider.dispose();
        localeProvider.dispose();
        await db.close();
      });

      await tester.pumpWidget(
        _wrapProxyScreen(
          api: api,
          deviceProvider: deviceProvider,
          localeProvider: localeProvider,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // Start 5s flash drop
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttleFlashDrop5s')));
      await tester.pumpAndSettle();
      expect(api.currentThrottle.preset, 'offline');
      expect(api.currentThrottle.dropRatePct, 100);

      // Advance 2s into countdown, then attempt manual switch to 2G which fails
      await tester.pump(const Duration(seconds: 2));
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttlePreset2g')));
      await tester.pumpAndSettle();

      // Still offline because 2G save failed
      expect(api.currentThrottle.preset, 'offline');

      // Advance past the remaining 3s countdown: flash drop MUST still auto-restore
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(api.currentThrottle.enabled, isFalse);
      expect(api.currentThrottle.dropRatePct, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  testWidgets(
    'preserves original flash drop auto-restore when starting a second flash drop fails',
    (tester) async {
      tester.view.physicalSize = const Size(1400, 900);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(() {
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      });

      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final deviceProvider = DeviceProvider(db: db);
      final localeProvider = LocaleProvider();
      final api = _FakeFlashDropApiClient(
        initialThrottle: ProxyThrottleProfile.forPreset('3g'),
        failRestoreAttempts: 0,
      );

      addTearDown(() async {
        deviceProvider.dispose();
        localeProvider.dispose();
        await db.close();
      });

      await tester.pumpWidget(
        _wrapProxyScreen(
          api: api,
          deviceProvider: deviceProvider,
          localeProvider: localeProvider,
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 50));

      // 1. Start 5s flash drop (succeeds)
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttleFlashDrop5s')));
      await tester.pumpAndSettle();
      expect(api.currentThrottle.preset, 'offline');
      expect(api.currentThrottle.dropRatePct, 100);

      // 2. Advance 2s, then force subsequent offline saves to fail and tap 10s flash drop
      await tester.pump(const Duration(seconds: 2));
      api.failPresets = const {'offline'};
      await tester.tap(
        find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text(tr('networkProxy.throttleFlashDrop10s')));
      await tester.pumpAndSettle();

      // Still offline after failed 10s extension
      expect(api.currentThrottle.preset, 'offline');

      // 3. Advance past the remaining 3s of the original 5s flash drop:
      // original timer and restoreProfile MUST remain intact and restore 3G.
      await tester.pump(const Duration(seconds: 4));
      await tester.pump();
      expect(api.currentThrottle.preset, '3g');
      expect(api.currentThrottle.dropRatePct, 0);

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );

  for (final changeProfile in [false, true]) {
    testWidgets(
      changeProfile
          ? 'leaves a newer profile in place after a lost flash drop response'
          : 'restores the old profile after a lost flash drop response',
      (tester) async {
        tester.view.physicalSize = const Size(1400, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final deviceProvider = DeviceProvider(db: db);
        final localeProvider = LocaleProvider();
        final api = _FakeFlashDropApiClient(
          initialThrottle: ProxyThrottleProfile.forPreset('3g'),
          failRestoreAttempts: 0,
          loseOfflineAcknowledgement: true,
        );
        addTearDown(() async {
          deviceProvider.dispose();
          localeProvider.dispose();
          await db.close();
        });

        await tester.pumpWidget(
          _wrapProxyScreen(
            api: api,
            deviceProvider: deviceProvider,
            localeProvider: localeProvider,
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('network_proxy_throttle_quick_menu')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text(tr('networkProxy.throttleFlashDrop5s')));
        await tester.pumpAndSettle();
        expect(api.currentThrottle.preset, 'offline');

        if (changeProfile) {
          api.currentThrottle = ProxyThrottleProfile.forPreset('2g');
        }
        await tester.pump(const Duration(seconds: 6));
        await tester.pumpAndSettle();

        expect(api.currentThrottle.preset, changeProfile ? '2g' : '3g');
        expect(api.setThrottleCalls, changeProfile ? 1 : 2);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );
  }
}
