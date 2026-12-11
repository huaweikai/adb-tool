import 'dart:async';

import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/device.dart';
import '../providers/device_provider.dart';
import '../services/api_client.dart';
import '../utils/proxy_session_filter.dart';
import 'android_ca_push_section.dart';

/// Deduplicated online Android device entry for ADB HTTP proxy management.
class AndroidProxyTarget {
  final String stableSerial;
  final String displayName;
  final String preferredAdbSerial;
  final bool hasUsb;
  final bool hasWifi;

  const AndroidProxyTarget({
    required this.stableSerial,
    required this.displayName,
    required this.preferredAdbSerial,
    required this.hasUsb,
    required this.hasWifi,
  });
}

String _deviceProxyErrorMessage(Object error) {
  if (error is AdbProxyPermissionException) {
    return tr('networkProxy.deviceProxySecureSettingsDenied');
  }
  return error.toString();
}

bool isAdbProxyActive(String? proxyValue) {
  final v = proxyValue?.trim() ?? '';
  return v.isNotEmpty && v != ':0' && v != 'null';
}

bool doesProxyMatchServer(
  String? proxyValue, {
  required int port,
  required List<String> lanIps,
}) {
  if (!isAdbProxyActive(proxyValue)) return false;
  final v = proxyValue!.trim();
  if (v == '127.0.0.1:$port' || v == 'localhost:$port') return true;
  for (final ip in lanIps) {
    if (v == '$ip:$port') return true;
  }
  return false;
}

/// Returns online Android targets whose active proxy currently points to this
/// proxy server (either via `127.0.0.1:<port>` reverse or any local LAN IP).
List<AndroidProxyTarget> collectTargetsUsingCurrentProxy({
  required List<AndroidProxyTarget> targets,
  required Map<String, String> deviceProxies,
  required int port,
  required List<String> lanIps,
}) {
  return targets.where((t) {
    final proxy = deviceProxies[t.stableSerial];
    return doesProxyMatchServer(proxy, port: port, lanIps: lanIps);
  }).toList();
}

DeviceTransportType _resolveAndroidTransport(Device d) {
  switch (d.transport) {
    case 'usb':
      return DeviceTransportType.usb;
    case 'wifi':
      return DeviceTransportType.wifi;
    default:
      return transportTypeForSerial(d.serial);
  }
}

/// Collects unique online Android devices, deduplicated by stable identity
/// (so a device connected over both USB and Wi-Fi appears once, preferring USB).
List<AndroidProxyTarget> collectOnlineAndroidProxyTargets(
  DeviceProvider provider,
) {
  final seen = <String>{};
  final result = <AndroidProxyTarget>[];

  for (final device in provider.devices) {
    if (!device.isOnline || device.platform != 'android') continue;
    final stableId = stableIdentityFor(device);
    if (!seen.add(stableId)) continue;

    final transports = provider
        .transportsFor(stableId)
        .where((d) => d.isOnline && d.platform == 'android')
        .toList();
    final preferred = transports.isNotEmpty ? transports.first : device;

    final hasUsb = transports.any(
      (t) => _resolveAndroidTransport(t) == DeviceTransportType.usb,
    );
    final hasWifi = transports.any(
      (t) => _resolveAndroidTransport(t) == DeviceTransportType.wifi,
    );

    final name = provider.displayNameFor(stableId);
    result.add(
      AndroidProxyTarget(
        stableSerial: stableId,
        displayName:
            (name != null && name.isNotEmpty) ? name : preferred.displayName,
        preferredAdbSerial: preferred.serial,
        hasUsb: hasUsb,
        hasWifi: hasWifi,
      ),
    );
  }
  return result;
}

