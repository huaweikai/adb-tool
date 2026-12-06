import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import '../models/android_crash.dart';
import '../services/api_client.dart';

/// Global controller for the backend's lightweight Android crash watcher
/// (`/ws/crashes` + `/api/android/crashes`).
///
/// Maintains:
///   - A persistent, auto-reconnecting WebSocket subscription for live crashes.
///   - In-memory list of detected crashes (synced with backend persisted files).
///   - Unread crash count per device serial so the sidebar can show a badge.
///   - Persisted user toggles for auto-watching and global crash toast popups.
class AndroidCrashWatcherProvider extends ChangeNotifier {
  static const _prefToastKey = 'android_crash_toast_enabled';
  static const _prefEnabledKey = 'android_crash_watcher_enabled';
  static const _maxBackoffSeconds = 30;

  final ApiClient _api;
  final SharedPreferences? _prefs;

  WebSocketChannel? _ws;
  StreamSubscription? _sub;
  Timer? _reconnectTimer;
  int _reconnectAttempt = 0;
  bool _reconnecting = false;
  bool _disposed = false;
  bool _connected = false;

  bool _enabled = true;
  bool _toastEnabled = true;
  bool _loading = false;
  String? _error;
  String _storageDir = '';
  List<String> _watching = const [];
  List<AndroidCrashRecord> _crashes = const [];
  final Map<String, int> _unreadBySerial = {};

  final _crashEventController =
      StreamController<AndroidCrashRecord>.broadcast();
  final _crashUpdatedController = StreamController<String>.broadcast();

  AndroidCrashWatcherProvider(this._api, {SharedPreferences? preferences})
      : _prefs = preferences {
    _toastEnabled = _prefs?.getBool(_prefToastKey) ?? true;
    _enabled = _prefs?.getBool(_prefEnabledKey) ?? true;
  }

  bool get enabled => _enabled;
  bool get toastEnabled => _toastEnabled;
  bool get connected => _connected;
  bool get loading => _loading;
  String? get error => _error;
  String get storageDir => _storageDir;
  List<String> get watching => _watching;
  List<AndroidCrashRecord> get crashes => _crashes;

  /// Emits each newly detected live crash (used by HomeScreen to display
  /// a global floating toast notification when [toastEnabled] is true).
  Stream<AndroidCrashRecord> get onCrashDetected =>
      _crashEventController.stream;

  /// Emits a crash ID when the backend finishes enriching its `.log` file
  /// with recent Logcat context, so open detail views can reload seamlessly.
  Stream<String> get onCrashUpdated => _crashUpdatedController.stream;

  List<AndroidCrashRecord> crashesFor(String serial) {
    return _crashes.where((c) => c.matchesDevice(serial)).toList();
  }

  int unreadCountFor(String serial) => _unreadBySerial[serial] ?? 0;

  void markReadFor(String serial) {
    if ((_unreadBySerial[serial] ?? 0) == 0) return;
    _unreadBySerial.remove(serial);
    notifyListeners();
  }

  /// Start the WebSocket connection and pull persisted crash records.
  /// Safe to call multiple times.
  Future<void> start() async {
    if (_disposed) return;
    _connectWs();
    try {
      // Push saved enabled preference to backend if user turned it off previously.
      if (!_enabled) {
        await _api.setAndroidCrashWatcherEnabled(false);
      }
      await refresh();
    } catch (e) {
      debugPrint('[AndroidCrashWatcher] initial sync failed: $e');
    }
  }

  Future<void> refresh({String? serial}) async {
    if (_disposed) return;
    _loading = true;
    _error = null;
    notifyListeners();
    try {
      final res = await _api.listAndroidCrashes();
      if (_disposed) return;
      _crashes = res.crashes;
      _enabled = res.enabled;
      _watching = res.watching;
      if (res.storageDir.isNotEmpty) {
        _storageDir = res.storageDir;
      }
      _loading = false;
      notifyListeners();
    } catch (e) {
      if (_disposed) return;
      _loading = false;
      _error = e.toString();
      notifyListeners();
    }
  }

