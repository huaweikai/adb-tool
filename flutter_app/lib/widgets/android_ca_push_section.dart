import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../providers/device_provider.dart';
import '../services/api_client.dart';
import 'device_proxy_dialog.dart';

/// Formats a user-facing instruction string after pushing the active CA cert
/// to an Android device over ADB.
String formatAdbCaPushFeedback(
  String deviceName,
  AdbCaPushResult res,
) {
  final path =
      res.remotePath.isNotEmpty ? res.remotePath : '/sdcard/Download/adb_tool_ca.crt';
  final file = res.fileName.isNotEmpty ? res.fileName : 'adb_tool_ca.crt';
  final key = res.settingsOpened
      ? 'networkProxy.adbCaPushedOpened'
      : 'networkProxy.adbCaPushedOnly';
  return tr(key, {
    'device': deviceName,
    'path': path,
    'file': file,
  });
}

/// Compact card rendered inside the CA certificate dialog allowing one-click
/// ADB push + system security/certificate settings launch for connected Android
/// devices, along with live CA installation status detection.
class AndroidCaPushSection extends StatefulWidget {
  const AndroidCaPushSection({super.key, this.enabled = true});

  final bool enabled;

  @override
  State<AndroidCaPushSection> createState() => _AndroidCaPushSectionState();
}

class _AndroidCaPushSectionState extends State<AndroidCaPushSection> {
  final Map<String, AdbCaStatus> _statuses = {};
  final Set<String> _busySerials = {};
  final Set<String> _queriedSerials = {};
  final Set<String> _checkingSerials = {};
  bool _refreshing = false;
  String? _noticeMsg;
  String? _errorMsg;

  ApiClient get _api => context.read<ApiClient>();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _refreshAll();
    });
  }

  Future<void> _refreshTargets(List<AndroidProxyTarget> targets) async {
    if (targets.isEmpty) return;
    await Future.wait(
      targets.map((target) async {
        if (!_checkingSerials.add(target.stableSerial)) return;
        try {
          final st = await _api.getAdbCaStatus(target.stableSerial);
          if (!mounted) return;
          _statuses[target.stableSerial] = st;
        } catch (_) {
          // Ignore individual status check failures gracefully.
        } finally {
          _checkingSerials.remove(target.stableSerial);
          _queriedSerials.add(target.stableSerial);
        }
      }),
    );
    if (mounted) setState(() {});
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
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _pushToDevice(AndroidProxyTarget target) async {
    if (!widget.enabled || _busySerials.contains(target.stableSerial)) return;
    setState(() {
      _busySerials.add(target.stableSerial);
      _errorMsg = null;
      _noticeMsg = null;
    });
    try {
      final res = await _api.pushAdbCaCert(
        target.stableSerial,
        openSettings: true,
      );
      if (!mounted) return;
      setState(() {
        _statuses[target.stableSerial] = res.caStatus;
        _noticeMsg = formatAdbCaPushFeedback(target.displayName, res);
      });
    } catch (e) {
      if (!mounted) return;
      setState(() => _errorMsg = '${target.displayName}: $e');
    } finally {
      if (mounted) setState(() => _busySerials.remove(target.stableSerial));
    }
  }

  Widget? _buildCaPill(
    AdbCaStatus? status,
    AppSemanticColors semantic,
  ) {
    if (status == null || status.location == 'unknown') return null;
    final Color color;
    final String label;
    if (status.installed) {
      color = semantic.success;
      label = status.location == 'system'
          ? tr('networkProxy.adbCaInstalledSystem')
          : tr('networkProxy.adbCaInstalledUser');
    } else {
      color = semantic.warning;
      label = tr('networkProxy.adbCaNotInstalled');
    }
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.14),
        borderRadius: BorderRadius.circular(AppRadius.xs),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontSize: 10.5,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final deviceProvider = context.watch<DeviceProvider>();
    final targets = collectOnlineAndroidProxyTargets(deviceProvider);
    if (targets.isEmpty) return const SizedBox.shrink();

    final unqueried = targets
        .where((t) => !_queriedSerials.contains(t.stableSerial) &&
            !_checkingSerials.contains(t.stableSerial))
        .toList();
    if (unqueried.isNotEmpty && !_refreshing) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _refreshTargets(unqueried);
      });
    }

    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);

    return Container(
      key: const ValueKey('android_ca_push_section'),
      width: double.infinity,
      margin: const EdgeInsets.only(bottom: 12),
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: semantic.info.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: semantic.info.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            children: [
              Icon(Icons.phone_android, size: 16, color: semantic.info),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  tr('networkProxy.adbCaSectionTitle'),
                  style: const TextStyle(
                    fontWeight: FontWeight.w600,
                    fontSize: 12.5,
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('android_ca_push_refresh_btn'),
                tooltip: tr('networkProxy.refresh'),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                padding: EdgeInsets.zero,
                onPressed: _refreshing || !widget.enabled ? null : _refreshAll,
                icon: _refreshing
                    ? const SizedBox(
                        width: 13,
                        height: 13,
                        child: CircularProgressIndicator(strokeWidth: 1.8),
                      )
                    : const Icon(Icons.refresh, size: 15),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            tr('networkProxy.adbCaSectionDesc'),
            style: TextStyle(
              fontSize: 11.5,
              color: theme.colorScheme.onSurfaceVariant,
              height: 1.35,
            ),
          ),
          const SizedBox(height: 8),
          for (var i = 0; i < targets.length; i++) ...[
            if (i > 0) const SizedBox(height: 6),
            Builder(
              builder: (_) {
                final t = targets[i];
                final busy = _busySerials.contains(t.stableSerial);
                final pill = _buildCaPill(_statuses[t.stableSerial], semantic);
                return Row(
                  children: [
                    Expanded(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            t.displayName,
                            style: const TextStyle(
                              fontWeight: FontWeight.w600,
                              fontSize: 12,
                            ),
                          ),
                          if (pill != null) pill,
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    OutlinedButton.icon(
                      key: ValueKey('ca_guide_push_android_${t.stableSerial}'),
                      onPressed: busy || !widget.enabled
                          ? null
                          : () => _pushToDevice(t),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                      ),
                      icon: busy
                          ? const SizedBox(
                              width: 12,
                              height: 12,
                              child: CircularProgressIndicator(strokeWidth: 1.8),
                            )
                          : const Icon(Icons.verified_user_outlined, size: 14),
                      label: Text(
                        tr('networkProxy.adbCaPushBtn'),
                        style: const TextStyle(fontSize: 11.5),
                      ),
                    ),
                  ],
                );
              },
            ),
          ],
          if (_noticeMsg != null) ...[
            const SizedBox(height: 8),
            Container(
              key: const ValueKey('android_ca_push_notice'),
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              decoration: BoxDecoration(
                color: semantic.success.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(AppRadius.sm),
                border: Border.all(
                  color: semantic.success.withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                _noticeMsg!,
                style: TextStyle(
                  fontSize: 11.5,
                  color: theme.colorScheme.onSurface,
                  height: 1.35,
                ),
              ),
            ),
          ],
          if (_errorMsg != null) ...[
            const SizedBox(height: 8),
            Text(
              _errorMsg!,
              style: TextStyle(fontSize: 11.5, color: semantic.danger),
            ),
          ],
        ],
      ),
    );
  }
}
