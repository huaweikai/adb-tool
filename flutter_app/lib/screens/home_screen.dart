import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../db/database.dart';
import '../models/device.dart';
import '../models/android_crash.dart';
import '../services/api_client.dart';
import '../services/device_stream.dart';
import '../providers/theme_provider.dart';
import '../providers/device_provider.dart'
    show
        DeviceSerialScope,
        DeviceScreenActiveScope,
        DeviceProvider,
        DeviceTransportType;
import '../providers/locale_provider.dart';
import '../providers/test_session_provider.dart';
import '../providers/emulator_engine_provider.dart';
import '../providers/emulator_java_provider.dart';
import '../providers/android_crash_watcher_provider.dart';
import '../i18n.dart';
import '../design/design_tokens.dart';
import '../widgets/recording_fab.dart';
import 'device_status_screen.dart';
import 'ios_crash_reports_screen.dart';
import 'ios_logs_screen.dart';
import 'ios_pcap_screen.dart';
import 'logcat_screen.dart';
import 'android_crash_logs_screen.dart';
import 'file_browser_screen.dart';
import 'app_manager_screen.dart';
import 'device_info_screen.dart';
import 'clipboard_screen.dart';
import 'backend_log_screen.dart';
import 'adb_command_screen.dart';
import 'test_session/test_session_hub_screen.dart';
import 'test_config_screen.dart';
import '../widgets/wireless_adb_dialog.dart';
import '../widgets/command_palette.dart';
import '../widgets/empty_state.dart';
import 'screen_mirror_screen.dart';
import 'view_hierarchy_screen.dart';
import 'emulator_settings_screen.dart';
import 'settings_screen.dart';
import 'network_proxy_screen.dart';

enum NavItem {
  status(DeviceCapability.deviceStatus),
  logcat(DeviceCapability.liveLogs),
  androidCrashes(DeviceCapability.androidCrashes),
  files(DeviceCapability.files),
  apps(DeviceCapability.apps),
  info(DeviceCapability.deviceInfo),
  clipboard(DeviceCapability.clipboard),
  hierarchy(DeviceCapability.viewHierarchy),
  command(DeviceCapability.adbCommands),
  session(DeviceCapability.testSession),
  mirror(DeviceCapability.screenMirror),
  crashReports(DeviceCapability.crashReports),
  iosLogs(DeviceCapability.iosLiveLogs),
  iosPcap(DeviceCapability.iosPcap),
  networkProxy(DeviceCapability.networkProxy);

  const NavItem(this.capability);

  final DeviceCapability capability;

  static Iterable<NavItem> availableTo(Set<DeviceCapability> capabilities) =>
      values.where((item) => capabilities.contains(item.capability));

  static Iterable<NavItem> sidebarPagesFor(
          Set<DeviceCapability> capabilities) =>
      availableTo(capabilities).where((item) =>
          item != NavItem.info &&
          item != NavItem.iosPcap &&
          item != NavItem.networkProxy);
}

const _navConfig = {
  NavItem.status: _NavConfig(Icons.phone_android, 'status'),
  NavItem.logcat: _NavConfig(Icons.list_alt, 'logcat'),
  NavItem.androidCrashes:
      _NavConfig(Icons.bug_report_outlined, 'androidCrashLogs'),
  NavItem.files: _NavConfig(Icons.folder_open, 'files'),
  NavItem.apps: _NavConfig(Icons.android, 'apps'),
  NavItem.info: _NavConfig(Icons.info_outline, 'info'),
  NavItem.crashReports: _NavConfig(Icons.bug_report_outlined, 'iosCrashReports'),
  NavItem.iosLogs: _NavConfig(Icons.list_alt, 'iosLiveLogs'),
  NavItem.clipboard: _NavConfig(Icons.content_paste, 'clipboard'),
  NavItem.hierarchy: _NavConfig(Icons.account_tree, 'viewHierarchy'),
  NavItem.command: _NavConfig(Icons.terminal, 'command'),
  NavItem.session: _NavConfig(Icons.assignment_outlined, 'testSession'),
  NavItem.mirror: _NavConfig(Icons.cast, 'screenMirror'),
  NavItem.iosPcap: _NavConfig(Icons.network_check_outlined, 'iosPcap'),
  NavItem.networkProxy: _NavConfig(Icons.wifi_tethering, 'networkProxy.title'),
};

class _NavConfig {
  final IconData icon;
  final String label;
  const _NavConfig(this.icon, this.label);
}

const _backendLogKey = '_backend_logs';
const _testConfigKey = '_test_config';
const _emulatorKey = '_emulator_settings';
const _settingsKey = '_settings';
const _networkProxyKey = '_network_proxy';

/// Digit keys for keyboard navigation (Cmd/Ctrl+1~9).
const _navDigitKeys = <LogicalKeyboardKey>[
  LogicalKeyboardKey.digit1,
  LogicalKeyboardKey.digit2,
  LogicalKeyboardKey.digit3,
  LogicalKeyboardKey.digit4,
  LogicalKeyboardKey.digit5,
  LogicalKeyboardKey.digit6,
  LogicalKeyboardKey.digit7,
  LogicalKeyboardKey.digit8,
  LogicalKeyboardKey.digit9,
];

class _CachedScreen extends StatelessWidget {
  final String? serial;
  final Widget child;

  const _CachedScreen({super.key, required this.serial, required this.child});

  @override
  Widget build(BuildContext context) {
    // NOTE: do NOT `context.watch<TestConfigProvider>()` here. Every
    // cached screen in the IndexedStack is mounted (kept alive); a watch
    // here would rebuild *all* of them on every TestConfigProvider
    // notify, even the non-active ones. Each screen watches the providers
    // it actually needs itself, so non-active tabs stay idle.
    return Provider<DeviceSerialScope>.value(
      value: DeviceSerialScope(serial),
      child: child,
    );
  }
}

/// Narrow value class for [HomeScreen]'s dependency on [DeviceProvider].
///
/// `context.select` compares the returned value with `==`. By overriding
/// `==` here (using [listEquals] for the device list) the screen rebuilds
/// only when the device list *contents* actually change — not on every
/// 5s `notifyListeners()` that reassigns the list to a fresh instance
/// holding identical data. This keeps the `IndexedStack` of cached
/// per-device screens from rebuilding every poll cycle.
class _HomeSnapshot {
  final List<SavedDevice> savedDevices;
  final bool online;
  final String? lastDbError;

  const _HomeSnapshot(this.savedDevices, this.online, this.lastDbError);

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _HomeSnapshot &&
          online == other.online &&
          lastDbError == other.lastDbError &&
          listEquals(savedDevices, other.savedDevices);

  @override
  int get hashCode =>
      Object.hash(online, lastDbError, Object.hashAll(savedDevices));
}

class HomeScreen extends StatefulWidget {
  final VoidCallback? onShutdown;
  final VoidCallback? onRestart;

