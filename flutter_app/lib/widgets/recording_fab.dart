// Global floating action button that appears whenever any device has an
// in-flight screen recording.
//
// Layout: always a child of the home-screen root (passed as a positioned
// widget in a Stack). When tapped:
//   - 1 active recording → calls onNavigate immediately
//   - N > 1 active recordings → shows a PopupMenu so the user can pick
//
// Architecture note: the FAB is "global" in the sense that it lives above
// every tab and survives tab switches. It does NOT span the entire app
// (i.e. not above dialogs / sheets / system overlays) — those are handled
// by the OS natively.
import 'dart:async';
import 'package:adb_tool/screens/home_screen.dart';
import 'package:flutter/material.dart';
import '../db/database.dart';
import '../design/design_tokens.dart';
import '../i18n.dart';
import '../providers/test_session_provider.dart';
import '../services/screen_record_owner.dart';

/// One device that currently has an active recording in flight.
class _ActiveRecording {
  final String serial;
  final String deviceName; // displayName from SavedDevice
  final String? sessionName; // null means file_browser recording
  final int startedAtMs; // epoch ms for elapsed time
  final ScreenRecordOwner owner;

  const _ActiveRecording({
    required this.serial,
    required this.deviceName,
    this.sessionName,
    required this.startedAtMs,
    required this.owner,
  });

  String get elapsedLabel {
    final secs =
        (DateTime.now().millisecondsSinceEpoch - startedAtMs) ~/ 1000;
    final m = secs ~/ 60;
    final s = secs % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }
}

/// Signature called when the user picks a recording to jump to.
typedef OnNavigateToRecord = void Function(String serial, NavItem item);

class RecordingOverlay extends StatefulWidget {
  final AppDatabase db;
  final TestSessionProvider sessionProvider;
  final OnNavigateToRecord onNavigateToRecord;

  const RecordingOverlay({
    super.key,
    required this.db,
    required this.sessionProvider,
    required this.onNavigateToRecord,
  });

  @override
  State<RecordingOverlay> createState() => _RecordingOverlayState();
}

class _RecordingOverlayState extends State<RecordingOverlay> {
  // Cache Drift streams in state so rebuilds never cancel/recreate live SQLite
  // query subscriptions. Elapsed time ticks live inside [_ElapsedTimerText],
  // which only mounts when an active recording FAB is actually visible.
  late Stream<List<SavedDevice>> _devicesStream;
  late Stream<List<TestSessionRow>> _sessionsStream;

  @override
  void initState() {
    super.initState();
    _devicesStream = widget.db.savedDevicesDao.watchAllSavedDevices();
    _sessionsStream = widget.sessionProvider.watchAllActiveSessions();
  }

