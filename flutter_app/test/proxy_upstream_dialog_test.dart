import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/mock_rule.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/models/proxy_throttle.dart';
import 'package:adb_tool/models/proxy_upstream.dart';
import 'package:adb_tool/providers/device_provider.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/screens/network_proxy_screen.dart';
import 'package:adb_tool/services/api_client.dart';
import 'package:adb_tool/widgets/proxy_upstream_dialog.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeUpstreamApiClient extends ApiClient {
  _FakeUpstreamApiClient({
    required this.sysStatus,
  }) : super('http://127.0.0.1:9876');

  SystemProxyStatus sysStatus;
  ProxyUpstreamConfig upstream = const ProxyUpstreamConfig();
  bool running = true;
  bool? lastChainUpstreamArg;
  int disableSysProxyCalls = 0;

  @override
  Future<ProxyServerStatus> getProxyStatus() async {
    return ProxyServerStatus(
      running: running,
      port: 8899,
      lanIps: const ['127.0.0.1'],
      sessionCount: 0,
      ruleCount: 0,
      throttle: const ProxyThrottleProfile(),
      throttleStats: const ProxyThrottleStats(),
      upstream: upstream,
    );
  }

  @override
  Future<List<MockRule>> getMockRules() async => const [];

  @override
  Future<List<String>> getPassthroughHosts() async => const [];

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
  Future<SystemProxyStatus> getSystemProxyStatus() async => sysStatus;

  @override
  Future<SystemProxyStatus> enableSystemProxy({
    bool chainUpstream = false,
  }) async {
    lastChainUpstreamArg = chainUpstream;
    if (chainUpstream && sysStatus.originalProxy.isNotEmpty) {
      upstream = const ProxyUpstreamConfig(
        enabled: true,
        scheme: 'http',
        host: '127.0.0.1',
        port: 7890,
        bypassLocal: true,
        autoChained: true,
      );
    }
    sysStatus = SystemProxyStatus(
      supported: true,
      enabled: true,
      managedByTool: true,
      host: '127.0.0.1',
      port: 8899,
      serviceName: 'Wi-Fi',
      currentProxy: '127.0.0.1:8899',
      originalProxy: sysStatus.originalProxy,
      platform: 'darwin',
      caTrusted: true,
    );
    return sysStatus;
  }

  @override
  Future<SystemProxyStatus> disableSystemProxy() async {
    disableSysProxyCalls++;
    if (upstream.autoChained) {
      upstream = const ProxyUpstreamConfig();
    }
    sysStatus = SystemProxyStatus(
      supported: true,
      enabled: false,
      managedByTool: false,
      host: '127.0.0.1',
      port: 8899,
      serviceName: 'Wi-Fi',
      currentProxy: '127.0.0.1:7890',
      originalProxy: 'http://127.0.0.1:7890',
      platform: 'darwin',
      caTrusted: true,
    );
    return sysStatus;
  }

  @override
  Future<List<ProxyUpstreamCandidate>> detectProxyUpstreams() async =>
      const [];

  @override
  Future<ProxyUpstreamConfig> setProxyUpstream(
    ProxyUpstreamConfig config,
  ) async {
    upstream = config;
    return config;
  }

  @override
  Future<ProxyUpstreamTestResult> testProxyUpstream(
    ProxyUpstreamConfig config,
  ) async {
    return const ProxyUpstreamTestResult(reachable: true, latencyMs: 3);
  }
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

  group('ProxyUpstreamConfig', () {
    test('serializes and formats display/compact labels', () {
      const cfg = ProxyUpstreamConfig(
        enabled: true,
        scheme: 'socks5',
        host: '127.0.0.1',
        port: 7891,
        bypassHosts: '*.internal',
        bypassLocal: true,
      );
      final rt = ProxyUpstreamConfig.fromJson(cfg.toJson());
      expect(rt.enabled, isTrue);
      expect(rt.scheme, 'socks5');
      expect(rt.host, '127.0.0.1');
      expect(rt.port, 7891);
      expect(rt.bypassHosts, '*.internal');
      expect(rt.displayAddress, 'socks5://127.0.0.1:7891');
      expect(rt.compactLabel, 'socks5://127.0.0.1:7891');

      const httpCfg = ProxyUpstreamConfig(
        enabled: true,
        scheme: 'http',
        host: '127.0.0.1',
        port: 7890,
      );
      expect(httpCfg.compactLabel, '127.0.0.1:7890');

      const splitCfg = ProxyUpstreamConfig(
        enabled: true,
        scheme: 'http',
        host: '127.0.0.1',
        port: 8443,
        httpEndpoint: ProxyUpstreamEndpoint(
          scheme: 'http',
          host: '127.0.0.1',
          port: 8080,
        ),
        httpsEndpoint: ProxyUpstreamEndpoint(
          scheme: 'http',
          host: '127.0.0.1',
          port: 8443,
        ),
      );
      expect(
        splitCfg.displayAddress,
        'http=http://127.0.0.1:8080; https=http://127.0.0.1:8443',
      );
      expect(splitCfg.compactLabel, '127.0.0.1:8080 / 127.0.0.1:8443');
    });
  });

  group('ProxyUpstreamDialog widget', () {
    testWidgets(
      'auto-detects local proxy, fills candidate, tests connectivity, guards self-loop, and submits',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyUpstreamConfig? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyUpstreamDialog(
                      ctx,
                      initialConfig: const ProxyUpstreamConfig(),
                      selfProxyPort: 8899,
                      onDetect: () async => const [
                        ProxyUpstreamCandidate(
                          scheme: 'http',
                          host: '127.0.0.1',
                          port: 7890,
                          source: 'system_proxy',
                          label: 'System Proxy (Wi-Fi)',
                          reachable: true,
                        ),
                      ],
                      onTest: (_) async => const ProxyUpstreamTestResult(
                        reachable: true,
                        latencyMs: 3,
                      ),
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

        // Detected candidate is rendered
        expect(find.text('http://127.0.0.1:7890'), findsOneWidget);

        // Tap "Use" fills host & port and turns on enable switch
        await tester.tap(
          find.byKey(const ValueKey('upstream_candidate_127.0.0.1_7890')),
        );
        await tester.pumpAndSettle();

        // Test connection shows latency
        await tester.tap(find.byKey(const ValueKey('upstream_test_btn')));
        await tester.pumpAndSettle();
        expect(find.text('Reachable (3 ms)'), findsOneWidget);

        // Self-loop port 8899 is rejected with clear error
        await tester.enterText(
          find.byKey(const ValueKey('upstream_port_field')),
          '8899',
        );
        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();
        expect(result, isNull);
        expect(find.textContaining('8899'), findsWidgets);

        // Restore valid port 7890 and submit
        await tester.enterText(
          find.byKey(const ValueKey('upstream_port_field')),
          '7890',
        );
        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.enabled, isTrue);
        expect(result!.scheme, 'http');
        expect(result!.host, '127.0.0.1');
        expect(result!.port, 7890);
        expect(result!.bypassLocal, isTrue);
      },
    );

    testWidgets('renders cleanly at narrow 460x640 window without overflow',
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
            body: ProxyUpstreamDialog(
              initialConfig: const ProxyUpstreamConfig(
                enabled: true,
                scheme: 'http',
                host: '127.0.0.1',
                port: 7890,
                autoChained: true,
              ),
              selfProxyPort: 8899,
              onDetect: () async => const [],
              onTest: (_) async =>
                  const ProxyUpstreamTestResult(reachable: true, latencyMs: 2),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets(
      'clears previous credentials immediately when clicking Use on a different candidate',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyUpstreamConfig? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyUpstreamDialog(
                      ctx,
                      initialConfig: const ProxyUpstreamConfig(
                        enabled: true,
                        scheme: 'https',
                        host: 'corp-proxy.example.com',
                        port: 8443,
                        username: 'alice',
                        password: 'super-secret@password',
                      ),
                      selfProxyPort: 8899,
                      onDetect: () async => const [
                        ProxyUpstreamCandidate(
                          scheme: 'http',
                          host: '127.0.0.1',
                          port: 7890,
                          source: 'local_port',
                          label: 'Clash (7890)',
                          reachable: true,
                        ),
                      ],
                      onTest: (_) async => const ProxyUpstreamTestResult(
                        reachable: true,
                        latencyMs: 2,
                      ),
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

        // Click "Use" on a different candidate endpoint
        await tester.tap(
          find.byKey(const ValueKey('upstream_candidate_127.0.0.1_7890')),
        );
        await tester.pumpAndSettle();

        // Notice is shown indicating credentials were cleared
        expect(
          find.byKey(const ValueKey('upstream_creds_cleared_notice')),
          findsOneWidget,
        );

        // Apply submits without old credentials
        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.host, '127.0.0.1');
        expect(result!.port, 7890);
        expect(result!.username, isEmpty);
        expect(result!.password, isEmpty);
      },
    );

    testWidgets(
      'requires explicit confirmation when manually changing endpoint with existing credentials',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyUpstreamConfig? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyUpstreamDialog(
                      ctx,
                      initialConfig: const ProxyUpstreamConfig(
                        enabled: true,
                        scheme: 'http',
                        host: 'corp-proxy.example.com',
                        port: 8080,
                        username: 'alice',
                        password: 'old-password',
                      ),
                      selfProxyPort: 8899,
                      onDetect: () async => const [],
                      onTest: (_) async => const ProxyUpstreamTestResult(
                        reachable: true,
                        latencyMs: 2,
                      ),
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

        // Manually change host without touching credentials
        await tester.enterText(
          find.byKey(const ValueKey('upstream_host_field')),
          'other-proxy.local',
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();

        // Confirmation dialog appears before sending old credentials
        expect(
          find.byKey(const ValueKey('upstream_cred_reuse_dialog')),
          findsOneWidget,
        );
        expect(result, isNull);

        // Choose "Clear Credentials & Continue"
        await tester.tap(
          find.byKey(const ValueKey('upstream_cred_reuse_clear')),
        );
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.host, 'other-proxy.local');
        expect(result!.username, isEmpty);
        expect(result!.password, isEmpty);
      },
    );

    testWidgets(
      'editing only username after host change still guards untouched old password and preserves new username on clear',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyUpstreamConfig? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyUpstreamDialog(
                      ctx,
                      initialConfig: const ProxyUpstreamConfig(
                        enabled: true,
                        scheme: 'http',
                        host: 'corp-proxy.example.com',
                        port: 8080,
                        username: 'alice',
                        password: 'old-secret-password',
                      ),
                      selfProxyPort: 8899,
                      onDetect: () async => const [],
                      onTest: (_) async => const ProxyUpstreamTestResult(
                        reachable: true,
                        latencyMs: 2,
                      ),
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

        // Change host and edit ONLY username (leave old password untouched)
        await tester.enterText(
          find.byKey(const ValueKey('upstream_host_field')),
          'new-proxy.local',
        );
        await tester.enterText(
          find.byKey(const ValueKey('upstream_user_field')),
          'bob',
        );
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();

        // Still prompts because old password belonged to corp-proxy.example.com
        expect(
          find.byKey(const ValueKey('upstream_cred_reuse_dialog')),
          findsOneWidget,
        );
        expect(result, isNull);

        await tester.tap(
          find.byKey(const ValueKey('upstream_cred_reuse_clear')),
        );
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.host, 'new-proxy.local');
        expect(result!.username, 'bob');
        expect(result!.password, isEmpty);
      },
    );

    testWidgets(
      'saving disabled after changing endpoint still guards stale credentials',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyUpstreamConfig? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyUpstreamDialog(
                      ctx,
                      initialConfig: const ProxyUpstreamConfig(
                        enabled: true,
                        scheme: 'http',
                        host: 'corp-proxy.example.com',
                        port: 8080,
                        username: 'alice',
                        password: 'old-password',
                      ),
                      selfProxyPort: 8899,
                      onDetect: () async => const [],
                      onTest: (_) async => const ProxyUpstreamTestResult(
                        reachable: true,
                        latencyMs: 2,
                      ),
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

        await tester.enterText(
          find.byKey(const ValueKey('upstream_host_field')),
          'other-proxy.local',
        );
        await tester.tap(find.byKey(const ValueKey('upstream_enable_switch')));
        await tester.pumpAndSettle();

        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('upstream_cred_reuse_dialog')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('upstream_cred_reuse_clear')),
        );
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.enabled, isFalse);
        expect(result!.host, 'other-proxy.local');
        expect(result!.username, isEmpty);
        expect(result!.password, isEmpty);
      },
    );

    testWidgets(
      'preserves auto-chained split HTTP/HTTPS routes when editing only bypass list',
      (tester) async {
        tester.view.physicalSize = const Size(960, 820);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        ProxyUpstreamConfig? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (ctx) => ElevatedButton(
                  onPressed: () async {
                    result = await showProxyUpstreamDialog(
                      ctx,
                      initialConfig: const ProxyUpstreamConfig(
                        enabled: true,
                        scheme: 'http',
                        host: '127.0.0.1',
                        port: 8443,
                        httpEndpoint: ProxyUpstreamEndpoint(
                          scheme: 'http',
                          host: '127.0.0.1',
                          port: 8080,
                        ),
                        httpsEndpoint: ProxyUpstreamEndpoint(
                          scheme: 'http',
                          host: '127.0.0.1',
                          port: 8443,
                        ),
                        autoChained: true,
                      ),
                      selfProxyPort: 8899,
                      onDetect: () async => const [],
                      onTest: (_) async => const ProxyUpstreamTestResult(
                        reachable: true,
                        latencyMs: 2,
                      ),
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

        // Shared auth inputs are disabled in split auto-chain mode
        expect(
          find.byKey(const ValueKey('upstream_split_auth_disabled_notice')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('upstream_user_field')),
          findsNothing,
        );

        await tester.enterText(
          find.byKey(const ValueKey('upstream_bypass_hosts_field')),
          '*.corp.local',
        );
        await tester.tap(find.byKey(const ValueKey('upstream_apply_btn')));
        await tester.pumpAndSettle();

        expect(result, isNotNull);
        expect(result!.autoChained, isTrue);
        expect(result!.httpEndpoint?.port, 8080);
        expect(result!.httpsEndpoint?.port, 8443);
        expect(result!.bypassHosts, '*.corp.local');
        expect(result!.username, isEmpty);
        expect(result!.password, isEmpty);
      },
    );
  });

  group('NetworkProxyScreen system proxy auto-chaining', () {
    testWidgets(
      'chains existing OS proxy as upstream on enable and reverts on disable',
      (tester) async {
        tester.view.physicalSize = const Size(1440, 900);
        tester.view.devicePixelRatio = 1.0;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        final db = AppDatabase.forTesting(NativeDatabase.memory());
        final deviceProvider = DeviceProvider(db: db);
        final localeProvider = LocaleProvider();
        final api = _FakeUpstreamApiClient(
          sysStatus: const SystemProxyStatus(
            supported: true,
            enabled: false,
            managedByTool: false,
            host: '127.0.0.1',
            port: 8899,
            serviceName: 'Wi-Fi',
            currentProxy: '127.0.0.1:7890',
            originalProxy: 'http://127.0.0.1:7890',
            platform: 'darwin',
            caTrusted: true,
          ),
        );
        addTearDown(() async {
          deviceProvider.dispose();
          localeProvider.dispose();
          await db.close();
        });

        await tester.pumpWidget(
          MultiProvider(
            providers: [
              Provider<ApiClient>.value(value: api),
              ChangeNotifierProvider<DeviceProvider>.value(
                value: deviceProvider,
              ),
              ChangeNotifierProvider<LocaleProvider>.value(
                value: localeProvider,
              ),
              Provider<DeviceScreenActiveScope>.value(
                value: const DeviceScreenActiveScope(true),
              ),
            ],
            child: const MaterialApp(
              home: Scaffold(body: NetworkProxyScreen()),
            ),
          ),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 50));

        // Tap desktop system proxy button -> confirmation dialog offers chaining 127.0.0.1:7890
        await tester.tap(find.text(tr('networkProxy.systemProxyBtn')));
        await tester.pumpAndSettle();

        expect(
          find.byKey(const ValueKey('system_proxy_chain_upstream_checkbox')),
          findsOneWidget,
        );
        await tester.tap(
          find.byKey(const ValueKey('system_proxy_confirm_enable_btn')),
        );
        await tester.pumpAndSettle();

        expect(api.lastChainUpstreamArg, isTrue);
        expect(api.upstream.enabled, isTrue);
        expect(api.upstream.port, 7890);
        expect(
          find.text(
            tr('networkProxy.upstreamBtnActive', {'addr': '127.0.0.1:7890'}),
          ),
          findsOneWidget,
        );

        // Disable system proxy -> reverts auto-chained upstream
        await tester.tap(find.text(tr('networkProxy.systemProxyOn')));
        await tester.pumpAndSettle();

        expect(api.disableSysProxyCalls, 1);
        expect(api.upstream.enabled, isFalse);
        expect(find.text(tr('networkProxy.upstreamBtn')), findsOneWidget);

        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );

    for (final pendingBeforeClick in [true, false]) {
      testWidgets(
        pendingBeforeClick
            ? 'retries pending auto-chain restore after reload'
            : 'retries restore when the click refresh discovers a pending backup',
        (tester) async {
          tester.view.physicalSize = const Size(1440, 900);
          tester.view.devicePixelRatio = 1.0;
          addTearDown(() {
            tester.view.resetPhysicalSize();
            tester.view.resetDevicePixelRatio();
          });

          final db = AppDatabase.forTesting(NativeDatabase.memory());
          final deviceProvider = DeviceProvider(db: db);
          final localeProvider = LocaleProvider();
          final api = _FakeUpstreamApiClient(
            sysStatus: const SystemProxyStatus(
              supported: true,
              enabled: false,
              managedByTool: false,
              host: '127.0.0.1',
              port: 8899,
              serviceName: 'Wi-Fi',
              currentProxy: '127.0.0.1:7890',
              originalProxy: 'http://127.0.0.1:7890',
              platform: 'darwin',
              caTrusted: true,
            ),
          );
          if (pendingBeforeClick) {
            api.upstream = const ProxyUpstreamConfig(
              enabled: true,
              scheme: 'http',
              host: '127.0.0.1',
              port: 7890,
              bypassLocal: true,
              autoChained: true,
            );
          }
          addTearDown(() async {
            deviceProvider.dispose();
            localeProvider.dispose();
            await db.close();
          });

          await tester.pumpWidget(
            MultiProvider(
              providers: [
                Provider<ApiClient>.value(value: api),
                ChangeNotifierProvider<DeviceProvider>.value(
                  value: deviceProvider,
                ),
                ChangeNotifierProvider<LocaleProvider>.value(
                  value: localeProvider,
                ),
                Provider<DeviceScreenActiveScope>.value(
                  value: const DeviceScreenActiveScope(true),
                ),
              ],
              child: const MaterialApp(
                home: Scaffold(body: NetworkProxyScreen()),
              ),
            ),
          );
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 50));

          if (pendingBeforeClick) {
            expect(
              find.text(tr('networkProxy.systemProxyRetryRestoreBtn')),
              findsOneWidget,
            );
          } else {
            expect(find.text(tr('networkProxy.systemProxyBtn')), findsOneWidget);
            api.sysStatus = const SystemProxyStatus(
              supported: true,
              managedByTool: true,
              serviceName: 'Wi-Fi',
              platform: 'darwin',
            );
          }

          await tester.tap(
            find.byKey(const ValueKey('network_proxy_system_proxy_btn')),
          );
          await tester.pumpAndSettle();

          expect(api.disableSysProxyCalls, 1);
          expect(find.byKey(const ValueKey('system_proxy_confirm_enable_btn')),
              findsNothing);
          expect(api.lastChainUpstreamArg, isNull);
          expect(api.upstream.autoChained, isFalse);
          expect(api.upstream.enabled, isFalse);
          expect(find.text(tr('networkProxy.systemProxyBtn')), findsOneWidget);

          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
      );
    }
  });
}