  const HomeScreen({
    super.key,
    this.onShutdown,
    this.onRestart,
  });

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> with WidgetsBindingObserver {
  final DeviceStreamService _deviceStream = DeviceStreamService();
  late final DeviceProvider _deviceProvider;
  StreamSubscription<AndroidCrashRecord>? _crashToastSub;

  final Set<String> _expandedSerials = {};
  final Map<String, _CachedScreen> _screens = {};
  String? _activeKey;
  bool _restoredFromState = false;

  // Sidebar resize state. _sidebarWidth lives in a ValueNotifier so per-frame
  // drag updates don't setState() the whole HomeScreen (which would also rebuild
  // every keep-mounted screen inside IndexedStack — commit 18b0ca5). The sidebar
  // rebuilds itself via ValueListenableBuilder + RepaintBoundary.
  final ValueNotifier<double> _sidebarWidth = ValueNotifier(240);
  bool _sidebarCollapsed = false;
  bool _isDragging = false;
  static const double _defaultSidebarWidth = 240;
  static const double _minSidebarWidth = 200;
  static const double _maxSidebarWidth = 400;
  static const double _collapsedSidebarWidth = 56;
  static const Duration _sidebarAnimDuration = Duration(milliseconds: 150);

  @override
  void initState() {
    super.initState();
    _deviceProvider = context.read<DeviceProvider>();
    WidgetsBinding.instance.addObserver(this);
    _restoreState();
    _connectDeviceStream();
    _initCrashWatcher();
  }

  void _initCrashWatcher() {
    AndroidCrashWatcherProvider? watcher;
    try {
      watcher = context.read<AndroidCrashWatcherProvider>();
    } catch (_) {
      return;
    }
    _crashToastSub = watcher.onCrashDetected.listen(_handleCrashDetected);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      watcher?.start();
    });
  }

  void _handleCrashDetected(AndroidCrashRecord rec) {
    if (!mounted) return;
    AndroidCrashWatcherProvider? watcher;
    try {
      watcher = context.read<AndroidCrashWatcherProvider>();
    } catch (_) {
      return;
    }

    // Match against SavedDevice so wireless devices (whose adbSerial is ip:port
    // while SavedDevice.serial is ro.serialno) jump to the right sidebar row.
    final dp = context.read<DeviceProvider>();
    final matched = dp.savedDevices
        .where((d) => rec.matchesDevice(d.serial))
        .firstOrNull;
    final targetSerial = matched?.serial ?? rec.serial;
    final deviceLabel = matched?.displayName ??
        (rec.serial.isNotEmpty ? rec.serial : rec.adbSerial);

    // If the user is already viewing this device's crash screen, clear unread
    // and skip the floating toast to avoid noise.
    if (_activeKey == '${targetSerial}_${NavItem.androidCrashes.name}') {
      watcher.markReadFor(targetSerial);
      if (rec.serial != targetSerial) {
        watcher.markReadFor(rec.serial);
      }
      return;
    }

    if (!watcher.toastEnabled) return;

    final semantic = AppSemanticColors.of(context);
    final title = tr('androidCrash.toastTitle', {
      'kind': rec.type.badgeLabel,
      'device': deviceLabel,
    });
    final appFrame = rec.primaryAppFrame;
    final subtitleParts = <String>[
      if (rec.packageName.isNotEmpty) rec.packageName,
      if (appFrame != null) appFrame,
      if (rec.summary.isNotEmpty) rec.summary,
    ];
    final subtitle = subtitleParts.join(' · ');

    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final screenWidth = MediaQuery.sizeOf(context).width;
    final toastWidth = (screenWidth - 48).clamp(280.0, 540.0);

    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        behavior: SnackBarBehavior.floating,
        width: toastWidth,
        elevation: 6,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        backgroundColor: semantic.danger,
        duration: const Duration(seconds: 6),
        content: Row(
          children: [
            const Icon(
              Icons.bug_report_outlined,
              color: Colors.white,
              size: 20,
            ),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: const TextStyle(
                      color: Colors.white,
                      fontWeight: FontWeight.w700,
                      fontSize: AppFontSize.body,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (subtitle.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        subtitle,
                        style: TextStyle(
                          color: Colors.white.withValues(alpha: 0.92),
                          fontSize: AppFontSize.md,
                          fontFamily: AppFontFamily.mono,
                          fontFamilyFallback: AppFontFamily.monoFallback,
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
        action: targetSerial.isNotEmpty
            ? SnackBarAction(
                label: tr('androidCrash.toastView'),
                textColor: Colors.white,
                onPressed: () =>
                    _navigateTo(targetSerial, NavItem.androidCrashes),
              )
            : null,
      ),
    );
  }

  void _connectDeviceStream() {
    final api = context.read<ApiClient>();
    _deviceProvider.connectDeviceStream(_deviceStream, api);
    _deviceStream.connect();
  }

  Future<void> _restoreState() async {
    final dp = context.read<DeviceProvider>();
    final db = dp.db;

    // Read the singleton row ONCE instead of four times — the previous
    // getActiveKey / getExpandedSerials / getSidebarWidth /
    // getSidebarCollapsed calls each issued their own SELECT against
    // app_states on every app launch.
    final state = await db.appStatesDao.getAppState();
    final activeKey = state.activeKey;
    final expandedSerials = db.appStatesDao.expandedSerialsFromState(state);
    final sidebarWidth = state.sidebarWidth;
    final sidebarCollapsed = state.sidebarCollapsed;

    if (!mounted) return;

    setState(() {
      if (activeKey != null && activeKey.isNotEmpty) {
        _activeKey = activeKey;
      }
      _expandedSerials
        ..clear()
        ..addAll(expandedSerials);
      _sidebarWidth.value =
          sidebarWidth.toDouble().clamp(_minSidebarWidth, _maxSidebarWidth);
      _sidebarCollapsed = sidebarCollapsed;
    });

    // Restore emulator toolchain selections from DB
    // Import the providers to use them
    if (!mounted) return;
    try {
      final emulatorEngineProvider = context.read<EmulatorEngineProvider>();
      final emulatorJavaProvider = context.read<EmulatorJavaProvider>();

      // Restore SDK selection first, then Java
      await emulatorEngineProvider.restoreFromDB();
      if (!mounted) return;
      await emulatorJavaProvider.restoreFromDB();
    } catch (e) {
      debugPrint('[HomeScreen] Failed to restore emulator state: $e');
    }
  }

  @override
  void dispose() {
    _crashToastSub?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    _deviceProvider.disconnectDeviceStream();
    _deviceStream.dispose();
    _sidebarWidth.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.paused) {
      _deviceProvider.pauseStream();
      _deviceStream.pause();
    } else if (state == AppLifecycleState.resumed) {
      // Resume subscription first so it's ready when the WS snapshot arrives.
      _deviceProvider.resumeStream();
      _deviceStream.resume();
    }
  }

  String navLabel(NavItem item) {
    final c = _navConfig[item]!;
    return tr(c.label);
  }

  void _toggleExpand(String serial) {
    setState(() {
      if (_expandedSerials.contains(serial)) {
        _expandedSerials.remove(serial);
      } else {
        _expandedSerials.add(serial);
        if (_screens.isEmpty) {
          final firstPage = _defaultPageFor(serial);
          if (firstPage != null) _navigateTo(serial, firstPage);
        }
      }
    });
    _persistState();
  }

  static const int _maxCachedScreens = 10;

  NavItem? _defaultPageFor(String serial) {
    final capabilities = context.read<DeviceProvider>().capabilitiesFor(serial);
    return NavItem.sidebarPagesFor(capabilities).firstOrNull ??
        NavItem.availableTo(capabilities).firstOrNull;
  }

  void _navigateTo(String serial, NavItem item) {
    final devices = context.read<DeviceProvider>();
    if (!devices.capabilitiesFor(serial).contains(item.capability)) return;
    devices.select(serial);
    final key = '${serial}_${item.name}';
    if (!_screens.containsKey(key)) {
      Widget screen;
      switch (item) {
        case NavItem.status:
          screen = const DeviceStatusScreen();
        case NavItem.logcat:
          screen = const LogcatScreen();
        case NavItem.androidCrashes:
          screen = const AndroidCrashLogsScreen();
        case NavItem.files:
          screen = const FileBrowserScreen();
        case NavItem.apps:
          screen = const AppManagerScreen();
        case NavItem.info:
          screen = const DeviceInfoScreen();
        case NavItem.clipboard:
          screen = const ClipboardScreen();
        case NavItem.hierarchy:
          screen = const ViewHierarchyScreen();
        case NavItem.command:
          screen = const AdbCommandScreen();
        case NavItem.session:
          screen = const TestSessionHubScreen();
        case NavItem.mirror:
          screen = const ScreenMirrorScreen();
        case NavItem.crashReports:
          screen = const IosCrashReportsScreen();
        case NavItem.iosLogs:
          screen = const IosLogsScreen();
        case NavItem.iosPcap:
          screen = const IosPcapScreen();
        case NavItem.networkProxy:
          screen = const NetworkProxyScreen();
      }
      _screens[key] = _CachedScreen(
        key: ValueKey(key),
        serial: serial,
        child: KeyedSubtree(
          key: ValueKey('screen:$key'),
          child: screen,
        ),
      );
      _evictCache();
    }
    // Also expand the device in the sidebar so the user can see where they are.
    if (!_expandedSerials.contains(serial)) {
      _expandedSerials.add(serial);
    }
    if (item == NavItem.androidCrashes) {
      try {
        context.read<AndroidCrashWatcherProvider>().markReadFor(serial);
      } catch (_) {}
    }
    setState(() => _activeKey = key);
    _persistState();
  }

  void _evictCache() {
    if (_screens.length <= _maxCachedScreens) return;
    final toRemove = _screens.length - _maxCachedScreens;
    final keys = _screens.keys.toList();
    int removed = 0;
    for (final k in keys) {
      if (removed >= toRemove) break;
      if (k == _activeKey ||
          k == _backendLogKey ||
          k == _testConfigKey ||
          k == _emulatorKey ||
          k == _settingsKey ||
          k == _networkProxyKey) {
        continue;
      }
      _screens.remove(k);
      removed++;
    }
  }

  void _openBackendLogs() {
    if (!_screens.containsKey(_backendLogKey)) {
      _screens[_backendLogKey] = const _CachedScreen(
        serial: null,
        child: BackendLogScreen(),
      );
    }
    setState(() => _activeKey = _backendLogKey);
  }

  void _openTestConfig() {
    if (!_screens.containsKey(_testConfigKey)) {
      _screens[_testConfigKey] = const _CachedScreen(
        serial: null,
        child: TestConfigScreen(),
      );
    }
    setState(() => _activeKey = _testConfigKey);
  }

  void _openEmulatorSettings() {
    if (!_screens.containsKey(_emulatorKey)) {
      _screens[_emulatorKey] = _CachedScreen(
        serial: null,
        child: const EmulatorSettingsScreen(),
      );
    }
    setState(() => _activeKey = _emulatorKey);
  }

  void _openSettings() {
    if (!_screens.containsKey(_settingsKey)) {
      _screens[_settingsKey] = const _CachedScreen(
        serial: null,
        child: SettingsScreen(),
      );
    }
    setState(() => _activeKey = _settingsKey);
  }

  void _openNetworkProxy() {
    if (!_screens.containsKey(_networkProxyKey)) {
      _screens[_networkProxyKey] = const _CachedScreen(
        serial: null,
        child: NetworkProxyScreen(),
      );
    }
    setState(() => _activeKey = _networkProxyKey);
  }

  /// Restore the active page from saved _activeKey
  void _restoreActivePage(List<SavedDevice> savedDevices) {
    if (_activeKey == null) return;

    // Check if it's a backend log or test config page
    if (_activeKey == _backendLogKey) {
      _openBackendLogs();
      return;
    }
    if (_activeKey == _testConfigKey) {
      _openTestConfig();
      return;
    }
    if (_activeKey == _emulatorKey) {
      _openEmulatorSettings();
      return;
    }
    if (_activeKey == _settingsKey) {
      _openSettings();
      return;
    }
    if (_activeKey == _networkProxyKey) {
      _openNetworkProxy();
      return;
    }

    // Parse device serial and nav item from _activeKey (format: "serial_itemName")
    final splitIndex = _activeKey!.lastIndexOf('_');
    if (splitIndex <= 0 || splitIndex == _activeKey!.length - 1) return;

    final serial = _activeKey!.substring(0, splitIndex);
    final itemName = _activeKey!.substring(splitIndex + 1);

    // Check if the device still exists in saved devices
    final deviceExists = savedDevices.any((d) => d.serial == serial);
    if (!deviceExists) {
      // Device no longer exists, clear the state
      setState(() {
        _activeKey = null;
        _restoredFromState = false;
      });
      return;
    }

    // Find the NavItem
    final navItem =
        NavItem.values.where((item) => item.name == itemName).firstOrNull;
    final capabilities = context.read<DeviceProvider>().capabilitiesFor(serial);
    final supportedItems = NavItem.availableTo(capabilities);
    final restoredItem =
        supportedItems.contains(navItem) ? navItem : supportedItems.firstOrNull;
    if (restoredItem == null) return;

    // Expand the device in sidebar
    if (!_expandedSerials.contains(serial)) {
      setState(() {
        _expandedSerials.add(serial);
      });
    }

    // Navigate to the page
    _navigateTo(serial, restoredItem);
  }

  @override
  Widget build(BuildContext context) {
    final snapshot = context.select<DeviceProvider, _HomeSnapshot>(
      (p) => _HomeSnapshot(p.savedDevices, p.online, p.lastDbError),
    );
    context.watch<LocaleProvider>();
    final savedDevices = snapshot.savedDevices;
    final backendOnline = snapshot.online;

    // Restore page from saved state when devices are loaded
    if (savedDevices.isNotEmpty && _activeKey != null && !_restoredFromState) {
      _restoredFromState = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _restoreActivePage(savedDevices);
      });
    }

    final isMacOS = defaultTargetPlatform == TargetPlatform.macOS;

    return CallbackShortcuts(
      bindings: {
        // Command palette: Cmd/Ctrl+K
        SingleActivator(LogicalKeyboardKey.keyK, meta: isMacOS, control: !isMacOS):
            _openCommandPalette,
        // Toggle sidebar: Cmd/Ctrl+B
        SingleActivator(LogicalKeyboardKey.keyB, meta: isMacOS, control: !isMacOS):
            _toggleSidebarCollapsed,
        // Navigate to device function: Cmd/Ctrl+1~8
        for (int i = 0; i < NavItem.values.length && i < _navDigitKeys.length; i++)
          SingleActivator(_navDigitKeys[i], meta: isMacOS, control: !isMacOS):
            () => _navigateShortcut(i + 1),
      },
      child: Focus(
        autofocus: true,
        child: Scaffold(
          body: Column(
            children: [
              if (!backendOnline) _buildOfflineBanner(context),
              if (snapshot.lastDbError != null)
                _buildDbErrorBanner(context, snapshot.lastDbError!),
              Expanded(
                child: Row(
                  children: [
                    _buildResizableSidebar(context, savedDevices, backendOnline),
                    Expanded(child: _buildContent()),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  void _navigateShortcut(int index) {
    final activeSerials = _expandedSerials.toList();
    if (activeSerials.isEmpty) return;
    final serial = activeSerials.last;
    final capabilities = context.read<DeviceProvider>().capabilitiesFor(serial);
    final items = NavItem.sidebarPagesFor(capabilities).toList(growable: false);
    if (index < 1 || index > items.length) return;
    _navigateTo(serial, items[index - 1]);
  }

  void _openCommandPalette() {
    final devices = context.read<DeviceProvider>();
    final list = <PaletteItem>[];

    // Per-device function pages
    for (final device in devices.savedDevices) {
      for (final item
          in NavItem.availableTo(devices.capabilitiesFor(device.serial))) {
        final icon = _navConfig[item]!.icon;
        list.add(PaletteItem(
          title: navLabel(item),
          subtitle: device.displayName,
          icon: icon,
          onSelect: () => _navigateTo(device.serial, item),
        ));
      }
    }

    // Global entries
    list.add(PaletteItem(
      title: tr('testConfigCenter'),
      subtitle: tr('config'),
      icon: Icons.tune,
      onSelect: _openTestConfig,
    ));
    list.add(PaletteItem(
      title: tr('emulatorSettings.title'),
      subtitle: 'Android',
      icon: Icons.smartphone,
      onSelect: _openEmulatorSettings,
    ));
    list.add(PaletteItem(
      title: tr('settings.title'),
      subtitle: 'Settings',
      icon: Icons.settings,
      onSelect: _openSettings,
    ));
    list.add(PaletteItem(
      title: tr('backendLogs'),
      subtitle: 'Go',
      icon: Icons.terminal,
      onSelect: _openBackendLogs,
    ));
    list.add(PaletteItem(
      title: tr('wirelessAdb'),
      subtitle: '',
      icon: Icons.wifi_tethering,
      onSelect: _showWirelessAdbDialog,
    ));

    CommandPalette.show(context, items: list);
  }

  Widget _buildContent() {
    if (_activeKey == null || !_screens.containsKey(_activeKey)) {
      return _buildWelcome();
    }

    final entries = _screens.entries.toList();
    final activeIndex = entries.indexWhere((entry) => entry.key == _activeKey);
    if (activeIndex < 0) {
      return _buildWelcome();
    }

    return Stack(
      children: [
        IndexedStack(
          index: activeIndex,
          children: entries.map((entry) {
            final active = entry.key == _activeKey;
            return TickerMode(
              enabled: active,
              child: IgnorePointer(
                ignoring: !active,
                child: ExcludeSemantics(
                  excluding: !active,
                  child: Provider<DeviceScreenActiveScope>.value(
                    value: DeviceScreenActiveScope(active),
                    child: SizedBox.expand(child: entry.value),
                  ),
                ),
              ),
            );
          }).toList(),
        ),
        RecordingOverlay(
          db: context.read<AppDatabase>(),
          sessionProvider: context.read<TestSessionProvider>(),
          onNavigateToRecord: _navigateToRecord,
        ),
      ],
    );
  }

  void _navigateToRecord(String serial, NavItem item) {
    _navigateTo(serial, item);
  }

  Widget _buildWelcome() {
    return EmptyState(
      icon: Icons.android,
      title: tr('appTitle'),
      subtitle: tr('welcome'),
    );
  }

  void _removeDevice(String serial) async {
    final sessionProvider = context.read<TestSessionProvider>();
    final deviceProvider = context.read<DeviceProvider>();
    try {
      await sessionProvider.finishRunningSessionForDevice(serial);
    } catch (_) {}
    final ok = await deviceProvider.removeDevice(serial);
    if (!mounted) return;
    if (!ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('removeDeviceFailed')),
          duration: const Duration(seconds: 3),
        ),
      );
      return;
    }
    setState(() {
      _screens.removeWhere((_, screen) => screen.serial == serial);
      _expandedSerials.remove(serial);
      if (_activeKey != null && !_screens.containsKey(_activeKey)) {
        _activeKey = null;
      }
    });
    _persistState();
  }

  Future<void> _persistState() async {
    final dp = context.read<DeviceProvider>();
    await dp.db.appStatesDao.updateAppState(
      activeKey: _activeKey,
      expandedSerials: _expandedSerials.toList(),
      sidebarWidth: _sidebarWidth.value.round(),
      sidebarCollapsed: _sidebarCollapsed,
    );
  }

  void _toggleSidebarCollapsed() {
    setState(() {
      _sidebarCollapsed = !_sidebarCollapsed;
    });
    _persistState();
  }

  void _onDragStart(DragStartDetails details) {
    setState(() => _isDragging = true);
  }

  void _onDragUpdate(DragUpdateDetails details) {
    // No setState: updates ValueNotifier directly so only the sidebar
    // subtree rebuilds (via ValueListenableBuilder below).
    _sidebarWidth.value = (_sidebarWidth.value + details.delta.dx)
        .clamp(_minSidebarWidth, _maxSidebarWidth);
  }

  void _onDragEnd(DragEndDetails details) {
    setState(() => _isDragging = false);
    _persistState();
  }

  void _resetSidebarWidth() {
    _sidebarWidth.value = _defaultSidebarWidth;
    if (_sidebarCollapsed) {
      setState(() => _sidebarCollapsed = false);
    }
    _persistState();
  }

  Widget _buildResizableSidebar(
      BuildContext context, List<SavedDevice> devices, bool online) {
    final theme = Theme.of(context);
    final viewportWidth = MediaQuery.sizeOf(context).width;
    final forceCollapsed = viewportWidth < 680;
    final effectiveCollapsed = _sidebarCollapsed || forceCollapsed;
    final maxAllowedWidth =
        (viewportWidth - 440).clamp(_minSidebarWidth, _maxSidebarWidth);
    return RepaintBoundary(
      child: ValueListenableBuilder<double>(
        valueListenable: _sidebarWidth,
        builder: (context, width, _) {
          final expandedWidth = width.clamp(_minSidebarWidth, maxAllowedWidth);
          final currentWidth =
              effectiveCollapsed ? _collapsedSidebarWidth : expandedWidth;
          // Duration: 0 during drag (instant feedback), 150ms on collapse toggle
          // so the width animates smoothly without per-frame lag while dragging.
          return AnimatedContainer(
            duration: _isDragging ? Duration.zero : _sidebarAnimDuration,
            curve: Curves.easeOutCubic,
            width: currentWidth,
            child: ClipRect(
              child: Stack(
                children: [
                  effectiveCollapsed
                      ? _buildCollapsedSidebar(theme, devices)
                      : OverflowBox(
                          alignment: Alignment.topLeft,
                          minWidth: expandedWidth,
                          maxWidth: expandedWidth,
                          child: _buildSidebar(
                            context,
                            devices,
                            online,
                            expandedWidth,
                          ),
                        ),
                  if (!effectiveCollapsed)
                    Positioned(
                      right: 0,
                      top: 0,
                      bottom: 0,
                      child: _buildDragHandle(theme),
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildDragHandle(ThemeData theme) {
    return Tooltip(
      message: tr('resizeSidebarHint'),
      child: GestureDetector(
        behavior: HitTestBehavior.translucent,
        onHorizontalDragStart: _onDragStart,
        onHorizontalDragUpdate: _onDragUpdate,
        onHorizontalDragEnd: _onDragEnd,
        onDoubleTap: _resetSidebarWidth,
        child: MouseRegion(
          cursor: SystemMouseCursors.resizeLeftRight,
          child: Container(
            width: 6,
            color: _isDragging
                ? theme.colorScheme.primary.withAlpha(60)
                : Colors.transparent,
          ),
        ),
      ),
    );
  }

  // Theme-aware connection status dot color. Green is kept hardcoded (universal
  // "online" semantic) but uses a slightly desaturated shade; red falls back to
  // theme.error so it respects dark/light mode.
  Color _statusDotColor(ThemeData theme, bool isConnected) =>
      isConnected ? Colors.green.shade400 : theme.colorScheme.error;

  Widget _buildCollapsedSidebar(ThemeData theme, List<SavedDevice> devices) {
    return Container(
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(right: BorderSide(color: theme.dividerColor)),
      ),
      child: Column(
        children: [
          // Expand button
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 12),
            child: Tooltip(
              message: tr('expandSidebar'),
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: _toggleSidebarCollapsed,
                child: Padding(
                  padding: const EdgeInsets.all(8),
                  child: Icon(Icons.chevron_right,
                      size: 20, color: theme.colorScheme.primary),
                ),
              ),
            ),
          ),
          const Divider(height: 1),
          // Device icons
          Expanded(
            child: ListView(
              padding: const EdgeInsets.symmetric(vertical: 4),
              children: devices.map((d) {
                final isConnected =
                    context.read<DeviceProvider>().isDeviceConnected(d.serial);
                final isActiveDevice = _screens[_activeKey]?.serial == d.serial;
                return Tooltip(
                  message: d.displayName,
                  preferBelow: false,
                  child: InkWell(
                    onTap: () => _collapsedDeviceTap(d.serial),
                    child: Container(
                      padding: const EdgeInsets.symmetric(vertical: 8),
                      color: isActiveDevice
                          ? theme.colorScheme.primaryContainer
                          : null,
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          CircleAvatar(
                              radius: 12,
                              backgroundColor: isActiveDevice
                                  ? theme.colorScheme.primary
                                  : theme.colorScheme.surfaceContainerHighest,
                              child: Text(
                                d.displayName.isNotEmpty
                                    ? d.displayName[0].toUpperCase()
                                    : '?',
                                style: TextStyle(
                                  fontSize: AppFontSize.sm,
                                  fontWeight: FontWeight.w600,
                                  color: isActiveDevice
                                      ? theme.colorScheme.onPrimary
                                      : theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                          const SizedBox(height: 2),
                          Container(
                            width: 6,
                            height: 6,
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: _statusDotColor(theme, isConnected),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
          ),
          const Divider(height: 1),
          // Global entries as icon-only
          _buildCollapsedGlobalEntry(
            theme,
            icon: Icons.wifi_tethering,
            tooltip: tr('networkProxy.title'),
            isActive: _activeKey == _networkProxyKey,
            onTap: () => _expandAndOpen(_openNetworkProxy),
          ),
          _buildCollapsedGlobalEntry(
            theme,
            icon: Icons.tune,
            tooltip: tr('testConfigCenter'),
            isActive: _activeKey == _testConfigKey,
            onTap: () => _expandAndOpen(_openTestConfig),
          ),
          _buildCollapsedGlobalEntry(
            theme,
            icon: Icons.smartphone,
            tooltip: tr('emulatorSettings.title'),
            isActive: _activeKey == _emulatorKey,
            onTap: () => _expandAndOpen(_openEmulatorSettings),
          ),
          _buildCollapsedGlobalEntry(
            theme,
            icon: Icons.settings,
            tooltip: tr('settings.title'),
            isActive: _activeKey == _settingsKey,
            onTap: () => _expandAndOpen(_openSettings),
          ),
          _buildCollapsedGlobalEntry(
            theme,
            icon: Icons.terminal,
            tooltip: tr('backendLogs'),
            isActive: _activeKey == _backendLogKey,
            onTap: () => _expandAndOpen(_openBackendLogs),
          ),
        ],
      ),
    );
  }

  // Click a device icon while sidebar is collapsed: expand sidebar and ensure
  // the device is in the expanded set, in a single setState + single
  // _persistState (previously each helper triggered its own — two DB writes
  // per tap, plus a brief inconsistent intermediate frame).
  void _collapsedDeviceTap(String serial) {
    final firstPage = _expandedSerials.isEmpty ? _defaultPageFor(serial) : null;
    if (firstPage != null) {
      setState(() => _sidebarCollapsed = false);
      _navigateTo(serial, firstPage);
      return;
    }
    setState(() {
      _sidebarCollapsed = false;
      _expandedSerials.add(serial); // Set.add is no-op if already present.
    });
    _persistState();
  }

  // Click a global entry while sidebar is collapsed: expand sidebar and open
  // the target page in a single persist (collapsed=false + activeKey together).
  VoidCallback _expandAndOpen(VoidCallback openFn) {
    return () {
      if (_sidebarCollapsed) {
        setState(() => _sidebarCollapsed = false);
      }
      openFn(); // openFn does its own setState(_activeKey); Flutter coalesces
      _persistState();
    };
  }

  Widget _buildCollapsedGlobalEntry(
    ThemeData theme, {
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    bool isActive = false,
  }) {
    return Tooltip(
      message: tooltip,
      preferBelow: false,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
        child: Material(
          color: isActive
              ? theme.colorScheme.primary.withValues(alpha: 0.14)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.sm),
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: Icon(
                icon,
                size: 19,
                color: isActive
                    ? theme.colorScheme.primary
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
        ),
      ),
    );
  }

  /// Section header for sidebar zones.
  Widget _buildSectionHeader(
    ThemeData theme, {
    required String title,
    String? subtitle,
    List<Widget>? actions,
  }) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(
          AppSpacing.md, AppSpacing.sm, AppSpacing.sm, AppSpacing.xs),
      child: Row(
        children: [
          Text(
            title,
            style: TextStyle(
              fontSize: AppFontSize.xs,
              fontWeight: FontWeight.w600,
              letterSpacing: 0.5,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (subtitle != null) ...[
            const SizedBox(width: AppSpacing.xs),
            Container(
              padding:
                  const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
              decoration: BoxDecoration(
                color: theme.colorScheme.primary.withAlpha(30),
                borderRadius: BorderRadius.circular(AppRadius.full),
              ),
              child: Text(
                subtitle,
                style: TextStyle(
                  fontSize: AppFontSize.xs,
                  color: theme.colorScheme.primary,
                ),
              ),
            ),
          ],
          const Spacer(),
          if (actions != null) ...actions,
        ],
      ),
    );
  }

  Widget _buildIconAction(
    ThemeData theme, {
    required IconData icon,
    required String tooltip,
    required VoidCallback onTap,
    Color? color,
  }) {
    final fg = color ?? theme.colorScheme.onSurfaceVariant;
    return Tooltip(
      message: tooltip,
      child: InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Icon(icon, size: 16, color: fg),
        ),
      ),
    );
  }

  Widget _buildSidebar(
    BuildContext context,
    List<SavedDevice> devices,
    bool online,
    double sidebarWidth,
  ) {
    final theme = Theme.of(context);
    final deviceProvider = context.read<DeviceProvider>();
    final api = context.read<ApiClient>();

    return Container(
      width: sidebarWidth,
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(right: BorderSide(color: theme.dividerColor)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _buildHeader(theme),
          const Divider(height: 1),
          _buildSectionHeader(
            theme,
            title: tr('devices'),
            subtitle: devices.isNotEmpty ? '${devices.length}' : null,
            actions: [
              _buildIconAction(theme,
                  icon: Icons.sync,
                  tooltip: tr('refresh'),
                  onTap: () => deviceProvider.refresh(api)),
              _buildIconAction(theme,
                  icon: Icons.wifi_tethering,
                  tooltip: tr('wirelessAdb'),
                  onTap: _showWirelessAdbDialog),
              if (widget.onRestart != null)
                _buildIconAction(theme,
                    icon: Icons.refresh,
                    tooltip: tr('restart'),
                    onTap: () {
                      widget.onRestart!();
                      _clearAllState();
                    }),
              if (widget.onShutdown != null)
                _buildIconAction(theme,
                    icon: Icons.power_settings_new,
                    tooltip: tr('shutdown'),
                    color: theme.colorScheme.error,
                    onTap: () => _confirmShutdown(context)),
            ],
          ),
          Expanded(
            child: _DeviceTreeArea(
              expandedSerials: _expandedSerials,
              activeDeviceSerials: {
                for (final entry in _screens.entries)
                  if (entry.value.serial != null) entry.value.serial!,
              },
              activeKey: _activeKey,
              onToggleExpand: _toggleExpand,
              onRemoveDevice: _removeDevice,
              onNavigateTo: _navigateTo,
            ),
          ),
          const Divider(height: 1),
          _buildSectionHeader(
            theme,
            title: tr('tools'),
          ),
          _buildGlobalEntry(
            theme,
            keyName: _networkProxyKey,
            icon: Icons.wifi_tethering,
            label: tr('networkProxy.title'),
            badge: 'MITM',
            extraBadge: 'BETA',
            onTap: _openNetworkProxy,
          ),
          _buildGlobalEntry(
            theme,
            keyName: _testConfigKey,
            icon: Icons.tune,
            label: tr('testConfigCenter'),
            badge: tr('config'),
            onTap: _openTestConfig,
          ),
          _buildGlobalEntry(
            theme,
            keyName: _emulatorKey,
            icon: Icons.smartphone,
            label: tr('emulatorSettings.title'),
            badge: 'Android',
            extraBadge: 'BETA',
            onTap: _openEmulatorSettings,
          ),
          _buildGlobalEntry(
            theme,
            keyName: _settingsKey,
            icon: Icons.settings,
            label: tr('settings.title'),
            badge: 'Settings',
            onTap: _openSettings,
          ),
          _buildGlobalEntry(
            theme,
            keyName: _backendLogKey,
            icon: Icons.terminal,
            label: tr('backendLogs'),
            badge: 'Go',
            onTap: _openBackendLogs,
          ),
          const SizedBox(height: AppSpacing.sm),
        ],
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final isDark = theme.brightness == Brightness.dark;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 10, 10),
      child: Row(
        children: [
          Container(
            width: 26,
            height: 26,
            decoration: BoxDecoration(
              color: theme.colorScheme.primary.withValues(alpha: 0.14),
              borderRadius: BorderRadius.circular(AppRadius.sm),
              border: Border.all(
                color: theme.colorScheme.primary.withValues(alpha: 0.3),
              ),
            ),
            child: Icon(Icons.adb, size: 16, color: theme.colorScheme.primary),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              'ADB Tool',
              style: theme.textTheme.titleSmall?.copyWith(
                fontWeight: FontWeight.w700,
                letterSpacing: 0.2,
              ),
              overflow: TextOverflow.ellipsis,
              maxLines: 1,
            ),
          ),
          Tooltip(
            message: tr('theme'),
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: () => context.read<ThemeProvider>().toggle(),
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: Icon(
                  isDark ? Icons.light_mode_outlined : Icons.dark_mode_outlined,
                  size: 16,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          Tooltip(
            message: 'EN / 中文',
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: () => context.read<LocaleProvider>().toggle(),
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
                decoration: BoxDecoration(
                  color: theme.colorScheme.surfaceContainerHighest
                      .withValues(alpha: 0.6),
                  border: Border.all(color: theme.dividerColor),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                ),
                child: Text(
                  context.read<LocaleProvider>().currentLang == 'zh'
                      ? 'EN'
                      : '文',
                  style: TextStyle(
                    fontSize: AppFontSize.sm,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ),
          const SizedBox(width: 2),
          Tooltip(
            message: tr('collapseSidebar'),
            child: InkWell(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              onTap: _toggleSidebarCollapsed,
              child: Padding(
                padding: const EdgeInsets.all(5),
                child: Icon(
                  Icons.chevron_left,
                  size: 17,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildOfflineBanner(BuildContext context) {
    final theme = Theme.of(context);
    final api = context.read<ApiClient>();
    final deviceProvider = context.read<DeviceProvider>();

    return MaterialBanner(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      backgroundColor: theme.colorScheme.errorContainer,
      leading: Icon(Icons.cloud_off, color: theme.colorScheme.onErrorContainer),
      content: Text(
        tr('backendOffline'),
        style: TextStyle(
          fontSize: 12,
          color: theme.colorScheme.onErrorContainer,
        ),
      ),
      actions: [
        if (widget.onRestart != null)
          TextButton(
            onPressed: () {
              widget.onRestart!();
              _clearAllState();
            },
            child: Text(tr('restart'),
                style: TextStyle(
                    fontSize: 12, color: theme.colorScheme.onErrorContainer)),
          ),
        TextButton(
          onPressed: () => deviceProvider.refresh(api),
          child: Text(tr('refresh'),
              style: TextStyle(
                  fontSize: 12, color: theme.colorScheme.onErrorContainer)),
        ),
      ],
    );
  }

  /// Warning (not error) banner for DB persistence failures. Backend is
  /// healthy, so this is rendered in amber instead of red and offers a
  /// Copy button so the user can paste the actual error to share/grep.
  Widget _buildDbErrorBanner(BuildContext context, String error) {
    final theme = Theme.of(context);
    final fg = theme.colorScheme.onErrorContainer;
    return MaterialBanner(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      backgroundColor: const Color(0xFFFFE0B2), // amber 100 — distinct from red
      leading: Icon(Icons.warning_amber_rounded, color: fg),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 96),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                tr('dbErrorTitle'),
                style: TextStyle(
                    fontSize: 12, fontWeight: FontWeight.w600, color: fg),
              ),
              const SizedBox(height: 2),
              Text(
                tr('dbErrorBody', {'error': error}),
                style: TextStyle(fontSize: 11, color: fg),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () async {
            await Clipboard.setData(ClipboardData(text: error));
            if (!context.mounted) return;
            ScaffoldMessenger.of(context).showSnackBar(
              SnackBar(
                content: Text(tr('copyError')),
                duration: const Duration(seconds: 2),
              ),
            );
          },
          child: Text(
            tr('copyError'),
            style: TextStyle(fontSize: 12, color: fg),
          ),
        ),
      ],
    );
  }

  void _clearAllState() {
    // Don't pause the device stream here — the WS will handle
    // disconnection/reconnection automatically when the backend
    // restarts. Pausing it here would permanently kill the stream
    // because nothing resumes it.
    _screens.clear();
    _expandedSerials.clear();
    _activeKey = null;
    context.read<DeviceProvider>().select(null);
  }

  Future<void> _showWirelessAdbDialog() async {
    final api = context.read<ApiClient>();
    final deviceProvider = context.read<DeviceProvider>();
    await showDialog<void>(
      context: context,
      builder: (_) =>
          WirelessAdbDialog(api: api, deviceProvider: deviceProvider),
    );
  }

  void _confirmShutdown(BuildContext context) {
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(tr('confirmShutdown')),
        content: Text(tr('shutdownHint')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx),
            child: Text(tr('cancel')),
          ),
          FilledButton(
            onPressed: () {
              Navigator.pop(ctx);
              _clearAllState();
              widget.onShutdown!();
            },
            style: FilledButton.styleFrom(
                backgroundColor: Theme.of(ctx).colorScheme.error),
            child: Text(tr('shutdown')),
          ),
        ],
      ),
    );
  }

  Widget _buildGlobalEntry(
    ThemeData theme, {
    required String keyName,
    required IconData icon,
    required String label,
    required String badge,
    String? extraBadge,
    required VoidCallback onTap,
  }) {
    final isActive = _activeKey == keyName;
    final semantic = AppSemanticColors.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 1.5),
      child: Material(
        color: isActive
            ? theme.colorScheme.primary.withValues(alpha: 0.13)
            : Colors.transparent,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: InkWell(
          borderRadius: BorderRadius.circular(AppRadius.sm),
          onTap: onTap,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
            decoration: isActive
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(
                      color: theme.colorScheme.primary.withValues(alpha: 0.25),
                    ),
                  )
                : null,
            child: Row(
              children: [
                AnimatedContainer(
                  duration: AppDuration.fast,
                  width: 3,
                  height: isActive ? 14 : 0,
                  margin: const EdgeInsets.only(right: 7),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.primary,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                  ),
                ),
                Icon(
                  icon,
                  size: 16,
                  color: isActive
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant,
                ),
                const SizedBox(width: 9),
                Expanded(
                  child: Text(
                    label,
                    style: TextStyle(
                      fontSize: AppFontSize.body,
                      fontWeight:
                          isActive ? FontWeight.w600 : FontWeight.w500,
                      color: isActive
                          ? theme.colorScheme.primary
                          : theme.colorScheme.onSurface,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (extraBadge != null) ...[
                  Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: semantic.warning.withValues(alpha: 0.16),
                      borderRadius: BorderRadius.circular(AppRadius.xs),
                      border: Border.all(
                        color: semantic.warning.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Text(
                      extraBadge,
                      style: TextStyle(
                        fontSize: 9,
                        fontWeight: FontWeight.w700,
                        letterSpacing: 0.4,
                        color: semantic.warning,
                      ),
                    ),
                  ),
                  const SizedBox(width: 5),
                ],
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 5, vertical: 1.5),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.surfaceContainerHighest
                        .withValues(alpha: 0.75),
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                  ),
                  child: Text(
                    badge,
                    style: TextStyle(
                      fontSize: 9,
                      fontWeight: FontWeight.w500,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Sidebar list of saved devices. Split out from [_HomeScreenState] so
/// `DeviceProvider.notifyListeners()` only rebuilds *this* subtree
/// instead of the whole `HomeScreen` (which would also rebuild the
/// `IndexedStack` of per-device screens, the top toolbar, the
/// backend-log/test-config entries, etc.). On Windows the previous
/// "rebuild everything" pattern combined with rapid list-shape changes
/// (e.g. first device plugged in flipping the empty-state branch into
/// a non-empty `ListView` mid-rebuild) tripped the a11y bridge into
/// `UNREACHABLE` and crashed the app.
///
/// State owned by [_HomeScreenState] (parent) is passed in as
/// immutable inputs + callbacks; the widget itself does not hold any
/// mutable state — the consumer-driven rebuild path is enough for
/// what this widget needs to do.
class _DeviceTreeArea extends StatelessWidget {
  const _DeviceTreeArea({
    required this.expandedSerials,
    required this.activeDeviceSerials,
    required this.activeKey,
    required this.onToggleExpand,
    required this.onRemoveDevice,
    required this.onNavigateTo,
  });

  /// Stable identities (SavedDevice.serial = ro.serialno) whose
  /// function-item list is currently expanded.
  final Set<String> expandedSerials;

  /// Stable identities that own a cached screen in the right-hand
  /// `IndexedStack` — used to highlight the active device row.
  /// Derived from the parent's `_screens` map.
  final Set<String> activeDeviceSerials;

  /// The currently focused screen key (`${serial}_${item.name}`).
  /// Used to render the per-row active highlight for function items.
  final String? activeKey;

  final void Function(String serial) onToggleExpand;
  final void Function(String serial) onRemoveDevice;
  final void Function(String serial, NavItem item) onNavigateTo;

  // Static dot color helper — kept here to avoid leaking theme
  // coloring into the parent. Mirrors the original
  // _HomeScreenState._statusDotColor.
  static Color _statusDotColor(ThemeData theme, bool isConnected) =>
      isConnected ? Colors.green.shade400 : theme.colorScheme.error;

  @override
  Widget build(BuildContext context) {
    return Consumer<DeviceProvider>(
      builder: (context, deviceProvider, _) {
        final devices = deviceProvider.savedDevices;
        final theme = Theme.of(context);

        if (devices.isEmpty) {
          return Center(
            child: Padding(
              padding: const EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.phone_android,
                      size: 40,
                      color: theme.colorScheme.onSurfaceVariant.withAlpha(100)),
                  const SizedBox(height: 8),
                  Text(tr('noDevices'),
                      style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant)),
                  const SizedBox(height: 4),
                  Text(tr('noDevicesHint'),
                      style: TextStyle(
                          fontSize: 10,
                          color: theme.colorScheme.onSurfaceVariant
                              .withAlpha(150))),
                ],
              ),
            ),
          );
        }

        return ListView(
          padding: const EdgeInsets.symmetric(vertical: 4),
          // KeyedSubtree around each child: without an explicit Key,
          // Flutter falls back to position-based matching for
          // ListView's direct children. When the savedDevices list
          // changes shape (insert / remove / reorder) the lack of a
          // stable key causes the per-row element/state to drift to
          // the wrong row — on Windows that combination with rapid
          // rebuilds can trip the a11y tree into UNREACHABLE and
          // crash the app. Stable keys tie each row to its
          // SavedDevice.serial (= stable identity) so expanded /
          // active / cached-screen state stays correct.
          children: devices
              .map((d) => KeyedSubtree(
                    key: ValueKey('device-node:${d.serial}'),
                    child: _buildDeviceNode(context, d, theme),
                  ))
              .toList(),
        );
      },
    );
  }

  Widget _buildDeviceNode(
      BuildContext context, SavedDevice d, ThemeData theme) {
    final devices = context.read<DeviceProvider>();
    final isExpanded = expandedSerials.contains(d.serial);
    final hasActiveScreen = activeDeviceSerials.contains(d.serial);
    final isConnected = d.isConnected;
    final isIos = Device.isIosIdentity(d.serial);
    final pages = NavItem.sidebarPagesFor(devices.capabilitiesFor(d.serial));
    final iosTransport = isIos
        ? devices.transportSummariesFor(d.serial).firstOrNull?.type
        : null;
    // SavedDevice.serial is the stable identity (ro.serialno, e.g.
    // 'R5CT70AHPDR'); its current Wi-Fi transport (if any) lives on
    // the DeviceProvider's online list. We must NOT gate the
    // disconnect button on the serial string itself (e.g. `contains(':')`)
    // — the stable identity never contains ':' once the row is
    // upgraded past v9 migration, so the button would vanish.
    final hasWifi = devices.hasWifiTransport(d.serial);

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Material(
          color: hasActiveScreen
              ? theme.colorScheme.primaryContainer.withAlpha(80)
              : Colors.transparent,
          child: InkWell(
            onTap: pages.isEmpty ? null : () => onToggleExpand(d.serial),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                children: [
                  Icon(
                    pages.isEmpty
                        ? Icons.phone_iphone
                        : (isExpanded ? Icons.expand_more : Icons.chevron_right),
                    size: 18,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                  const SizedBox(width: 4),
                  Container(
                    width: 8,
                    height: 8,
                    decoration: BoxDecoration(
                      shape: BoxShape.circle,
                      color: _statusDotColor(theme, isConnected),
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (iosTransport != null) ...[
                    Icon(
                      switch (iosTransport) {
                        DeviceTransportType.wifi => Icons.wifi,
                        DeviceTransportType.usb => Icons.usb,
                        _ => Icons.phone_iphone,
                      },
                      size: 14,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                    const SizedBox(width: 4),
                  ],
                  Expanded(
                    child: Text(
                      d.displayName,
                      style: const TextStyle(
                          fontSize: 12, fontWeight: FontWeight.w500),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  // ConstrainedBox caps the serial so it can't push
                  // the row past available width when the sidebar is
                  // at its min (200px) and the row has
                  // sync_problem/remove/disconnect icons attached.
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 80),
                    child: Text(
                      d.serial.length > 12
                          ? '...${d.serial.substring(d.serial.length - 8)}'
                          : d.serial,
                      style: TextStyle(
                          fontSize: 9,
                          color: theme.colorScheme.onSurfaceVariant),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                  ),
                  if (!isConnected)
                    Padding(
                      padding: const EdgeInsets.only(left: 4),
                      child: Icon(
                        Icons.sync_problem,
                        size: 14,
                        color: Colors.orange.withAlpha(200),
                      ),
                    ),
                  // Remove device button (only show when disconnected)
                  if (!isConnected)
                    Tooltip(
                      message: tr('removeDevice'),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(4),
                        onTap: () => onRemoveDevice(d.serial),
                        child: const Padding(
                          padding: EdgeInsets.only(left: 4),
                          child: Icon(Icons.close, size: 14),
                        ),
                      ),
                    ),
                  // Disconnect wireless button — show only when the
                  // device currently has a live Wi-Fi transport to
                  // disconnect from. The disconnect target is the
                  // `ip:port` of that transport, not the saved PK.
                  if (isConnected && hasWifi) _disconnectButton(context, d),
                ],
              ),
            ),
          ),
        ),
        if (isExpanded)
          ...pages.map((item) => _buildFunctionItem(context, d, item, theme)),
      ],
    );
  }

  Widget _disconnectButton(BuildContext context, SavedDevice d) {
    return Tooltip(
      message: tr('disconnect'),
      child: InkWell(
        borderRadius: BorderRadius.circular(4),
        onTap: () => _disconnect(context, d),
        child: const Padding(
          padding: EdgeInsets.only(left: 4),
          child: Icon(Icons.close, size: 14),
        ),
      ),
    );
  }

  Future<void> _disconnect(BuildContext context, SavedDevice d) async {
    final api = context.read<ApiClient>();
    final deviceProvider = context.read<DeviceProvider>();

    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(tr('disconnectConfirm')),
        content: Text(tr('disconnectConfirmBody', {'name': d.displayName})),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('cancel')),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('disconnect')),
          ),
        ],
      ),
    );
    if (ok != true) return;
    // adb-wireless-disconnect takes the **Wi-Fi transport address**
    // (ip:port), not the saved device's PK (ro.serialno) and not
    // `onlineAddressFor` (which is USB-preferred and would hand back
    // a USB serial — `adb disconnect <usb-serial>` is a no-op or an
    // error). Resolve the current Wi-Fi transport explicitly.
    if (!context.mounted) return;
    final wifiTransport =
        context.read<DeviceProvider>().wifiTransportFor(d.serial);
    if (wifiTransport == null) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('disconnectFailed', {'name': d.displayName})),
          duration: const Duration(seconds: 3),
        ),
      );
      return;
    }
    final result = await api.disconnectWirelessAdb(wifiTransport.serial);
    if (!context.mounted) return;
    if (result.ok) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('disconnectSuccess', {'name': d.displayName})),
          duration: const Duration(seconds: 2),
        ),
      );
    } else {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(result.error.isNotEmpty
              ? result.error
              : tr('disconnectFailed', {'name': d.displayName})),
          duration: const Duration(seconds: 3),
        ),
      );
    }
    deviceProvider.refresh(api);
  }

  Widget _buildFunctionItem(
      BuildContext context, SavedDevice d, NavItem item, ThemeData theme) {
    final key = '${d.serial}_${item.name}';
    final c = _navConfig[item]!;
    final isActive = activeKey == key;

    return Material(
      color: isActive ? theme.colorScheme.primaryContainer : Colors.transparent,
      child: InkWell(
        onTap: () => onNavigateTo(d.serial, item),
        child: Padding(
          padding:
              const EdgeInsets.only(left: 42, right: 12, top: 6, bottom: 6),
          child: Row(
            children: [
              Icon(c.icon,
                  size: 16,
                  color: isActive
                      ? theme.colorScheme.primary
                      : theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 10),
              // Expanded with ellipsis: at min sidebar width (200px)
              // the available width is ~146px; long labels like
              // "Test Session Hub" / "Screen Mirror" would otherwise
              // overflow the row.
              Expanded(
                child: Text(
                  tr(_navConfig[item]!.label),
                  style: TextStyle(
                    fontSize: 12,
                    fontWeight: isActive ? FontWeight.w600 : FontWeight.normal,
                    color: isActive
                        ? theme.colorScheme.primary
                        : theme.colorScheme.onSurface,
                  ),
                  overflow: TextOverflow.ellipsis,
                  maxLines: 1,
                ),
              ),
              if (item == NavItem.androidCrashes)
                _CrashUnreadBadge(serial: d.serial),
            ],
          ),
        ),
      ),
    );
  }
}

class _CrashUnreadBadge extends StatelessWidget {
  final String serial;

  const _CrashUnreadBadge({required this.serial});

  @override
  Widget build(BuildContext context) {
    int unread = 0;
    try {
      unread = context.select<AndroidCrashWatcherProvider, int>(
        (w) => w.unreadCountFor(serial),
      );
    } catch (_) {
      return const SizedBox.shrink();
    }
    if (unread <= 0) return const SizedBox.shrink();
    final semantic = AppSemanticColors.of(context);
    return Container(
      margin: const EdgeInsets.only(left: 6),
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: semantic.danger,
        borderRadius: BorderRadius.circular(AppRadius.full),
      ),
      child: Text(
        unread > 99 ? '99+' : '$unread',
        style: const TextStyle(
          fontSize: 9,
          fontWeight: FontWeight.w700,
          color: Colors.white,
        ),
      ),
    );
  }
}
