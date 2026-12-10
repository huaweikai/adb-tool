import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/proxy_upstream.dart';

Future<ProxyUpstreamConfig?> showProxyUpstreamDialog(
  BuildContext context, {
  required ProxyUpstreamConfig initialConfig,
  required Future<List<ProxyUpstreamCandidate>> Function() onDetect,
  required Future<ProxyUpstreamTestResult> Function(ProxyUpstreamConfig) onTest,
  int? selfProxyPort,
}) {
  return showDialog<ProxyUpstreamConfig>(
    context: context,
    builder: (_) => ProxyUpstreamDialog(
      initialConfig: initialConfig,
      onDetect: onDetect,
      onTest: onTest,
      selfProxyPort: selfProxyPort,
    ),
  );
}

class ProxyUpstreamDialog extends StatefulWidget {
  final ProxyUpstreamConfig initialConfig;
  final Future<List<ProxyUpstreamCandidate>> Function() onDetect;
  final Future<ProxyUpstreamTestResult> Function(ProxyUpstreamConfig) onTest;
  final int? selfProxyPort;

  const ProxyUpstreamDialog({
    super.key,
    required this.initialConfig,
    required this.onDetect,
    required this.onTest,
    this.selfProxyPort,
  });

  @override
  State<ProxyUpstreamDialog> createState() => _ProxyUpstreamDialogState();
}

enum _CredReuseDecision { clear, keep }

class _EndpointKey {
  final String scheme;
  final String host;
  final int port;

  _EndpointKey(String scheme, String host, this.port)
      : scheme = scheme.trim().toLowerCase(),
        host = host.trim().toLowerCase();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _EndpointKey &&
          scheme == other.scheme &&
          host == other.host &&
          port == other.port;

  @override
  int get hashCode => Object.hash(scheme, host, port);
}

class _ProxyUpstreamDialogState extends State<ProxyUpstreamDialog> {
  late bool _enabled;
  late String _scheme;
  late bool _bypassLocal;
  late bool _showAuth;
  late final TextEditingController _hostCtrl;
  late final TextEditingController _portCtrl;
  late final TextEditingController _bypassCtrl;
  late final TextEditingController _userCtrl;
  late final TextEditingController _passCtrl;

  // Tracks which endpoint each credential field belongs to independently so
  // changing endpoints (even when only editing username or saving disabled)
  // never leaks an old proxy's username or password to a new proxy.
  late final _EndpointKey _initialEndpoint;
  _EndpointKey? _userOwner;
  _EndpointKey? _passOwner;
  bool _credentialsClearedNotice = false;
  bool _manualEndpointOverride = false;

