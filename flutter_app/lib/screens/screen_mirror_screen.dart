import 'dart:async';
import 'dart:io';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../design/design_tokens.dart';
import '../i18n.dart';
import '../providers/device_provider.dart';
import '../providers/locale_provider.dart';
import '../providers/mirror_state_provider.dart';
import '../providers/scrcpy_record_state_provider.dart';
import '../providers/scrcpy_settings_provider.dart';
import '../services/api_client.dart';
import '../widgets/empty_state.dart';
import '../widgets/offline_guard.dart';
import '../widgets/page_header_bar.dart';
import '../widgets/scrcpy_settings_panel.dart';
import '../widgets/scrcpy_shortcut_reference.dart';

/// Screen-mirror (scrcpy) control panel.
///
/// The actual video stream runs in scrcpy's own SDL window outside this
/// Flutter app — we don't embed it. This screen is just a launcher
/// plus a row of shortcut buttons that fire `adb shell input keyevent`
/// so the user can do common things (home / back / recents / power /
/// vol) without having to reach for the device while scrcpy is focused.
///
/// Layout (split horizontal, collapses to single column on narrow
/// windows — scrcpy's own window is detached so the right side has
/// plenty of space on a typical desktop):
///
///   ┌──────────────────┬──────────────────┐
///   │  Settings panel  │  Status + Start  │
///   │  (per-device     │  + Shortcut grid │
///   │   persisted)     │                  │
///   └──────────────────┴──────────────────┘
class ScreenMirrorScreen extends StatefulWidget {
  const ScreenMirrorScreen({super.key});

  @override
  State<ScreenMirrorScreen> createState() => _ScreenMirrorScreenState();
}

class _ScreenMirrorScreenState extends State<ScreenMirrorScreen> {
  /// Stable device identity (ro.serialno). Each _CachedScreen provides
  /// its own DeviceSerialScope so this returns the device THIS screen
  /// instance belongs to.
  String? get _selectedSerial => context.read<DeviceSerialScope>().serial;

  /// 2s poll timer — catches "user closed the scrcpy SDL window".
  Timer? _pollTimer;
  bool _deactivated = false;