  Future<void> setEnabled(bool value) async {
    _enabled = value;
    await _prefs?.setBool(_prefEnabledKey, value);
    notifyListeners();
    try {
      final actual = await _api.setAndroidCrashWatcherEnabled(value);
      if (_disposed) return;
      _enabled = actual;
      await refresh();
    } catch (e) {
      debugPrint('[AndroidCrashWatcher] toggle failed: $e');
    }
  }

  Future<void> setToastEnabled(bool value) async {
    _toastEnabled = value;
    await _prefs?.setBool(_prefToastKey, value);
    notifyListeners();
  }

  Future<void> deleteCrash(String id) async {
    await _api.deleteAndroidCrash(id);
    if (_disposed) return;
    _crashes = _crashes.where((c) => c.id != id).toList();
    notifyListeners();
  }

  Future<void> clearCrashes({String? serial}) async {
    await _api.clearAndroidCrashes(serial: serial);
    if (_disposed) return;
    if (serial == null || serial.isEmpty) {
      _crashes = const [];
      _unreadBySerial.clear();
    } else {
      _crashes = _crashes.where((c) => !c.matchesDevice(serial)).toList();
      _unreadBySerial.remove(serial);
    }
    notifyListeners();
  }

  void _connectWs() {
    if (_disposed || _ws != null || _reconnecting) return;
    final baseUri = Uri.parse(_api.baseUrl);
    final wsScheme = baseUri.scheme == 'https' ? 'wss' : 'ws';
    final wsUri = baseUri.replace(
      scheme: wsScheme,
      path: '/ws/crashes',
      query: null,
    );

    final channel = WebSocketChannel.connect(wsUri);
    _ws = channel;
    _sub = channel.stream.listen(
      (data) {
        try {
          final msg = json.decode(data as String) as Map<String, dynamic>;
          final type = msg['type']?.toString();
          if (type == 'status') {
            if (msg['enabled'] is bool) {
              _enabled = msg['enabled'] as bool;
            }
            if (msg['watching'] is List) {
              _watching = (msg['watching'] as List)
                  .map((e) => e.toString())
                  .toList();
            }
            notifyListeners();
          } else if (type == 'crash' && msg['crash'] is Map) {
            final rec = AndroidCrashRecord.fromJson(
              Map<String, dynamic>.from(msg['crash'] as Map),
            );
            _crashes = [rec, ..._crashes.where((c) => c.id != rec.id)];
            if (rec.serial.isNotEmpty) {
              _unreadBySerial[rec.serial] =
                  (_unreadBySerial[rec.serial] ?? 0) + 1;
            }
            notifyListeners();
            _crashEventController.add(rec);
          } else if (type == 'crash_updated' && msg['crash'] is Map) {
            final rec = AndroidCrashRecord.fromJson(
              Map<String, dynamic>.from(msg['crash'] as Map),
            );
            if (rec.id.isNotEmpty) {
              _crashUpdatedController.add(rec.id);
            }
          }
        } catch (e) {
          debugPrint('[AndroidCrashWatcher] ws parse error: $e');
        }
      },
      onError: (_) => _scheduleReconnect(),
      onDone: () => _scheduleReconnect(),
      cancelOnError: false,
    );

    channel.ready.then((_) {
      if (_disposed) return;
      final wasReconnect = _reconnectAttempt > 0;
      _connected = true;
      _reconnectAttempt = 0;
      notifyListeners();
      if (wasReconnect) {
        refresh();
      }
    }).catchError((_) {
      _scheduleReconnect();
    });
  }

  void _scheduleReconnect() {
    if (_disposed || _reconnecting) return;
    _reconnecting = true;
    _connected = false;
    _sub?.cancel();
    _sub = null;
    try {
      _ws?.sink.close();
    } catch (_) {}
    _ws = null;

    final delay = min(
      _maxBackoffSeconds,
      1 << min(_reconnectAttempt, 5),
    );
    _reconnectAttempt++;
    _reconnectTimer?.cancel();
    _reconnectTimer = Timer(Duration(seconds: delay), () {
      _reconnecting = false;
      if (!_disposed) _connectWs();
    });
  }

  @override
  void dispose() {
    _disposed = true;
    _reconnectTimer?.cancel();
    _sub?.cancel();
    try {
      _ws?.sink.close();
    } catch (_) {}
    _crashEventController.close();
    _crashUpdatedController.close();
    super.dispose();
  }
}