/// Maps LAN IPv4 addresses of connected wireless ADB devices to their friendly display names.
/// Uses `stableIdentityFor(d)` (hardware serial) so saved aliases and model names resolve properly.
Map<String, String> collectWifiDeviceIpLabels(DeviceProvider provider) {
  final map = <String, String>{};
  final ipv4Pattern = RegExp(r'^\d+\.\d+\.\d+\.\d+$');
  for (final d in provider.devices) {
    final ip = extractClientIpHost(d.serial);
    if (!ip.contains('.') || !ipv4Pattern.hasMatch(ip)) continue;

    final stableId = stableIdentityFor(d);
    final resolved = provider.displayNameFor(stableId)?.trim() ?? '';
    String label = resolved;
    if (label.isEmpty || label == stableId || label == d.serial) {
      if (d.displayName.isNotEmpty && d.displayName != d.serial) {
        label = d.displayName;
      }
    }
    if (label.isNotEmpty && label != d.serial && label != ip) {
      map[ip] = label;
    }
  }
  return map;
}

Future<void> showDeviceProxyDialog(
  BuildContext context, {
  required bool running,
  required int port,
  required String selectedIp,
  required List<String> lanIps,
  required Map<String, String> initialProxies,
  required ValueChanged<Map<String, String>> onProxiesChanged,
}) {
  return showDialog<void>(
    context: context,
    builder: (ctx) => DeviceProxyDialog(
      running: running,
      port: port,
      selectedIp: selectedIp,
      lanIps: lanIps,
      initialProxies: initialProxies,
      onProxiesChanged: onProxiesChanged,
    ),
  );
}

class DeviceProxyDialog extends StatefulWidget {
  final bool running;
  final int port;
  final String selectedIp;
  final List<String> lanIps;
  final Map<String, String> initialProxies;
  final ValueChanged<Map<String, String>> onProxiesChanged;

  const DeviceProxyDialog({
    super.key,
    required this.running,
    required this.port,
    required this.selectedIp,
    required this.lanIps,
    required this.initialProxies,
    required this.onProxiesChanged,
  });

  @override
  State<DeviceProxyDialog> createState() => _DeviceProxyDialogState();
}

class _DeviceProxyDialogState extends State<DeviceProxyDialog> {
  late Map<String, String> _proxies;
  final Map<String, AdbCaStatus> _caStatuses = {};
  final Set<String> _busySerials = {};
  final Set<String> _checkingSerials = {};
  final Set<String> _queriedSerials = {};
  bool _refreshing = true;
  String? _errorMsg;
  String? _caNoticeMsg;

  ApiClient get _api => context.read<ApiClient>();