  List<ProxyUpstreamCandidate> _candidates = const [];
  bool _detecting = false;
  bool _testing = false;
  ProxyUpstreamTestResult? _testResult;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final c = widget.initialConfig;
    _enabled = c.enabled;
    _scheme = c.scheme.isNotEmpty ? c.scheme : 'http';
    _bypassLocal = c.bypassLocal;
    _showAuth = c.username.isNotEmpty || c.password.isNotEmpty;
    _initialEndpoint = _EndpointKey(_scheme, c.host, c.port);
    if (c.username.trim().isNotEmpty) {
      _userOwner = _initialEndpoint;
    }
    if (c.password.isNotEmpty) {
      _passOwner = _initialEndpoint;
    }
    _hostCtrl = TextEditingController(text: c.host.isNotEmpty ? c.host : '');
    _portCtrl = TextEditingController(text: c.port > 0 ? '${c.port}' : '');
    _bypassCtrl = TextEditingController(text: c.bypassHosts);
    _userCtrl = TextEditingController(text: c.username);
    _passCtrl = TextEditingController(text: c.password);
    _runDetect();
  }

  _EndpointKey get _currentEndpoint =>
      _EndpointKey(_scheme, _hostCtrl.text, int.tryParse(_portCtrl.text.trim()) ?? 0);

  bool get _hasStaleUsername =>
      _userCtrl.text.trim().isNotEmpty &&
      _userOwner != null &&
      _userOwner != _currentEndpoint;

  bool get _hasStalePassword =>
      _passCtrl.text.isNotEmpty &&
      _passOwner != null &&
      _passOwner != _currentEndpoint;

  bool get _hasUnconfirmedEndpointCredentials =>
      _hasStaleUsername || _hasStalePassword;

  bool get _preserveAutoChain =>
      widget.initialConfig.autoChained &&
      _enabled &&
      !_manualEndpointOverride &&
      _currentEndpoint == _initialEndpoint;

  bool get _isSplitAutoChainMode =>
      _preserveAutoChain && widget.initialConfig.hasProtocolRoutes;

  void _onUsernameChanged() {
    if (_userCtrl.text.trim().isNotEmpty) {
      _userOwner = _currentEndpoint;
    } else {
      _userOwner = null;
    }
    _credentialsClearedNotice = false;
  }

  void _onPasswordChanged() {
    if (_passCtrl.text.isNotEmpty) {
      _passOwner = _currentEndpoint;
    } else {
      _passOwner = null;
    }
    _credentialsClearedNotice = false;
  }

  void _bindAllCredentialsToCurrentEndpoint() {
    _userOwner = _userCtrl.text.trim().isNotEmpty ? _currentEndpoint : null;
    _passOwner = _passCtrl.text.isNotEmpty ? _currentEndpoint : null;
    _credentialsClearedNotice = false;
  }

  void _clearStaleCredentials({required bool showNotice}) {
    var cleared = false;
    if (_hasStaleUsername) {
      _userCtrl.clear();
      _userOwner = null;
      cleared = true;
    }
    if (_hasStalePassword) {
      _passCtrl.clear();
      _passOwner = null;
      cleared = true;
    }
    if (_userCtrl.text.trim().isEmpty && _passCtrl.text.isEmpty) {
      _showAuth = false;
    }
    if (cleared && showNotice) {
      _credentialsClearedNotice = true;
    }
  }

  Future<_CredReuseDecision?> _confirmCredentialsOnEndpointChange() {
    return showDialog<_CredReuseDecision>(
      context: context,
      builder: (ctx) => AlertDialog(
        key: const ValueKey('upstream_cred_reuse_dialog'),
        title: Text(tr('networkProxy.upstreamCredReuseTitle')),
        content: Text(tr('networkProxy.upstreamCredReuseDesc')),
        actions: [
          TextButton(
            key: const ValueKey('upstream_cred_reuse_cancel'),
            onPressed: () => Navigator.of(ctx).pop(),
            child: Text(tr('networkProxy.cancel')),
          ),
          TextButton(
            key: const ValueKey('upstream_cred_reuse_keep'),
            onPressed: () => Navigator.of(ctx).pop(_CredReuseDecision.keep),
            child: Text(tr('networkProxy.upstreamCredReuseKeep')),
          ),
          FilledButton(
            key: const ValueKey('upstream_cred_reuse_clear'),
            onPressed: () => Navigator.of(ctx).pop(_CredReuseDecision.clear),
            child: Text(tr('networkProxy.upstreamCredReuseClear')),
          ),
        ],
      ),
    );
  }

  Future<bool> _resolveStaleCredentialsIfNeeded() async {
    if (!_hasUnconfirmedEndpointCredentials) return true;
    final decision = await _confirmCredentialsOnEndpointChange();
    if (!mounted || decision == null) return false;
    setState(() {
      if (decision == _CredReuseDecision.clear) {
        _clearStaleCredentials(showNotice: true);
      } else {
        _bindAllCredentialsToCurrentEndpoint();
      }
    });
    return true;
  }

  @override
  void dispose() {
    _hostCtrl.dispose();
    _portCtrl.dispose();
    _bypassCtrl.dispose();
    _userCtrl.dispose();
    _passCtrl.dispose();
    super.dispose();
  }

  Future<void> _runDetect() async {
    setState(() => _detecting = true);
    try {
      final list = await widget.onDetect();
      if (!mounted) return;
      setState(() => _candidates = list);
    } catch (_) {
      if (mounted) setState(() => _candidates = const []);
    } finally {
      if (mounted) setState(() => _detecting = false);
    }
  }

  void _applyCandidate(ProxyUpstreamCandidate cand) {
    final targetKey = _EndpointKey(cand.scheme, cand.host, cand.port);
    setState(() {
      _enabled = true;
      _scheme = cand.scheme;
      _hostCtrl.text = cand.host;
      _portCtrl.text = '${cand.port}';
      if (targetKey != _initialEndpoint ||
          widget.initialConfig.hasProtocolRoutes) {
        _manualEndpointOverride = true;
      }
      _clearStaleCredentials(showNotice: true);
      _validationError = null;
      _testResult = null;
    });
  }

  ProxyUpstreamConfig? _buildConfig({required bool requireValidHostPort}) {
    final host = _hostCtrl.text.trim();
    final portText = _portCtrl.text.trim();
    final port = int.tryParse(portText) ?? 0;

    if (requireValidHostPort) {
      if (host.isEmpty) {
        setState(() => _validationError = tr('networkProxy.upstreamErrorHostRequired'));
        return null;
      }
      if (port <= 0 || port > 65535) {
        setState(() => _validationError = tr('networkProxy.upstreamErrorInvalidPort'));
        return null;
      }
      final selfPort = widget.selfProxyPort ?? 0;
      final lowerHost = host.toLowerCase();
      if (selfPort > 0 &&
          port == selfPort &&
          (lowerHost == '127.0.0.1' ||
              lowerHost == 'localhost' ||
              lowerHost == '::1' ||
              lowerHost == '0.0.0.0')) {
        setState(
          () => _validationError = tr('networkProxy.upstreamErrorSelfLoop', {
            'port': '$selfPort',
          }),
        );
        return null;
      }
    }

    setState(() => _validationError = null);
    final keepAutoChain = _preserveAutoChain;
    final splitMode = _isSplitAutoChainMode;
    return ProxyUpstreamConfig(
      enabled: _enabled,
      scheme: _scheme,
      host: host,
      port: port,
      httpEndpoint: keepAutoChain ? widget.initialConfig.httpEndpoint : null,
      httpsEndpoint: keepAutoChain ? widget.initialConfig.httpsEndpoint : null,
      username: splitMode ? '' : _userCtrl.text.trim(),
      password: splitMode ? '' : _passCtrl.text,
      bypassHosts: _bypassCtrl.text.trim(),
      bypassLocal: _bypassLocal,
      autoChained: keepAutoChain,
    );
  }

  Future<void> _runTest() async {
    var cfg = _buildConfig(requireValidHostPort: true);
    if (cfg == null) return;
    if (!await _resolveStaleCredentialsIfNeeded()) return;
    cfg = _buildConfig(requireValidHostPort: true);
    if (cfg == null) return;
    setState(() {
      _testing = true;
      _testResult = null;
    });
    try {
      final res = await widget.onTest(cfg.copyWith(enabled: true));
      if (!mounted) return;
      setState(() => _testResult = res);
    } catch (e) {
      if (mounted) {
        setState(
          () => _testResult = ProxyUpstreamTestResult(
            reachable: false,
            error: e.toString(),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _submit() async {
    var cfg = _buildConfig(requireValidHostPort: _enabled);
    if (cfg == null) return;
    if (!await _resolveStaleCredentialsIfNeeded()) return;
    cfg = _buildConfig(requireValidHostPort: _enabled);
    if (cfg == null) return;
    if (!mounted) return;
    Navigator.of(context).pop(cfg);
  }

  void _turnOff() {
    _clearStaleCredentials(showNotice: false);
    final cfg = _buildConfig(requireValidHostPort: false) ??
        widget.initialConfig.copyWith(
          enabled: false,
          autoChained: false,
          clearProtocolEndpoints: true,
        );
    Navigator.of(context).pop(
      cfg.copyWith(
        enabled: false,
        autoChained: false,
        clearProtocolEndpoints: true,
      ),
    );
  }

  String _sourceTag(String source) {
    switch (source) {
      case 'system_proxy':
        return tr('networkProxy.upstreamSourceSystem');
      case 'system_proxy_backup':
        return tr('networkProxy.upstreamSourceSystemBackup');
      case 'env':
        return tr('networkProxy.upstreamSourceEnv');
      case 'local_port':
        return tr('networkProxy.upstreamSourceLocalPort');
      default:
        return source;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);

    return AlertDialog(
      titlePadding: const EdgeInsets.fromLTRB(20, 16, 16, 10),
      contentPadding: const EdgeInsets.fromLTRB(20, 4, 20, 8),
      actionsPadding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
      title: Row(
        children: [
          Icon(
            Icons.alt_route_rounded,
            size: 20,
            color: _enabled ? theme.colorScheme.primary : theme.colorScheme.onSurfaceVariant,
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              tr('networkProxy.upstreamTitle'),
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                fontSize: AppFontSize.headline,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          Switch(
            key: const ValueKey('upstream_enable_switch'),
            value: _enabled,
            onChanged: (v) {
              if (v &&
                  _hostCtrl.text.trim().isEmpty &&
                  _candidates.isNotEmpty) {
                final firstReachable = _candidates.firstWhere(
                  (c) => c.reachable,
                  orElse: () => _candidates.first,
                );
                _applyCandidate(firstReachable);
                return;
              }
              setState(() {
                _enabled = v;
                _validationError = null;
              });
            },
          ),
        ],
      ),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 540),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (_preserveAutoChain) ...[
                Container(
                  margin: const EdgeInsets.only(bottom: 8),
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 3,
                  ),
                  decoration: BoxDecoration(
                    color: semantic.info.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Text(
                    widget.initialConfig.hasProtocolRoutes
                        ? '${tr('networkProxy.upstreamAutoChainedBadge')} · ${widget.initialConfig.displayAddress}'
                        : tr('networkProxy.upstreamAutoChainedBadge'),
                    style: TextStyle(
                      fontSize: 11,
                      fontWeight: FontWeight.w600,
                      color: semantic.info,
                    ),
                  ),
                ),
              ],
              Text(
                tr('networkProxy.upstreamDesc'),
                style: TextStyle(
                  fontSize: AppFontSize.subtitle,
                  color: theme.colorScheme.onSurfaceVariant,
                  height: 1.4,
                ),
              ),
              const SizedBox(height: 12),

              // Auto-detected local VPN / system proxy candidates
              Row(
                children: [
                  Expanded(
                    child: Text(
                      tr('networkProxy.upstreamDetectedTitle'),
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontSize: AppFontSize.body,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                  TextButton.icon(
                    key: const ValueKey('upstream_rescan_btn'),
                    onPressed: _detecting ? null : _runDetect,
                    icon: _detecting
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          )
                        : const Icon(Icons.refresh, size: 15),
                    label: Text(
                      tr('networkProxy.upstreamRescan'),
                      style: const TextStyle(fontSize: AppFontSize.subtitle),
                    ),
                    style: TextButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              if (_detecting && _candidates.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Text(
                    tr('networkProxy.upstreamDetecting'),
                    style: TextStyle(
                      fontSize: AppFontSize.subtitle,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else if (_candidates.isEmpty)
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: semantic.surfaceSubtle,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: semantic.borderSubtle),
                  ),
                  child: Text(
                    tr('networkProxy.upstreamNoneDetected'),
                    style: TextStyle(
                      fontSize: AppFontSize.subtitle,
                      color: theme.colorScheme.onSurfaceVariant,
                      height: 1.35,
                    ),
                  ),
                )
              else
                Column(
                  children: _candidates.map((cand) {
                    final selected = _hostCtrl.text.trim() == cand.host &&
                        _portCtrl.text.trim() == '${cand.port}' &&
                        _scheme == cand.scheme;
                    return Container(
                      margin: const EdgeInsets.only(bottom: 6),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 8,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? theme.colorScheme.primary.withValues(alpha: 0.08)
                            : semantic.surfaceSubtle,
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                        border: Border.all(
                          color: selected
                              ? theme.colorScheme.primary.withValues(alpha: 0.5)
                              : semantic.borderSubtle,
                        ),
                      ),
                      child: Row(
                        children: [
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: cand.reachable
                                  ? semantic.success
                                  : theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.4),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  cand.displayAddress,
                                  style: const TextStyle(
                                    fontFamily: 'monospace',
                                    fontSize: AppFontSize.body,
                                    fontWeight: FontWeight.w600,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  '${_sourceTag(cand.source)} · ${cand.label}',
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 11,
                                    color: theme.colorScheme.onSurfaceVariant,
                                  ),
                                ),
                              ],
                            ),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            key: ValueKey(
                              'upstream_candidate_${cand.host}_${cand.port}',
                            ),
                            onPressed: () => _applyCandidate(cand),
                            style: OutlinedButton.styleFrom(
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 6,
                              ),
                            ),
                            child: Text(
                              tr('networkProxy.upstreamUseCandidate'),
                              style: const TextStyle(
                                fontSize: AppFontSize.subtitle,
                              ),
                            ),
                          ),
                        ],
                      ),
                    );
                  }).toList(),
                ),

              const SizedBox(height: 12),
              Text(
                tr('networkProxy.upstreamAddressSection'),
                style: const TextStyle(
                  fontSize: AppFontSize.body,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(height: 8),
              Builder(
                builder: (context) {
                  final compact = MediaQuery.sizeOf(context).width < 520;
                  final schemeField = DropdownButtonFormField<String>(
                    key: const ValueKey('upstream_scheme_dropdown'),
                    isExpanded: true,
                    initialValue: _scheme,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.upstreamScheme'),
                      isDense: true,
                      border: const OutlineInputBorder(),
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 10,
                      ),
                    ),
                    items: const [
                      DropdownMenuItem(value: 'http', child: Text('HTTP')),
                      DropdownMenuItem(value: 'https', child: Text('HTTPS')),
                      DropdownMenuItem(value: 'socks5', child: Text('SOCKS5')),
                    ],
                    onChanged: (v) {
                      if (v != null) {
                        setState(() {
                          _scheme = v;
                          _testResult = null;
                        });
                      }
                    },
                  );
                  final hostField = TextField(
                    key: const ValueKey('upstream_host_field'),
                    controller: _hostCtrl,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.upstreamHost'),
                      hintText: '127.0.0.1',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) => setState(() {
                      _validationError = null;
                      _testResult = null;
                    }),
                  );
                  final portField = TextField(
                    key: const ValueKey('upstream_port_field'),
                    controller: _portCtrl,
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly],
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.upstreamPort'),
                      hintText: '7890',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                    onChanged: (_) => setState(() {
                      _validationError = null;
                      _testResult = null;
                    }),
                  );
                  if (compact) {
                    return Column(
                      children: [
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Expanded(child: schemeField),
                            const SizedBox(width: 8),
                            Expanded(child: portField),
                          ],
                        ),
                        const SizedBox(height: 8),
                        hostField,
                      ],
                    );
                  }
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      SizedBox(width: 112, child: schemeField),
                      const SizedBox(width: 8),
                      Expanded(flex: 3, child: hostField),
                      const SizedBox(width: 8),
                      SizedBox(width: 88, child: portField),
                    ],
                  );
                },
              ),
              const SizedBox(height: 8),
              Row(
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('upstream_test_btn'),
                    onPressed: _testing ? null : _runTest,
                    icon: _testing
                        ? const SizedBox(
                            width: 13,
                            height: 13,
                            child: CircularProgressIndicator(strokeWidth: 1.8),
                          )
                        : const Icon(Icons.network_ping, size: 15),
                    label: Text(
                      tr('networkProxy.upstreamTestBtn'),
                      style: const TextStyle(fontSize: AppFontSize.subtitle),
                    ),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (_testResult != null)
                    Expanded(
                      child: Row(
                        children: [
                          Icon(
                            _testResult!.reachable
                                ? Icons.check_circle_outline
                                : Icons.error_outline,
                            size: 16,
                            color: _testResult!.reachable
                                ? semantic.success
                                : semantic.danger,
                          ),
                          const SizedBox(width: 4),
                          Expanded(
                            child: Text(
                              _testResult!.reachable
                                  ? tr('networkProxy.upstreamTestOk', {
                                      'ms': '${_testResult!.latencyMs}',
                                    })
                                  : tr('networkProxy.upstreamTestFail', {
                                      'error': _testResult!.error,
                                    }),
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                fontSize: AppFontSize.subtitle,
                                color: _testResult!.reachable
                                    ? semantic.success
                                    : semantic.danger,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
              if (_validationError != null) ...[
                const SizedBox(height: 8),
                Text(
                  _validationError!,
                  style: TextStyle(
                    fontSize: AppFontSize.subtitle,
                    color: semantic.danger,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ],

              const SizedBox(height: 10),
              CheckboxListTile(
                key: const ValueKey('upstream_bypass_local_checkbox'),
                value: _bypassLocal,
                onChanged: (v) => setState(() => _bypassLocal = v ?? true),
                controlAffinity: ListTileControlAffinity.leading,
                contentPadding: EdgeInsets.zero,
                dense: true,
                title: Text(
                  tr('networkProxy.upstreamBypassLocal'),
                  style: const TextStyle(fontSize: AppFontSize.subtitle),
                ),
              ),
              TextField(
                key: const ValueKey('upstream_bypass_hosts_field'),
                controller: _bypassCtrl,
                decoration: InputDecoration(
                  labelText: tr('networkProxy.upstreamBypassHosts'),
                  hintText: tr('networkProxy.upstreamBypassHostsHint'),
                  isDense: true,
                  border: const OutlineInputBorder(),
                ),
              ),
              if (_credentialsClearedNotice) ...[
                const SizedBox(height: 6),
                Container(
                  key: const ValueKey('upstream_creds_cleared_notice'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: semantic.warning.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                    border: Border.all(
                      color: semantic.warning.withValues(alpha: 0.35),
                    ),
                  ),
                  child: Text(
                    tr('networkProxy.upstreamCredentialsClearedNotice'),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
              const SizedBox(height: 6),
              if (_isSplitAutoChainMode)
                Container(
                  key: const ValueKey('upstream_split_auth_disabled_notice'),
                  width: double.infinity,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 6,
                  ),
                  decoration: BoxDecoration(
                    color: semantic.surfaceSubtle,
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                    border: Border.all(color: semantic.borderSubtle),
                  ),
                  child: Text(
                    tr('networkProxy.upstreamSplitAuthDisabledNotice'),
                    style: TextStyle(
                      fontSize: 11.5,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else ...[
                InkWell(
                  onTap: () => setState(() => _showAuth = !_showAuth),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _showAuth
                              ? Icons.keyboard_arrow_down
                              : Icons.keyboard_arrow_right,
                          size: 16,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            tr('networkProxy.upstreamAuthToggle'),
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppFontSize.subtitle,
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (_showAuth) ...[
                  const SizedBox(height: 6),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('upstream_user_field'),
                          controller: _userCtrl,
                          decoration: InputDecoration(
                            labelText: tr('networkProxy.upstreamUsername'),
                            isDense: true,
                            border: const OutlineInputBorder(),
                          ),
                          onChanged: (_) => setState(_onUsernameChanged),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('upstream_pass_field'),
                          controller: _passCtrl,
                          obscureText: true,
                          decoration: InputDecoration(
                            labelText: tr('networkProxy.upstreamPassword'),
                            isDense: true,
                            border: const OutlineInputBorder(),
                          ),
                          onChanged: (_) => setState(_onPasswordChanged),
                        ),
                      ),
                    ],
                  ),
                ],
              ],

              const SizedBox(height: 10),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(9),
                decoration: BoxDecoration(
                  color: semantic.info.withValues(alpha: 0.08),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: semantic.info.withValues(alpha: 0.25),
                  ),
                ),
                child: Text(
                  tr('networkProxy.upstreamTunTip'),
                  style: TextStyle(
                    fontSize: 11.5,
                    color: theme.colorScheme.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        if (widget.initialConfig.enabled)
          TextButton(
            key: const ValueKey('upstream_turn_off_btn'),
            onPressed: _turnOff,
            style: TextButton.styleFrom(foregroundColor: semantic.danger),
            child: Text(tr('networkProxy.upstreamTurnOff')),
          ),
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(tr('networkProxy.cancel')),
        ),
        ElevatedButton(
          key: const ValueKey('upstream_apply_btn'),
          onPressed: _submit,
          child: Text(tr('networkProxy.upstreamApply')),
        ),
      ],
    );
  }
}
