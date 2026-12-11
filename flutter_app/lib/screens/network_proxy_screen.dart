import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/mock_rule.dart';
import '../models/proxy_passthrough.dart';
import '../models/proxy_session.dart';
import '../models/proxy_throttle.dart';
import '../models/proxy_upstream.dart';
import '../providers/device_provider.dart';
import '../services/api_client.dart';
import '../utils/jwt_utils.dart';
import '../utils/proxy_har_utils.dart';
import '../utils/proxy_session_filter.dart';
import '../widgets/android_ca_push_section.dart';
import '../widgets/device_proxy_dialog.dart';
import '../widgets/json_body_viewer.dart';
import '../widgets/mock_rule_edit_dialog.dart';
import '../widgets/page_header_bar.dart';
import '../widgets/proxy_throttle_dialog.dart';
import '../widgets/proxy_upstream_dialog.dart';
import '../widgets/qr_code_view.dart';
import '../widgets/request_replay_dialog.dart';

class NetworkProxyScreen extends StatefulWidget {
  const NetworkProxyScreen({super.key});

  @override
  State<NetworkProxyScreen> createState() => _NetworkProxyScreenState();
}

class _NetworkProxyScreenState extends State<NetworkProxyScreen> {
  ApiClient get _api => context.read<ApiClient>();

  bool _loading = false;
  bool _replaying = false;
  bool _restartTipDismissed = false;
  bool _tunnelDiagDismissed = false;
  final Set<String> _dismissedPinningHosts = {};
  TunnelDiagnosticReport? _cachedTunnelDiagnostic;
  ProxyStatus? _status;
  final TextEditingController _portCtrl = TextEditingController(text: '8899');
  final TextEditingController _searchCtrl = TextEditingController();

  List<ProxySession> _sessions = [];
  ProxySession? _selectedSession;
  bool _hasImportedSessions = false;
  String _searchFilter = '';
  String _methodFilter = '';
  String _clientFilter = '';
  bool _onlyMocked = false;
  bool _hideTunnels = false;
  bool _onlyErrors = false;
  bool _hideStaticAssets = false;
  bool _searchBody = false;
  final Set<String> _focusedHosts = {};
  final Set<String> _ignoredHosts = {};
  double _listPaneWidth = 420.0;
  bool _draggingSplit = false;

  List<MockRule> _rules = [];
  ProxyPassthroughSettings _passthrough = const ProxyPassthroughSettings();
  List<String> get _passthroughHosts => _passthrough.hosts;
  ProxyThrottleProfile _throttle = const ProxyThrottleProfile();
  ProxyThrottleStats _throttleStats = const ProxyThrottleStats();
  ProxyUpstreamConfig _upstream = const ProxyUpstreamConfig();
  List<CustomThrottlePreset> _customThrottlePresets = [];
  bool _throttleBusy = false;
  bool _upstreamBusy = false;
  bool _restartingForegroundApp = false;
  Timer? _flashDropTimer;
  Timer? _flashDropRetryTimer;
  int _flashDropRemainingSec = 0;
  ProxyThrottleProfile? _flashDropRestoreProfile;
  ProxyThrottleProfile? _unconfirmedFlashDropProfile;
  bool _flashDropRestoring = false;
  int _flashDropGeneration = 0;
  Map<String, String> _deviceProxies = {};
  SystemProxyStatus? _sysProxyStatus;
  bool _sysProxyBusy = false;
  Set<String> _knownAndroidSerials = {};
  int _proxyCheckGeneration = 0;
  String? _selectedIp;
  ProxyCaInfo? _activeCaInfo;

  WebSocketChannel? _wsChannel;
  StreamSubscription? _wsSub;
  Timer? _pollTimer;
  Timer? _wsFlushTimer;
  bool _wsDirty = false;
  bool _wasActive = true;
  bool _deactivated = false;

  int _inspectorTab = 0; // 0: Response, 1: Request, 2: Overview

  TunnelDiagnosticReport get _tunnelDiagnostic =>
      _cachedTunnelDiagnostic ??= analyzeTunnelOnlySessions(
        _sessions,
        passthroughHosts: _passthroughHosts,
        decryptSelected: _passthrough.decryptSelected,
        dismissedPinningHosts: _dismissedPinningHosts,
        clientFilter: _clientFilter,
      );

  void _changeClientFilter(String clientId) {
    if (_clientFilter == clientId) return;
    _clientFilter = clientId;
    _cachedTunnelDiagnostic = null;
  }

  void _applyPassthroughSettings(ProxyPassthroughSettings settings) {
    if (_passthrough.decryptSelected != settings.decryptSelected ||
        !listEquals(_passthroughHosts, settings.hosts)) {
      _cachedTunnelDiagnostic = null;
    }
    _passthrough = settings;
  }

  void _upsertSession(ProxySession session) {
    final index = _sessions.indexWhere((entry) => entry.id == session.id);
    if (index >= 0) {
      _sessions[index] = session;
    } else {
      _sessions.insert(0, session);
      if (_sessions.length > 500) {
        _sessions.removeLast();
      }
    }
    _cachedTunnelDiagnostic = null;
  }

  bool _isScreenActive({bool listen = false}) {
    if (!mounted || _deactivated) return false;
    try {
      final scope = listen
          ? context.watch<DeviceScreenActiveScope>()
          : context.read<DeviceScreenActiveScope>();
      return scope.active;
    } on ProviderNotFoundException {
      return true;
    }
  }

