import 'dart:async';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../providers/device_provider.dart';
import '../services/api_client.dart';
import '../widgets/page_header_bar.dart';

class IosPcapScreen extends StatefulWidget {
  const IosPcapScreen({super.key});

  @override
  State<IosPcapScreen> createState() => _IosPcapScreenState();
}

class _IosPcapScreenState extends State<IosPcapScreen> {
  String? _serial;
  IosPcapStatus? _status;
  bool _busy = false;
  bool _wasActive = true;
  bool _deactivated = false;
  Timer? _pollTimer;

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

  final TextEditingController _processController = TextEditingController();
  String _selectedInterface = 'all';

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final serial = context.watch<DeviceSerialScope>().serial;
    final devices = context.watch<DeviceProvider>();
    final active = _isScreenActive(listen: true);
    final target = devices.isDeviceConnected(serial) ? serial : null;
    if (target != _serial) {
      _serial = target;
      _status = null;
      _stopTimer();
      if (target != null && active) {
        _fetchStatus(target);
      }
    } else if (active && !_wasActive && target != null) {
      _fetchStatus(target, background: true);
    }
    _wasActive = active;
  }

  @override
  void deactivate() {
    _deactivated = true;
    _stopTimer();
    super.deactivate();
  }

  @override
  void activate() {
    super.activate();
    _deactivated = false;
    if (_status?.isCapturing == true) {
      _startTimer();
    }
  }

  @override
  void dispose() {
    _deactivated = true;
    _stopTimer();
    _processController.dispose();
    super.dispose();
  }

  void _startTimer() {
    _pollTimer?.cancel();
    if (_deactivated) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (!mounted || _deactivated || !_isScreenActive()) return;
      final serial = _serial;
      if (serial != null) {
        _fetchStatus(serial, background: true);
      }
    });
  }

  void _stopTimer() {
    _pollTimer?.cancel();
    _pollTimer = null;
  }

  Future<void> _fetchStatus(String serial, {bool background = false}) async {
    try {
      final status = await context.read<ApiClient>().getIosPcapStatus(serial);
      if (!mounted) return;
      setState(() {
        _status = status;
        if (status.isCapturing) {
          if (_pollTimer == null) _startTimer();
        } else {
          _stopTimer();
        }
      });
    } catch (_) {
      if (!background && mounted) {
        setState(() => _status = null);
      }
    }
  }

  Future<void> _startCapture() async {
    final serial = _serial;
    if (serial == null || _busy) return;
    setState(() => _busy = true);
    try {
      final iface = _selectedInterface == 'all' ? null : _selectedInterface;
      final process = _processController.text.trim().isEmpty
          ? null
          : _processController.text.trim();
      final status = await context.read<ApiClient>().startIosPcap(
            serial,
            process: process,
            interface: iface,
          );
      if (!mounted) return;
      setState(() {
        _status = status;
        _startTimer();
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${tr('iosPcapActionFailed')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _stopCapture() async {
    final serial = _serial;
    if (serial == null || _busy) return;
    setState(() => _busy = true);
    try {
      final status = await context.read<ApiClient>().stopIosPcap(serial);
      if (!mounted) return;
      setState(() {
        _status = status;
        _stopTimer();
      });
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${tr('iosPcapActionFailed')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _openWireshark() async {
    final serial = _serial;
    if (serial == null || _busy) return;
    setState(() => _busy = true);
    try {
      await context.read<ApiClient>().openIosPcapInWireshark(
            serial,
            path: _status?.filePath,
          );
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(tr('iosPcapWiresharkSuccess'))),
        );
      }
    } catch (e) {
      if (mounted) {
        final errStr = e.toString();
        final msg = errStr.contains('Wireshark was not found')
            ? tr('iosPcapWiresharkNotFound')
            : '${tr('iosPcapActionFailed')}: $e';
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(msg)),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _exportPcap() async {
    final serial = _serial;
    if (serial == null || _busy) return;
    final defaultName = _status?.filePath.isNotEmpty == true
        ? _status!.filePath.split(RegExp(r'[/\\]')).last
        : 'capture.pcapng';

    final api = context.read<ApiClient>();
    final location = await getSaveLocation(suggestedName: defaultName);
    if (location == null || !mounted) return;

    setState(() => _busy = true);
    try {
      final bytes = await api.downloadIosPcap(
            serial,
            path: _status?.filePath,
          );
      await File(location.path).writeAsBytes(bytes);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${tr('iosPcapExportSuccess')}: ${location.path}')),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('${tr('iosPcapActionFailed')}: $e')),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _formatDuration(double seconds) {
    final totalSec = seconds.round();
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    final h = totalSec ~/ 3600;
    if (h > 0) {
      return '$h:$m:$s';
    }
    return '$m:$s';
  }

  String _formatBytes(int bytes) {
    if (bytes <= 0) return '0 B';
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '${(bytes / (1024 * 1024)).toStringAsFixed(2)} MB';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final serial = _serial;

    if (serial == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.phone_iphone,
                size: 64, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 16),
            Text(tr('iosPcapOffline'), style: theme.textTheme.titleMedium),
          ],
        ),
      );
    }

    final isCapturing = _status?.isCapturing ?? false;
    final hasFile = (_status?.filePath.isNotEmpty ?? false) &&
        (_status?.packets ?? 0) >= 0;

    final deviceProvider = context.watch<DeviceProvider>();
    final currentDevice = deviceProvider.devices
        .where((d) => d.matchesIdentity(serial))
        .firstOrNull;
    final isWifi = currentDevice?.transport == 'wifi';

    final semantic = AppSemanticColors.of(context);
    final statusColor = isCapturing
        ? semantic.success
        : (_status?.status == 'stopped'
            ? semantic.warning
            : theme.colorScheme.onSurfaceVariant);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PageHeaderBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.network_check_outlined,
                  size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: AppSpacing.sm),
              Text(
                tr('iosPcapTitle'),
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
              const SizedBox(width: AppSpacing.sm),
              StatusPill(
                label: isCapturing
                    ? tr('iosPcapStatusCapturing')
                    : (_status?.status == 'stopped'
                        ? tr('iosPcapStatusStopped')
                        : tr('iosPcapStatusIdle')),
                color: statusColor,
                showDot: true,
              ),
            ],
          ),
          children: [
            IconButton(
              icon: const Icon(Icons.refresh, size: 18),
              tooltip: tr('refresh'),
              onPressed: _busy ? null : () => _fetchStatus(serial),
            ),
          ],
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(20),
            children: [
          if (isWifi) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: semantic.warning.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: semantic.warning.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.warning_amber_rounded,
                      color: semantic.warning, size: 22),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr('iosPcapWifiWarningTitle'),
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: semantic.warning,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          tr('iosPcapWifiWarningBody'),
                          style: TextStyle(
                            fontSize: 13,
                            color: theme.colorScheme.onSurface,
                            height: 1.4,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          if (_status?.error?.isNotEmpty == true) ...[
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: semantic.danger.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: semantic.danger.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Icon(Icons.error_outline, color: semantic.danger, size: 22),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          tr('iosPcapErrorBanner'),
                          style: TextStyle(
                            fontWeight: FontWeight.bold,
                            color: semantic.danger,
                          ),
                        ),
                        const SizedBox(height: 4),
                        SelectableText(
                          _status!.error!,
                          style: TextStyle(
                            fontSize: 12,
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            color: theme.colorScheme.onSurface,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
          ],
          // 1. Capture Dashboard Card
          Card(
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              side: BorderSide(
                color: isCapturing
                    ? semantic.success.withValues(alpha: 0.55)
                    : semantic.borderSubtle,
                width: isCapturing ? 1.5 : 1,
              ),
            ),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      StatusPill(
                        label: isCapturing
                            ? tr('iosPcapStatusCapturing')
                            : (_status?.status == 'stopped'
                                ? tr('iosPcapStatusStopped')
                                : tr('iosPcapStatusIdle')),
                        color: statusColor,
                        showDot: true,
                      ),
                      const Spacer(),
                      if (_status?.startTime.isNotEmpty ?? false)
                        Text(
                          _status!.startTime.split('.').first.replaceFirst('T', ' '),
                          style: theme.textTheme.bodySmall?.copyWith(
                            fontFamily: AppFontFamily.mono,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 20),
                  // Live Stats Row
                  Row(
                    children: [
                      Expanded(
                        child: _StatBox(
                          icon: Icons.timer_outlined,
                          title: tr('iosPcapDuration'),
                          value: _formatDuration(_status?.duration ?? 0),
                          color: semantic.info,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _StatBox(
                          icon: Icons.alt_route,
                          title: tr('iosPcapPackets'),
                          value: '${_status?.packets ?? 0}',
                          color: theme.colorScheme.tertiary,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: _StatBox(
                          icon: Icons.storage_outlined,
                          title: tr('iosPcapDataSize'),
                          value: _formatBytes(_status?.bytes ?? 0),
                          color: semantic.success,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 24),
                  // Action Button Toolbar
                  Wrap(
                    spacing: 12,
                    runSpacing: 10,
                    children: [
                      if (!isCapturing)
                        Tooltip(
                          message: isWifi ? tr('iosPcapWifiWarningTitle') : '',
                          child: ElevatedButton.icon(
                            icon: const Icon(Icons.fiber_manual_record, color: Colors.white, size: 18),
                            label: Text(tr('iosPcapStart')),
                            style: ElevatedButton.styleFrom(
                              backgroundColor: semantic.success,
                              foregroundColor: Colors.white,
                              padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                            ),
                            onPressed: (_busy || isWifi) ? null : _startCapture,
                          ),
                        )
                      else
                        ElevatedButton.icon(
                          icon: const Icon(Icons.stop, color: Colors.white, size: 18),
                          label: Text(tr('iosPcapStop')),
                          style: ElevatedButton.styleFrom(
                            backgroundColor: semantic.danger,
                            foregroundColor: Colors.white,
                            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
                          ),
                          onPressed: _busy ? null : _stopCapture,
                        ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.insights, size: 18),
                        label: Text(tr('iosPcapOpenWireshark')),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                        ),
                        onPressed: (_busy || !hasFile) ? null : _openWireshark,
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.download, size: 18),
                        label: Text(tr('iosPcapExportFile')),
                        style: OutlinedButton.styleFrom(
                          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
                        ),
                        onPressed: (_busy || !hasFile) ? null : _exportPcap,
                      ),
                    ],
                  ),
                  if (_status?.filePath.isNotEmpty ?? false) ...[
                    const SizedBox(height: 16),
                    Text(
                      '${tr('file')}: ${_status!.filePath}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: AppFontFamily.mono,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),

          const SizedBox(height: 20),

          // 2. Filters Card
          Card(
            elevation: 1,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
            child: Padding(
              padding: const EdgeInsets.all(20),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    tr('iosPcapFilterTitle'),
                    style: theme.textTheme.titleMedium?.copyWith(fontWeight: FontWeight.bold),
                  ),
                  const SizedBox(height: 16),
                  TextField(
                    controller: _processController,
                    enabled: !isCapturing && !_busy,
                    decoration: InputDecoration(
                      labelText: tr('iosPcapFilterProcess'),
                      hintText: tr('iosPcapFilterProcessHint'),
                      prefixIcon: const Icon(Icons.tune),
                      suffixIcon: _processController.text.isNotEmpty && !isCapturing
                          ? IconButton(
                              icon: const Icon(Icons.clear),
                              onPressed: () => setState(() => _processController.clear()),
                            )
                          : null,
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 16),
                  Text(tr('iosPcapFilterInterface'), style: theme.textTheme.bodyMedium),
                  const SizedBox(height: 8),
                  SegmentedButton<String>(
                    segments: [
                      ButtonSegment(
                        value: 'all',
                        label: Text(tr('iosPcapFilterInterfaceAll')),
                        icon: const Icon(Icons.all_inclusive, size: 16),
                      ),
                      ButtonSegment(
                        value: 'en0',
                        label: Text(tr('iosPcapFilterInterfaceWifi')),
                        icon: const Icon(Icons.wifi, size: 16),
                      ),
                      ButtonSegment(
                        value: 'pdp_ip0',
                        label: Text(tr('iosPcapFilterInterfaceCellular')),
                        icon: const Icon(Icons.signal_cellular_alt, size: 16),
                      ),
                    ],
                    selected: {_selectedInterface},
                    onSelectionChanged: isCapturing
                        ? null
                        : (selected) {
                            setState(() => _selectedInterface = selected.first);
                          },
                  ),
                ],
              ),
            ),
          ),

          const SizedBox(height: 20),

          // 3. Informational Highlights
          Card(
            elevation: 0,
            color: semantic.surfaceSubtle,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.lg),
              side: BorderSide(color: semantic.borderSubtle),
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  _HighlightItem(
                    icon: Icons.verified_user_outlined,
                    color: semantic.success,
                    text: tr('iosPcapTipNoProxy'),
                  ),
                  const Divider(height: 20),
                  _HighlightItem(
                    icon: Icons.tag,
                    color: semantic.info,
                    text: tr('iosPcapTipProcess'),
                  ),
                  const Divider(height: 20),
                  _HighlightItem(
                    icon: Icons.lan_outlined,
                    color: theme.colorScheme.tertiary,
                    text: tr('iosPcapTipAllProtocols'),
                  ),
                  const Divider(height: 20),
                  _HighlightItem(
                    icon: Icons.usb,
                    color: semantic.warning,
                    text: tr('iosPcapTipDevMode'),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
        ),
      ],
    );
  }
}

class _StatBox extends StatelessWidget {
  final IconData icon;
  final String title;
  final String value;
  final Color color;

  const _StatBox({
    required this.icon,
    required this.title,
    required this.value,
    required this.color,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: color.withValues(alpha: 0.25)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(icon, size: 16, color: color),
              const SizedBox(width: 6),
              Text(
                title,
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            value,
            style: theme.textTheme.headlineSmall?.copyWith(
              fontWeight: FontWeight.bold,
              color: color,
            ),
          ),
        ],
      ),
    );
  }
}

class _HighlightItem extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String text;

  const _HighlightItem({
    required this.icon,
    required this.color,
    required this.text,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Icon(icon, size: 20, color: color),
        const SizedBox(width: 12),
        Expanded(
          child: Text(
            text,
            style: theme.textTheme.bodyMedium?.copyWith(height: 1.4),
          ),
        ),
      ],
    );
  }
}