  bool _isScreenActive() {
    if (!mounted || _deactivated) return false;
    try {
      return context.read<DeviceScreenActiveScope>().active;
    } on ProviderNotFoundException {
      return true;
    }
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || _deactivated) return;
      final mirror = context.read<MirrorStateProvider>();
      final devices = context.read<DeviceProvider>();
      final stable = _selectedSerial;
      if (stable != null && devices.isDeviceConnected(stable)) {
        mirror.refresh(stable);
      }
      _startPoll();
      context.read<ScrcpySettingsProvider>().setActiveSerial(stable);
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final s = _selectedSerial;
    if (s != _lastSeenSerial) {
      _lastSeenSerial = s;
      final settings = context.read<ScrcpySettingsProvider>();
      settings.setActiveSerial(s);
      if (s != null && context.read<DeviceProvider>().isDeviceConnected(s)) {
        context.read<MirrorStateProvider>().refresh(s);
      }
    }
  }

  String? _lastSeenSerial;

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
    _startPoll();
  }

  @override
  void dispose() {
    _deactivated = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    super.dispose();
  }

  void _startPoll() {
    _pollTimer?.cancel();
    if (_deactivated) return;
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) {
      if (!_isScreenActive()) return;
      final stable = _selectedSerial;
      if (stable == null) return;
      if (!context.read<DeviceProvider>().isDeviceConnected(stable)) return;
      context.read<MirrorStateProvider>().refresh(stable);
      context.read<ScrcpyRecordStateProvider>().refresh(serial: stable);
    });
  }

  Future<void> _onStart() async {
    final s = _selectedSerial;
    if (s == null) return;
    final mirror = context.read<MirrorStateProvider>();
    final recordProvider = context.read<ScrcpyRecordStateProvider>();
    if (mirror.isBusy(s)) return;
    // Refresh from backend so recording-block check sees current state.
    await mirror.refresh(s);
    await recordProvider.refresh(serial: s);
    final recording = recordProvider.statusFor(s);
    if (recording.running && recording.serial == s) {
      if (!mounted) return;
      final ok = await showDialog<bool>(
        context: context,
        builder: (ctx) => AlertDialog(
          title: Text(tr('scrcpy.recordingBusyTitle')),
          content: Text(tr('scrcpy.recordingBusyBody')),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('recording.scrcpyBusyCancel')),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('scrcpy.recordingBusyContinue')),
            ),
          ],
        ),
      );
      if (ok != true) return;
      try {
        await recordProvider.stop(s);
      } catch (e) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(tr('recording.stopFailed', {'error': e.toString()})),
              duration: const Duration(seconds: 4),
            ),
          );
        }
        return;
      }
    }
    if (!mounted) return;
    final opts = context.read<ScrcpySettingsProvider>().current;
    if (opts == null) {
      return;
    }
    final recordPath = opts.record;
    if (opts.recordEnabled && (recordPath ?? '').isNotEmpty) {
      final exists = await Directory(recordPath!).exists();
      if (!exists) {
        if (mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
              content: Text(tr('scrcpyRecordFolderNotFound')),
              duration: const Duration(seconds: 5),
            ),
          );
        }
        return;
      }
    }
    try {
      await mirror.start(s, opts);
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr('scrcpyWindowHint')),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr('scrcpyStartFailed', {'error': e.toString()})),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    }
  }

  Future<void> _onStop() async {
    final s = _selectedSerial;
    if (s == null) return;
    final mirror = context.read<MirrorStateProvider>();
    if (mirror.isBusy(s)) return;
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('scrcpyConfirmStop')),
        content: Text(tr('scrcpyConfirmStopBody')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('scrcpyStop')),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;

    try {
      await mirror.stop(s);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(tr('scrcpyStopFailed', {'error': e.toString()})),
            duration: const Duration(seconds: 3),
          ),
        );
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    context.watch<DeviceSerialScope>();
    context.watch<LocaleProvider>();
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final stable = _selectedSerial;
    if (stable == null) {
      return EmptyState(
        icon: Icons.cast_connected_outlined,
        title: tr('scrcpyNoDevice'),
      );
    }

    // Per-device status — each screen instance queries only the status
    // for its own device serial.
    final status = context.select<MirrorStateProvider, ScrcpyStatus>(
        (p) => p.statusFor(stable));
    final busy = context.select<MirrorStateProvider, bool>(
        (p) => p.isBusy(stable));
    final recording = context.select<ScrcpyRecordStateProvider, ScrcpyRecordStatus>(
        (p) => p.statusFor(stable));
    final isRunning = status.running;
    final elapsed = context.select<MirrorStateProvider, int>(
        (p) => p.elapsedFor(stable));
    final recordingBlocksMirror =
        recording.running && recording.serial == stable;

    return OfflineGuard(
      serial: stable,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          PageHeaderBar(
            title: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(Icons.cast_connected,
                    size: 18, color: theme.colorScheme.primary),
                const SizedBox(width: AppSpacing.sm),
                Text(
                  tr('scrcpyTitle', {'serial': stable}),
                  style: theme.textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
                const SizedBox(width: AppSpacing.sm),
                StatusPill(
                  label: isRunning
                      ? tr('scrcpyElapsed', {'seconds': elapsed.toString()})
                      : tr('scrcpyStopped'),
                  color: isRunning
                      ? semantic.success
                      : theme.colorScheme.onSurfaceVariant,
                  showDot: isRunning,
                ),
              ],
            ),
            children: [
              if (recording.running)
                StatusPill(
                  label: recordingBlocksMirror
                      ? tr('scrcpy.recordingActiveOnCard',
                          {'seconds': recording.elapsedSeconds.toString()})
                      : tr('scrcpy.recordingActiveOther'),
                  color:
                      recordingBlocksMirror ? semantic.danger : semantic.warning,
                  icon: recordingBlocksMirror
                      ? Icons.fiber_manual_record
                      : Icons.info_outline,
                ),
            ],
          ),
          Expanded(
            child: LayoutBuilder(
              builder: (context, constraints) {
                const breakpoint = 720.0;
                final rightPane = _RightPane(
                  serial: stable,
                  isRunning: isRunning,
                  elapsed: elapsed,
                  busy: busy,
                  recording: recording,
                  recordingBlocksMirror: recordingBlocksMirror,
                  onStart: _onStart,
                  onStop: _onStop,
                );
                if (constraints.maxWidth >= breakpoint) {
                  return Row(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      const Expanded(
                        flex: 4,
                        child: Padding(
                          padding: EdgeInsets.fromLTRB(12, 12, 6, 12),
                          child: Card(
                            margin: EdgeInsets.zero,
                            child: ScrcpySettingsPanel(),
                          ),
                        ),
                      ),
                      Expanded(
                        flex: 3,
                        child: Padding(
                          padding: const EdgeInsets.fromLTRB(6, 12, 12, 12),
                          child: rightPane,
                        ),
                      ),
                    ],
                  );
                }
                return ListView(
                  padding: const EdgeInsets.all(12),
                  children: [
                    const Card(
                      margin: EdgeInsets.only(bottom: 12),
                      child: SizedBox(
                        height: 360,
                        child: ScrcpySettingsPanel(),
                      ),
                    ),
                    rightPane,
                  ],
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}

class _RightPane extends StatelessWidget {
  final String serial;
  final bool isRunning;
  final int elapsed;
  final bool busy;
  final ScrcpyRecordStatus recording;
  final bool recordingBlocksMirror;
  final VoidCallback onStart;
  final VoidCallback onStop;
  const _RightPane({
    required this.serial,
    required this.isRunning,
    required this.elapsed,
    required this.busy,
    required this.recording,
    required this.recordingBlocksMirror,
    required this.onStart,
    required this.onStop,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: LayoutBuilder(builder: (context, constraints) {
          final statusCard = _buildStatusCard(theme, semantic, serial,
              isRunning, elapsed, recording, recordingBlocksMirror);
          final startButton = Row(
            children: [
              Expanded(
                child: Tooltip(
                  message: recordingBlocksMirror
                      ? tr('scrcpy.recordingCantStartMirror')
                      : '',
                  child: FilledButton.icon(
                    onPressed: busy || recordingBlocksMirror
                        ? null
                        : (isRunning ? onStop : onStart),
                    icon: Icon(isRunning ? Icons.stop : Icons.play_arrow),
                    label: Text(
                      isRunning ? tr('scrcpyStop') : tr('scrcpyStart'),
                    ),
                    style: FilledButton.styleFrom(
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      backgroundColor:
                          isRunning ? semantic.danger : null,
                    ),
                  ),
                ),
              ),
              if (isRunning) ...[
                const SizedBox(width: 8),
                IconButton.filledTonal(
                  onPressed: busy || recordingBlocksMirror ? null : onStart,
                  tooltip: tr('scrcpyRestart'),
                  icon: const Icon(Icons.refresh),
                ),
              ],
            ],
          );
          final windowHint = Container(
            padding: const EdgeInsets.all(10),
            decoration: BoxDecoration(
              color: semantic.surfaceElevated,
              borderRadius: BorderRadius.circular(AppRadius.md),
              border: Border.all(color: semantic.borderSubtle),
            ),
            child: Row(
              children: [
                Icon(Icons.info_outline,
                    size: 16, color: theme.colorScheme.onSurfaceVariant),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    tr('scrcpyWindowHint'),
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                  ),
                ),
              ],
            ),
          );
          if (constraints.hasBoundedHeight) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                statusCard,
                const SizedBox(height: 16),
                startButton,
                const SizedBox(height: 12),
                windowHint,
                const SizedBox(height: 12),
                const Expanded(child: ScrcpyShortcutReference()),
              ],
            );
          }
          return Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              statusCard,
              const SizedBox(height: 16),
              startButton,
              const SizedBox(height: 12),
              windowHint,
              const SizedBox(height: 12),
              const ScrcpyShortcutReference(),
            ],
          );
        }),
      ),
    );
  }

  Widget _buildStatusCard(
    ThemeData theme,
    AppSemanticColors semantic,
    String serial,
    bool isRunning,
    int elapsed,
    ScrcpyRecordStatus recording,
    bool recordingBlocksMirror,
  ) {
    final color =
        isRunning ? semantic.success : theme.colorScheme.onSurfaceVariant;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: semantic.surfaceElevated,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(
          color: isRunning
              ? semantic.success.withValues(alpha: 0.4)
              : semantic.borderSubtle,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Container(
                width: 10,
                height: 10,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  color: isRunning
                      ? semantic.success
                      : theme.colorScheme.outline,
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      serial,
                      style: theme.textTheme.titleSmall?.copyWith(
                        fontFamily: AppFontFamily.mono,
                        fontWeight: FontWeight.w600,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 2),
                    Text(
                      isRunning
                          ? tr('scrcpyElapsed', {'seconds': elapsed.toString()})
                          : tr('scrcpyStopped'),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: color,
                        fontFamily: isRunning ? AppFontFamily.mono : null,
                        fontWeight: isRunning ? FontWeight.w600 : null,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (recording.running) ...[
            const SizedBox(height: 10),
            _buildRecordingBanner(theme, semantic, recording,
                isThisDevice: recordingBlocksMirror),
          ],
        ],
      ),
    );
  }

  Widget _buildRecordingBanner(
    ThemeData theme,
    AppSemanticColors semantic,
    ScrcpyRecordStatus recording, {
    required bool isThisDevice,
  }) {
    final accent = isThisDevice ? semantic.danger : semantic.warning;
    final elapsed = recording.elapsedSeconds;
    final titleText = isThisDevice
        ? tr('scrcpy.recordingActiveOnCard', {'seconds': elapsed.toString()})
        : tr('scrcpy.recordingActiveOther');
    return Container(
      padding: const EdgeInsets.all(8),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.12),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: accent.withValues(alpha: 0.38)),
      ),
      child: Row(
        children: [
          Icon(
            isThisDevice ? Icons.fiber_manual_record : Icons.info_outline,
            size: 14,
            color: accent,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: Text(
              titleText,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: accent, fontWeight: FontWeight.w600),
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}