  @override
  void initState() {
    super.initState();
    _proxies = Map<String, String>.from(widget.initialProxies);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshAll();
    });
  }

  void _emitProxies() {
    widget.onProxiesChanged(Map<String, String>.unmodifiable(_proxies));
  }

  Future<void> _refreshTargets(List<AndroidProxyTarget> targets) async {
    if (targets.isEmpty) return;
    final serials = targets.map((t) => t.stableSerial).toList();
    setState(() {
      _checkingSerials.addAll(serials);
    });

    await Future.wait(
      targets.map((target) async {
        try {
          final val = await _api.getAdbProxyStatus(target.stableSerial);
          if (!mounted) return;
          final trimmed = val.trim();
          _proxies[target.stableSerial] = isAdbProxyActive(trimmed) ? trimmed : '';
        } catch (_) {
          // Keep existing cached status if a single device fails to respond.
        }
        _queriedSerials.add(target.stableSerial);
        if (mounted) {
          setState(() {
            _checkingSerials.remove(target.stableSerial);
          });
        }
      }),
    );

    if (mounted) {
      _emitProxies();
      unawaited(_refreshCAStatuses(targets));
    }
  }

  Future<void> _refreshCAStatuses(List<AndroidProxyTarget> targets) async {
    final api = _api;
    await Future.wait(targets.map((target) async {
      try {
        final status = await api.getAdbCaStatus(target.stableSerial);
        if (mounted) {
          setState(() => _caStatuses[target.stableSerial] = status);
        }
      } catch (_) {
        // Certificate checks should not interrupt device proxy management.
      }
    }));
  }

  Future<void> _refreshAll() async {
    if (!mounted) return;
    final targets = collectOnlineAndroidProxyTargets(
      context.read<DeviceProvider>(),
    );
    setState(() {
      _refreshing = true;
      _errorMsg = null;
    });
    try {
      await _refreshTargets(targets);
    } finally {
      if (mounted) {
        setState(() => _refreshing = false);
      }
    }
  }

  Future<String> _applyProxyToDevice(AndroidProxyTarget target) async {
    final port = widget.port;
    final selectedIp = widget.selectedIp;
    if (target.hasUsb) {
      try {
        await _api.setAdbProxy(
          target.stableSerial,
          '127.0.0.1',
          port,
          useReverse: true,
          deviceName: target.displayName,
        );
        return '127.0.0.1:$port';
      } on AdbProxyPermissionException {
        rethrow;
      } catch (_) {
        if (selectedIp.isEmpty) rethrow;
        await _api.setAdbProxy(target.stableSerial, selectedIp, port);
        return '$selectedIp:$port';
      }
    } else {
      if (selectedIp.isEmpty) {
        throw Exception(tr('networkProxy.noLanIp'));
      }
      await _api.setAdbProxy(target.stableSerial, selectedIp, port);
      return '$selectedIp:$port';
    }
  }

  Future<void> _enableProxyFor(AndroidProxyTarget target) async {
    if (!widget.running || _busySerials.contains(target.stableSerial)) return;
    setState(() {
      _busySerials.add(target.stableSerial);
      _errorMsg = null;
    });
    try {
      final applied = await _applyProxyToDevice(target);
      String verified = applied;
      try {
        final actual = (await _api.getAdbProxyStatus(target.stableSerial)).trim();
        if (isAdbProxyActive(actual)) {
          verified = actual;
        }
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _proxies[target.stableSerial] = verified;
      });
      _emitProxies();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMsg = '${target.displayName}: ${_deviceProxyErrorMessage(e)}';
      });
    } finally {
      if (mounted) {
        setState(() => _busySerials.remove(target.stableSerial));
      }
    }
  }

  Future<void> _clearProxyFor(AndroidProxyTarget target) async {
    if (_busySerials.contains(target.stableSerial)) return;
    setState(() {
      _busySerials.add(target.stableSerial);
      _errorMsg = null;
    });
    try {
      await _api.clearAdbProxy(target.stableSerial);
      String verified = '';
      try {
        final actual = (await _api.getAdbProxyStatus(target.stableSerial)).trim();
        verified = isAdbProxyActive(actual) ? actual : '';
      } catch (_) {}
      if (!mounted) return;
      setState(() {
        _proxies[target.stableSerial] = verified;
      });
      _emitProxies();
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorMsg = '${target.displayName}: ${_deviceProxyErrorMessage(e)}';
      });
    } finally {
      if (mounted) {
        setState(() => _busySerials.remove(target.stableSerial));
      }
    }
  }

  Future<void> _enableAll(List<AndroidProxyTarget> targets) async {
    if (!widget.running) return;
    final toEnable = targets.where((t) {
      final proxy = _proxies[t.stableSerial];
      final matches = doesProxyMatchServer(
        proxy,
        port: widget.port,
        lanIps: widget.lanIps,
      );
      return !matches && !_busySerials.contains(t.stableSerial);
    }).toList();
    if (toEnable.isEmpty) return;

    setState(() {
      for (final t in toEnable) {
        _busySerials.add(t.stableSerial);
      }
      _errorMsg = null;
    });

    final errors = <String>[];
    await Future.wait(
      toEnable.map((target) async {
        try {
          final applied = await _applyProxyToDevice(target);
          String verified = applied;
          try {
            final actual =
                (await _api.getAdbProxyStatus(target.stableSerial)).trim();
            if (isAdbProxyActive(actual)) {
              verified = actual;
            }
          } catch (_) {}
          if (mounted) {
            _proxies[target.stableSerial] = verified;
          }
        } catch (e) {
          errors.add('${target.displayName}: ${_deviceProxyErrorMessage(e)}');
        } finally {
          if (mounted) {
            setState(() => _busySerials.remove(target.stableSerial));
          }
        }
      }),
    );

    if (mounted) {
      setState(() {
        if (errors.isNotEmpty) {
          _errorMsg = errors.join('\n');
        }
      });
      _emitProxies();
    }
  }

  Future<void> _clearAll(List<AndroidProxyTarget> targets) async {
    final toClear = targets.where((t) {
      return isAdbProxyActive(_proxies[t.stableSerial]) &&
          !_busySerials.contains(t.stableSerial);
    }).toList();
    if (toClear.isEmpty) return;

    setState(() {
      for (final t in toClear) {
        _busySerials.add(t.stableSerial);
      }
      _errorMsg = null;
    });

    final errors = <String>[];
    await Future.wait(
      toClear.map((target) async {
        try {
          await _api.clearAdbProxy(target.stableSerial);
          String verified = '';
          try {
            final actual =
                (await _api.getAdbProxyStatus(target.stableSerial)).trim();
            verified = isAdbProxyActive(actual) ? actual : '';
          } catch (_) {}
          if (mounted) {
            _proxies[target.stableSerial] = verified;
          }
        } catch (e) {
          errors.add('${target.displayName}: ${_deviceProxyErrorMessage(e)}');
        } finally {
          if (mounted) {
            setState(() => _busySerials.remove(target.stableSerial));
          }
        }
      }),
    );

    if (mounted) {
      setState(() {
        if (errors.isNotEmpty) {
          _errorMsg = errors.join('\n');
        }
      });
      _emitProxies();
    }
  }

  Widget _buildStatusPill({
    required String label,
    required Color color,
    bool showDot = false,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: color.withValues(alpha: 0.32)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (showDot) ...[
            Container(
              width: 6,
              height: 6,
              decoration: BoxDecoration(
                color: color,
                shape: BoxShape.circle,
              ),
            ),
            const SizedBox(width: 5),
          ],
          Text(
            label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(
              fontSize: AppFontSize.sm,
              fontWeight: FontWeight.w600,
              color: color,
              height: 1.2,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildTransportBadge(
    BuildContext context, {
    required IconData icon,
    required String label,
    required Color color,
  }) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.xs),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 11, color: color),
          const SizedBox(width: 3),
          Text(
            label,
            style: TextStyle(
              fontSize: AppFontSize.sm,
              fontWeight: FontWeight.w600,
              color: color,
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final deviceProvider = context.watch<DeviceProvider>();
    final targets = collectOnlineAndroidProxyTargets(deviceProvider);

    // Auto-query any newly plugged-in Android devices while dialog is open.
    final unqueried = targets
        .where(
          (t) =>
              !_queriedSerials.contains(t.stableSerial) &&
              !_checkingSerials.contains(t.stableSerial),
        )
        .toList();
    if (unqueried.isNotEmpty && !_refreshing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshTargets(unqueried);
      });
    }

    final activeCount = targets
        .where((t) => isAdbProxyActive(_proxies[t.stableSerial]))
        .length;
    final anyOffOrMismatch = targets.any(
      (t) => !doesProxyMatchServer(
        _proxies[t.stableSerial],
        port: widget.port,
        lanIps: widget.lanIps,
      ),
    );
    final anyBusy = _busySerials.isNotEmpty;
    final lanLabel = widget.selectedIp.isNotEmpty
        ? '${widget.selectedIp}:${widget.port}'
        : '-';

    return LayoutBuilder(
      builder: (context, viewport) {
        final maxW = viewport.maxWidth.isFinite
            ? viewport.maxWidth
            : MediaQuery.sizeOf(context).width;
        final hInset = maxW < 520 ? 16.0 : 40.0;
        final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 580.0);

        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: hInset,
            vertical: 20,
          ),
          title: Row(
            children: [
              Icon(Icons.phonelink_setup, color: semantic.info, size: 22),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Row(
                  children: [
                    Flexible(
                      child: Text(
                        tr('networkProxy.deviceProxyDialogTitle'),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    if (targets.isNotEmpty) ...[
                      const SizedBox(width: AppSpacing.sm),
                      _buildStatusPill(
                        label: tr(
                          'networkProxy.deviceProxyActiveSummary',
                          {
                            'active': '$activeCount',
                            'total': '${targets.length}',
                          },
                        ),
                        color: activeCount > 0
                            ? semantic.success
                            : theme.colorScheme.onSurfaceVariant,
                        showDot: activeCount > 0,
                      ),
                    ],
                  ],
                ),
              ),
              IconButton(
                tooltip: tr('networkProxy.refresh'),
                onPressed: _refreshing ? null : _refreshAll,
                icon: _refreshing
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.refresh, size: 18),
              ),
            ],
          ),
          content: SizedBox(
            width: dialogW,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Target / status hint banner
            Container(
              width: double.infinity,
              padding: const EdgeInsets.symmetric(
                horizontal: AppSpacing.md,
                vertical: AppSpacing.sm,
              ),
              decoration: BoxDecoration(
                color: (widget.running ? semantic.info : semantic.warning)
                    .withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: (widget.running ? semantic.info : semantic.warning)
                      .withValues(alpha: 0.3),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(
                    widget.running
                        ? Icons.info_outline
                        : Icons.warning_amber_rounded,
                    size: 16,
                    color: widget.running ? semantic.info : semantic.warning,
                  ),
                  const SizedBox(width: AppSpacing.sm),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          widget.running
                              ? tr(
                                  'networkProxy.deviceProxyServerRunningHint',
                                  {'port': '${widget.port}', 'lan': lanLabel},
                                )
                              : tr('networkProxy.deviceProxyServerStoppedHint'),
                          style: TextStyle(
                            fontSize: AppFontSize.body,
                            color: theme.colorScheme.onSurface,
                          ),
                        ),
                        if (widget.running) ...[
                          const SizedBox(height: 6),
                          Text(
                            tr('networkProxy.restartAppTip'),
                            style: TextStyle(
                              fontSize: AppFontSize.subtitle,
                              fontWeight: FontWeight.w500,
                              height: 1.35,
                              color: theme.colorScheme.onSurface,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ],
              ),
            ),

            if (_caNoticeMsg != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Container(
                key: const ValueKey('device_proxy_ca_notice'),
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.sm,
                ),
                decoration: BoxDecoration(
                  color: semantic.success.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: semantic.success.withValues(alpha: 0.35),
                  ),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(
                      Icons.verified_user_outlined,
                      size: 16,
                      color: semantic.success,
                    ),
                    const SizedBox(width: AppSpacing.sm),
                    Expanded(
                      child: SelectableText(
                        _caNoticeMsg!,
                        style: TextStyle(
                          fontSize: AppFontSize.body,
                          color: theme.colorScheme.onSurface,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],

            if (_errorMsg != null) ...[
              const SizedBox(height: AppSpacing.sm),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.sm,
                ),
                decoration: BoxDecoration(
                  color: semantic.danger.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                    color: semantic.danger.withValues(alpha: 0.35),
                  ),
                ),
                child: SelectableText(
                  _errorMsg!,
                  style: TextStyle(
                    fontSize: AppFontSize.body,
                    color: semantic.danger,
                  ),
                ),
              ),
            ],

            const SizedBox(height: AppSpacing.md),

            if (targets.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xl),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.phone_android,
                        size: 40,
                        color: theme.disabledColor,
                      ),
                      const SizedBox(height: AppSpacing.sm),
                      Text(
                        tr('networkProxy.noAndroidDevices'),
                        style: TextStyle(
                          fontWeight: FontWeight.w600,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        tr('networkProxy.noAndroidDevicesHint'),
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
            else
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 380),
                child: SingleChildScrollView(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var index = 0; index < targets.length; index++) ...[
                        if (index > 0) const SizedBox(height: AppSpacing.sm),
                        _buildDeviceRow(
                          context,
                          target: targets[index],
                          theme: theme,
                          semantic: semantic,
                        ),
                      ],
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
      actions: [
        if (targets.length > 1) ...[
          TextButton.icon(
            onPressed: (!widget.running || !anyOffOrMismatch || anyBusy)
                ? null
                : () => _enableAll(targets),
            icon: const Icon(Icons.link, size: 16),
            label: Text(tr('networkProxy.deviceProxyEnableAll')),
          ),
          TextButton.icon(
            onPressed: (activeCount == 0 || anyBusy)
                ? null
                : () => _clearAll(targets),
            icon: const Icon(Icons.link_off, size: 16),
            label: Text(tr('networkProxy.deviceProxyClearAll')),
          ),
        ],
        ElevatedButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('networkProxy.close')),
        ),
      ],
    );
      },
    );
  }

  Future<void> _pushCaCertFor(AndroidProxyTarget target) async {
    if (_busySerials.contains(target.stableSerial)) return;
    setState(() {
      _busySerials.add(target.stableSerial);
      _errorMsg = null;
      _caNoticeMsg = null;
    });
    try {
      final res = await _api.pushAdbCaCert(
        target.stableSerial,
        openSettings: true,
      );
      if (!mounted) return;
      setState(() {
        _caStatuses[target.stableSerial] = res.caStatus;
        _caNoticeMsg = formatAdbCaPushFeedback(target.displayName, res);
      });
    } catch (e) {
      if (mounted) {
        setState(() => _errorMsg = '${target.displayName}: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _busySerials.remove(target.stableSerial));
      }
    }
  }

  Future<void> _restartForegroundAppFor(AndroidProxyTarget target) async {
    setState(() {
      _busySerials.add(target.stableSerial);
      _errorMsg = null;
    });
    try {
      final pkg = await _api.restartAdbForegroundApp(
        target.preferredAdbSerial,
      );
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
        setState(() => _errorMsg = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _busySerials.remove(target.stableSerial));
      }
    }
  }

  Widget _buildDeviceRow(
    BuildContext context, {
    required AndroidProxyTarget target,
    required ThemeData theme,
    required AppSemanticColors semantic,
  }) {
    final proxyVal = _proxies[target.stableSerial] ?? '';
    final isOn = isAdbProxyActive(proxyVal);
    final isCurrentMatch = doesProxyMatchServer(
      proxyVal,
      port: widget.port,
      lanIps: widget.lanIps,
    );
    final isOtherProxy = isOn && !isCurrentMatch;
    final isBusy = _busySerials.contains(target.stableSerial);
    final isChecking = _checkingSerials.contains(target.stableSerial);

    final accentColor = isOtherProxy
        ? semantic.warning
        : (isOn ? semantic.success : theme.colorScheme.onSurfaceVariant);

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.md,
        vertical: 10,
      ),
      decoration: BoxDecoration(
        color: isOn
            ? accentColor.withValues(alpha: 0.08)
            : semantic.surfaceSubtle,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: isOn
              ? accentColor.withValues(alpha: 0.45)
              : semantic.borderSubtle,
        ),
      ),
      child: Row(
        children: [
          Icon(
            Icons.phone_android,
            size: 22,
            color: accentColor,
          ),
          const SizedBox(width: AppSpacing.md),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text(
                      target.displayName,
                      style: const TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: AppFontSize.subtitle,
                      ),
                    ),
                    if (target.hasUsb)
                      _buildTransportBadge(
                        context,
                        icon: Icons.usb,
                        label: 'USB',
                        color: semantic.info,
                      ),
                    if (target.hasWifi)
                      _buildTransportBadge(
                        context,
                        icon: Icons.wifi,
                        label: 'Wi-Fi',
                        color: theme.colorScheme.secondary,
                      ),
                    _buildStatusPill(
                      label: isOtherProxy
                          ? tr('networkProxy.deviceProxyOther')
                          : (isOn
                              ? tr('networkProxy.deviceProxyOn')
                              : tr('networkProxy.deviceProxyOff')),
                      color: accentColor,
                      showDot: isOn,
                    ),
                    if (_caStatuses[target.stableSerial] != null &&
                        _caStatuses[target.stableSerial]!.location != 'unknown')
                      _buildStatusPill(
                        label: _caStatuses[target.stableSerial]!.installed
                            ? (_caStatuses[target.stableSerial]!.location ==
                                    'system'
                                ? tr('networkProxy.adbCaInstalledSystem')
                                : tr('networkProxy.adbCaInstalledUser'))
                            : tr('networkProxy.adbCaNotInstalled'),
                        color: _caStatuses[target.stableSerial]!.installed
                            ? semantic.success
                            : semantic.warning,
                      ),
                  ],
                ),
                const SizedBox(height: 3),
                Text(
                  target.preferredAdbSerial,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppFontFamily.mono,
                    fontFamilyFallback: AppFontFamily.monoFallback,
                    fontSize: AppFontSize.md,
                    color: theme.hintColor,
                  ),
                ),
                if (isOn) ...[
                  const SizedBox(height: 2),
                  Text(
                    tr(
                      'networkProxy.adbProxyActive',
                      {'proxy': proxyVal},
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      fontSize: AppFontSize.md,
                      fontWeight: FontWeight.w500,
                      color: accentColor,
                    ),
                  ),
                ] else if (isChecking) ...[
                  const SizedBox(height: 2),
                  Text(
                    tr('networkProxy.deviceProxyChecking'),
                    style: TextStyle(
                      fontSize: AppFontSize.md,
                      color: theme.hintColor,
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          if (isBusy)
            const Padding(
              padding: EdgeInsets.symmetric(horizontal: 12),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          else ...[
            if (isOtherProxy && widget.running)
              TextButton(
                onPressed: () => _enableProxyFor(target),
                child: Text(
                  tr('networkProxy.deviceProxyApplyCurrent'),
                ),
              ),
            IconButton(
              key: ValueKey(
                'device_proxy_push_ca_${target.stableSerial}',
              ),
              tooltip: tr('networkProxy.adbCaPushTooltip'),
              icon: Icon(
                _caStatuses[target.stableSerial]?.installed == true
                    ? Icons.verified_user
                    : Icons.verified_user_outlined,
                size: 18,
                color: _caStatuses[target.stableSerial]?.installed == true
                    ? semantic.success
                    : null,
              ),
              visualDensity: VisualDensity.compact,
              onPressed: () => _pushCaCertFor(target),
            ),
            IconButton(
              key: ValueKey(
                'device_proxy_restart_app_${target.stableSerial}',
              ),
              tooltip: tr('networkProxy.restartForegroundAppTooltip'),
              icon: const Icon(Icons.restart_alt, size: 19),
              visualDensity: VisualDensity.compact,
              onPressed: () => _restartForegroundAppFor(target),
            ),
            Tooltip(
              message: (!isOn && !widget.running)
                  ? tr('networkProxy.deviceProxyStartFirstTooltip')
                  : '',
              child: Switch(
                key: ValueKey(
                  'device_proxy_switch_${target.stableSerial}',
                ),
                value: isOn,
                onChanged: (!isOn && !widget.running)
                    ? null
                    : (next) {
                        if (next) {
                          _enableProxyFor(target);
                        } else {
                          _clearProxyFor(target);
                        }
                      },
              ),
            ),
          ],
        ],
      ),
    );
  }
}