  void _startPollTimer() {
    _pollTimer?.cancel();
    if (_deactivated) return;
    // Poll status and sessions every 3 seconds as fallback — skip completely
    // while the page is hidden to avoid background HTTP
    // traffic and full-screen rebuilds.
    _pollTimer = Timer.periodic(const Duration(seconds: 3), (_) {
      if (!mounted || _deactivated || !_isScreenActive()) return;
      _refreshStatus(silent: true);
      if (_status?.running ?? false) {
        if (_wsChannel == null) {
          _connectWebSocket();
          if (!_hasImportedSessions) _loadSessions();
        } else if (!_hasImportedSessions &&
            (_status?.sessionCount ?? 0) != _sessions.length) {
          _loadSessions();
        }
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _knownAndroidSerials = collectOnlineAndroidProxyTargets(
      context.read<DeviceProvider>(),
    ).map((t) => t.stableSerial).toSet();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated) return;
      _refreshStatus();
      _loadRules();
      _loadPassthroughSettings();
      _loadSessions();
      _checkAllDeviceProxies();
      _loadSystemProxyStatus();
      _loadActiveCaInfo();
      _loadCustomThrottlePresets();
    });

    _startPollTimer();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final active = _isScreenActive(listen: true);
    if (active && !_wasActive) {
      if (_wsDirty) {
        _wsDirty = false;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && !_deactivated) setState(() {});
        });
      }
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && !_deactivated && _isScreenActive()) {
          _refreshStatus(silent: true);
          _checkAllDeviceProxies();
          _loadSystemProxyStatus();
        }
      });
    }
    _wasActive = active;
  }

  @override
  void deactivate() {
    _deactivated = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _deactivated = false;
    _startPollTimer();
  }

  @override
  void dispose() {
    _deactivated = true;
    _flashDropGeneration++;
    _flashDropTimer?.cancel();
    _flashDropRetryTimer?.cancel();
    _wsFlushTimer?.cancel();
    _wsSub?.cancel();
    _wsChannel?.sink.close();
    _pollTimer?.cancel();
    _pollTimer = null;
    _portCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  Uri _buildProxyWsUri() {
    final base = Uri.parse(_api.baseUrl);
    final wsScheme = base.scheme == 'https' ? 'wss' : 'ws';
    return base.replace(scheme: wsScheme, path: '/ws/proxy/sessions');
  }

  void _connectWebSocket() {
    _wsSub?.cancel();
    _wsChannel?.sink.close();

    final wsUri = _buildProxyWsUri();
    try {
      _wsChannel = WebSocketChannel.connect(wsUri);
      _wsSub = _wsChannel?.stream.listen(
        (data) {
          if (!mounted) return;
          try {
            final json = jsonDecode(data as String) as Map<String, dynamic>;
            final session = ProxySession.fromJson(json);
            _upsertSession(session);
            if (_selectedSession?.id == session.id) {
              _selectedSession = session;
            }
            // Retain sessions while the page is hidden. On return, paint
            // them and recompute the diagnostic together.
            if (!_isScreenActive()) {
              _wsDirty = true;
              return;
            }
            // Coalesce bursty HTTP traffic into at most ~8 UI repaints/sec.
            _wsFlushTimer ??= Timer(const Duration(milliseconds: 120), () {
              _wsFlushTimer = null;
              if (mounted && _isScreenActive()) {
                setState(() {});
              } else {
                _wsDirty = true;
              }
            });
          } catch (_) {}
        },
        onError: (_) {
          _wsChannel = null;
        },
        onDone: () {
          _wsChannel = null;
        },
      );
    } catch (_) {
      _wsChannel = null;
    }
  }

  Future<void> _refreshStatus({bool silent = false}) async {
    if (!silent) setState(() => _loading = true);
    try {
      final status = await _api.getProxyStatus();
      if (!mounted) return;
      setState(() {
        _status = status;
        if (!_throttleBusy) {
          _throttle = status.throttle;
          _throttleStats = status.throttleStats;
        }
        if (!_upstreamBusy) {
          _upstream = status.upstream;
        }
        if (status.ips.isNotEmpty) {
          if (_selectedIp == null || !status.ips.contains(_selectedIp)) {
            _selectedIp = status.ips.first;
          }
        }
        if (status.running && _portCtrl.text != status.port.toString()) {
          _portCtrl.text = status.port.toString();
        }
      });
      if (status.running && _wsChannel == null) {
        _connectWebSocket();
        _loadSessions();
      }
    } catch (_) {
    } finally {
      if (mounted && !silent) setState(() => _loading = false);
    }
  }

  Future<void> _loadActiveCaInfo() async {
    try {
      final info = await _api.getProxyCaInfo();
      if (mounted) setState(() => _activeCaInfo = info);
    } catch (_) {}
  }

  Future<void> _loadSystemProxyStatus() async {
    try {
      final st = await _api.getSystemProxyStatus();
      if (mounted) setState(() => _sysProxyStatus = st);
    } catch (_) {}
  }

  static const _customThrottlePresetsPrefsKey =
      'proxy_custom_throttle_presets_v1';

  Future<void> _loadCustomThrottlePresets() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final raw = prefs.getString(_customThrottlePresetsPrefsKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      final loaded = decoded
          .whereType<Map>()
          .map((e) => CustomThrottlePreset.fromJson(Map<String, dynamic>.from(e)))
          .where((e) => e.id.isNotEmpty && e.name.isNotEmpty)
          .toList();
      if (mounted) {
        setState(() => _customThrottlePresets = loaded);
      }
    } catch (_) {}
  }

  Future<void> _persistCustomThrottlePresets(
    List<CustomThrottlePreset> list,
  ) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final encoded = jsonEncode(list.map((e) => e.toJson()).toList());
      await prefs.setString(_customThrottlePresetsPrefsKey, encoded);
    } catch (_) {}
  }

  void _onSaveCustomThrottlePreset(CustomThrottlePreset preset) {
    final next = [..._customThrottlePresets, preset];
    setState(() => _customThrottlePresets = next);
    _persistCustomThrottlePresets(next);
  }

  void _onDeleteCustomThrottlePreset(String id) {
    final next = _customThrottlePresets.where((e) => e.id != id).toList();
    setState(() => _customThrottlePresets = next);
    _persistCustomThrottlePresets(next);
  }

  Future<void> _openThrottleDialog(
    List<AndroidProxyTarget> androidTargets,
    List<ClientSourceOption> clientSourceOptions,
    Map<String, String> wifiIpLabels, {
    ProxyThrottleProfile? overrideInitialProfile,
  }) async {
    if (_throttleBusy) return;
    final seen = <String>{};
    final targets = <ThrottleClientTargetOption>[];
    for (final opt in clientSourceOptions) {
      if (opt.id == 'replay' || opt.id == 'har') continue;
      if (seen.add(opt.id)) {
        targets.add(ThrottleClientTargetOption(id: opt.id, label: opt.label));
      }
    }
    for (final d in androidTargets) {
      if (d.hasUsb) {
        final usbId = 'usb:${d.preferredAdbSerial}';
        if (seen.add(usbId)) {
          targets.add(
            ThrottleClientTargetOption(id: usbId, label: d.displayName),
          );
        }
      }
    }
    for (final entry in wifiIpLabels.entries) {
      final ipId = 'ip:${entry.key}';
      if (seen.add(ipId)) {
        targets.add(
          ThrottleClientTargetOption(
            id: ipId,
            label: '${entry.value} (${entry.key})',
          ),
        );
      }
    }
    if (seen.add('local')) {
      targets.add(
        ThrottleClientTargetOption(
          id: 'local',
          label: tr('networkProxy.clientLocal'),
        ),
      );
    }

    final result = await showProxyThrottleDialog(
      context,
      initialProfile: overrideInitialProfile ?? _throttle,
      clientTargets: targets,
      customPresets: _customThrottlePresets,
      onSaveCustomPreset: _onSaveCustomThrottlePreset,
      onDeleteCustomPreset: _onDeleteCustomThrottlePreset,
    );
    if (result == null || !mounted) return;
    await _saveThrottleProfile(result);
  }

  String _resolveThrottleClientLabel(
    String clientId, {
    required List<ClientSourceOption> clientSourceOptions,
    required List<AndroidProxyTarget> androidTargets,
    required Map<String, String> wifiIpLabels,
    required String localLabel,
    required String replayLabel,
  }) {
    for (final opt in clientSourceOptions) {
      if (opt.id == clientId) return opt.label;
    }
    if (clientId.startsWith('usb:')) {
      final serial = clientId.substring(4);
      for (final d in androidTargets) {
        if (d.preferredAdbSerial == serial || d.stableSerial == serial) {
          return d.displayName;
        }
      }
    }
    return formatClientFilterFallbackLabel(
      clientId,
      wifiIpLabels: wifiIpLabels,
      localLabel: localLabel,
      replayLabel: replayLabel,
    );
  }

  bool get _hasPendingFlashDrop =>
      _flashDropRemainingSec > 0 ||
      _flashDropRestoreProfile != null ||
      _flashDropRestoring ||
      _flashDropRetryTimer != null;

  void _cancelFlashDropTimerOnly() {
    _flashDropGeneration++;
    _flashDropTimer?.cancel();
    _flashDropTimer = null;
    _flashDropRetryTimer?.cancel();
    _flashDropRetryTimer = null;
    _flashDropRemainingSec = 0;
    _flashDropRestoreProfile = null;
    _unconfirmedFlashDropProfile = null;
    _flashDropRestoring = false;
  }

  Future<void> _startFlashDrop(int seconds) async {
    if (_throttleBusy || seconds <= 0) return;
    final alreadyPending = _hasPendingFlashDrop;
    final restoreProfile = _flashDropRestoreProfile ?? _throttle;
    final offline = ProxyThrottleProfile.forPreset(
      'offline',
      targetClientId: _throttle.targetClientId,
      hostPattern: _throttle.hostPattern,
      hostMode: _throttle.hostMode,
    );
    final saveTime = Stopwatch()..start();
    final ok = await _saveThrottleProfile(
      offline,
      clearFlashDrop: false,
      showToast: false,
    );
    // A failed extension keeps the existing deadline. For a new flash,
    // keep recovery scheduled even if the backend acknowledgement was lost.
    if (!mounted || (!ok && alreadyPending)) {
      return;
    }
    _flashDropGeneration++;
    final gen = _flashDropGeneration;
    _flashDropTimer?.cancel();
    _flashDropTimer = null;
    _flashDropRetryTimer?.cancel();
    _flashDropRetryTimer = null;
    final remaining = ok ? seconds : seconds - saveTime.elapsed.inSeconds;
    setState(() {
      _flashDropRestoreProfile = restoreProfile;
      _unconfirmedFlashDropProfile = ok ? null : offline;
      _flashDropRemainingSec = remaining > 0 ? remaining : 0;
      _flashDropRestoring = false;
    });
    if (remaining <= 0) {
      await _finishFlashDrop(gen: gen);
      return;
    }
    _flashDropTimer = Timer.periodic(const Duration(seconds: 1), (timer) {
      if (!mounted || gen != _flashDropGeneration) {
        timer.cancel();
        return;
      }
      if (_flashDropRemainingSec <= 1) {
        timer.cancel();
        _flashDropTimer = null;
        _finishFlashDrop(gen: gen);
      } else {
        setState(() => _flashDropRemainingSec--);
      }
    });
  }

  Future<void> _finishFlashDrop({int? gen, int retryAttempt = 0}) async {
    final targetGen = gen ?? _flashDropGeneration;
    if (!mounted || targetGen != _flashDropGeneration) return;
    if (_flashDropRestoring) return;

    final prev = _flashDropRestoreProfile;
    if (prev == null) {
      setState(_cancelFlashDropTimerOnly);
      return;
    }

    _flashDropTimer?.cancel();
    _flashDropTimer = null;
    _flashDropRetryTimer?.cancel();
    _flashDropRetryTimer = null;

    if (_throttleBusy) {
      _flashDropRetryTimer = Timer(const Duration(milliseconds: 500), () {
        _finishFlashDrop(gen: targetGen, retryAttempt: retryAttempt);
      });
      return;
    }

    setState(() {
      _flashDropRemainingSec = 0;
      _flashDropRestoring = true;
    });

    final unconfirmedProfile = _unconfirmedFlashDropProfile;
    final ok = await _saveThrottleProfile(
      prev,
      clearFlashDrop: false,
      showToast: false,
      onlyIfCurrent: unconfirmedProfile,
    );
    if (!mounted || targetGen != _flashDropGeneration) return;

    if (ok) {
      setState(_cancelFlashDropTimerOnly);
      if (unconfirmedProfile == null) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('networkProxy.throttleFlashDropRestored'))),
        );
      }
      return;
    }

    // Restoration API failed — preserve _flashDropRestoreProfile and retry
    // with bounded backoff so transient errors do not leave the proxy offline.
    setState(() => _flashDropRestoring = false);
    const retryDelaysSec = [1, 2, 3, 5, 5, 5];
    if (retryAttempt < retryDelaysSec.length) {
      _flashDropRetryTimer = Timer(
        Duration(seconds: retryDelaysSec[retryAttempt]),
        () => _finishFlashDrop(gen: targetGen, retryAttempt: retryAttempt + 1),
      );
    }
  }

  Future<bool> _saveThrottleProfile(
    ProxyThrottleProfile profile, {
    bool clearFlashDrop = true,
    bool showToast = true,
    ProxyThrottleProfile? onlyIfCurrent,
  }) async {
    setState(() => _throttleBusy = true);
    try {
      if (onlyIfCurrent != null) {
        final status = await _api.getProxyStatus();
        if (!mounted) return false;
        if (!mapEquals(status.throttle.toJson(), onlyIfCurrent.toJson())) {
          setState(() {
            _throttle = status.throttle;
            _throttleStats = status.throttleStats;
          });
          return true;
        }
      }
      final saved = await _api.setProxyThrottle(profile);
      if (!mounted) return false;
      setState(() {
        if (clearFlashDrop && _hasPendingFlashDrop) {
          _cancelFlashDropTimerOnly();
        }
        _throttle = saved;
        _throttleStats = const ProxyThrottleStats();
      });
      if (showToast) {
        final summary = saved.formatCompactSummary(
          offlineLabel: tr('networkProxy.throttleOfflineShort'),
          blackholeLabel: tr('networkProxy.throttleBlackholeShort'),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              saved.enabled
                  ? tr('networkProxy.throttleSavedOn', {
                      'summary': summary.isNotEmpty ? summary : 'ON',
                    })
                  : tr('networkProxy.throttleSavedOff'),
            ),
          ),
        );
      }
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _throttleBusy = false);
    }
  }

  Future<void> _restartForegroundApp(AndroidProxyTarget target) async {
    if (_restartingForegroundApp) return;
    setState(() => _restartingForegroundApp = true);
    try {
      final pkg = await _api.restartAdbForegroundApp(target.preferredAdbSerial);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tr('networkProxy.restartForegroundAppSuccess', {
              'device': target.displayName,
              'pkg': pkg.isNotEmpty ? pkg : 'App',
            }),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _restartingForegroundApp = false);
    }
  }

  Future<void> _installLocalCa() async {
    try {
      final updated = await _api.installLocalProxyCa();
      if (!mounted) return;
      setState(() => _sysProxyStatus = updated);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('networkProxy.localCaInstalledMsg'))),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error: $e'),
          backgroundColor: AppSemanticColors.of(context).danger,
        ),
      );
    }
  }

  Future<void> _openUpstreamDialog() async {
    if (_upstreamBusy) return;
    final selfPort = _status?.running == true
        ? (_status?.port ?? 8899)
        : (int.tryParse(_portCtrl.text.trim()) ?? 8899);
    final result = await showProxyUpstreamDialog(
      context,
      initialConfig: _upstream,
      onDetect: () => _api.detectProxyUpstreams(),
      onTest: (cfg) => _api.testProxyUpstream(cfg),
      selfProxyPort: selfPort,
    );
    if (result == null || !mounted) return;
    await _saveUpstreamConfig(result);
  }

  Future<bool> _saveUpstreamConfig(ProxyUpstreamConfig config) async {
    setState(() => _upstreamBusy = true);
    try {
      final saved = await _api.setProxyUpstream(config);
      if (!mounted) return false;
      setState(() => _upstream = saved);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            saved.enabled
                ? tr('networkProxy.upstreamSavedOn', {
                    'addr': saved.displayAddress,
                  })
                : tr('networkProxy.upstreamSavedOff'),
          ),
        ),
      );
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
      return false;
    } finally {
      if (mounted) setState(() => _upstreamBusy = false);
    }
  }

  bool get _hasPendingSystemProxyRecovery {
    final status = _sysProxyStatus;
    if (status == null || status.enabled) return false;
    return status.managedByTool || _upstream.autoChained;
  }

  Future<bool?> _confirmSystemProxyEnable(String existingProxy) async {
    final semantic = AppSemanticColors.of(context);
    bool shouldChain = existingProxy.isNotEmpty;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) => AlertDialog(
          title: Row(
            children: [
              Icon(
                Icons.warning_amber_rounded,
                color: semantic.warning,
                size: 22,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr('networkProxy.systemProxyConfirmTitle'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 480),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (existingProxy.isNotEmpty) ...[
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    margin: const EdgeInsets.only(bottom: 10),
                    decoration: BoxDecoration(
                      color: semantic.warning.withValues(alpha: 0.12),
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(
                        color: semantic.warning.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr('networkProxy.systemProxyExistingWarning', {
                            'proxy': existingProxy,
                          }),
                          style: TextStyle(
                            fontSize: AppFontSize.subtitle,
                            fontWeight: FontWeight.w600,
                            color: semantic.warning,
                          ),
                        ),
                        const SizedBox(height: 6),
                        Material(
                          type: MaterialType.transparency,
                          child: CheckboxListTile(
                            key: const ValueKey(
                              'system_proxy_chain_upstream_checkbox',
                            ),
                            value: shouldChain,
                            onChanged: (v) => setDialogState(
                              () => shouldChain = v ?? false,
                            ),
                            controlAffinity: ListTileControlAffinity.leading,
                            contentPadding: EdgeInsets.zero,
                            dense: true,
                            title: Text(
                              tr(
                                'networkProxy.systemProxyChainUpstreamOption',
                                {'proxy': existingProxy},
                              ),
                              style: const TextStyle(
                                fontSize: AppFontSize.subtitle,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            subtitle: Text(
                              tr('networkProxy.systemProxyChainUpstreamHint'),
                              style: TextStyle(
                                fontSize: 11.5,
                                color: Theme.of(ctx)
                                    .colorScheme
                                    .onSurfaceVariant,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
                Text(
                  tr('networkProxy.systemProxyConfirmDesc'),
                  style: const TextStyle(
                    fontSize: AppFontSize.subtitle,
                    height: 1.5,
                  ),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('networkProxy.cancel')),
            ),
            ElevatedButton(
              key: const ValueKey('system_proxy_confirm_enable_btn'),
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('networkProxy.systemProxyConfirmEnable')),
            ),
          ],
        ),
      ),
    );
    if (confirmed != true) return null;
    return existingProxy.isNotEmpty && shouldChain;
  }

  Future<void> _toggleSystemProxy() async {
    if (_sysProxyBusy) return;
    setState(() => _sysProxyBusy = true);
    try {
      final (systemProxyStatus, proxyStatus) = await (
        _api.getSystemProxyStatus(),
        _api.getProxyStatus(),
      ).wait;
      if (!mounted) return;
      setState(() {
        _sysProxyStatus = systemProxyStatus;
        if (!_upstreamBusy) _upstream = proxyStatus.upstream;
      });

      final shouldDisableOrRecover = systemProxyStatus.enabled ||
          systemProxyStatus.managedByTool ||
          proxyStatus.upstream.autoChained;
      if (shouldDisableOrRecover) {
        final updated = await _api.disableSystemProxy();
        if (!mounted) return;
        setState(() => _sysProxyStatus = updated);
        await _refreshStatus(silent: true);
        if (!mounted) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: const Duration(seconds: 5),
            content: Text(tr('networkProxy.systemProxyDisabledMsg')),
          ),
        );
      } else {
        final existingProxy = systemProxyStatus.originalProxy.isNotEmpty
            ? systemProxyStatus.originalProxy
            : systemProxyStatus.currentProxy;
        setState(() => _sysProxyBusy = false);
        final chainUpstream = await _confirmSystemProxyEnable(existingProxy);
        if (chainUpstream == null || !mounted) return;
        setState(() => _sysProxyBusy = true);

        // Auto-start capture server if not running yet
        if (!proxyStatus.running) {
          final port = int.tryParse(_portCtrl.text.trim()) ?? 8899;
          await _api.startProxy(port: port);
          _connectWebSocket();
          await _refreshStatus(silent: true);
        }
        final updated = await _api.enableSystemProxy(
          chainUpstream: chainUpstream,
        );
        if (!mounted) return;
        setState(() => _sysProxyStatus = updated);
        await _refreshStatus(silent: true);
        if (!mounted) return;
        final target = updated.serviceName.isNotEmpty
            ? '${updated.serviceName} · ${updated.host}:${updated.port}'
            : '${updated.host}:${updated.port}';
        final chainedAddr = _upstream.enabled && _upstream.displayAddress.isNotEmpty
            ? _upstream.displayAddress
            : existingProxy;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            duration: Duration(seconds: updated.caTrusted ? 4 : 6),
            content: Text(
              chainUpstream && chainedAddr.isNotEmpty
                  ? tr('networkProxy.systemProxyEnabledChainedMsg', {
                      'target': target,
                      'upstream': chainedAddr,
                    })
                  : tr('networkProxy.systemProxyEnabledMsg', {
                      'target': target,
                    }),
            ),
            action: updated.caTrusted
                ? null
                : SnackBarAction(
                    label: tr('networkProxy.localCaNeedTrustAction'),
                    onPressed: _installLocalCa,
                  ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _sysProxyBusy = false);
    }
  }

  Future<void> _loadRules() async {
    try {
      final rules = await _api.getMockRules();
      if (mounted) setState(() => _rules = rules);
    } catch (_) {}
  }

  Future<void> _loadPassthroughSettings() async {
    try {
      final settings = await _api.getPassthroughSettings();
      if (mounted) setState(() => _applyPassthroughSettings(settings));
    } catch (_) {}
  }

  Future<void> _toggleHostPassthrough(String host) async {
    final normalized = host.trim().toLowerCase();
    if (normalized.isEmpty) return;
    final exists = _passthroughHosts.contains(normalized);
    try {
      final updated = exists
          ? await _api.removePassthroughHost(normalized)
          : await _api.addPassthroughHost(normalized);
      if (!mounted) return;
      setState(() => _applyPassthroughSettings(updated));
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tr(
              updated.decryptSelected
                  ? (exists
                      ? 'networkProxy.decryptHostRemoved'
                      : 'networkProxy.decryptHostAdded')
                  : (exists
                      ? 'networkProxy.passthroughRemoved'
                      : 'networkProxy.passthroughAdded'),
              {'host': normalized},
            ),
          ),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('Error: $e'),
          backgroundColor: AppSemanticColors.of(context).danger,
        ),
      );
    }
  }

  Future<void> _openPassthroughDialog() async {
    await Future.wait([
      _loadPassthroughSettings(),
      _refreshStatus(silent: true),
    ]);
    if (!mounted) return;
    final inputCtrl = TextEditingController();
    bool busy = false;
    String? errorMsg;

    await showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> updateSettings(
            Future<ProxyPassthroughSettings?> Function() operation,
          ) async {
            if (busy) return;
            setDialogState(() {
              busy = true;
              errorMsg = null;
            });
            try {
              final updated = await operation();
              if (mounted && updated != null) {
                setState(() => _applyPassthroughSettings(updated));
              }
            } on FormatException {
              errorMsg = tr('networkProxy.passthroughImportInvalid');
            } catch (e) {
              errorMsg = e.toString();
            } finally {
              if (ctx.mounted) setDialogState(() => busy = false);
            }
          }

          Future<void> addHost() async {
            final raw = inputCtrl.text.trim();
            if (raw.isEmpty) return;
            await updateSettings(() async {
              final updated = await _api.addPassthroughHost(raw);
              if (ctx.mounted) inputCtrl.clear();
              return updated;
            });
          }

          Future<void> importHosts() => updateSettings(() async {
                final file = await openFile(
                  acceptedTypeGroups: const [
                    XTypeGroup(label: 'JSON', extensions: ['json']),
                  ],
                );
                if (file == null || !ctx.mounted) return null;
                final hosts = ProxyPassthroughSettings.parseImport(
                  await file.readAsString(),
                );
                return _api.importPassthroughHosts(hosts);
              });

          return LayoutBuilder(
            builder: (ctx, viewport) {
              final maxW = viewport.maxWidth.isFinite
                  ? viewport.maxWidth
                  : MediaQuery.sizeOf(ctx).width;
              final hInset = maxW < 520 ? 16.0 : 40.0;
              final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 560.0);
              return AlertDialog(
                scrollable: true,
                insetPadding: EdgeInsets.symmetric(
                  horizontal: hInset,
                  vertical: 20,
                ),
                title: Row(
                  children: [
                    const Icon(Icons.alt_route, color: Colors.orange),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tr('networkProxy.passthroughTitle'),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ],
                ),
                content: SizedBox(
                  width: dialogW,
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      InputDecorator(
                        decoration: InputDecoration(
                          labelText: tr('networkProxy.passthroughMode'),
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        child: DropdownButtonHideUnderline(
                          child: DropdownButton<bool>(
                            value: _passthrough.decryptSelected,
                            isExpanded: true,
                            isDense: true,
                            items: [
                              DropdownMenuItem(
                                value: false,
                                child: Text(
                                    tr('networkProxy.passthroughModeList')),
                              ),
                              DropdownMenuItem(
                                value: true,
                                child: Text(
                                    tr('networkProxy.decryptSelectedMode')),
                              ),
                            ],
                            onChanged: busy
                                ? null
                                : (value) {
                                    if (value == null ||
                                        value == _passthrough.decryptSelected) {
                                      return;
                                    }
                                    updateSettings(
                                        () => _api.setDecryptSelected(value));
                                  },
                          ),
                        ),
                      ),
                      const SizedBox(height: 8),
                      Text(
                        tr(_passthrough.decryptSelected
                            ? 'networkProxy.decryptSelectedDesc'
                            : 'networkProxy.passthroughDesc'),
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(ctx).hintColor,
                        ),
                      ),
                      SwitchListTile(
                        contentPadding: EdgeInsets.zero,
                        title: Text(tr('networkProxy.verifyTargetCertificate')),
                        subtitle: Text([
                          tr('networkProxy.verifyTargetCertificateIpLimit'),
                          tr(_status?.running != false
                              ? 'networkProxy.verifyTargetCertificateLocked'
                              : 'networkProxy.verifyTargetCertificateNextStart'),
                          if (!_passthrough.verifyTargetCertificate)
                            tr('networkProxy.verifyTargetCertificateOff'),
                        ].join(' ')),
                        value: _passthrough.verifyTargetCertificate,
                        onChanged: busy || _status?.running != false
                            ? null
                            : (value) => updateSettings(() async {
                                  try {
                                    return await _api
                                        .setVerifyTargetCertificate(value);
                                  } catch (_) {
                                    await Future.wait([
                                      _loadPassthroughSettings(),
                                      _refreshStatus(silent: true),
                                    ]);
                                    rethrow;
                                  }
                                }),
                      ),
                      const SizedBox(height: 12),
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: inputCtrl,
                              enabled: !busy,
                              onSubmitted: (_) => addHost(),
                              decoration: InputDecoration(
                                labelText: tr('networkProxy.passthroughDomain'),
                                hintText: tr('networkProxy.passthroughHint'),
                                border: const OutlineInputBorder(),
                                isDense: true,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          ElevatedButton(
                            onPressed: busy ? null : addHost,
                            child: Text(tr('networkProxy.passthroughAdd')),
                          ),
                        ],
                      ),
                      if (errorMsg != null) ...[
                        const SizedBox(height: 6),
                        Text(
                          errorMsg!,
                          style:
                              const TextStyle(color: Colors.red, fontSize: 12),
                        ),
                      ],
                      const SizedBox(height: 12),
                      // AlertDialog measures its content before layout.
                      // A tight height keeps that measurement off the viewport.
                      SizedBox(
                        height: _passthroughHosts.isEmpty
                            ? null
                            : (_passthroughHosts.length * 56.0)
                                .clamp(0.0, 260.0),
                        child: _passthroughHosts.isEmpty
                            ? Padding(
                                padding:
                                    const EdgeInsets.symmetric(vertical: 24),
                                child: Center(
                                  child: Text(
                                    tr(_passthrough.decryptSelected
                                        ? 'networkProxy.decryptSelectedEmpty'
                                        : 'networkProxy.passthroughEmpty'),
                                    textAlign: TextAlign.center,
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Theme.of(ctx).hintColor,
                                    ),
                                  ),
                                ),
                              )
                            : ListView.separated(
                                primary: false,
                                itemCount: _passthroughHosts.length,
                                separatorBuilder: (_, __) =>
                                    const Divider(height: 1),
                                itemBuilder: (_, idx) {
                                  final host = _passthroughHosts[idx];
                                  return ListTile(
                                    dense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 6,
                                    ),
                                    leading: const Icon(
                                      Icons.verified_user_outlined,
                                      size: 16,
                                      color: Colors.orange,
                                    ),
                                    title: Text(
                                      host,
                                      style: TextStyle(
                                        fontFamily: AppFontFamily.mono,
                                        fontFamilyFallback:
                                            AppFontFamily.monoFallback,
                                        fontSize: 12.5,
                                      ),
                                    ),
                                    trailing: IconButton(
                                      tooltip: tr(
                                          'networkProxy.passthroughRemoveRule'),
                                      icon: const Icon(
                                        Icons.delete_outline,
                                        size: 18,
                                        color: Colors.red,
                                      ),
                                      visualDensity: VisualDensity.compact,
                                      onPressed: busy
                                          ? null
                                          : () => updateSettings(
                                                () =>
                                                    _api.removePassthroughHost(
                                                        host),
                                              ),
                                    ),
                                  );
                                },
                              ),
                      ),
                    ],
                  ),
                ),
                actions: [
                  TextButton.icon(
                    onPressed: busy ? null : importHosts,
                    icon: const Icon(Icons.file_open_outlined),
                    label: Text(tr('networkProxy.passthroughImport')),
                  ),
                  TextButton(
                    onPressed: busy ? null : () => Navigator.pop(ctx),
                    child: Text(tr('networkProxy.close')),
                  ),
                ],
              );
            },
          );
        },
      ),
    );
    inputCtrl.dispose();
  }

  Future<void> _loadSessions() async {
    try {
      final sessions = await _api.getProxySessions();
      if (mounted) {
        setState(() {
          _sessions = sessions;
          _cachedTunnelDiagnostic = null;
          if (_selectedSession != null) {
            final found = _sessions.where((s) => s.id == _selectedSession!.id);
            if (found.isNotEmpty) {
              _selectedSession = found.first;
            }
          }
        });
      }
    } catch (_) {}
  }

  Future<void> _checkAllDeviceProxies() async {
    if (!mounted) return;
    final targets = collectOnlineAndroidProxyTargets(
      context.read<DeviceProvider>(),
    );
    final gen = ++_proxyCheckGeneration;
    if (targets.isEmpty) {
      if (_deviceProxies.isNotEmpty) {
        setState(() => _deviceProxies = {});
      }
      return;
    }

    final next = <String, String>{};
    await Future.wait(
      targets.map((target) async {
        try {
          final proxy = (await _api.getAdbProxyStatus(target.stableSerial)).trim();
          next[target.stableSerial] = isAdbProxyActive(proxy) ? proxy : '';
        } catch (_) {
          final prev = _deviceProxies[target.stableSerial];
          if (prev != null) {
            next[target.stableSerial] = prev;
          }
        }
      }),
    );

    if (!mounted || gen != _proxyCheckGeneration) return;
    setState(() {
      _deviceProxies = next;
    });
  }

  Future<void> _openDeviceProxyDialog() async {
    final ips = _status?.ips ?? [];
    final port = _status?.port ?? 8899;
    final selectedIp =
        (_selectedIp != null && ips.contains(_selectedIp))
            ? _selectedIp!
            : (ips.isNotEmpty ? ips.first : '');
    final running = _status?.running ?? false;

    await showDeviceProxyDialog(
      context,
      running: running,
      port: port,
      selectedIp: selectedIp,
      lanIps: ips,
      initialProxies: _deviceProxies,
      onProxiesChanged: (updated) {
        if (!mounted) return;
        setState(() {
          _deviceProxies = Map<String, String>.from(updated);
        });
      },
    );
  }

  Future<void> _toggleProxy() async {
    final running = _status?.running ?? false;
    bool shouldClearDevices = false;
    List<AndroidProxyTarget> activeTargetsToClear = const [];

    if (running) {
      final targets = collectOnlineAndroidProxyTargets(
        context.read<DeviceProvider>(),
      );
      final port = _status?.port ?? (int.tryParse(_portCtrl.text.trim()) ?? 8899);
      final ips = _status?.ips ?? const <String>[];
      activeTargetsToClear = collectTargetsUsingCurrentProxy(
        targets: targets,
        deviceProxies: _deviceProxies,
        port: port,
        lanIps: ips,
      );

      if (activeTargetsToClear.isNotEmpty) {
        final deviceNames = activeTargetsToClear
            .map((t) => '• ${t.displayName}')
            .join('\n');
        final choice = await showDialog<String>(
          context: context,
          builder: (ctx) => AlertDialog(
            title: Text(tr('networkProxy.stopWithDevicesTitle')),
            content: Text(
              tr('networkProxy.stopWithDevicesDesc', {'devices': deviceNames}),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(tr('networkProxy.cancel')),
              ),
              OutlinedButton(
                onPressed: () => Navigator.pop(ctx, 'stop_only'),
                child: Text(tr('networkProxy.stopOnly')),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx, 'stop_and_clear'),
                child: Text(tr('networkProxy.stopAndClearProxies')),
              ),
            ],
          ),
        );
        if (choice == null || !mounted) return;
        shouldClearDevices = choice == 'stop_and_clear';
      }
    }

    setState(() => _loading = true);
    try {
      if (running) {
        int clearedCount = 0;
        if (shouldClearDevices && activeTargetsToClear.isNotEmpty) {
          final updated = Map<String, String>.from(_deviceProxies);
          final permissionFailures = <String>[];
          await Future.wait(
            activeTargetsToClear.map((target) async {
              try {
                await _api.clearAdbProxy(target.preferredAdbSerial);
                updated[target.stableSerial] = '';
                clearedCount++;
              } on AdbProxyPermissionException {
                permissionFailures.add(target.displayName);
              } catch (_) {}
            }),
          );
          if (mounted) {
            setState(() => _deviceProxies = updated);
          }
          if (permissionFailures.isNotEmpty) {
            if (mounted) {
              ScaffoldMessenger.of(context).showSnackBar(
                SnackBar(
                  content: Text(
                    '${permissionFailures.join(', ')}\n'
                    '${tr('networkProxy.deviceProxySecureSettingsDenied')}',
                  ),
                  backgroundColor: AppSemanticColors.of(context).danger,
                ),
              );
            }
            return;
          }
        }

        await _api.stopProxy();
        _wsSub?.cancel();
        _wsChannel?.sink.close();
        _wsChannel = null;
        if (mounted) {
          final msg = clearedCount > 0
              ? tr('networkProxy.proxyStoppedAndCleared', {
                  'count': '$clearedCount',
                })
              : tr('networkProxy.proxyStopped');
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(msg)),
          );
        }
      } else {
        final port = int.tryParse(_portCtrl.text.trim()) ?? 8899;
        await _api.startProxy(port: port);
        _connectWebSocket();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(tr('networkProxy.proxyStarted', {'port': '$port'})),
            ),
          );
        }
      }
      await _refreshStatus(silent: true);
      await _loadSystemProxyStatus();
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('Error: $e'),
              backgroundColor: AppSemanticColors.of(context).danger),
        );
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _exportHar(List<ProxySession> source) async {
    final exportable = source
        .where((s) => s.method.toUpperCase() != 'CONNECT')
        .toList();
    if (exportable.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('networkProxy.harEmpty'))),
      );
      return;
    }
    try {
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final location = await getSaveLocation(
        suggestedName: 'adb-tool-capture-$stamp.har',
        acceptedTypeGroups: const [
          XTypeGroup(label: 'HAR Archive', extensions: ['har', 'json']),
        ],
      );
      if (location == null) return;

      final harContent = exportSessionsToHarJson(exportable);
      await File(location.path).writeAsString(harContent);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              tr('networkProxy.harExported', {'count': '${exportable.length}'}),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    }
  }

  Future<void> _importHar() async {
    try {
      final file = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(label: 'HAR Archive', extensions: ['har', 'json']),
        ],
      );
      if (file == null) return;
      final raw = await file.readAsString();
      final imported = importSessionsFromHarJson(raw);
      if (!mounted) return;
      setState(() {
        _hasImportedSessions = true;
        _sessions = [...imported, ..._sessions];
        if (_sessions.length > 1000) {
          _sessions = _sessions.sublist(0, 1000);
        }
        _cachedTunnelDiagnostic = null;
        if (imported.isNotEmpty) {
          _changeClientFilter('');
          _selectedSession = imported.first;
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            tr('networkProxy.harImported', {'count': '${imported.length}'}),
          ),
        ),
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    }
  }

  Future<void> _clearSessions() async {
    try {
      await _api.clearProxySessions();
      if (!mounted) return;
      setState(() {
        _hasImportedSessions = false;
        _changeClientFilter('');
        _tunnelDiagDismissed = false;
        _dismissedPinningHosts.clear();
        _sessions = [];
        _cachedTunnelDiagnostic = null;
        _selectedSession = null;
      });
    } catch (_) {}
  }

  Future<void> _exportCaCert() async {
    try {
      final pem = await _api.getProxyCaCert();
      final location = await getSaveLocation(
        suggestedName: 'adb-tool-proxy-ca.crt',
        acceptedTypeGroups: const [
          XTypeGroup(label: 'Certificate', extensions: ['crt', 'pem']),
        ],
      );
      if (location == null) return;

      await File(location.path).writeAsString(pem);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('networkProxy.caFileSaved'))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text('Error: $e'),
              backgroundColor: AppSemanticColors.of(context).danger),
        );
      }
    }
  }

  Future<String?> _promptCaName(String initialName) async {
    final ctrl = TextEditingController(text: initialName);
    final res = await showDialog<String>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('networkProxy.caRenameTitle')),
        content: TextField(
          controller: ctrl,
          autofocus: true,
          decoration: InputDecoration(
            hintText: tr('networkProxy.caNameHint'),
            border: const OutlineInputBorder(),
            isDense: true,
          ),
          onSubmitted: (val) => Navigator.pop(ctx, val.trim()),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('networkProxy.cancel')),
          ),
          ElevatedButton(
            onPressed: () => Navigator.pop(ctx, ctrl.text.trim()),
            child: Text(tr('networkProxy.save')),
          ),
        ],
      ),
    );
    ctrl.dispose();
    return res;
  }

  Future<void> _openCaDialog() async {
    List<ProxyCaInfo> caList = [];
    try {
      caList = await _api.getProxyCaList();
    } catch (_) {}
    if (!mounted) return;

    bool busy = false;
    String? errorMsg;

    await showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          Future<void> reloadList() async {
            caList = await _api.getProxyCaList();
          }

          Future<void> handleImport() async {
            setDialogState(() {
              busy = true;
              errorMsg = null;
            });
            try {
              final certFile = await openFile(
                acceptedTypeGroups: const [
                  XTypeGroup(
                    label: 'CA Certificate (.crt / .pem / .cer)',
                    extensions: ['crt', 'pem', 'cer'],
                  ),
                ],
              );
              if (certFile == null) {
                setDialogState(() => busy = false);
                return;
              }
              final certPem = await certFile.readAsString();
              String keyPem = '';
              if (!certPem.toUpperCase().contains('PRIVATE KEY')) {
                if (mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(
                      content: Text(tr('networkProxy.caSelectKeyPrompt')),
                      duration: const Duration(seconds: 3),
                    ),
                  );
                }
                final keyFile = await openFile(
                  acceptedTypeGroups: const [
                    XTypeGroup(
                      label: 'Private Key (.key / .pem)',
                      extensions: ['key', 'pem'],
                    ),
                  ],
                );
                if (keyFile == null) {
                  setDialogState(() => busy = false);
                  return;
                }
                keyPem = await keyFile.readAsString();
              }

              final baseName = certFile.name.replaceAll(RegExp(r'\.[^.]+$'), '');
              final chosenName = await _promptCaName(baseName);
              if (chosenName == null) {
                setDialogState(() => busy = false);
                return;
              }

              final imported = await _api.importCustomCa(
                name: chosenName,
                certPem: certPem,
                keyPem: keyPem,
              );
              await reloadList();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      tr('networkProxy.caImported', {'cn': imported.name}),
                    ),
                  ),
                );
              }
            } catch (e) {
              errorMsg = e.toString();
            } finally {
              if (ctx.mounted) {
                setDialogState(() => busy = false);
              }
            }
          }

          Future<void> handleSelect(ProxyCaInfo item) async {
            if (item.active || busy) return;
            setDialogState(() {
              busy = true;
              errorMsg = null;
            });
            try {
              final switched = await _api.selectProxyCa(item.id);
              await reloadList();
              await _loadSystemProxyStatus();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      tr('networkProxy.caSwitched', {'name': switched.name}),
                    ),
                  ),
                );
              }
            } catch (e) {
              errorMsg = e.toString();
            } finally {
              if (ctx.mounted) {
                setDialogState(() => busy = false);
              }
            }
          }

          Future<void> handleRename(ProxyCaInfo item) async {
            if (busy || item.isDefault) return;
            final newName = await _promptCaName(item.name);
            if (newName == null || newName.isEmpty || newName == item.name) {
              return;
            }
            setDialogState(() {
              busy = true;
              errorMsg = null;
            });
            try {
              final updated = await _api.renameProxyCa(item.id, newName);
              await reloadList();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(
                    content: Text(
                      tr('networkProxy.caRenamed', {'name': updated.name}),
                    ),
                  ),
                );
              }
            } catch (e) {
              errorMsg = e.toString();
            } finally {
              if (ctx.mounted) {
                setDialogState(() => busy = false);
              }
            }
          }

          Future<void> handleDelete(ProxyCaInfo item) async {
            if (busy || item.isDefault) return;
            setDialogState(() {
              busy = true;
              errorMsg = null;
            });
            try {
              await _api.deleteProxyCa(item.id);
              await reloadList();
              if (mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  SnackBar(content: Text(tr('networkProxy.caDeleted'))),
                );
              }
            } catch (e) {
              errorMsg = e.toString();
            } finally {
              if (ctx.mounted) {
                setDialogState(() => busy = false);
              }
            }
          }

          return LayoutBuilder(
            builder: (ctx, viewport) {
              final maxW = viewport.maxWidth.isFinite
                  ? viewport.maxWidth
                  : MediaQuery.sizeOf(ctx).width;
              final hInset = maxW < 520 ? 16.0 : 40.0;
              final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 640.0);
              return AlertDialog(
                insetPadding: EdgeInsets.symmetric(
                  horizontal: hInset,
                  vertical: 20,
                ),
                title: Row(
                  children: [
                    const Icon(Icons.verified_user, color: Colors.teal),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tr('networkProxy.caTitle'),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton.icon(
                      onPressed: busy ? null : handleImport,
                      icon: const Icon(Icons.upload_file, size: 16),
                      label: Text(tr('networkProxy.caImportCustom')),
                    ),
                  ],
                ),
                content: SizedBox(
                  width: dialogW,
                  child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (_sysProxyStatus?.supported ?? false) ...[
                      Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(10),
                        margin: const EdgeInsets.only(bottom: 12),
                        decoration: BoxDecoration(
                          color: (_sysProxyStatus!.caTrusted
                                  ? Colors.green
                                  : Colors.orange)
                              .withValues(alpha: 0.08),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: (_sysProxyStatus!.caTrusted
                                    ? Colors.green
                                    : Colors.orange)
                                .withValues(alpha: 0.35),
                          ),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Icon(
                              _sysProxyStatus!.caTrusted
                                  ? Icons.verified
                                  : Icons.desktop_windows_outlined,
                              size: 20,
                              color: _sysProxyStatus!.caTrusted
                                  ? Colors.green
                                  : Colors.orange.shade700,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 4,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      Text(
                                        tr('networkProxy.localCaTitle'),
                                        style: const TextStyle(
                                          fontWeight: FontWeight.bold,
                                          fontSize: 13,
                                        ),
                                      ),
                                      Container(
                                        padding: const EdgeInsets.symmetric(
                                          horizontal: 6,
                                          vertical: 1,
                                        ),
                                        decoration: BoxDecoration(
                                          color: (_sysProxyStatus!.caTrusted
                                                  ? Colors.green
                                                  : Colors.orange)
                                              .withValues(alpha: 0.16),
                                          borderRadius:
                                              BorderRadius.circular(6),
                                        ),
                                        child: Text(
                                          _sysProxyStatus!.caTrusted
                                              ? tr('networkProxy.localCaTrusted')
                                              : tr(
                                                  'networkProxy.localCaUntrusted',
                                                ),
                                          style: TextStyle(
                                            fontSize: 10.5,
                                            fontWeight: FontWeight.bold,
                                            color: _sysProxyStatus!.caTrusted
                                                ? Colors.green.shade700
                                                : Colors.orange.shade800,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 3),
                                  Text(
                                    tr('networkProxy.localCaDesc'),
                                    style: TextStyle(
                                      fontSize: 12,
                                      color: Theme.of(ctx).hintColor,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            if (_sysProxyStatus!.caTrusted)
                              OutlinedButton.icon(
                                key: const ValueKey('local_ca_remove_btn'),
                                style: OutlinedButton.styleFrom(
                                  foregroundColor: Colors.red.shade700,
                                  side: BorderSide(
                                    color: Colors.red.withValues(alpha: 0.55),
                                  ),
                                ),
                                onPressed: busy
                                    ? null
                                    : () async {
                                        setDialogState(() {
                                          busy = true;
                                          errorMsg = null;
                                        });
                                        try {
                                          final updated =
                                              await _api.removeLocalProxyCa();
                                          if (mounted) {
                                            setState(
                                              () => _sysProxyStatus = updated,
                                            );
                                          }
                                          if (mounted) {
                                            ScaffoldMessenger.of(context)
                                                .showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                  tr(
                                                    'networkProxy.localCaRemovedMsg',
                                                  ),
                                                ),
                                              ),
                                            );
                                          }
                                        } catch (e) {
                                          errorMsg = e.toString();
                                        } finally {
                                          if (ctx.mounted) {
                                            setDialogState(() => busy = false);
                                          }
                                        }
                                      },
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 16,
                                ),
                                label: Text(
                                  busy
                                      ? tr('networkProxy.localCaRemoving')
                                      : tr('networkProxy.localCaRemoveBtn'),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              )
                            else
                              ElevatedButton.icon(
                                key: const ValueKey('local_ca_install_btn'),
                                onPressed: busy
                                    ? null
                                    : () async {
                                        setDialogState(() {
                                          busy = true;
                                          errorMsg = null;
                                        });
                                        try {
                                          final updated =
                                              await _api.installLocalProxyCa();
                                          if (mounted) {
                                            setState(
                                              () => _sysProxyStatus = updated,
                                            );
                                          }
                                          if (mounted) {
                                            ScaffoldMessenger.of(context)
                                                .showSnackBar(
                                              SnackBar(
                                                content: Text(
                                                  tr(
                                                    'networkProxy.localCaInstalledMsg',
                                                  ),
                                                ),
                                              ),
                                            );
                                          }
                                        } catch (e) {
                                          errorMsg = e.toString();
                                        } finally {
                                          if (ctx.mounted) {
                                            setDialogState(() => busy = false);
                                          }
                                        }
                                      },
                                icon: const Icon(Icons.verified_user, size: 15),
                                label: Text(
                                  busy
                                      ? tr('networkProxy.localCaInstalling')
                                      : tr('networkProxy.localCaInstallBtn'),
                                  style: const TextStyle(fontSize: 12),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ],
                    Text(
                      tr('networkProxy.caManagerTitle'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 13,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Text(
                      tr('networkProxy.caImportHint'),
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(ctx).hintColor,
                      ),
                    ),
                    if (errorMsg != null) ...[
                      const SizedBox(height: 8),
                      SelectableText(
                        errorMsg!,
                        style: const TextStyle(color: Colors.red, fontSize: 12),
                      ),
                    ],
                    const SizedBox(height: 10),
                    ...caList.map((item) {
                      final isActive = item.active;
                      return Container(
                        margin: const EdgeInsets.only(bottom: 8),
                        decoration: BoxDecoration(
                          color: isActive
                              ? Colors.teal.withValues(alpha: 0.08)
                              : Colors.grey.withValues(alpha: 0.06),
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: isActive
                                ? Colors.teal.withValues(alpha: 0.5)
                                : Colors.grey.withValues(alpha: 0.25),
                          ),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(8),
                          onTap: busy ? null : () => handleSelect(item),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 10,
                              vertical: 8,
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  isActive
                                      ? Icons.radio_button_checked
                                      : Icons.radio_button_unchecked,
                                  color: isActive ? Colors.teal : Colors.grey,
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        crossAxisAlignment:
                                            WrapCrossAlignment.center,
                                        children: [
                                          Text(
                                            item.name.isNotEmpty
                                                ? item.name
                                                : item.commonName,
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                              fontSize: 13,
                                            ),
                                            overflow: TextOverflow.ellipsis,
                                          ),
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 1,
                                            ),
                                            decoration: BoxDecoration(
                                              color: item.isCustom
                                                  ? Colors.teal
                                                      .withValues(alpha: 0.15)
                                                  : Colors.blueGrey
                                                      .withValues(alpha: 0.15),
                                              borderRadius:
                                                  BorderRadius.circular(6),
                                            ),
                                            child: Text(
                                              item.isCustom
                                                  ? tr(
                                                      'networkProxy.caBadgeCustom',
                                                    )
                                                  : tr(
                                                      'networkProxy.caBadgeDefault',
                                                    ),
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold,
                                                color: item.isCustom
                                                    ? Colors.teal
                                                    : Colors.blueGrey,
                                              ),
                                            ),
                                          ),
                                          if (isActive)
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 6,
                                                vertical: 1,
                                              ),
                                              decoration: BoxDecoration(
                                                color: Colors.teal,
                                                borderRadius:
                                                    BorderRadius.circular(6),
                                              ),
                                              child: Text(
                                                tr(
                                                  'networkProxy.caActiveBadge',
                                                ),
                                                style: const TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.bold,
                                                  color: Colors.white,
                                                ),
                                              ),
                                            ),
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        'CN: ${item.commonName}  |  ${item.notBefore} ~ ${item.notAfter}',
                                        style: TextStyle(
                                          fontFamily: AppFontFamily.mono,
                                          fontSize: 11,
                                        ),
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    ],
                                  ),
                                ),
                                if (!item.isDefault) ...[
                                  IconButton(
                                    tooltip: tr('networkProxy.caRenameTitle'),
                                    icon: const Icon(Icons.edit, size: 17),
                                    visualDensity: VisualDensity.compact,
                                    onPressed:
                                        busy ? null : () => handleRename(item),
                                  ),
                                  IconButton(
                                    tooltip: tr('networkProxy.delete'),
                                    icon: const Icon(
                                      Icons.delete_outline,
                                      size: 18,
                                      color: Colors.red,
                                    ),
                                    visualDensity: VisualDensity.compact,
                                    onPressed:
                                        busy ? null : () => handleDelete(item),
                                  ),
                                ],
                              ],
                            ),
                          ),
                        ),
                      );
                    }),
                    const SizedBox(height: 8),
                    // Mobile QR Code Card — scan directly on iOS / Wi-Fi Android
                    Builder(
                      builder: (_) {
                        final isRunning = _status?.running ?? false;
                        final activePort = _status?.port ?? 8899;
                        final lanIps = _status?.ips ?? const <String>[];
                        final qrIp = (_selectedIp != null &&
                                lanIps.contains(_selectedIp))
                            ? _selectedIp!
                            : (lanIps.isNotEmpty ? lanIps.first : '127.0.0.1');
                        final qrUrl = 'http://$qrIp:$activePort/';
                        return Container(
                          key: const ValueKey('ca_dialog_qr_card'),
                          width: double.infinity,
                          padding: const EdgeInsets.all(12),
                          margin: const EdgeInsets.only(bottom: 10),
                          decoration: BoxDecoration(
                            color: Colors.teal.withValues(alpha: 0.06),
                            borderRadius: BorderRadius.circular(10),
                            border: Border.all(
                              color: Colors.teal.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              QrCodeView(
                                key: const ValueKey('ca_dialog_qr_code'),
                                data: qrUrl,
                                size: 124,
                              ),
                              const SizedBox(width: 14),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Row(
                                      children: [
                                        const Icon(
                                          Icons.qr_code_2,
                                          size: 17,
                                          color: Colors.teal,
                                        ),
                                        const SizedBox(width: 6),
                                        Expanded(
                                          child: Text(
                                            tr('networkProxy.caQrTitle'),
                                            style: const TextStyle(
                                              fontWeight: FontWeight.bold,
                                              fontSize: 13,
                                            ),
                                          ),
                                        ),
                                      ],
                                    ),
                                    const SizedBox(height: 6),
                                    Text(
                                      isRunning
                                          ? tr('networkProxy.caQrHintRunning')
                                          : tr('networkProxy.caQrHintStopped'),
                                      style: TextStyle(
                                        fontSize: 12,
                                        height: 1.35,
                                        color: isRunning
                                            ? Theme.of(ctx).hintColor
                                            : Colors.orange.shade800,
                                      ),
                                    ),
                                    const SizedBox(height: 8),
                                    Wrap(
                                      spacing: 8,
                                      runSpacing: 6,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 8,
                                            vertical: 4,
                                          ),
                                          decoration: BoxDecoration(
                                            color: Theme.of(ctx)
                                                .colorScheme
                                                .surfaceContainerHighest
                                                .withValues(alpha: 0.6),
                                            borderRadius:
                                                BorderRadius.circular(6),
                                          ),
                                          child: SelectableText(
                                            qrUrl,
                                            style: TextStyle(
                                              fontFamily: AppFontFamily.mono,
                                              fontFamilyFallback:
                                                  AppFontFamily.monoFallback,
                                              fontSize: 12,
                                              fontWeight: FontWeight.w600,
                                            ),
                                          ),
                                        ),
                                        OutlinedButton.icon(
                                          onPressed: () {
                                            Clipboard.setData(
                                              ClipboardData(text: qrUrl),
                                            );
                                            if (mounted) {
                                              ScaffoldMessenger.of(context)
                                                  .showSnackBar(
                                                SnackBar(
                                                  content: Text(
                                                    tr(
                                                      'networkProxy.caQrUrlCopied',
                                                      {'url': qrUrl},
                                                    ),
                                                  ),
                                                ),
                                              );
                                            }
                                          },
                                          style: OutlinedButton.styleFrom(
                                            visualDensity:
                                                VisualDensity.compact,
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 10,
                                            ),
                                          ),
                                          icon: const Icon(
                                            Icons.copy,
                                            size: 14,
                                          ),
                                          label: Text(
                                            tr('networkProxy.caQrCopyUrl'),
                                            style: const TextStyle(fontSize: 12),
                                          ),
                                        ),
                                        if (!isRunning)
                                          ElevatedButton.icon(
                                            onPressed: busy
                                                ? null
                                                : () async {
                                                    setDialogState(
                                                      () => busy = true,
                                                    );
                                                    await _toggleProxy();
                                                    if (ctx.mounted) {
                                                      setDialogState(
                                                        () => busy = false,
                                                      );
                                                    }
                                                  },
                                            style: ElevatedButton.styleFrom(
                                              visualDensity:
                                                  VisualDensity.compact,
                                            ),
                                            icon: const Icon(
                                              Icons.play_arrow,
                                              size: 15,
                                            ),
                                            label: Text(
                                              tr('networkProxy.caQrStartNow'),
                                              style:
                                                  const TextStyle(fontSize: 12),
                                            ),
                                          ),
                                      ],
                                    ),
                                    if (lanIps.length > 1) ...[
                                      const SizedBox(height: 6),
                                      Wrap(
                                        spacing: 6,
                                        runSpacing: 4,
                                        children: lanIps
                                            .map(
                                              (ip) => ChoiceChip(
                                                label: Text(
                                                  ip,
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontFamily:
                                                        AppFontFamily.mono,
                                                    fontFamilyFallback:
                                                        AppFontFamily
                                                            .monoFallback,
                                                  ),
                                                ),
                                                selected: ip == qrIp,
                                                visualDensity:
                                                    VisualDensity.compact,
                                                onSelected: (_) {
                                                  setState(
                                                    () => _selectedIp = ip,
                                                  );
                                                  setDialogState(() {});
                                                },
                                              ),
                                            )
                                            .toList(),
                                      ),
                                    ],
                                  ],
                                ),
                              ),
                            ],
                          ),
                        );
                      },
                    ),
                    AndroidCaPushSection(
                      key: ValueKey(
                        caList.where((ca) => ca.active).firstOrNull
                            ?.sha256Fingerprint,
                      ),
                      enabled: !busy,
                    ),
                    ExpansionTile(
                      tilePadding: EdgeInsets.zero,
                      title: Text(
                        tr('networkProxy.caInstallGuideTitle'),
                        style: const TextStyle(
                          fontWeight: FontWeight.bold,
                          fontSize: 13,
                        ),
                      ),
                      childrenPadding: const EdgeInsets.only(bottom: 8),
                      children: [
                        Container(
                          padding: const EdgeInsets.all(10),
                          decoration: BoxDecoration(
                            color: Colors.blue.withValues(alpha: 0.08),
                            borderRadius: BorderRadius.circular(8),
                            border: Border.all(
                              color: Colors.blue.withValues(alpha: 0.3),
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(Icons.download, color: Colors.blue),
                              const SizedBox(width: 8),
                              Expanded(
                                child: SelectableText(
                                  tr('networkProxy.caDownloadStep'),
                                  style: const TextStyle(fontSize: 12.5),
                                ),
                              ),
                            ],
                          ),
                        ),
                        const SizedBox(height: 12),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            tr('networkProxy.caIosStep'),
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SelectableText(
                            tr('networkProxy.caIosDetail'),
                            style: const TextStyle(fontSize: 12, height: 1.4),
                          ),
                        ),
                        const SizedBox(height: 12),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            tr('networkProxy.caAndroidStep'),
                            style: const TextStyle(fontWeight: FontWeight.bold),
                          ),
                        ),
                        const SizedBox(height: 4),
                        Align(
                          alignment: Alignment.centerLeft,
                          child: SelectableText(
                            tr('networkProxy.caAndroidDetail'),
                            style: const TextStyle(fontSize: 12, height: 1.4),
                          ),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              OutlinedButton.icon(
                onPressed: busy
                    ? null
                    : () {
                        Navigator.pop(ctx);
                        _exportCaCert();
                      },
                icon: const Icon(Icons.save_alt, size: 16),
                label: Text(tr('networkProxy.saveCaFile')),
              ),
              ElevatedButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('OK'),
              ),
            ],
          );
            },
          );
        },
      ),
    );
    await _loadActiveCaInfo();
  }

  Future<void> _exportRules() async {
    if (_rules.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(tr('networkProxy.noRulesToExport'))),
      );
      return;
    }
    try {
      final location = await getSaveLocation(
        suggestedName: 'adb-tool-mock-rules.json',
        acceptedTypeGroups: const [
          XTypeGroup(label: 'JSON', extensions: ['json']),
        ],
      );
      if (location == null) return;
      final payload = const JsonEncoder.withIndent('  ').convert(
        _rules.map((r) => r.toJson()).toList(),
      );
      await File(location.path).writeAsString(payload);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              tr('networkProxy.rulesExported', {'count': '${_rules.length}'}),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    }
  }

  Future<bool> _importRules() async {
    try {
      final file = await openFile(
        acceptedTypeGroups: const [
          XTypeGroup(label: 'JSON', extensions: ['json']),
        ],
      );
      if (file == null) return false;
      final raw = await file.readAsString();
      final decoded = jsonDecode(raw);
      final List<dynamic> list;
      if (decoded is List) {
        list = decoded;
      } else if (decoded is Map && decoded['rules'] is List) {
        list = decoded['rules'] as List;
      } else {
        throw const FormatException('Expected JSON array or {"rules": [...]}');
      }
      final incoming = list
          .whereType<Map>()
          .map(
            (m) => MockRule.fromJson(
              m.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList();
      final updated = await _api.importMockRules(incoming, replace: false);
      if (mounted) {
        setState(() => _rules = updated);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              tr('networkProxy.rulesImported', {'count': '${incoming.length}'}),
            ),
          ),
        );
      }
      return true;
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
      return false;
    }
  }

  void _openRulesManager() {
    showDialog(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setDialogState) {
          return LayoutBuilder(
            builder: (ctx, viewport) {
              final maxW = viewport.maxWidth.isFinite
                  ? viewport.maxWidth
                  : MediaQuery.sizeOf(ctx).width;
              final maxH = viewport.maxHeight.isFinite
                  ? viewport.maxHeight
                  : MediaQuery.sizeOf(ctx).height;
              final hInset = maxW < 520 ? 16.0 : 40.0;
              final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 700.0);
              final dialogH = (maxH - 200).clamp(180.0, 400.0);
              return AlertDialog(
                insetPadding: EdgeInsets.symmetric(
                  horizontal: hInset,
                  vertical: 20,
                ),
                title: Row(
                  children: [
                    const Icon(Icons.auto_fix_high, color: Colors.purple),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        tr('networkProxy.ruleManager'),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    const SizedBox(width: 8),
                    ElevatedButton.icon(
                      onPressed: () async {
                        final newRule = await _showRuleEditDialog(null);
                        if (newRule != null) {
                          await _loadRules();
                          setDialogState(() {});
                          setState(() {});
                        }
                      },
                      icon: const Icon(Icons.add, size: 16),
                      label: Text(tr('networkProxy.addRule')),
                    ),
                  ],
                ),
                content: SizedBox(
                  width: dialogW,
                  height: dialogH,
              child: _rules.isEmpty
                  ? Center(
                      child: Text(
                        tr('networkProxy.noRules'),
                        style: TextStyle(color: Theme.of(context).hintColor),
                      ),
                    )
                  : ListView.separated(
                      itemCount: _rules.length,
                      separatorBuilder: (_, __) => const Divider(height: 1),
                      itemBuilder: (ctx, i) {
                        final rule = _rules[i];
                        final isMock = rule.action == 'mock';
                        final isJsonPatch = rule.action == 'json_patch';
                        final isFault = rule.action == 'fault';
                        final accentColor = isMock
                            ? Colors.purple
                            : (isJsonPatch
                                ? Colors.teal
                                : (isFault ? Colors.deepOrange : Colors.indigo));
                        final badgeText = isMock
                            ? 'MOCK (${rule.mockStatus})'
                            : (isJsonPatch
                                ? 'JSON PATCH (${rule.jsonPatches.length})'
                                : (isFault
                                    ? 'FAULT · ${rule.faultType.toUpperCase()}'
                                    : 'REWRITE'));
                        return Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                          child: Row(
                            children: [
                              Icon(
                                isMock
                                    ? Icons.reply_all
                                    : (isJsonPatch
                                        ? Icons.tune
                                        : (isFault
                                            ? Icons.bolt
                                            : Icons.find_replace)),
                                color: accentColor,
                                size: 20,
                              ),
                              const SizedBox(width: 10),
                              Expanded(
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Wrap(
                                      spacing: 6,
                                      runSpacing: 4,
                                      crossAxisAlignment:
                                          WrapCrossAlignment.center,
                                      children: [
                                        Text(
                                          rule.name,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.bold,
                                          ),
                                        ),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 2,
                                          ),
                                          decoration: BoxDecoration(
                                            color: accentColor.withValues(
                                              alpha: 0.15,
                                            ),
                                            borderRadius:
                                                BorderRadius.circular(4),
                                          ),
                                          child: Text(
                                            badgeText,
                                            style: TextStyle(
                                              fontSize: 10,
                                              fontWeight: FontWeight.bold,
                                              color: accentColor,
                                            ),
                                          ),
                                        ),
                                        if (rule.delayMs > 0)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.amber
                                                  .withValues(alpha: 0.2),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              '+${rule.delayMs}ms',
                                              style: TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold,
                                                color: Colors.amber.shade900,
                                              ),
                                            ),
                                          ),
                                        if (rule.method.isNotEmpty)
                                          Container(
                                            padding: const EdgeInsets.symmetric(
                                              horizontal: 6,
                                              vertical: 2,
                                            ),
                                            decoration: BoxDecoration(
                                              color: Colors.blueGrey.withValues(
                                                alpha: 0.15,
                                              ),
                                              borderRadius:
                                                  BorderRadius.circular(4),
                                            ),
                                            child: Text(
                                              rule.method,
                                              style: const TextStyle(
                                                fontSize: 10,
                                                fontWeight: FontWeight.bold,
                                              ),
                                            ),
                                          ),
                                      ],
                                    ),
                                    const SizedBox(height: 2),
                                    Text(
                                      rule.urlPattern,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: AppFontFamily.mono,
                                        fontSize: 11,
                                        color: Theme.of(ctx).hintColor,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                              Switch(
                                value: rule.enabled,
                                onChanged: (val) async {
                                  final updated = rule.copyWith(enabled: val);
                                  await _api.saveMockRule(updated);
                                  await _loadRules();
                                  setDialogState(() {});
                                  setState(() {});
                                },
                              ),
                              IconButton(
                                icon: const Icon(Icons.edit, size: 18),
                                visualDensity: VisualDensity.compact,
                                onPressed: () async {
                                  final edited =
                                      await _showRuleEditDialog(rule);
                                  if (edited != null) {
                                    await _loadRules();
                                    setDialogState(() {});
                                    setState(() {});
                                  }
                                },
                              ),
                              IconButton(
                                icon: Icon(
                                  Icons.delete,
                                  size: 18,
                                  color: AppSemanticColors.of(ctx).danger,
                                ),
                                visualDensity: VisualDensity.compact,
                                onPressed: () async {
                                  await _api.deleteMockRule(rule.id);
                                  await _loadRules();
                                  setDialogState(() {});
                                  setState(() {});
                                },
                              ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
            actions: [
              OutlinedButton.icon(
                onPressed: () async {
                  final ok = await _importRules();
                  if (ok && ctx.mounted) {
                    setDialogState(() {});
                  }
                },
                icon: const Icon(Icons.file_upload_outlined, size: 16),
                label: Text(tr('networkProxy.importRules')),
              ),
              OutlinedButton.icon(
                onPressed: _rules.isEmpty ? null : _exportRules,
                icon: const Icon(Icons.file_download_outlined, size: 16),
                label: Text(tr('networkProxy.exportRules')),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(tr('networkProxy.close')),
              ),
            ],
          );
            },
          );
        },
      ),
    );
  }

  Future<MockRule?> _showRuleEditDialog(
    MockRule? initial, {
    String? sampleResponseJson,
  }) {
    return showMockRuleEditDialog(
      context,
      initial: initial,
      sampleResponseJson: sampleResponseJson,
      onSave: (rule) => _api.saveMockRule(rule),
    );
  }

  Future<void> _quickMockField(
    ProxySession session,
    JsonTreeNode node,
  ) async {
    final res = await showQuickFieldMockDialog(
      context,
      session: session,
      node: node,
      existingRules: _rules,
    );
    if (res == null || !mounted) return;

    if (res.openAdvancedEditor) {
      final saved = await _showRuleEditDialog(
        res.rule,
        sampleResponseJson: session.responseBody,
      );
      if (saved != null) {
        await _loadRules();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('networkProxy.ruleSaved'))),
          );
        }
      }
      return;
    }

    try {
      await _api.saveMockRule(res.rule);
      await _loadRules();
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(
              res.isUpdatingExisting
                  ? tr('networkProxy.ruleUpdated')
                  : tr('networkProxy.ruleSaved'),
            ),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    }
  }

  void _quickMockSession(ProxySession session) {
    final uri = Uri.tryParse(session.url);
    final defaultPattern =
        (uri != null && uri.path.isNotEmpty) ? uri.path : session.url;
    final initialRule = MockRule(
      id: 'rule_${DateTime.now().millisecondsSinceEpoch}',
      name: 'Mock: $defaultPattern',
      enabled: true,
      urlPattern: defaultPattern,
      isRegex: false,
      method: session.method,
      action: 'mock',
      mockStatus: session.statusCode > 0 ? session.statusCode : 200,
      mockHeaders: session.responseHeaders,
      mockBody: session.responseBody,
    );
    _showRuleEditDialog(
      initialRule,
      sampleResponseJson: session.responseBody,
    ).then((saved) {
      if (saved != null) {
        _loadRules();
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(tr('networkProxy.ruleSaved'))),
          );
        }
      }
    });
  }

  void _acceptReplayedSession(ProxySession result) {
    if (!mounted) return;
    setState(() {
      _upsertSession(result);
      _selectedSession = result;
      _inspectorTab = 0;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          tr('networkProxy.replaySuccess', {
            'status': '${result.statusCode}',
            'ms': '${result.durationMs}',
          }),
        ),
      ),
    );
  }

  Future<void> _repeatSession(ProxySession session) async {
    if (_replaying || session.method.toUpperCase() == 'CONNECT') return;
    setState(() => _replaying = true);
    try {
      final result = await _api.replayProxyRequest(
        method: session.method,
        url: session.url,
        headers: session.requestHeaders,
        body: session.requestBody,
      );
      _acceptReplayedSession(result);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _replaying = false);
    }
  }

  Future<void> _editAndReplaySession(ProxySession session) async {
    if (session.method.toUpperCase() == 'CONNECT') return;
    final result = await showRequestReplayDialog(
      context,
      initialSession: session,
      onSend: ({
        required String method,
        required String url,
        required Map<String, String> headers,
        required String body,
        required bool followRedirects,
      }) {
        return _api.replayProxyRequest(
          method: method,
          url: url,
          headers: headers,
          body: body,
          followRedirects: followRedirects,
        );
      },
    );
    if (result != null) {
      _acceptReplayedSession(result);
    }
  }

  Future<void> _showSessionContextMenu(
    BuildContext menuContext,
    Offset globalPosition,
    ProxySession session,
  ) async {
    final overlay =
        Overlay.of(menuContext).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;

    final host = extractSessionHost(session);
    final isFocused = host.isNotEmpty && _focusedHosts.contains(host);
    final clientId = resolveSessionClientId(session);
    final isFilteredClient = clientId.isNotEmpty && _clientFilter == clientId;
    final isTunnel = session.method.toUpperCase() == 'CONNECT';

    final selected = await showMenu<String>(
      context: menuContext,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(globalPosition.dx, globalPosition.dy, 1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        if (clientId.isNotEmpty)
          PopupMenuItem(
            value: isFilteredClient ? 'clear_client' : 'filter_client',
            child: Row(
              children: [
                Icon(
                  _clientSourceIcon(clientSourceKindForId(clientId)),
                  size: 16,
                ),
                const SizedBox(width: 8),
                Text(
                  isFilteredClient
                      ? tr('networkProxy.showAllClients')
                      : tr('networkProxy.filterOnlyThisClient'),
                ),
              ],
            ),
          ),
        if (host.isNotEmpty)
          PopupMenuItem(
            value: isFocused ? 'unfocus' : 'focus',
            child: Row(
              children: [
                Icon(
                  isFocused
                      ? Icons.filter_center_focus
                      : Icons.center_focus_strong,
                  size: 16,
                ),
                const SizedBox(width: 8),
                Text(
                  isFocused
                      ? tr('networkProxy.unfocusHost')
                      : tr('networkProxy.focusHost'),
                ),
              ],
            ),
          ),
        if (host.isNotEmpty)
          PopupMenuItem(
            value: 'ignore',
            child: Row(
              children: [
                const Icon(Icons.block, size: 16),
                const SizedBox(width: 8),
                Text(tr('networkProxy.ignoreHost')),
              ],
            ),
          ),
        if (host.isNotEmpty &&
            (_passthroughHosts.contains(host) ||
                !PassthroughHostMatcher(_passthroughHosts).matches(host)))
          PopupMenuItem(
            value: 'toggle_passthrough',
            child: Row(
              children: [
                const Icon(Icons.alt_route, size: 16, color: Colors.orange),
                const SizedBox(width: 8),
                Text(
                  tr(_passthrough.decryptSelected
                      ? (_passthroughHosts.contains(host)
                          ? 'networkProxy.decryptHostRemoveMenu'
                          : 'networkProxy.decryptHostAddMenu')
                      : (_passthroughHosts.contains(host)
                          ? 'networkProxy.passthroughRemoveHostMenu'
                          : 'networkProxy.passthroughAddHostMenu')),
                ),
              ],
            ),
          ),
        if (host.isNotEmpty)
          PopupMenuItem(
            value: 'throttle_host',
            child: Row(
              children: [
                Icon(
                  Icons.network_check,
                  size: 16,
                  color: AppSemanticColors.of(context).warning,
                ),
                const SizedBox(width: 8),
                Text(tr('networkProxy.throttleContextHost')),
              ],
            ),
          ),
        if (clientId.isNotEmpty && clientId != 'replay' && clientId != 'har')
          PopupMenuItem(
            value: 'throttle_client',
            child: Row(
              children: [
                Icon(
                  Icons.speed,
                  size: 16,
                  color: AppSemanticColors.of(context).warning,
                ),
                const SizedBox(width: 8),
                Text(tr('networkProxy.throttleContextClient')),
              ],
            ),
          ),
        if (host.isNotEmpty) const PopupMenuDivider(height: 8),
        PopupMenuItem(
          value: 'copy_url',
          child: Row(
            children: [
              const Icon(Icons.copy, size: 16),
              const SizedBox(width: 8),
              Text(tr('networkProxy.copyUrl')),
            ],
          ),
        ),
        if (!isTunnel)
          PopupMenuItem(
            value: 'copy_curl',
            child: Row(
              children: [
                const Icon(Icons.terminal, size: 16),
                const SizedBox(width: 8),
                Text(tr('networkProxy.copyCurl')),
              ],
            ),
          ),
        if (!isTunnel)
          PopupMenuItem(
            value: 'copy_bug',
            child: Row(
              children: [
                const Icon(Icons.bug_report_outlined, size: 16),
                const SizedBox(width: 8),
                Text(tr('networkProxy.copyBugSummary')),
              ],
            ),
          ),
        if (!isTunnel)
          PopupMenuItem(
            value: 'repeat',
            child: Row(
              children: [
                const Icon(Icons.replay, size: 16),
                const SizedBox(width: 8),
                Text(tr('networkProxy.repeatRequest')),
              ],
            ),
          ),
        if (!isTunnel)
          PopupMenuItem(
            value: 'edit_replay',
            child: Row(
              children: [
                const Icon(Icons.edit_note, size: 16),
                const SizedBox(width: 8),
                Text(tr('networkProxy.editAndReplay')),
              ],
            ),
          ),
        if (!isTunnel)
          PopupMenuItem(
            value: 'quick_mock',
            child: Row(
              children: [
                const Icon(Icons.auto_fix_high, size: 16, color: Colors.purple),
                const SizedBox(width: 8),
                Text(tr('networkProxy.quickMock')),
              ],
            ),
          ),
      ],
    );

    if (selected == null || !mounted) return;
    switch (selected) {
      case 'filter_client':
        setState(() => _changeClientFilter(clientId));
        break;
      case 'clear_client':
        setState(() => _changeClientFilter(''));
        break;
      case 'focus':
        setState(() {
          _ignoredHosts.remove(host);
          _focusedHosts.add(host);
        });
        break;
      case 'unfocus':
        setState(() => _focusedHosts.remove(host));
        break;
      case 'ignore':
        setState(() {
          _focusedHosts.remove(host);
          _ignoredHosts.add(host);
        });
        break;
      case 'toggle_passthrough':
        await _toggleHostPassthrough(host);
        break;
      case 'throttle_host':
        {
          final deviceProvider = context.read<DeviceProvider>();
          final androidTargets =
              collectOnlineAndroidProxyTargets(deviceProvider);
          final wifiIpLabels = _collectWifiDeviceIpLabels(deviceProvider);
          final clientSourceOptions = collectClientSourceOptions(
            _sessions,
            wifiIpLabels: wifiIpLabels,
            localLabel: tr('networkProxy.clientLocal'),
            replayLabel: tr('networkProxy.clientReplay'),
          );
          final base = _throttle.enabled
              ? _throttle
              : ProxyThrottleProfile.forPreset('3g');
          await _openThrottleDialog(
            androidTargets,
            clientSourceOptions,
            wifiIpLabels,
            overrideInitialProfile: base.copyWith(
              enabled: true,
              hostPattern: host,
              hostMode: 'include',
            ),
          );
        }
        break;
      case 'throttle_client':
        {
          final deviceProvider = context.read<DeviceProvider>();
          final androidTargets =
              collectOnlineAndroidProxyTargets(deviceProvider);
          final wifiIpLabels = _collectWifiDeviceIpLabels(deviceProvider);
          final clientSourceOptions = collectClientSourceOptions(
            _sessions,
            wifiIpLabels: wifiIpLabels,
            localLabel: tr('networkProxy.clientLocal'),
            replayLabel: tr('networkProxy.clientReplay'),
          );
          final base = _throttle.enabled
              ? _throttle
              : ProxyThrottleProfile.forPreset('3g');
          await _openThrottleDialog(
            androidTargets,
            clientSourceOptions,
            wifiIpLabels,
            overrideInitialProfile: base.copyWith(
              enabled: true,
              targetClientId: clientId,
            ),
          );
        }
        break;
      case 'copy_url':
        Clipboard.setData(ClipboardData(text: session.url));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('networkProxy.copied'))),
        );
        break;
      case 'copy_curl':
        Clipboard.setData(ClipboardData(text: _buildCurlCommand(session)));
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('networkProxy.curlCopied'))),
        );
        break;
      case 'copy_bug':
        Clipboard.setData(
          ClipboardData(text: buildBugSummaryMarkdown(session)),
        );
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('networkProxy.bugSummaryCopied'))),
        );
        break;
      case 'repeat':
        await _repeatSession(session);
        break;
      case 'edit_replay':
        await _editAndReplaySession(session);
        break;
      case 'quick_mock':
        _quickMockSession(session);
        break;
    }
  }

  String _buildCurlCommand(ProxySession session) {
    return buildCurlCommandForSession(session);
  }

  String? _findHeaderIgnoreCase(Map<String, String> headers, String name) {
    final target = name.toLowerCase();
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == target) return entry.value;
    }
    return null;
  }

  IconData _clientSourceIcon(ClientSourceKind kind) {
    switch (kind) {
      case ClientSourceKind.usb:
        return Icons.smartphone;
      case ClientSourceKind.wifi:
        return Icons.wifi;
      case ClientSourceKind.local:
        return Icons.computer;
      case ClientSourceKind.replay:
        return Icons.replay;
      case ClientSourceKind.other:
        return Icons.devices_outlined;
    }
  }

  Map<String, String> _collectWifiDeviceIpLabels(DeviceProvider provider) {
    return collectWifiDeviceIpLabels(provider);
  }

  Color _getStatusColor(int code) {
    final semantic = AppSemanticColors.of(context);
    if (code >= 200 && code < 300) return semantic.success;
    if (code >= 300 && code < 400) return semantic.info;
    if (code >= 400 && code < 500) return semantic.warning;
    if (code >= 500) return semantic.danger;
    return Theme.of(context).colorScheme.onSurfaceVariant;
  }

  Color _getMethodColor(String method) {
    final semantic = AppSemanticColors.of(context);
    final theme = Theme.of(context);
    switch (method.toUpperCase()) {
      case 'GET':
        return semantic.info;
      case 'POST':
        return semantic.success;
      case 'PUT':
        return semantic.warning;
      case 'DELETE':
        return semantic.danger;
      case 'PATCH':
        return theme.colorScheme.tertiary;
      case 'CONNECT':
        return theme.colorScheme.secondary;
      default:
        return theme.colorScheme.onSurfaceVariant;
    }
  }

  String _formatSize(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  void _showFilterHelpDialog() {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    const examples = [
      'method:get',
      'method:post',
      'status:4xx',
      'status:5xx',
      'ms:>1000',
      'body:error',
      'header:authorization',
      'device:local',
      'host:api.',
      '-qr_code',
    ];
    showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Row(
          children: [
            Icon(Icons.help_outline, size: 20, color: theme.colorScheme.primary),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                tr('networkProxy.filterHelpTitle'),
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 460),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SelectableText(
                tr('networkProxy.filterSyntaxHelp'),
                style: const TextStyle(fontSize: AppFontSize.subtitle, height: 1.5),
              ),
              const SizedBox(height: 12),
              Text(
                tr('networkProxy.filterQuickExamples'),
                style: TextStyle(
                  fontSize: AppFontSize.body,
                  fontWeight: FontWeight.w600,
                  color: theme.hintColor,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: examples
                    .map(
                      (ex) => ActionChip(
                        label: Text(
                          ex,
                          style: TextStyle(
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            fontSize: AppFontSize.body,
                          ),
                        ),
                        backgroundColor: semantic.surfaceSubtle,
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          final current = _searchCtrl.text.trim();
                          final next = current.isEmpty ? ex : '$current $ex';
                          _searchCtrl.text = next;
                          _searchCtrl.selection = TextSelection.collapsed(
                            offset: next.length,
                          );
                          setState(() => _searchFilter = next);
                          Navigator.pop(ctx);
                        },
                      ),
                    )
                    .toList(),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('networkProxy.close')),
          ),
        ],
      ),
    );
  }

  ButtonStyle _compactHeaderOutlinedStyle(
    BuildContext context, {
    Color? accentColor,
    bool active = false,
  }) {
    final semantic = AppSemanticColors.of(context);
    final theme = Theme.of(context);
    return OutlinedButton.styleFrom(
      fixedSize: const Size.fromHeight(32),
      minimumSize: const Size(0, 32),
      maximumSize: const Size(double.infinity, 32),
      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      visualDensity: VisualDensity.standard,
      padding: const EdgeInsets.symmetric(horizontal: 10),
      textStyle: const TextStyle(
        fontSize: AppFontSize.body,
        fontWeight: FontWeight.w500,
      ),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      backgroundColor: active && accentColor != null
          ? accentColor.withValues(alpha: 0.11)
          : theme.colorScheme.surface,
      foregroundColor: active && accentColor != null
          ? accentColor
          : theme.colorScheme.onSurface,
      side: BorderSide(
        color: active && accentColor != null
            ? accentColor.withValues(alpha: 0.65)
            : semantic.borderSubtle,
      ),
    );
  }

  Widget _buildHeaderDivider(AppSemanticColors semantic) {
    return Container(
      width: 1,
      height: 18,
      margin: const EdgeInsets.symmetric(horizontal: 2),
      color: semantic.borderSubtle,
    );
  }

  Widget _buildCompactIconBox(
    BuildContext context, {
    required Widget child,
  }) {
    final semantic = AppSemanticColors.of(context);
    final theme = Theme.of(context);
    return Material(
      color: theme.colorScheme.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        side: BorderSide(color: semantic.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: 32,
        height: 32,
        child: child,
      ),
    );
  }

  Widget _buildDeviceProxyButton(
    BuildContext context, {
    required List<AndroidProxyTarget> androidTargets,
    required int port,
    required List<String> ips,
    required AppSemanticColors semantic,
  }) {
    final activeTargets = androidTargets
        .where((t) => isAdbProxyActive(_deviceProxies[t.stableSerial]))
        .toList();

    final hasAnyActive = activeTargets.isNotEmpty;
    final hasMismatch = activeTargets.any(
      (t) => !doesProxyMatchServer(
        _deviceProxies[t.stableSerial],
        port: port,
        lanIps: ips,
      ),
    );
    final accentColor = hasMismatch ? semantic.warning : semantic.success;

    final String tooltip;
    if (activeTargets.isNotEmpty) {
      tooltip = activeTargets
          .map((t) => '${t.displayName}: ${_deviceProxies[t.stableSerial]}')
          .join('\n');
    } else if (androidTargets.isEmpty) {
      tooltip = tr('networkProxy.noAndroidDevices');
    } else {
      tooltip = tr(
        'networkProxy.deviceProxyTooltipNone',
        {'count': '${androidTargets.length}'},
      );
    }

    final Widget labelWidget;
    if (activeTargets.isEmpty) {
      labelWidget = Text(tr('networkProxy.deviceProxyBtn'));
    } else if (activeTargets.length == 1) {
      labelWidget = ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 190),
        child: Text(
          '${tr('networkProxy.deviceProxyBtn')}: ${activeTargets.first.displayName}',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
      );
    } else {
      labelWidget = Text(
        tr(
          'networkProxy.deviceProxyActiveCount',
          {'count': '${activeTargets.length}'},
        ),
      );
    }

    return Tooltip(
      message: tooltip,
      child: OutlinedButton.icon(
        key: const ValueKey('network_proxy_device_proxy_btn'),
        onPressed: _openDeviceProxyDialog,
        style: _compactHeaderOutlinedStyle(
          context,
          accentColor: accentColor,
          active: hasAnyActive,
        ),
        icon: Icon(
          hasAnyActive ? Icons.link : Icons.phonelink_setup,
          size: 15,
        ),
        label: labelWidget,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final running = _status?.running ?? false;
    final port = _status?.port ?? 8899;
    final ips = _status?.ips ?? [];
    final deviceProvider = context.watch<DeviceProvider>();
    final androidTargets = collectOnlineAndroidProxyTargets(deviceProvider);
    final currentSerials = androidTargets.map((t) => t.stableSerial).toSet();
    if (currentSerials.length != _knownAndroidSerials.length ||
        !currentSerials.containsAll(_knownAndroidSerials)) {
      _knownAndroidSerials = currentSerials;
      _deviceProxies.removeWhere((serial, _) => !currentSerials.contains(serial));
      if (_isScreenActive()) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _isScreenActive()) {
            _checkAllDeviceProxies();
          }
        });
      }
    }

    final wifiIpLabels = _collectWifiDeviceIpLabels(deviceProvider);
    final localLabel = tr('networkProxy.clientLocal');
    final replayLabel = tr('networkProxy.clientReplay');
    final clientSourceOptions = collectClientSourceOptions(
      _sessions,
      wifiIpLabels: wifiIpLabels,
      localLabel: localLabel,
      replayLabel: replayLabel,
    );
    final activeClientOption = _clientFilter.isEmpty
        ? null
        : clientSourceOptions
            .where((o) => o.id == _clientFilter)
            .firstOrNull;

    final filteredSessions = filterProxySessions(
      _sessions,
      ProxySessionFilterConfig(
        query: _searchFilter,
        methodFilter: _methodFilter,
        clientFilter: _clientFilter,
        wifiIpLabels: wifiIpLabels,
        localLabel: localLabel,
        replayLabel: replayLabel,
        onlyMocked: _onlyMocked,
        hideTunnels: _hideTunnels,
        onlyErrors: _onlyErrors,
        hideStaticAssets: _hideStaticAssets,
        searchBody: _searchBody,
        focusedHosts: _focusedHosts,
        ignoredHosts: _ignoredHosts,
      ),
    );

    final semantic = AppSemanticColors.of(context);
    return Column(
      children: [
        // Header Tier 1: Capture Engine + Proxy Sources (left) & Session Utilities (right)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: 8,
          ),
          decoration: BoxDecoration(
            color: semantic.surfaceElevated,
            border: Border(
              bottom: BorderSide(color: semantic.borderSubtle),
            ),
          ),
          child: LayoutBuilder(
            builder: (context, headerConstraints) {
              final engineAndSources = <Widget>[
                // Start / Stop Proxy Button
                ElevatedButton.icon(
                  onPressed: _loading ? null : _toggleProxy,
                  style: ElevatedButton.styleFrom(
                    backgroundColor:
                        running ? semantic.danger : semantic.success,
                    foregroundColor: Colors.white,
                    elevation: 0,
                    fixedSize: const Size.fromHeight(32),
                    minimumSize: const Size(0, 32),
                    maximumSize: const Size(double.infinity, 32),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    visualDensity: VisualDensity.standard,
                    padding: const EdgeInsets.symmetric(horizontal: 12),
                    textStyle: const TextStyle(
                      fontSize: AppFontSize.body,
                      fontWeight: FontWeight.w600,
                    ),
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                    ),
                  ),
                  icon: Icon(running ? Icons.stop : Icons.play_arrow, size: 16),
                  label: Text(
                    running
                        ? tr('networkProxy.stop')
                        : tr('networkProxy.start'),
                  ),
                ),
                // Live running status pill
                StatusPill(
                  label: running
                      ? tr('networkProxy.statusRunning')
                      : tr('networkProxy.statusStopped'),
                  color: running
                      ? semantic.success
                      : theme.colorScheme.onSurfaceVariant,
                  showDot: true,
                ),
                // Compact inline Port input (exact 32px Container + collapsed TextField -> guaranteed vertical alignment)
                Container(
                  height: 32,
                  width: 112,
                  padding: const EdgeInsets.symmetric(horizontal: 9),
                  decoration: BoxDecoration(
                    color: running
                        ? semantic.surfaceSubtle.withValues(alpha: 0.65)
                        : semantic.surfaceSubtle,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(
                      color: running
                          ? semantic.borderSubtle.withValues(alpha: 0.6)
                          : semantic.borderSubtle,
                    ),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.center,
                    children: [
                      Text(
                        tr('networkProxy.port'),
                        style: TextStyle(
                          fontSize: AppFontSize.md,
                          color: theme.hintColor,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Expanded(
                        child: TextField(
                          controller: _portCtrl,
                          enabled: !running,
                          keyboardType: TextInputType.number,
                          maxLines: 1,
                          style: TextStyle(
                            fontSize: 13,
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            fontWeight: FontWeight.w600,
                            height: 1.2,
                            color: running
                                ? theme.hintColor
                                : theme.colorScheme.onSurface,
                          ),
                          decoration: const InputDecoration(
                            hintText: '8899',
                            isCollapsed: true,
                            filled: false,
                            border: InputBorder.none,
                            enabledBorder: InputBorder.none,
                            focusedBorder: InputBorder.none,
                            disabledBorder: InputBorder.none,
                            contentPadding: EdgeInsets.zero,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                // LAN IPs clickable badge (exact 32px height)
                if (ips.isNotEmpty)
                  Builder(
                    builder: (context) {
                      final activeIp =
                          (_selectedIp != null && ips.contains(_selectedIp))
                              ? _selectedIp!
                              : ips.first;
                      return Material(
                        color: semantic.surfaceSubtle,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          side: BorderSide(color: semantic.borderSubtle),
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: PopupMenuButton<String>(
                          tooltip: tr('networkProxy.lanIps'),
                          onSelected: (ip) {
                            setState(() => _selectedIp = ip);
                            Clipboard.setData(
                              ClipboardData(text: '$ip:$port'),
                            );
                            ScaffoldMessenger.of(context).showSnackBar(
                              SnackBar(
                                content: Text(
                                  '$ip:$port ${tr('networkProxy.copied')}',
                                ),
                              ),
                            );
                          },
                          itemBuilder: (ctx) => ips
                              .map(
                                (ip) => PopupMenuItem(
                                  value: ip,
                                  child: Row(
                                    children: [
                                      Icon(
                                        ip == activeIp
                                            ? Icons.check_circle
                                            : Icons.wifi,
                                        size: 16,
                                        color: ip == activeIp
                                            ? Colors.teal
                                            : null,
                                      ),
                                      const SizedBox(width: 8),
                                      Text('$ip:$port'),
                                    ],
                                  ),
                                ),
                              )
                              .toList(),
                          child: SizedBox(
                            height: 32,
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                              ),
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.wifi,
                                    size: 14,
                                    color:
                                        running ? Colors.teal : theme.hintColor,
                                  ),
                                  const SizedBox(width: 6),
                                  Text(
                                    '$activeIp:$port',
                                    style: TextStyle(
                                      fontSize: AppFontSize.body,
                                      fontFamily: AppFontFamily.mono,
                                      fontFamilyFallback:
                                          AppFontFamily.monoFallback,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (ips.length > 1) ...[
                                    const SizedBox(width: 2),
                                    Icon(
                                      Icons.arrow_drop_down,
                                      size: 16,
                                      color: theme.hintColor,
                                    ),
                                  ],
                                ],
                              ),
                            ),
                          ),
                        ),
                      );
                    },
                  ),
                _buildHeaderDivider(semantic),
                // Device Proxy selector (supports multiple Android devices)
                _buildDeviceProxyButton(
                  context,
                  androidTargets: androidTargets,
                  port: port,
                  ips: ips,
                  semantic: semantic,
                ),
                // Desktop System Proxy toggle (macOS / Windows browser capture)
                if (_sysProxyStatus?.supported ?? false)
                  Builder(
                    builder: (_) {
                      final sysOn = _sysProxyStatus!.enabled;
                      final needsRecovery = _hasPendingSystemProxyRecovery;
                      final target = _sysProxyStatus!.serviceName.isNotEmpty
                          ? '${_sysProxyStatus!.serviceName} · ${_sysProxyStatus!.host}:${_sysProxyStatus!.port}'
                          : '${_sysProxyStatus!.host}:${_sysProxyStatus!.port}';
                      return Tooltip(
                        message: sysOn
                            ? tr('networkProxy.systemProxyTooltipOn', {
                                'target': target,
                              })
                            : (needsRecovery
                                ? tr(
                                    'networkProxy.systemProxyRetryRestoreTooltip',
                                  )
                                : tr('networkProxy.systemProxyTooltipOff')),
                        child: OutlinedButton.icon(
                          key: const ValueKey('network_proxy_system_proxy_btn'),
                          onPressed: _sysProxyBusy ? null : _toggleSystemProxy,
                          style: _compactHeaderOutlinedStyle(
                            context,
                            accentColor: needsRecovery
                                ? semantic.warning
                                : semantic.success,
                            active: sysOn || needsRecovery,
                          ),
                          icon: _sysProxyBusy
                              ? const SizedBox(
                                  width: 13,
                                  height: 13,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                )
                              : Icon(
                                  sysOn
                                      ? Icons.public
                                      : (needsRecovery
                                          ? Icons.restore
                                          : Icons.computer),
                                  size: 15,
                                ),
                          label: Text(
                            sysOn
                                ? tr('networkProxy.systemProxyOn')
                                : (needsRecovery
                                    ? tr(
                                        'networkProxy.systemProxyRetryRestoreBtn',
                                      )
                                    : tr('networkProxy.systemProxyBtn')),
                          ),
                        ),
                      );
                    },
                  ),
              ];

              final utilityActions = Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _buildCompactIconBox(
                    context,
                    child: PopupMenuButton<String>(
                      tooltip: tr('networkProxy.harMenu'),
                      padding: EdgeInsets.zero,
                      onSelected: (action) {
                        if (action == 'export_filtered') {
                          _exportHar(filteredSessions);
                        } else if (action == 'export_all') {
                          _exportHar(_sessions);
                        } else if (action == 'import') {
                          _importHar();
                        }
                      },
                      itemBuilder: (_) => [
                        PopupMenuItem(
                          value: 'export_filtered',
                          child: Row(
                            children: [
                              const Icon(
                                Icons.file_download_outlined,
                                size: 16,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                tr('networkProxy.harExportFiltered', {
                                  'count': '${filteredSessions.length}',
                                }),
                              ),
                            ],
                          ),
                        ),
                        PopupMenuItem(
                          value: 'export_all',
                          child: Row(
                            children: [
                              const Icon(
                                Icons.download_for_offline_outlined,
                                size: 16,
                              ),
                              const SizedBox(width: 8),
                              Text(
                                tr('networkProxy.harExportAll', {
                                  'count': '${_sessions.length}',
                                }),
                              ),
                            ],
                          ),
                        ),
                        const PopupMenuDivider(height: 8),
                        PopupMenuItem(
                          value: 'import',
                          child: Row(
                            children: [
                              const Icon(Icons.file_upload_outlined, size: 16),
                              const SizedBox(width: 8),
                              Text(tr('networkProxy.harImport')),
                            ],
                          ),
                        ),
                      ],
                      child: SizedBox(
                        width: 32,
                        height: 32,
                        child: Icon(
                          Icons.import_export,
                          size: 17,
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  _buildCompactIconBox(
                    context,
                    child: Tooltip(
                      message: tr('networkProxy.clearSessions'),
                      child: InkWell(
                        onTap: _clearSessions,
                        child: SizedBox(
                          width: 32,
                          height: 32,
                          child: Icon(
                            Icons.delete_sweep_outlined,
                            size: 17,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              );

              if (headerConstraints.maxWidth >= 680) {
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 8,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: engineAndSources,
                      ),
                    ),
                    const SizedBox(width: 8),
                    utilityActions,
                  ],
                );
              }
              return Wrap(
                spacing: 8,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [...engineAndSources, utilityActions],
              );
            },
          ),
        ),

        // Header Tier 2: Interception & Debug Tools Strip (Mock / Weak Network / Passthrough / CA)
        Container(
          width: double.infinity,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: 6,
          ),
          decoration: BoxDecoration(
            color: semantic.surfaceSubtle,
            border: Border(
              bottom: BorderSide(color: semantic.borderSubtle),
            ),
          ),
          child: Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              // Upstream Proxy button (VPN / external proxy chaining)
              Builder(
                builder: (_) {
                  final upOn = _upstream.enabled && _upstream.isConfigured;
                  return OutlinedButton.icon(
                    key: const ValueKey('network_proxy_upstream_btn'),
                    onPressed: _upstreamBusy ? null : _openUpstreamDialog,
                    style: _compactHeaderOutlinedStyle(
                      context,
                      accentColor: semantic.info,
                      active: upOn,
                    ),
                    icon: const Icon(Icons.alt_route_rounded, size: 15),
                    label: Text(
                      upOn
                          ? tr('networkProxy.upstreamBtnActive', {
                              'addr': _upstream.compactLabel,
                            })
                          : tr('networkProxy.upstreamBtn'),
                    ),
                  );
                },
              ),
              // Mock Rules button
              Builder(
                builder: (_) {
                  final activeRules = _rules.where((r) => r.enabled).length;
                  return OutlinedButton.icon(
                    onPressed: _openRulesManager,
                    style: _compactHeaderOutlinedStyle(
                      context,
                      accentColor: Colors.purple,
                      active: activeRules > 0,
                    ),
                    icon: const Icon(Icons.auto_fix_high, size: 15),
                    label: Text(
                      '${tr('networkProxy.mockRules')} ($activeRules)',
                    ),
                  );
                },
              ),
              // Unified Weak Network Split Button (single cohesive bordered capsule)
              Builder(
                builder: (_) {
                  final throttleOn = _throttle.enabled;
                  final summary = _throttle.formatCompactSummary(
                    offlineLabel: tr('networkProxy.throttleOfflineShort'),
                    blackholeLabel: tr('networkProxy.throttleBlackholeShort'),
                  );
                  final flashActive = _flashDropRemainingSec > 0;
                  final accentColor =
                      flashActive ? semantic.danger : semantic.warning;
                  final borderColor = throttleOn
                      ? accentColor.withValues(alpha: 0.65)
                      : semantic.borderSubtle;
                  final fgColor = throttleOn
                      ? accentColor
                      : theme.colorScheme.onSurface;
                  return Material(
                    color: throttleOn
                        ? accentColor.withValues(alpha: 0.11)
                        : theme.colorScheme.surface,
                    shape: RoundedRectangleBorder(
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      side: BorderSide(color: borderColor),
                    ),
                    clipBehavior: Clip.antiAlias,
                    child: SizedBox(
                      height: 32,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          InkWell(
                            key: const ValueKey('network_proxy_throttle_btn'),
                            onTap: _throttleBusy
                                ? null
                                : () => _openThrottleDialog(
                                      androidTargets,
                                      clientSourceOptions,
                                      wifiIpLabels,
                                    ),
                            child: SizedBox(
                              height: 32,
                              child: Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                                child: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    Icon(
                                      flashActive
                                          ? Icons.wifi_off
                                          : (throttleOn
                                              ? Icons.network_check
                                              : Icons.speed),
                                      size: 15,
                                      color: fgColor,
                                    ),
                                    const SizedBox(width: 6),
                                    Text(
                                      flashActive
                                          ? '${tr('networkProxy.throttleOfflineShort')} ${_flashDropRemainingSec}s'
                                          : (throttleOn
                                              ? tr(
                                                  'networkProxy.throttleBtnActive',
                                                  {
                                                    'summary':
                                                        summary.isNotEmpty
                                                            ? summary
                                                            : 'ON',
                                                  },
                                                )
                                              : tr('networkProxy.throttleBtn')),
                                      style: TextStyle(
                                        fontSize: AppFontSize.body,
                                        fontWeight: throttleOn
                                            ? FontWeight.w600
                                            : FontWeight.w500,
                                        color: fgColor,
                                      ),
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                          Container(width: 1, height: 18, color: borderColor),
                          PopupMenuButton<String>(
                          key: const ValueKey(
                            'network_proxy_throttle_quick_menu',
                          ),
                          enabled: !_throttleBusy,
                          tooltip: tr('networkProxy.throttleQuickMenuTooltip'),
                          padding: EdgeInsets.zero,
                          onSelected: (value) {
                            if (value.startsWith('custom_')) {
                              final id = value.substring(7);
                              final found = _customThrottlePresets
                                  .where((e) => e.id == id)
                                  .firstOrNull;
                              if (found != null) {
                                _saveThrottleProfile(
                                  found.profile.copyWith(enabled: true),
                                );
                              }
                              return;
                            }
                            switch (value) {
                              case 'preset_3g':
                              case 'preset_2g':
                              case 'preset_elevator':
                              case 'preset_slow_fixed':
                              case 'preset_offline':
                                final presetId = value.substring(7);
                                _saveThrottleProfile(
                                  ProxyThrottleProfile.forPreset(
                                    presetId,
                                    targetClientId: _throttle.targetClientId,
                                    hostPattern: _throttle.hostPattern,
                                    hostMode: _throttle.hostMode,
                                  ),
                                );
                                break;
                              case 'flash_5s':
                                _startFlashDrop(5);
                                break;
                              case 'flash_10s':
                                _startFlashDrop(10);
                                break;
                              case 'disable':
                                if (_flashDropRemainingSec > 0) {
                                  _finishFlashDrop();
                                } else {
                                  _saveThrottleProfile(
                                    _throttle.copyWith(
                                      enabled: false,
                                      preset: 'off',
                                    ),
                                  );
                                }
                                break;
                              case 'configure':
                                _openThrottleDialog(
                                  androidTargets,
                                  clientSourceOptions,
                                  wifiIpLabels,
                                );
                                break;
                            }
                          },
                          itemBuilder: (_) => [
                            PopupMenuItem(
                              value: 'preset_3g',
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.signal_cellular_alt_2_bar,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(tr('networkProxy.throttlePreset3g')),
                                ],
                              ),
                            ),
                            PopupMenuItem(
                              value: 'preset_2g',
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.signal_cellular_alt_1_bar,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(tr('networkProxy.throttlePreset2g')),
                                ],
                              ),
                            ),
                            PopupMenuItem(
                              value: 'preset_elevator',
                              child: Row(
                                children: [
                                  const Icon(
                                    Icons.signal_cellular_connected_no_internet_4_bar,
                                    size: 16,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    tr('networkProxy.throttlePresetElevator'),
                                  ),
                                ],
                              ),
                            ),
                            PopupMenuItem(
                              value: 'preset_slow_fixed',
                              child: Row(
                                children: [
                                  const Icon(Icons.hourglass_bottom, size: 16),
                                  const SizedBox(width: 8),
                                  Text(
                                    tr('networkProxy.throttlePresetSlowFixed'),
                                  ),
                                ],
                              ),
                            ),
                            PopupMenuItem(
                              value: 'preset_offline',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.wifi_off,
                                    size: 16,
                                    color: semantic.danger,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(
                                    tr('networkProxy.throttlePresetOffline'),
                                  ),
                                ],
                              ),
                            ),
                            if (_customThrottlePresets.isNotEmpty) ...[
                              const PopupMenuDivider(height: 8),
                              ..._customThrottlePresets.map(
                                (cp) => PopupMenuItem(
                                  value: 'custom_${cp.id}',
                                  child: Row(
                                    children: [
                                      const Icon(Icons.bookmark, size: 15),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          cp.name,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ],
                            const PopupMenuDivider(height: 8),
                            PopupMenuItem(
                              value: 'flash_5s',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.bolt,
                                    size: 16,
                                    color: semantic.warning,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(tr('networkProxy.throttleFlashDrop5s')),
                                ],
                              ),
                            ),
                            PopupMenuItem(
                              value: 'flash_10s',
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.bolt,
                                    size: 16,
                                    color: semantic.warning,
                                  ),
                                  const SizedBox(width: 8),
                                  Text(tr('networkProxy.throttleFlashDrop10s')),
                                ],
                              ),
                            ),
                            if (throttleOn) ...[
                              const PopupMenuDivider(height: 8),
                              PopupMenuItem(
                                value: 'disable',
                                child: Row(
                                  children: [
                                    Icon(
                                      Icons.power_settings_new,
                                      size: 16,
                                      color: semantic.danger,
                                    ),
                                    const SizedBox(width: 8),
                                    Text(
                                      tr('networkProxy.throttleDisableNow'),
                                      style: TextStyle(color: semantic.danger),
                                    ),
                                  ],
                                ),
                              ),
                            ],
                            const PopupMenuDivider(height: 8),
                            PopupMenuItem(
                              value: 'configure',
                              child: Row(
                                children: [
                                  const Icon(Icons.tune, size: 16),
                                  const SizedBox(width: 8),
                                  Text(tr('networkProxy.throttleOpenSettings')),
                                ],
                              ),
                            ),
                          ],
                          child: SizedBox(
                            width: 26,
                            height: 32,
                            child: Icon(
                              Icons.arrow_drop_down,
                              size: 18,
                              color: fgColor,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                );
                },
              ),
              // SSL Passthrough button
              OutlinedButton.icon(
                onPressed: _openPassthroughDialog,
                style: _compactHeaderOutlinedStyle(
                  context,
                  accentColor: Colors.orange.shade700,
                  active: _passthrough.decryptSelected ||
                      _passthroughHosts.isNotEmpty,
                ),
                icon: const Icon(Icons.alt_route, size: 15),
                label: Text(
                  _passthrough.decryptSelected
                      ? '${tr('networkProxy.decryptHostsBtn')} (${_passthroughHosts.length})'
                      : _passthroughHosts.isNotEmpty
                          ? '${tr('networkProxy.passthroughBtn')} (${_passthroughHosts.length})'
                          : tr('networkProxy.passthroughBtn'),
                ),
              ),
              // CA Certificate guide & manager button (shows active CA badge)
              OutlinedButton.icon(
                onPressed: _openCaDialog,
                style: _compactHeaderOutlinedStyle(
                  context,
                  accentColor: Colors.teal,
                  active: _activeCaInfo?.isCustom ?? false,
                ),
                icon: Icon(
                  (_activeCaInfo?.isCustom ?? false)
                      ? Icons.verified_user
                      : Icons.security,
                  size: 15,
                ),
                label: Text(
                  (_activeCaInfo != null && _activeCaInfo!.isCustom)
                      ? '${tr('networkProxy.caGuide')}: ${_activeCaInfo!.name}'
                      : tr('networkProxy.caGuide'),
                ),
              ),
            ],
          ),
        ),

          // Search / Filter Row (responsive wrap when window is narrow)
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
            decoration: BoxDecoration(
              color: theme.scaffoldBackgroundColor,
              border: Border(
                bottom: BorderSide(
                  color: theme.dividerColor.withValues(alpha: 0.3),
                ),
              ),
            ),
            child: LayoutBuilder(
              builder: (context, constraints) {
                const methodOptions = [
                  '',
                  'GET',
                  'POST',
                  'PUT',
                  'PATCH',
                  'DELETE',
                  'HEAD',
                  'OPTIONS',
                ];
                final methodColor = _methodFilter.isNotEmpty
                    ? _getMethodColor(_methodFilter)
                    : theme.colorScheme.onSurfaceVariant;
                final methodSelector = PopupMenuButton<String>(
                  key: const ValueKey('proxy_method_filter_btn'),
                  tooltip: tr('networkProxy.methodAll'),
                  initialValue: _methodFilter,
                  onSelected: (val) => setState(() => _methodFilter = val),
                  itemBuilder: (_) => methodOptions
                      .map(
                        (m) => PopupMenuItem<String>(
                          value: m,
                          child: Row(
                            children: [
                              SizedBox(
                                width: 18,
                                child: _methodFilter == m
                                    ? Icon(
                                        Icons.check,
                                        size: 15,
                                        color: theme.colorScheme.primary,
                                      )
                                    : null,
                              ),
                              const SizedBox(width: 6),
                              Text(
                                m.isEmpty ? tr('networkProxy.methodAll') : m,
                                style: TextStyle(
                                  fontWeight: m.isEmpty
                                      ? FontWeight.normal
                                      : FontWeight.bold,
                                  color: m.isEmpty ? null : _getMethodColor(m),
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                      .toList(),
                  child: Container(
                    height: 32,
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: _methodFilter.isNotEmpty
                          ? methodColor.withValues(alpha: 0.12)
                          : theme.cardColor,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(
                        color: _methodFilter.isNotEmpty
                            ? methodColor.withValues(alpha: 0.55)
                            : semantic.borderSubtle,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          _methodFilter.isEmpty
                              ? tr('networkProxy.methodAll')
                              : _methodFilter,
                          style: TextStyle(
                            fontSize: 12,
                            fontWeight: _methodFilter.isNotEmpty
                                ? FontWeight.bold
                                : FontWeight.w500,
                            color: methodColor,
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.arrow_drop_down,
                          size: 18,
                          color: methodColor,
                        ),
                      ],
                    ),
                  ),
                );
                final clientActive = _clientFilter.isNotEmpty;
                final clientAccent = clientActive
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant;
                final clientSelector = PopupMenuButton<String>(
                  key: const ValueKey('proxy_client_filter_btn'),
                  tooltip: tr('networkProxy.clientAll'),
                  initialValue: _clientFilter,
                  onSelected: (val) => setState(() => _changeClientFilter(val)),
                  itemBuilder: (_) => [
                    PopupMenuItem<String>(
                      value: '',
                      child: Row(
                        children: [
                          SizedBox(
                            width: 18,
                            child: _clientFilter.isEmpty
                                ? Icon(
                                    Icons.check,
                                    size: 15,
                                    color: theme.colorScheme.primary,
                                  )
                                : null,
                          ),
                          const SizedBox(width: 6),
                          Text(tr('networkProxy.clientAll')),
                        ],
                      ),
                    ),
                    if (clientSourceOptions.isNotEmpty)
                      const PopupMenuDivider(height: 8),
                    ...clientSourceOptions.map(
                      (opt) => PopupMenuItem<String>(
                        value: opt.id,
                        child: Row(
                          children: [
                            SizedBox(
                              width: 18,
                              child: _clientFilter == opt.id
                                  ? Icon(
                                      Icons.check,
                                      size: 15,
                                      color: theme.colorScheme.primary,
                                    )
                                  : Icon(
                                      _clientSourceIcon(opt.kind),
                                      size: 15,
                                      color: theme.hintColor,
                                    ),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                opt.label,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            const SizedBox(width: 8),
                            Text(
                              '(${opt.count})',
                              style: TextStyle(
                                fontSize: 11,
                                color: theme.hintColor,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ],
                  child: Container(
                    height: 32,
                    constraints: const BoxConstraints(maxWidth: 180),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    decoration: BoxDecoration(
                      color: clientActive
                          ? clientAccent.withValues(alpha: 0.12)
                          : theme.cardColor,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(
                        color: clientActive
                            ? clientAccent.withValues(alpha: 0.55)
                            : semantic.borderSubtle,
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          activeClientOption != null
                              ? _clientSourceIcon(activeClientOption.kind)
                              : (clientActive
                                  ? _clientSourceIcon(
                                      clientSourceKindForId(_clientFilter),
                                    )
                                  : Icons.devices_outlined),
                          size: 15,
                          color: clientAccent,
                        ),
                        const SizedBox(width: 5),
                        Flexible(
                          child: Text(
                            activeClientOption != null
                                ? activeClientOption.label
                                : (clientActive
                                    ? formatClientFilterFallbackLabel(
                                        _clientFilter,
                                        wifiIpLabels: wifiIpLabels,
                                        localLabel: localLabel,
                                        replayLabel: replayLabel,
                                      )
                                    : tr('networkProxy.clientAll')),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 12,
                              fontWeight: clientActive
                                  ? FontWeight.bold
                                  : FontWeight.w500,
                              color: clientAccent,
                            ),
                          ),
                        ),
                        const SizedBox(width: 2),
                        Icon(
                          Icons.arrow_drop_down,
                          size: 18,
                          color: clientAccent,
                        ),
                      ],
                    ),
                  ),
                );
                final showClientInline = constraints.maxWidth >= 560;
                final searchField = Row(
                  children: [
                    methodSelector,
                    if (showClientInline) ...[
                      const SizedBox(width: 6),
                      clientSelector,
                    ],
                    const SizedBox(width: 8),
                    Expanded(
                      child: Container(
                        height: 32,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                        decoration: BoxDecoration(
                          color: semantic.surfaceSubtle,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(color: semantic.borderSubtle),
                        ),
                        child: Row(
                          crossAxisAlignment: CrossAxisAlignment.center,
                          children: [
                            Icon(
                              Icons.search,
                              size: 16,
                              color: theme.hintColor,
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: TextField(
                                controller: _searchCtrl,
                                maxLines: 1,
                                style: const TextStyle(
                                  fontSize: AppFontSize.body,
                                  height: 1.2,
                                ),
                                onChanged: (val) =>
                                    setState(() => _searchFilter = val.trim()),
                                decoration: InputDecoration(
                                  hintText: tr('networkProxy.filterHint'),
                                  hintStyle: TextStyle(
                                    fontSize: AppFontSize.body,
                                    color: theme.hintColor,
                                    height: 1.2,
                                  ),
                                  isCollapsed: true,
                                  filled: false,
                                  border: InputBorder.none,
                                  enabledBorder: InputBorder.none,
                                  focusedBorder: InputBorder.none,
                                  disabledBorder: InputBorder.none,
                                  contentPadding: EdgeInsets.zero,
                                ),
                              ),
                            ),
                            if (_searchFilter.isNotEmpty) ...[
                              const SizedBox(width: 4),
                              InkWell(
                                borderRadius: BorderRadius.circular(4),
                                onTap: () {
                                  _searchCtrl.clear();
                                  setState(() => _searchFilter = '');
                                },
                                child: Padding(
                                  padding: const EdgeInsets.all(2),
                                  child: Icon(
                                    Icons.clear,
                                    size: 14,
                                    color: theme.hintColor,
                                  ),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                    ),
                    const SizedBox(width: 2),
                    IconButton(
                      key: const ValueKey('proxy_filter_help_btn'),
                      tooltip: tr('networkProxy.filterSyntaxHelp'),
                      icon: Icon(
                        Icons.help_outline,
                        size: 18,
                        color: theme.hintColor,
                      ),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 28,
                        minHeight: 28,
                      ),
                      onPressed: _showFilterHelpDialog,
                    ),
                  ],
                );
                const chipLabelStyle = TextStyle(fontSize: 11.5);
                final filterChips = <Widget>[
                  if (!showClientInline) clientSelector,
                  FilterChip(
                    key: const ValueKey('proxy_search_body_chip'),
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: chipLabelStyle,
                    label: Text(tr('networkProxy.searchBody')),
                    selected: _searchBody,
                    onSelected: (val) => setState(() => _searchBody = val),
                    avatar: Icon(
                      Icons.find_in_page_outlined,
                      size: 14,
                      color: theme.colorScheme.primary,
                    ),
                  ),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: chipLabelStyle,
                    label: Text(tr('networkProxy.onlyErrors')),
                    selected: _onlyErrors,
                    onSelected: (val) => setState(() => _onlyErrors = val),
                    avatar: Icon(
                      Icons.error_outline,
                      size: 14,
                      color: semantic.danger,
                    ),
                  ),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: chipLabelStyle,
                    label: Text(tr('networkProxy.hideStatic')),
                    selected: _hideStaticAssets,
                    onSelected: (val) =>
                        setState(() => _hideStaticAssets = val),
                    avatar: const Icon(
                      Icons.image_not_supported_outlined,
                      size: 14,
                      color: Colors.blueGrey,
                    ),
                  ),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: chipLabelStyle,
                    label: Text(tr('networkProxy.hideTunnels')),
                    selected: _hideTunnels,
                    onSelected: (val) => setState(() => _hideTunnels = val),
                    avatar: const Icon(
                      Icons.visibility_off_outlined,
                      size: 14,
                      color: Colors.teal,
                    ),
                  ),
                  FilterChip(
                    visualDensity: VisualDensity.compact,
                    materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    labelStyle: chipLabelStyle,
                    label: Text(tr('networkProxy.mockedBadge')),
                    selected: _onlyMocked,
                    onSelected: (val) => setState(() => _onlyMocked = val),
                    avatar: const Icon(
                      Icons.auto_fix_high,
                      size: 14,
                      color: Colors.purple,
                    ),
                  ),
                  Text(
                    tr(
                      'networkProxy.sessionsCount',
                      {'count': '${filteredSessions.length}'},
                    ),
                    style: TextStyle(fontSize: 11.5, color: theme.hintColor),
                  ),
                ];

                final hostFilterChips = <Widget>[
                  ..._focusedHosts.map(
                    (h) => InputChip(
                      avatar: Icon(
                        Icons.center_focus_strong,
                        size: 14,
                        color: theme.colorScheme.primary,
                      ),
                      label: Text(
                        tr('networkProxy.focusedChip', {'host': h}),
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      onDeleted: () => setState(() => _focusedHosts.remove(h)),
                    ),
                  ),
                  ..._ignoredHosts.map(
                    (h) => InputChip(
                      avatar: Icon(
                        Icons.block,
                        size: 14,
                        color: semantic.warning,
                      ),
                      label: Text(
                        tr('networkProxy.ignoredChip', {'host': h}),
                        style: const TextStyle(fontSize: 11.5),
                      ),
                      visualDensity: VisualDensity.compact,
                      onDeleted: () => setState(() => _ignoredHosts.remove(h)),
                    ),
                  ),
                  if (_focusedHosts.length + _ignoredHosts.length > 1)
                    TextButton(
                      onPressed: () => setState(() {
                        _focusedHosts.clear();
                        _ignoredHosts.clear();
                      }),
                      style: TextButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 8),
                      ),
                      child: Text(
                        tr('networkProxy.clearHostFilters'),
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                ];

                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (constraints.maxWidth >= 1320)
                      Row(
                        children: [
                          Expanded(child: searchField),
                          const SizedBox(width: 8),
                          Wrap(
                            spacing: 6,
                            runSpacing: 6,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: filterChips,
                          ),
                        ],
                      )
                    else ...[
                      searchField,
                      const SizedBox(height: 6),
                      SingleChildScrollView(
                        scrollDirection: Axis.horizontal,
                        child: Row(
                          children: [
                            for (var i = 0; i < filterChips.length; i++) ...[
                              if (i > 0) const SizedBox(width: 6),
                              filterChips[i],
                            ],
                          ],
                        ),
                      ),
                    ],
                    if (hostFilterChips.isNotEmpty) ...[
                      const SizedBox(height: 6),
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: hostFilterChips,
                      ),
                    ],
                  ],
                );
              },
            ),
          ),

          // Active Global Weak-Network Banner (never let QA forget throttling is ON)
          if (_throttle.enabled)
            Builder(
              builder: (_) {
                final summaryParts = <String>[];
                final compact = _throttle.formatCompactSummary(
                  offlineLabel: tr('networkProxy.throttleOfflineShort'),
                  blackholeLabel: tr('networkProxy.throttleBlackholeShort'),
                );
                if (compact.isNotEmpty) summaryParts.add(compact);
                if (_throttle.targetClientId.isNotEmpty) {
                  summaryParts.add(
                    _resolveThrottleClientLabel(
                      _throttle.targetClientId,
                      clientSourceOptions: clientSourceOptions,
                      androidTargets: androidTargets,
                      wifiIpLabels: wifiIpLabels,
                      localLabel: localLabel,
                      replayLabel: replayLabel,
                    ),
                  );
                }
                if (_throttle.hostPattern.isNotEmpty) {
                  summaryParts.add(
                    _throttle.hostMode == 'exclude'
                        ? '${tr('networkProxy.throttleScopeHostExcludePrefix')}: ${_throttle.hostPattern}'
                        : _throttle.hostPattern,
                  );
                }
                final summaryText = summaryParts.join(' · ');
                final flashActive = _flashDropRemainingSec > 0;
                final armedOnly = !running && !flashActive;
                final bannerColor =
                    armedOnly ? semantic.warning : semantic.danger;
                final bannerText = flashActive
                    ? tr('networkProxy.throttleFlashDropBanner', {
                        'sec': '$_flashDropRemainingSec',
                      })
                    : (armedOnly
                        ? tr('networkProxy.throttleArmedBanner', {
                            'summary':
                                summaryText.isNotEmpty ? summaryText : 'ON',
                          })
                        : tr('networkProxy.throttleActiveBanner', {
                            'summary':
                                summaryText.isNotEmpty ? summaryText : 'ON',
                          }));
                return Container(
                  key: const ValueKey('network_proxy_throttle_banner'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 7,
                  ),
                  decoration: BoxDecoration(
                    color: bannerColor.withValues(alpha: 0.09),
                    border: Border(
                      bottom: BorderSide(
                        color: bannerColor.withValues(alpha: 0.3),
                      ),
                    ),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        flashActive
                            ? Icons.wifi_off
                            : (armedOnly
                                ? Icons.schedule
                                : Icons.network_check),
                        size: 17,
                        color: bannerColor,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          bannerText,
                          style: TextStyle(
                            fontSize: AppFontSize.subtitle,
                            fontWeight: FontWeight.w600,
                            color: bannerColor,
                          ),
                        ),
                      ),
                      if (running && _throttleStats.matched > 0) ...[
                        const SizedBox(width: 8),
                        Container(
                          key: const ValueKey(
                            'network_proxy_throttle_stats_pill',
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: bannerColor.withValues(alpha: 0.14),
                            borderRadius: BorderRadius.circular(10),
                          ),
                          child: Text(
                            tr('networkProxy.throttleStatsSummary', {
                              'matched': '${_throttleStats.matched}',
                              'dropped': '${_throttleStats.dropped}',
                            }),
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: bannerColor,
                            ),
                          ),
                        ),
                      ],
                      const SizedBox(width: 4),
                      TextButton.icon(
                        key: const ValueKey('network_proxy_throttle_banner_off'),
                        onPressed: _throttleBusy
                            ? null
                            : () {
                                if (flashActive) {
                                  _finishFlashDrop();
                                } else {
                                  _saveThrottleProfile(
                                    _throttle.copyWith(
                                      enabled: false,
                                      preset: 'off',
                                    ),
                                  );
                                }
                              },
                        style: TextButton.styleFrom(
                          foregroundColor: bannerColor,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        icon: const Icon(Icons.power_settings_new, size: 15),
                        label: Text(tr('networkProxy.throttleDisableNow')),
                      ),
                    ],
                  ),
                );
              },
            ),

          // Restart-App Tip Banner (shown when capture or any device proxy is active)
          if (!_restartTipDismissed &&
              (running ||
                  _deviceProxies.values.any((p) => isAdbProxyActive(p))))
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
              decoration: BoxDecoration(
                color: semantic.warning.withValues(alpha: 0.08),
                border: Border(
                  bottom: BorderSide(
                    color: semantic.warning.withValues(alpha: 0.25),
                  ),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.center,
                children: [
                  Icon(
                    Icons.restart_alt,
                    size: 18,
                    color: semantic.warning,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      tr('networkProxy.restartAppTip'),
                      style: TextStyle(
                        fontSize: AppFontSize.subtitle,
                        fontWeight: FontWeight.w500,
                        height: 1.35,
                        color: theme.colorScheme.onSurface,
                      ),
                    ),
                  ),
                  if (androidTargets.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Builder(
                      builder: (_) {
                        final activeProxyTargets = androidTargets
                            .where(
                              (t) =>
                                  isAdbProxyActive(_deviceProxies[t.stableSerial]),
                            )
                            .toList();
                        final candidates = activeProxyTargets.isNotEmpty
                            ? activeProxyTargets
                            : androidTargets;
                        if (candidates.length == 1) {
                          final target = candidates.first;
                          return Tooltip(
                            message:
                                tr('networkProxy.restartForegroundAppTooltip'),
                            child: TextButton.icon(
                              key: const ValueKey(
                                'network_proxy_restart_fg_app_btn',
                              ),
                              onPressed: _restartingForegroundApp
                                  ? null
                                  : () => _restartForegroundApp(target),
                              style: TextButton.styleFrom(
                                foregroundColor: semantic.warning,
                                visualDensity: VisualDensity.compact,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                ),
                              ),
                              icon: _restartingForegroundApp
                                  ? SizedBox(
                                      width: 14,
                                      height: 14,
                                      child: CircularProgressIndicator(
                                        strokeWidth: 2,
                                        color: semantic.warning,
                                      ),
                                    )
                                  : const Icon(Icons.restart_alt, size: 16),
                              label: Text(
                                tr('networkProxy.restartForegroundAppBtn'),
                              ),
                            ),
                          );
                        }
                        return PopupMenuButton<AndroidProxyTarget>(
                          key: const ValueKey(
                            'network_proxy_restart_fg_app_btn',
                          ),
                          enabled: !_restartingForegroundApp,
                          tooltip:
                              tr('networkProxy.restartForegroundAppTooltip'),
                          onSelected: _restartForegroundApp,
                          itemBuilder: (_) => candidates
                              .map(
                                (t) => PopupMenuItem<AndroidProxyTarget>(
                                  value: t,
                                  child: Row(
                                    children: [
                                      const Icon(Icons.phone_android, size: 16),
                                      const SizedBox(width: 8),
                                      Flexible(
                                        child: Text(
                                          t.displayName,
                                          overflow: TextOverflow.ellipsis,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              )
                              .toList(),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 4,
                            ),
                            child: Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Icon(
                                  Icons.restart_alt,
                                  size: 16,
                                  color: semantic.warning,
                                ),
                                const SizedBox(width: 4),
                                Text(
                                  tr('networkProxy.restartForegroundAppBtn'),
                                  style: TextStyle(
                                    fontSize: AppFontSize.subtitle,
                                    fontWeight: FontWeight.w600,
                                    color: semantic.warning,
                                  ),
                                ),
                                Icon(
                                  Icons.arrow_drop_down,
                                  size: 16,
                                  color: semantic.warning,
                                ),
                              ],
                            ),
                          ),
                        );
                      },
                    ),
                  ],
                  const SizedBox(width: 4),
                  IconButton(
                    tooltip: tr('networkProxy.dismissTip'),
                    icon: Icon(
                      Icons.close,
                      size: 16,
                      color: theme.hintColor,
                    ),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints: const BoxConstraints(
                      minWidth: 26,
                      minHeight: 26,
                    ),
                    onPressed: () =>
                        setState(() => _restartTipDismissed = true),
                  ),
                ],
              ),
            ),

          // Automatic HTTPS Tunnel / CA / SSL Pinning Diagnostic Banner
          Builder(
            builder: (_) {
              final diag = _isScreenActive()
                  ? _tunnelDiagnostic
                  : _cachedTunnelDiagnostic;
              if (diag == null || !diag.shouldWarn) {
                return const SizedBox.shrink();
              }
              if (diag.kind == TunnelDiagnosticKind.caUntrusted &&
                  _tunnelDiagDismissed) {
                return const SizedBox.shrink();
              }
              final isCaIssue = diag.kind == TunnelDiagnosticKind.caUntrusted;
              final bannerAccent = isCaIssue ? semantic.info : semantic.warning;
              final message = isCaIssue
                  ? tr('networkProxy.tunnelDiagCaBanner', {
                      'count': '${diag.tunnelCount}',
                    })
                  : tr('networkProxy.tunnelDiagPinningBanner', {
                      'host': diag.topHost,
                      'count': '${diag.topHostCount}',
                    });
              return Container(
                key: const ValueKey('network_proxy_tunnel_diag_banner'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: bannerAccent.withValues(alpha: 0.09),
                  border: Border(
                    bottom: BorderSide(
                      color: bannerAccent.withValues(alpha: 0.3),
                    ),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Icon(
                      isCaIssue ? Icons.verified_user_outlined : Icons.alt_route,
                      size: 18,
                      color: bannerAccent,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        message,
                        style: TextStyle(
                          fontSize: AppFontSize.subtitle,
                          fontWeight: FontWeight.w500,
                          height: 1.35,
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (diag.topHost.isNotEmpty)
                      TextButton.icon(
                        key: const ValueKey(
                          'network_proxy_tunnel_diag_passthrough_btn',
                        ),
                        onPressed: _passthrough.decryptSelected
                            ? _openPassthroughDialog
                            : () => _toggleHostPassthrough(diag.topHost),
                        style: TextButton.styleFrom(
                          foregroundColor: semantic.warning,
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                        icon: const Icon(Icons.alt_route, size: 15),
                        label: Text(
                          _passthrough.decryptSelected
                              ? tr('networkProxy.passthroughTitle')
                              : tr('networkProxy.tunnelDiagAddPassthrough', {
                                  'host': diag.topHost,
                                }),
                        ),
                      ),
                    TextButton.icon(
                      key: const ValueKey('network_proxy_tunnel_diag_ca_btn'),
                      onPressed: _openCaDialog,
                      style: TextButton.styleFrom(
                        foregroundColor: Colors.teal,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(horizontal: 10),
                      ),
                      icon: const Icon(Icons.qr_code_2, size: 15),
                      label: Text(tr('networkProxy.tunnelDiagInstallCa')),
                    ),
                    IconButton(
                      tooltip: tr('networkProxy.dismissTip'),
                      icon: Icon(
                        Icons.close,
                        size: 16,
                        color: theme.hintColor,
                      ),
                      visualDensity: VisualDensity.compact,
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(
                        minWidth: 26,
                        minHeight: 26,
                      ),
                      onPressed: () {
                        setState(() {
                          if (isCaIssue) {
                            _tunnelDiagDismissed = true;
                          } else if (diag.topHost.isNotEmpty) {
                            _dismissedPinningHosts.add(diag.topHost);
                            _cachedTunnelDiagnostic = null;
                          }
                        });
                      },
                    ),
                  ],
                ),
              );
            },
          ),

          // Main Body: Responsive Split View (side-by-side on wide, stacked on narrow)
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                final sessionListPane = filteredSessions.isEmpty
                    ? Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.wifi_tethering,
                                size: 48,
                                color: theme.disabledColor,
                              ),
                              const SizedBox(height: 12),
                              Text(
                                tr('networkProxy.noSessions'),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontWeight: FontWeight.bold,
                                  color: theme.hintColor,
                                ),
                              ),
                              const SizedBox(height: 6),
                              Text(
                                tr('networkProxy.noSessionsHint'),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: AppFontSize.subtitle,
                                  color: theme.hintColor,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : ListView.separated(
                        itemCount: filteredSessions.length,
                        separatorBuilder: (_, __) =>
                            const Divider(height: 1, indent: 8, endIndent: 8),
                        itemBuilder: (ctx, i) {
                          final session = filteredSessions[i];
                          final isSelected = _selectedSession?.id == session.id;
                          final uri = Uri.tryParse(session.url);
                          final path = uri?.path.isNotEmpty == true
                              ? uri!.path
                              : session.url;
                          final host = uri?.host ?? '';
                          final sourceLabel = resolveSessionClientLabel(
                            session,
                            wifiIpLabels: wifiIpLabels,
                            localLabel: localLabel,
                            replayLabel: replayLabel,
                          );
                          final sourceKind = clientSourceKindForId(
                            resolveSessionClientId(session),
                          );

                          return GestureDetector(
                            onSecondaryTapDown: (details) =>
                                _showSessionContextMenu(
                              context,
                              details.globalPosition,
                              session,
                            ),
                            child: InkWell(
                              onTap: () =>
                                  setState(() => _selectedSession = session),
                              child: Container(
                              color: isSelected
                                  ? theme.colorScheme.primary
                                      .withValues(alpha: 0.12)
                                  : null,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 8,
                              ),
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(
                                        child: Wrap(
                                          spacing: 6,
                                          runSpacing: 2,
                                          crossAxisAlignment:
                                              WrapCrossAlignment.center,
                                          children: [
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 5,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: _getStatusColor(
                                                  session.statusCode,
                                                ).withValues(alpha: 0.18),
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                session.statusCode > 0
                                                    ? '${session.statusCode}'
                                                    : '...',
                                                style: TextStyle(
                                                  fontSize: 11,
                                                  fontWeight: FontWeight.bold,
                                                  color: _getStatusColor(
                                                    session.statusCode,
                                                  ),
                                                ),
                                              ),
                                            ),
                                            Container(
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                horizontal: 5,
                                                vertical: 2,
                                              ),
                                              decoration: BoxDecoration(
                                                color: _getMethodColor(
                                                  session.method,
                                                ).withValues(alpha: 0.15),
                                                borderRadius:
                                                    BorderRadius.circular(4),
                                              ),
                                              child: Text(
                                                session.method,
                                                style: TextStyle(
                                                  fontSize: 10,
                                                  fontWeight: FontWeight.bold,
                                                  color: _getMethodColor(
                                                    session.method,
                                                  ),
                                                ),
                                              ),
                                            ),
                                            if (session.isMocked)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 4,
                                                  vertical: 1,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: Colors.purple
                                                      .withValues(alpha: 0.2),
                                                  borderRadius:
                                                      BorderRadius.circular(3),
                                                ),
                                                child: Text(
                                                  tr('networkProxy.mockedBadge'),
                                                  style: const TextStyle(
                                                    fontSize: 9,
                                                    fontWeight: FontWeight.bold,
                                                    color: Colors.purple,
                                                  ),
                                                ),
                                              ),
                                            if (session.isThrottled)
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 4,
                                                  vertical: 1,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: semantic.warning
                                                      .withValues(alpha: 0.2),
                                                  borderRadius:
                                                      BorderRadius.circular(3),
                                                ),
                                                child: Text(
                                                  tr('networkProxy.throttledBadge'),
                                                  style: TextStyle(
                                                    fontSize: 9,
                                                    fontWeight: FontWeight.bold,
                                                    color: semantic.warning,
                                                  ),
                                                ),
                                              ),
                                            if (session.clientIp == 'Replay')
                                              Container(
                                                padding:
                                                    const EdgeInsets.symmetric(
                                                  horizontal: 4,
                                                  vertical: 1,
                                                ),
                                                decoration: BoxDecoration(
                                                  color: semantic.info
                                                      .withValues(alpha: 0.18),
                                                  borderRadius:
                                                      BorderRadius.circular(3),
                                                ),
                                                child: Text(
                                                  tr('networkProxy.replayBadge'),
                                                  style: TextStyle(
                                                    fontSize: 9,
                                                    fontWeight: FontWeight.bold,
                                                    color: semantic.info,
                                                  ),
                                                ),
                                              ),
                                          ],
                                        ),
                                      ),
                                      const SizedBox(width: 6),
                                      Builder(
                                        builder: (_) {
                                          final tier = sessionLatencyTier(
                                            session.durationMs,
                                          );
                                          final durationColor =
                                              tier == SessionLatencyTier.verySlow
                                                  ? semantic.danger
                                                  : (tier ==
                                                          SessionLatencyTier
                                                              .slow
                                                      ? semantic.warning
                                                      : theme.hintColor);
                                          final durationWeight =
                                              tier == SessionLatencyTier.verySlow
                                                  ? FontWeight.w700
                                                  : (tier ==
                                                          SessionLatencyTier
                                                              .slow
                                                      ? FontWeight.w600
                                                      : FontWeight.normal);
                                          return Text.rich(
                                            TextSpan(
                                              children: [
                                                TextSpan(
                                                  text: '${session.durationMs}ms',
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    fontWeight: durationWeight,
                                                    color: durationColor,
                                                  ),
                                                ),
                                                TextSpan(
                                                  text:
                                                      ' · ${_formatSize(session.responseSize)}',
                                                  style: TextStyle(
                                                    fontSize: 11,
                                                    color: theme.hintColor,
                                                  ),
                                                ),
                                              ],
                                            ),
                                            maxLines: 1,
                                            overflow: TextOverflow.ellipsis,
                                          );
                                        },
                                      ),
                                    ],
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    path,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: 12.5,
                                      fontWeight: FontWeight.w600,
                                    ),
                                  ),
                                  if (host.isNotEmpty || sourceLabel.isNotEmpty)
                                    Row(
                                      children: [
                                        if (host.isNotEmpty)
                                          Expanded(
                                            child: Text(
                                              host,
                                              maxLines: 1,
                                              overflow: TextOverflow.ellipsis,
                                              style: TextStyle(
                                                fontSize: 11,
                                                color: theme.hintColor,
                                              ),
                                            ),
                                          )
                                        else
                                          const Spacer(),
                                        if (sourceLabel.isNotEmpty) ...[
                                          const SizedBox(width: 6),
                                          ConstrainedBox(
                                            constraints: const BoxConstraints(
                                              maxWidth: 130,
                                            ),
                                            child: Row(
                                              mainAxisSize: MainAxisSize.min,
                                              children: [
                                                Icon(
                                                  _clientSourceIcon(sourceKind),
                                                  size: 11,
                                                  color: theme.hintColor,
                                                ),
                                                const SizedBox(width: 3),
                                                Flexible(
                                                  child: Text(
                                                    sourceLabel,
                                                    maxLines: 1,
                                                    overflow:
                                                        TextOverflow.ellipsis,
                                                    style: TextStyle(
                                                      fontSize: 10.5,
                                                      color: theme.hintColor,
                                                    ),
                                                  ),
                                                ),
                                              ],
                                            ),
                                          ),
                                        ],
                                      ],
                                    ),
                                ],
                              ),
                            ),
                          ),
                          );
                        },
                      );

                final inspectorPane = _selectedSession == null
                    ? Center(
                        child: SingleChildScrollView(
                          padding: const EdgeInsets.all(16),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Icon(
                                Icons.http,
                                size: 42,
                                color: theme.disabledColor,
                              ),
                              const SizedBox(height: AppSpacing.sm),
                              Text(
                                tr('networkProxy.selectSessionHint'),
                                textAlign: TextAlign.center,
                                style: TextStyle(
                                  fontSize: AppFontSize.body,
                                  color: theme.hintColor,
                                ),
                              ),
                            ],
                          ),
                        ),
                      )
                    : _buildInspector(context, _selectedSession!);

                // Narrow width: stack list above inspector so both get full width
                if (constraints.maxWidth < 680) {
                  // When available height is also tight (e.g. wrapped header on a
                  // small window), scroll the stacked panes instead of crushing
                  // the inspector below its header height.
                  if (constraints.maxHeight < 440) {
                    return SingleChildScrollView(
                      child: Column(
                        children: [
                          SizedBox(height: 150, child: sessionListPane),
                          Divider(height: 1, color: semantic.borderSubtle),
                          SizedBox(height: 460, child: inspectorPane),
                        ],
                      ),
                    );
                  }
                  final listHeight =
                      (constraints.maxHeight * 0.34).clamp(120.0, 240.0);
                  return Column(
                    children: [
                      SizedBox(height: listHeight, child: sessionListPane),
                      Divider(height: 1, color: semantic.borderSubtle),
                      Expanded(child: inspectorPane),
                    ],
                  );
                }

                // Wide width: side-by-side split with clamped left pane so
                // the inspector always retains >= 320px.
                final maxListWidth =
                    (constraints.maxWidth - 326.0).clamp(220.0, 680.0);
                final minListWidth =
                    maxListWidth < 260.0 ? maxListWidth : 260.0;
                final effectiveListWidth =
                    _listPaneWidth.clamp(minListWidth, maxListWidth);

                return Row(
                  children: [
                    SizedBox(
                      width: effectiveListWidth,
                      child: sessionListPane,
                    ),
                    // Draggable Vertical Splitter
                    MouseRegion(
                      cursor: SystemMouseCursors.resizeColumn,
                      child: GestureDetector(
                        behavior: HitTestBehavior.translucent,
                        onHorizontalDragStart: (_) =>
                            setState(() => _draggingSplit = true),
                        onHorizontalDragEnd: (_) =>
                            setState(() => _draggingSplit = false),
                        onHorizontalDragUpdate: (details) {
                          setState(() {
                            _listPaneWidth = (_listPaneWidth + details.delta.dx)
                                .clamp(minListWidth, maxListWidth);
                          });
                        },
                        child: Container(
                          width: 6,
                          alignment: Alignment.center,
                          color: _draggingSplit
                              ? theme.colorScheme.primary
                                  .withValues(alpha: 0.15)
                              : Colors.transparent,
                          child: Container(
                            width: _draggingSplit ? 2 : 1,
                            color: _draggingSplit
                                ? theme.colorScheme.primary
                                : semantic.borderSubtle,
                          ),
                        ),
                      ),
                    ),
                    Expanded(child: inspectorPane),
                  ],
                );
              },
            ),
          ),
        ],
    );
  }

  Widget _buildInspector(BuildContext context, ProxySession session) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final uri = Uri.tryParse(session.url);
    final statusColor = _getStatusColor(session.statusCode);

    final inspectorHeader = Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: semantic.surfaceElevated,
        border: Border(
          bottom: BorderSide(color: semantic.borderSubtle),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 6,
                  vertical: 3,
                ),
                decoration: BoxDecoration(
                  color:
                      _getMethodColor(session.method).withValues(alpha: 0.18),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                ),
                child: Text(
                  session.method,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    fontSize: AppFontSize.md,
                    color: _getMethodColor(session.method),
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: SelectableText(
                  session.url,
                  style: TextStyle(
                    fontFamily: AppFontFamily.mono,
                    fontFamilyFallback: AppFontFamily.monoFallback,
                    fontSize: AppFontSize.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              StatusPill(
                label: session.statusCode > 0
                    ? (session.statusText.isNotEmpty
                        ? '${session.statusCode} ${session.statusText}'
                        : '${session.statusCode}')
                    : 'Pending',
                color: statusColor,
                showDot: true,
              ),
              _buildMetaChip(
                context,
                icon: Icons.timer_outlined,
                label: '${session.durationMs} ms',
              ),
              _buildMetaChip(
                context,
                icon: Icons.download_outlined,
                label: _formatSize(session.responseSize),
              ),
              if (session.requestSize > 0)
                _buildMetaChip(
                  context,
                  icon: Icons.upload_outlined,
                  label: _formatSize(session.requestSize),
                ),
              if (session.clientIp.isNotEmpty || session.clientId.isNotEmpty)
                Builder(
                  builder: (ctx) {
                    final dp = ctx.read<DeviceProvider>();
                    final label = resolveSessionClientLabel(
                      session,
                      wifiIpLabels: _collectWifiDeviceIpLabels(dp),
                      localLabel: tr('networkProxy.clientLocal'),
                      replayLabel: tr('networkProxy.clientReplay'),
                    );
                    final kind = clientSourceKindForId(
                      resolveSessionClientId(session),
                    );
                    return _buildMetaChip(
                      ctx,
                      icon: _clientSourceIcon(kind),
                      label: label.isNotEmpty ? label : session.clientIp,
                    );
                  },
                ),
              IconButton(
                tooltip: tr('networkProxy.copy'),
                icon: const Icon(Icons.copy, size: 15),
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.all(4),
                constraints:
                    const BoxConstraints(minWidth: 28, minHeight: 28),
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: session.url));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(tr('networkProxy.copied'))),
                  );
                },
              ),
              if (session.method.toUpperCase() != 'CONNECT')
                IconButton(
                  tooltip: tr('networkProxy.copyCurl'),
                  icon: const Icon(Icons.terminal, size: 15),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: () {
                    Clipboard.setData(
                      ClipboardData(text: _buildCurlCommand(session)),
                    );
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(tr('networkProxy.curlCopied')),
                      ),
                    );
                  },
                ),
              if (session.method.toUpperCase() != 'CONNECT')
                IconButton(
                  tooltip: tr('networkProxy.copyBugSummary'),
                  icon: const Icon(Icons.bug_report_outlined, size: 15),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: () {
                    Clipboard.setData(
                      ClipboardData(text: buildBugSummaryMarkdown(session)),
                    );
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(tr('networkProxy.bugSummaryCopied')),
                      ),
                    );
                  },
                ),
              if (session.method.toUpperCase() != 'CONNECT')
                IconButton(
                  key: const ValueKey('inspector_repeat_btn'),
                  tooltip: tr('networkProxy.repeatRequest'),
                  icon: _replaying
                      ? const SizedBox(
                          width: 13,
                          height: 13,
                          child: CircularProgressIndicator(strokeWidth: 1.8),
                        )
                      : const Icon(Icons.replay, size: 15),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints:
                      const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed:
                      _replaying ? null : () => _repeatSession(session),
                ),
              if (session.method.toUpperCase() != 'CONNECT')
                OutlinedButton.icon(
                  key: const ValueKey('inspector_edit_replay_btn'),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 10,
                      vertical: 6,
                    ),
                  ),
                  onPressed: () => _editAndReplaySession(session),
                  icon: const Icon(Icons.edit_note, size: 15),
                  label: Text(
                    tr('networkProxy.editAndReplay'),
                    style: const TextStyle(fontSize: 11),
                  ),
                ),
              ElevatedButton.icon(
                style: ElevatedButton.styleFrom(
                  backgroundColor: Colors.purple.shade600,
                  foregroundColor: Colors.white,
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                ),
                onPressed: () => _quickMockSession(session),
                icon: const Icon(Icons.auto_fix_high, size: 14),
                label: Text(
                  tr('networkProxy.quickMock'),
                  style: const TextStyle(fontSize: 11),
                ),
              ),
            ],
          ),
          if (session.isMocked) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 4,
              ),
              decoration: BoxDecoration(
                color: Colors.purple.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: Colors.purple.withValues(alpha: 0.3),
                ),
              ),
              child: Row(
                children: [
                  const Icon(
                    Icons.verified,
                    size: 14,
                    color: Colors.purple,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      'Matched Mock Rule: ${session.matchedRule}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: Colors.purple,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ] else if (session.isThrottled &&
              (session.matchedRule?.isNotEmpty ?? false)) ...[
            const SizedBox(height: 6),
            Container(
              padding: const EdgeInsets.symmetric(
                horizontal: 8,
                vertical: 4,
              ),
              decoration: BoxDecoration(
                color: AppSemanticColors.of(context)
                    .warning
                    .withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(4),
                border: Border.all(
                  color: AppSemanticColors.of(context)
                      .warning
                      .withValues(alpha: 0.35),
                ),
              ),
              child: Row(
                children: [
                  Icon(
                    Icons.network_check,
                    size: 14,
                    color: AppSemanticColors.of(context).warning,
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      session.matchedRule!,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 11,
                        fontWeight: FontWeight.bold,
                        color: AppSemanticColors.of(context).warning,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );

    final inspectorTabs = Container(
      width: double.infinity,
      decoration: BoxDecoration(
        border: Border(
          bottom: BorderSide(
            color: theme.dividerColor.withValues(alpha: 0.3),
          ),
        ),
      ),
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        child: Row(
          children: [
            _buildTabButton(0, tr('networkProxy.response')),
            _buildTabButton(1, tr('networkProxy.request')),
            _buildTabButton(2, tr('networkProxy.overview')),
          ],
        ),
      ),
    );

    final tabContent = IndexedStack(
      index: _inspectorTab,
      children: [
        _buildResponseTab(session),
        _buildRequestTab(session, uri),
        _buildOverviewTab(session),
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxHeight < 420) {
          return SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                inspectorHeader,
                inspectorTabs,
                SizedBox(height: 340, child: tabContent),
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            inspectorHeader,
            inspectorTabs,
            Expanded(child: tabContent),
          ],
        );
      },
    );
  }

  Widget _buildMetaChip(
    BuildContext context, {
    required IconData icon,
    required String label,
  }) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: semantic.surfaceSubtle,
        borderRadius: BorderRadius.circular(AppRadius.xs),
        border: Border.all(color: semantic.borderSubtle),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 12, color: theme.hintColor),
          const SizedBox(width: 4),
          Text(
            label,
            style: TextStyle(
              fontFamily: AppFontFamily.mono,
              fontFamilyFallback: AppFontFamily.monoFallback,
              fontSize: AppFontSize.sm,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTabButton(int index, String label) {
    final isSelected = _inspectorTab == index;
    final theme = Theme.of(context);
    return InkWell(
      onTap: () => setState(() => _inspectorTab = index),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 10),
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(
              color: isSelected ? theme.colorScheme.primary : Colors.transparent,
              width: 2,
            ),
          ),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: isSelected ? FontWeight.bold : FontWeight.normal,
            color: isSelected ? theme.colorScheme.primary : null,
          ),
        ),
      ),
    );
  }

  Future<void> _saveResponseImage(Uint8List bytes, String ext) async {
    try {
      final stamp = DateTime.now()
          .toIso8601String()
          .replaceAll(':', '-')
          .split('.')
          .first;
      final location = await getSaveLocation(
        suggestedName: 'capture-$stamp.$ext',
        acceptedTypeGroups: [
          XTypeGroup(label: 'Image', extensions: [ext]),
        ],
      );
      if (location == null) return;
      await File(location.path).writeAsBytes(bytes);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('networkProxy.imageSaved'))),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('Error: $e'),
            backgroundColor: AppSemanticColors.of(context).danger,
          ),
        );
      }
    }
  }

  Widget _buildResponseTab(ProxySession session) {
    final contentType =
        _findHeaderIgnoreCase(session.responseHeaders, 'content-type');
    final headersSection = session.responseHeaders.isNotEmpty
        ? _buildCollapsibleKeyValueSection(
            key: ValueKey('resp_headers_${session.id}'),
            title:
                '${tr('networkProxy.headers')} (${session.responseHeaders.length})',
            entries: session.responseHeaders,
            initiallyExpanded: false,
            maxExpandedHeight: 200,
          )
        : null;
    final bodyViewer = JsonBodyViewer(
      sessionKey: session.id,
      rawBody: session.responseBody,
      bodyEncoding: session.responseBodyEncoding,
      contentType: contentType,
      title: tr('networkProxy.body'),
      onSaveImage: _saveResponseImage,
      onMockField: (node) => _quickMockField(session, node),
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxHeight < 300) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (headersSection != null) ...[
                  headersSection,
                  const SizedBox(height: 10),
                ],
                SizedBox(height: 260, child: bodyViewer),
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (headersSection != null) ...[
                headersSection,
                const SizedBox(height: 10),
              ],
              Expanded(child: bodyViewer),
            ],
          ),
        );
      },
    );
  }

  Widget _buildRequestTab(ProxySession session, Uri? uri) {
    final queryParams = uri?.queryParameters ?? {};
    final contentType =
        _findHeaderIgnoreCase(session.requestHeaders, 'content-type');
    final hasBody = session.requestBody.isNotEmpty;

    if (!hasBody) {
      return SingleChildScrollView(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (queryParams.isNotEmpty) ...[
              _buildCollapsibleKeyValueSection(
                key: ValueKey('req_query_${session.id}'),
                title: '${tr('networkProxy.query')} (${queryParams.length})',
                entries: queryParams,
                initiallyExpanded: true,
              ),
              const SizedBox(height: 10),
            ],
            if (session.requestHeaders.isNotEmpty)
              _buildCollapsibleKeyValueSection(
                key: ValueKey('req_headers_${session.id}'),
                title:
                    '${tr('networkProxy.headers')} (${session.requestHeaders.length})',
                entries: session.requestHeaders,
                initiallyExpanded: true,
              ),
          ],
        ),
      );
    }

    final querySection = queryParams.isNotEmpty
        ? _buildCollapsibleKeyValueSection(
            key: ValueKey('req_query_${session.id}'),
            title: '${tr('networkProxy.query')} (${queryParams.length})',
            entries: queryParams,
            initiallyExpanded: false,
            maxExpandedHeight: 160,
          )
        : null;
    final headersSection = session.requestHeaders.isNotEmpty
        ? _buildCollapsibleKeyValueSection(
            key: ValueKey('req_headers_${session.id}'),
            title:
                '${tr('networkProxy.headers')} (${session.requestHeaders.length})',
            entries: session.requestHeaders,
            initiallyExpanded: false,
            maxExpandedHeight: 180,
          )
        : null;
    final bodyViewer = JsonBodyViewer(
      sessionKey: session.id,
      rawBody: session.requestBody,
      contentType: contentType,
      title: tr('networkProxy.body'),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxHeight < 340) {
          return SingleChildScrollView(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (querySection != null) ...[
                  querySection,
                  const SizedBox(height: 8),
                ],
                if (headersSection != null) ...[
                  headersSection,
                  const SizedBox(height: 10),
                ],
                SizedBox(height: 260, child: bodyViewer),
              ],
            ),
          );
        }
        return Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (querySection != null) ...[
                querySection,
                const SizedBox(height: 8),
              ],
              if (headersSection != null) ...[
                headersSection,
                const SizedBox(height: 10),
              ],
              Expanded(child: bodyViewer),
            ],
          ),
        );
      },
    );
  }

  Widget _buildCollapsibleKeyValueSection({
    Key? key,
    required String title,
    required Map<String, String> entries,
    required bool initiallyExpanded,
    double? maxExpandedHeight,
  }) {
    final semantic = AppSemanticColors.of(context);
    final table = _buildHeadersTable(entries);
    return Material(
      color: semantic.surfaceSubtle,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        side: BorderSide(color: semantic.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: Theme(
        data: Theme.of(context).copyWith(dividerColor: Colors.transparent),
        child: ExpansionTile(
          key: key,
          dense: true,
          visualDensity: VisualDensity.compact,
          initiallyExpanded: initiallyExpanded,
          tilePadding: const EdgeInsets.symmetric(horizontal: 10),
          childrenPadding: const EdgeInsets.fromLTRB(8, 0, 8, 8),
          title: Text(
            title,
            style: const TextStyle(
              fontSize: AppFontSize.body,
              fontWeight: FontWeight.w600,
            ),
          ),
          children: [
            if (maxExpandedHeight != null)
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: maxExpandedHeight),
                child: SingleChildScrollView(child: table),
              )
            else
              table,
          ],
        ),
      ),
    );
  }

  Widget _buildOverviewTab(ProxySession session) {
    final items = [
      MapEntry('URL', session.url),
      MapEntry('Method', session.method),
      MapEntry('Status Code', '${session.statusCode}'),
      MapEntry('Duration', '${session.durationMs} ms'),
      MapEntry('Response Size', _formatSize(session.responseSize)),
      MapEntry('Client IP', session.clientIp),
      MapEntry(
        'Start Time',
        DateTime.fromMillisecondsSinceEpoch(session.startTime).toLocal().toString(),
      ),
      if (session.matchedRule != null && session.matchedRule!.isNotEmpty)
        MapEntry(
          session.isMocked ? 'Mock Rule' : 'Throttle',
          session.matchedRule!,
        ),
    ];

    return ListView.separated(
      padding: const EdgeInsets.all(16),
      itemCount: items.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (ctx, i) {
        final item = items[i];
        return Padding(
          padding: const EdgeInsets.symmetric(vertical: 8),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 130,
                child: Text(
                  item.key,
                  style: TextStyle(
                    fontWeight: FontWeight.bold,
                    color: Theme.of(context).hintColor,
                  ),
                ),
              ),
              Expanded(
                child: SelectableText(
                  item.value,
                  style: TextStyle(fontFamily: AppFontFamily.mono, fontSize: 12),
                ),
              ),
            ],
          ),
        );
      },
    );
  }

  void _showJwtDialog(String headerName, DecodedJwt jwt) {
    final semantic = AppSemanticColors.of(context);
    final expired = jwt.isExpired;
    showDialog<void>(
      context: context,
      builder: (ctx) => LayoutBuilder(
        builder: (ctx, viewport) {
          final maxW = viewport.maxWidth.isFinite
              ? viewport.maxWidth
              : MediaQuery.sizeOf(ctx).width;
          final hInset = maxW < 520 ? 16.0 : 40.0;
          final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 600.0);
          return AlertDialog(
            insetPadding: EdgeInsets.symmetric(
              horizontal: hInset,
              vertical: 20,
            ),
            title: Row(
              children: [
                Icon(
                  Icons.vpn_key_outlined,
                  size: 20,
                  color: expired ? semantic.danger : semantic.success,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '${tr('networkProxy.jwtTitle')} ($headerName)',
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (jwt.expiresAt != null)
                  StatusPill(
                    label: expired
                        ? tr('networkProxy.jwtExpired')
                        : tr('networkProxy.jwtValid'),
                    color: expired ? semantic.danger : semantic.success,
                    showDot: true,
                  ),
              ],
            ),
            content: SizedBox(
              width: dialogW,
              child: SingleChildScrollView(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (jwt.issuedAt != null || jwt.expiresAt != null) ...[
                      Wrap(
                        spacing: 12,
                        runSpacing: 6,
                        children: [
                          if (jwt.issuedAt != null)
                            Text(
                              '${tr('networkProxy.jwtIssuedAt')}: ${jwt.issuedAt!.toLocal()}',
                              style: TextStyle(
                                fontFamily: AppFontFamily.mono,
                                fontSize: AppFontSize.sm,
                                color: Theme.of(ctx).hintColor,
                              ),
                            ),
                          if (jwt.expiresAt != null)
                            Text(
                              '${tr('networkProxy.jwtExpiresAt')}: ${jwt.expiresAt!.toLocal()}',
                              style: TextStyle(
                                fontFamily: AppFontFamily.mono,
                                fontSize: AppFontSize.sm,
                                color: expired ? semantic.danger : semantic.success,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                        ],
                      ),
                      const SizedBox(height: 12),
                    ],
                    Text(
                      tr('networkProxy.jwtHeader'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12.5,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: semantic.surfaceSubtle,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(color: semantic.borderSubtle),
                      ),
                      child: SelectableText(
                        jwt.prettyHeader,
                        style: TextStyle(
                          fontFamily: AppFontFamily.mono,
                          fontFamilyFallback: AppFontFamily.monoFallback,
                          fontSize: AppFontSize.md,
                        ),
                      ),
                    ),
                    const SizedBox(height: 12),
                    Text(
                      tr('networkProxy.jwtPayload'),
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12.5,
                      ),
                    ),
                    const SizedBox(height: 4),
                    Container(
                      width: double.infinity,
                      padding: const EdgeInsets.all(10),
                      decoration: BoxDecoration(
                        color: semantic.surfaceSubtle,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(color: semantic.borderSubtle),
                      ),
                      child: SelectableText(
                        jwt.prettyPayload,
                        style: TextStyle(
                          fontFamily: AppFontFamily.mono,
                          fontFamilyFallback: AppFontFamily.monoFallback,
                          fontSize: AppFontSize.md,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            actions: [
              OutlinedButton.icon(
                onPressed: () {
                  Clipboard.setData(ClipboardData(text: jwt.prettyPayload));
                  ScaffoldMessenger.of(context).showSnackBar(
                    SnackBar(content: Text(tr('networkProxy.copied'))),
                  );
                },
                icon: const Icon(Icons.copy, size: 15),
                label: Text('${tr('networkProxy.copy')} Payload'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(tr('networkProxy.close')),
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildHeadersTable(Map<String, String> headers) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final entries = headers.entries.toList();
    return Container(
      decoration: BoxDecoration(
        color: theme.cardColor,
        border: Border.all(color: semantic.borderSubtle),
        borderRadius: BorderRadius.circular(AppRadius.sm),
      ),
      clipBehavior: Clip.antiAlias,
      child: Table(
        columnWidths: const {
          0: IntrinsicColumnWidth(),
          1: FlexColumnWidth(),
          2: FixedColumnWidth(32),
        },
        defaultVerticalAlignment: TableCellVerticalAlignment.middle,
        children: [
          for (var i = 0; i < entries.length; i++)
            TableRow(
              decoration: BoxDecoration(
                color: i.isOdd
                    ? semantic.surfaceSubtle.withValues(alpha: 0.55)
                    : null,
                border: i < entries.length - 1
                    ? Border(
                        bottom: BorderSide(
                          color: semantic.borderSubtle.withValues(alpha: 0.5),
                        ),
                      )
                    : null,
              ),
              children: [
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: SelectableText(
                    entries[i].key,
                    style: TextStyle(
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      fontWeight: FontWeight.w600,
                      fontSize: AppFontSize.md,
                      color: semantic.jsonKey,
                    ),
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 6,
                  ),
                  child: Builder(
                    builder: (_) {
                      final decodedJwt = tryDecodeJwt(entries[i].value);
                      return Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SelectableText(
                            entries[i].value,
                            style: TextStyle(
                              fontFamily: AppFontFamily.mono,
                              fontFamilyFallback: AppFontFamily.monoFallback,
                              fontSize: AppFontSize.md,
                            ),
                          ),
                          if (decodedJwt != null) ...[
                            const SizedBox(height: 4),
                            ActionChip(
                              avatar: Icon(
                                Icons.vpn_key_outlined,
                                size: 13,
                                color: decodedJwt.isExpired
                                    ? semantic.danger
                                    : semantic.success,
                              ),
                              label: Text(
                                decodedJwt.expiresAt != null
                                    ? '${tr('networkProxy.decodeJwt')} · ${decodedJwt.isExpired ? tr('networkProxy.jwtExpired') : tr('networkProxy.jwtValid')}'
                                    : tr('networkProxy.decodeJwt'),
                                style: const TextStyle(fontSize: 11),
                              ),
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(horizontal: 4),
                              onPressed: () =>
                                  _showJwtDialog(entries[i].key, decodedJwt),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                ),
                IconButton(
                  tooltip: tr('networkProxy.copy'),
                  icon: Icon(
                    Icons.copy,
                    size: 13,
                    color: theme.hintColor,
                  ),
                  visualDensity: VisualDensity.compact,
                  padding: EdgeInsets.zero,
                  constraints: const BoxConstraints(
                    minWidth: 28,
                    minHeight: 28,
                  ),
                  onPressed: () {
                    Clipboard.setData(ClipboardData(text: entries[i].value));
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(tr('networkProxy.copied')),
                        duration: const Duration(seconds: 2),
                      ),
                    );
                  },
                ),
              ],
            ),
        ],
      ),
    );
  }
}