  @override
  void didUpdateWidget(RecordingOverlay oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.db != widget.db) {
      _devicesStream = widget.db.savedDevicesDao.watchAllSavedDevices();
    }
    if (oldWidget.sessionProvider != widget.sessionProvider) {
      _sessionsStream = widget.sessionProvider.watchAllActiveSessions();
    }
  }

  @override
  Widget build(BuildContext context) {
    return Stack(
      children: [
        // Stream 1: all saved devices (to find recording owners)
        StreamBuilder<List<SavedDevice>>(
          stream: _devicesStream,
          builder: (context, devicesSnap) {
            if (!devicesSnap.hasData) return const SizedBox.shrink();

            // Stream 2: all active (running) sessions
            return StreamBuilder<List<TestSessionRow>>(
              stream: _sessionsStream,
              builder: (context, sessionsSnap) {
                final sessions = sessionsSnap.data ?? [];
                // Map serial → session name for quick lookup
                final sessionNameBySerial = {
                  for (final s in sessions) s.deviceSerial: s.name,
                };

                final recordings = <_ActiveRecording>[];
                for (final d in devicesSnap.data!) {
                  // Only show FAB for in-flight recording (not saving).
                  // Once saving starts, the recording is done from the user's
                  // perspective — the FAB should disappear immediately.
                  if (d.recordingOwner != null &&
                      d.recordingStartedAt != null &&
                      !d.recordingIsSaving) {
                    recordings.add(_ActiveRecording(
                      serial: d.serial,
                      deviceName: d.displayName,
                      sessionName: sessionNameBySerial[d.serial],
                      startedAtMs: d.recordingStartedAt!,
                      owner: ScreenRecordOwnerX.fromDb(d.recordingOwner!) ??
                             ScreenRecordOwner.fileBrowser,
                    ));
                  }
                }

                if (recordings.isEmpty) return const SizedBox.shrink();

                return Positioned(
                  bottom: 24,
                  right: 24,
                  child: recordings.length == 1
                      ? _buildSingleFab(recordings.single)
                      : _buildMultiFab(recordings),
                );
              },
            );
          },
        ),
      ],
    );
  }

  /// Single recording: a simple FAB that navigates directly on tap.
  Widget _buildSingleFab(_ActiveRecording r) {
    final recordDesc = switch (r.owner) {
      ScreenRecordOwner.testSession => r.sessionName,
      _ => tr('files'),
    };
    return FloatingActionButton.extended(
      heroTag: 'recording_fab_single',
      backgroundColor: Colors.red,
      onPressed: () => {
         if (r.owner == ScreenRecordOwner.testSession) {
           widget.onNavigateToRecord(r.serial, NavItem.session)
         } else {
           widget.onNavigateToRecord(r.serial, NavItem.files)
         }
      },
      icon: const Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.fiber_manual_record, color: Colors.white, size: 14),
          SizedBox(width: 4),
        ],
      ),
      label: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          _ElapsedTimerText(
            startedAtMs: r.startedAtMs,
            style: TextStyle(
              color: Colors.white,
              fontFamily: AppFontFamily.mono,
              fontFamilyFallback: AppFontFamily.monoFallback,
              fontSize: 13,
            ),
          ),
          const SizedBox(width: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 100),
            child: Text(
              recordDesc ?? tr('testSession'),
              style: const TextStyle(color: Colors.white70, fontSize: 11),
              overflow: TextOverflow.ellipsis,
            ),
          )
        ],
      ),
    );
  }

  /// Multiple recordings: a FAB with badge that opens a popup with the list.
  Widget _buildMultiFab(List<_ActiveRecording> recordings) {
    return PopupMenuButton<_ActiveRecording>(
      tooltip: tr('recordingActiveDevices', {'count': recordings.length.toString()}),
      onSelected: (r) => {
        if (r.owner == ScreenRecordOwner.testSession) {
          widget.onNavigateToRecord(r.serial, NavItem.session)
        } else {
          widget.onNavigateToRecord(r.serial, NavItem.files)
        }
      },
      itemBuilder: (context) => recordings.map((r) {
        final recordDesc = switch (r.owner) {
          ScreenRecordOwner.testSession => r.sessionName,
          _ => tr('files'),
        };
        return PopupMenuItem<_ActiveRecording>(
          value: r,
          child: Row(
            children: [
              const Icon(Icons.fiber_manual_record, color: Colors.red, size: 12),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      r.deviceName,
                      style: const TextStyle(fontWeight: FontWeight.w600),
                      overflow: TextOverflow.ellipsis,
                    ),
                    Text(
                      recordDesc ?? tr('testSession'),
                      style: TextStyle(
                        fontSize: 11,
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Text(
                r.elapsedLabel,
                style: TextStyle(
                  fontFamily: AppFontFamily.mono,
                  fontSize: 12,
                  color: Colors.red,
                ),
              ),
            ],
          ),
        );
      }).toList(),
      child: FloatingActionButton(
        heroTag: 'recording_fab_multi',
        backgroundColor: Colors.red,
        onPressed: null, // PopupMenuButton handles the tap
        child: Badge(
          label: Text('${recordings.length}'),
          child: const Icon(Icons.fiber_manual_record, color: Colors.white),
        ),
      ),
    );
  }
}

/// Self-contained 1-second elapsed timer that only exists while an active
/// recording FAB is mounted — zero timers or rebuilds when idle.
class _ElapsedTimerText extends StatefulWidget {
  final int startedAtMs;
  final TextStyle style;

  const _ElapsedTimerText({
    required this.startedAtMs,
    required this.style,
  });

  @override
  State<_ElapsedTimerText> createState() => _ElapsedTimerTextState();
}

class _ElapsedTimerTextState extends State<_ElapsedTimerText> {
  Timer? _timer;

  @override
  void initState() {
    super.initState();
    _timer = Timer.periodic(const Duration(seconds: 1), (_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  String _formatElapsed() {
    final secs =
        ((DateTime.now().millisecondsSinceEpoch - widget.startedAtMs) ~/ 1000)
            .clamp(0, 359999);
    final m = secs ~/ 60;
    final s = secs % 60;
    return '${m.toString().padLeft(2, '0')}:${s.toString().padLeft(2, '0')}';
  }

  @override
  Widget build(BuildContext context) {
    return Text(_formatElapsed(), style: widget.style);
  }
}
