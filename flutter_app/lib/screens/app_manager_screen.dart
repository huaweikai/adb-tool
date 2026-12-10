import 'package:flutter/material.dart';
import '../design/design_tokens.dart';
import '../services/drop_target.dart';
import '../models/app_package.dart';
import '../models/device.dart';
import '../services/api_client.dart';
import '../i18n.dart';
import '../widgets/loading_view.dart';
import '../widgets/error_view.dart';
import '../widgets/file_transfer.dart';
import '../widgets/offline_guard.dart';
import '../widgets/page_header_bar.dart';
import '../providers/locale_provider.dart';
import '../providers/device_provider.dart';
import 'package:provider/provider.dart';
import '../mixins/device_reconnect_mixin.dart';

class AppManagerScreen extends StatefulWidget {
  const AppManagerScreen({
    super.key,
  });

  @override
  State<AppManagerScreen> createState() => _AppManagerScreenState();
}

class _AppManagerScreenState extends State<AppManagerScreen>
    with DeviceReconnectMixin<AppManagerScreen> {
  /// Stable device identity (ro.serialno). Survives reconnects —
  /// handed to `ApiClient` directly; the API boundary resolves
  /// it to the current adb address on demand.
  String? get _selectedSerial => context.read<DeviceSerialScope>().serial;

  List<AppPackage> _allPackages = [];
  List<AppPackage> _filteredPackages = [];
  bool _loading = false;
  bool _dragOver = false;
  TransferState? _installState;
  TransferCancelToken? _installCancelToken;
  String? _error;
  bool _refreshingIcons = false;
  List<Map<String, dynamic>> _iconEntries = [];

  bool get _installing => _installState != null;
  final TextEditingController _searchCtrl = TextEditingController();

  @override
  void initState() {
    super.initState();
    _loadPackages();
    _loadCachedIcons();
  }

  Future<void> _loadCachedIcons() async {
    try {
      final db = context.read<DeviceProvider>().db;
      final rows = await db.appIconsDao.getAll();
      if (!mounted) return;
      _iconEntries = rows;
    } catch (_) {}
  }

  // ── DeviceReconnectMixin 实现 ─────────────────────────────────

  @override
  String? get reconnectSerial => _selectedSerial;

  @override
  void onDeviceReconnected() {
    if (_error != null || (_allPackages.isEmpty && !_loading)) {
      _loadPackages();
    }
  }

  Future<void> _loadPackages() async {
    if (_installing) return;
    if (_selectedSerial == null) {
      setState(() {
        _allPackages = [];
        _filteredPackages = [];
        _error = tr('selectDevice');
      });
      return;
    }
    setState(() {
      _loading = true;
      _error = null;
    });
    try {
      final pkgs = await context
          .read<ApiClient>()
          .getInstalledPackages(_selectedSerial ?? '');
      if (!mounted) return;
      setState(() {
        _allPackages = pkgs;
        _filteredPackages = pkgs;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = e.toString();
        _loading = false;
      });
    }
  }

  Future<void> _refreshIcons() async {
    if (_refreshingIcons || _installing) return;
    final serial = _selectedSerial;
    if (serial == null) return;
    setState(() => _refreshingIcons = true);
    try {
      final entries = await context.read<ApiClient>().refreshIcons(serial);
      if (!mounted) return;
      final db = context.read<DeviceProvider>().db;
      await db.appIconsDao.clear();
      for (final entry in entries) {
        final name = entry['name']?.toString() ?? '';
        final iconUrl = entry['iconUrl']?.toString() ?? '';
        if (name.isNotEmpty && iconUrl.isNotEmpty) {
          await db.appIconsDao.upsert(name, iconUrl);
        }
      }
      if (!mounted) return;
      _iconEntries = await db.appIconsDao.getAll();
      setState(() {
        _refreshingIcons = false;
      });
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('iconsRefreshed', {'count': '${entries.length}'})),
          behavior: SnackBarBehavior.floating,
        ),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _refreshingIcons = false);
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${tr('operationFailed')}: $e'),
          behavior: SnackBarBehavior.floating,
        ),
      );
    }
  }

  void _onSearch(String query) {
    if (_installing) return;
    setState(() {
      if (query.isEmpty) {
        _filteredPackages = List.from(_allPackages);
      } else {
        final q = query.toLowerCase();
        _filteredPackages = _allPackages
            .where((p) =>
                p.packageName.toLowerCase().contains(q) ||
                p.shortName.toLowerCase().contains(q))
            .toList();
      }
    });
  }

  Future<void> _clearAppData(AppPackage pkg) async {
    if (_installing) return;
    final deviceSerial = _selectedSerial;
    if (deviceSerial == null) return;
    final api = context.read<ApiClient>();
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(tr('clearData')),
        content: Text(tr('clearDataConfirm', {'pkg': pkg.packageName})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('clearData'))),
        ],
      ),
    );
    if (confirm != true) return;
    try {
      final result = await api
          .executeAdbCommand(deviceSerial, ['shell', 'pm', 'clear', pkg.packageName]);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(result.ok
                ? tr('dataCleared', {'pkg': pkg.packageName})
                : '${tr('operationFailed')}: ${result.error}')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${tr('operationFailed')}: $e')),
      );
    }
  }

  Future<void> _forceStopApp(AppPackage pkg) async {
    if (_installing) return;
    final deviceSerial = _selectedSerial;
    if (deviceSerial == null) return;
    final api = context.read<ApiClient>();
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(tr('forceStop')),
        content: Text(tr('forceStopConfirm', {'pkg': pkg.packageName})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('forceStop'))),
        ],
      ),
    );
    if (confirm != true) return;
    try {
      final result = await api.executeAdbCommand(
          deviceSerial, ['shell', 'am', 'force-stop', pkg.packageName]);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
            content: Text(result.ok
                ? tr('appForceStopped', {'pkg': pkg.packageName})
                : '${tr('operationFailed')}: ${result.error}')),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${tr('operationFailed')}: $e')),
      );
    }
  }

  Future<void> _uninstallPackage(AppPackage pkg) async {
    if (_installing) return;
    final deviceSerial = _selectedSerial;
    if (deviceSerial == null) return;
    final api = context.read<ApiClient>();
    final confirm = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Text(tr('confirmUninstall')),
        content: Text(tr('uninstallConfirm', {'pkg': pkg.packageName})),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: Text(tr('cancel'))),
          FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: Text(tr('uninstall'))),
        ],
      ),
    );
    if (confirm != true) return;

    try {
      final ok = await api.uninstallPackage(deviceSerial, pkg.packageName);
      if (!mounted) return;
      if (ok) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(tr('uninstallSuccess', {'pkg': pkg.packageName}))),
        );
        _loadPackages();
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
              content: Text(tr('uninstallFailed', {'pkg': pkg.packageName}))),
        );
      }
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('${tr('uninstallFailedMsg')}: $e')),
      );
    }
  }

  Future<void> _onDropApk(DropDoneDetails details) async {
    if (!mounted ||
        _installing ||
        !context.read<DeviceScreenActiveScope>().active) {
      return;
    }
    final deviceSerial = _selectedSerial;
    if (deviceSerial == null) return;
    final api = context.read<ApiClient>();
    if (mounted) setState(() => _dragOver = false);
    final isIos = Device.isIosIdentity(deviceSerial);
    for (final file in details.files) {
      final lower = file.name.toLowerCase();
      if (isIos ? !lower.endsWith('.ipa') : !lower.endsWith('.apk')) continue;
      final totalBytes = await file.length();
      if (!mounted ||
          _installing ||
          _selectedSerial != deviceSerial ||
          !context.read<DeviceScreenActiveScope>().active) {
        return;
      }
      final cancelToken = TransferCancelToken();
      try {
        _installCancelToken = cancelToken;
        setState(() {
          _installState = TransferState(
            mode: TransferMode.upload,
            fileName: file.name,
            sent: 0,
            total: totalBytes,
            phaseKey: 'preparing',
          );
        });
        final result = await api.installLocalPackage(
          deviceSerial,
          file.path,
          cancelToken: cancelToken,
          onProgress: (progress) {
            if (!mounted) return;
            setState(() {
              _installState = TransferState(
                mode: TransferMode.upload,
                fileName: file.name,
                sent: progress.sent,
                total: progress.total,
                phaseKey: progress.total > 0 && progress.sent >= progress.total
                    ? 'deviceInstalling'
                    : 'uploading',
              );
            });
          },
        );
        if (!mounted) return;
        _installCancelToken = null;
        setState(() => _installState = null);
        final successMsg = result.contains('已卸载')
            ? result
            : tr('installSuccess', {'name': file.name});
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(successMsg)),
        );
        _loadPackages();
      } catch (e) {
        if (!mounted) return;
        if (e is TransferCanceledException || cancelToken.canceled) {
          _installCancelToken = null;
          setState(() => _installState = null);
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(
                content: Text(tr('installCancelled', {'name': file.name}))),
          );
          break;
        }
        _installCancelToken = null;
        setState(() => _installState = null);
        _showInstallError(file.name, e.toString());
      }
    }
  }

  void _cancelInstall() {
    _installCancelToken?.cancel();
  }

  void _showInstallError(String fileName, String error) {
    final semantic = AppSemanticColors.of(context);
    final theme = Theme.of(context);
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        title: Row(children: [
          Icon(Icons.error_outline, color: semantic.danger, size: 24),
          const SizedBox(width: 8),
          Text(tr('installFailed')),
        ]),
        content: SizedBox(
          width: 400,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(fileName,
                  style: const TextStyle(fontWeight: FontWeight.w500)),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: semantic.danger.withValues(alpha: 0.1),
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(
                      color: semantic.danger.withValues(alpha: 0.3)),
                ),
                child: SelectableText(error,
                    style: TextStyle(
                        fontSize: 12, fontFamily: AppFontFamily.mono)),
              ),
              const SizedBox(height: 14),
              Text(tr('installHint'),
                  style: TextStyle(
                      fontSize: 12,
                      color: theme.colorScheme.onSurfaceVariant)),
            ],
          ),
        ),
        actions: [
          TextButton(
              onPressed: () => Navigator.pop(ctx), child: Text(tr('close'))),
        ],
      ),
    );
  }

  @override
  void dispose() {
    _installCancelToken?.cancel();
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    context.watch<DeviceSerialScope>();
    context.watch<LocaleProvider>();
    final theme = Theme.of(context);
    if (_selectedSerial == null) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.android,
                size: 48, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(height: 12),
            Text(tr('selectDeviceSidebar'),
                style: TextStyle(color: theme.colorScheme.onSurfaceVariant)),
          ],
        ),
      );
    }

    return DropTarget(
      onDragEntered: () {
        if (_installing) return;
        setState(() => _dragOver = true);
      },
      onDragExited: () {
        if (_installing) return;
        setState(() => _dragOver = false);
      },
      onDragDone: _onDropApk,
      child: OfflineGuard(
        serial: _selectedSerial!,
        child: Stack(
          children: [
            Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _buildToolbar(context),
                if (_loading)
                  const Expanded(child: LoadingView())
                else if (_error != null)
                  Expanded(
                    child: ErrorView(
                      message: _error!,
                      onRetry: _loadPackages,
                      retryLabel: tr('retry'),
                    ),
                  )
                else
                  Expanded(child: _buildPackageList(context)),
                _buildStatusBar(context),
              ],
            ),
            Positioned.fill(
              child: IgnorePointer(
                ignoring: !_dragOver,
                child: AnimatedOpacity(
                  opacity: _dragOver ? 1.0 : 0.0,
                  duration: const Duration(milliseconds: 200),
                  child: _buildDragOverlay(),
                ),
              ),
            ),
            if (_installState != null) _buildInstallingOverlay(_installState!),
          ],
        ),
      ),
    );
  }

  Widget _buildToolbar(BuildContext context) {
    return PageHeaderBar(
      children: [
        SizedBox(
          width: 300,
          child: TextField(
            controller: _searchCtrl,
            enabled: !_installing,
            onChanged: _onSearch,
            decoration: InputDecoration(
              hintText: tr('searchHint'),
              hintStyle: const TextStyle(fontSize: 12),
              prefixIcon: const Icon(Icons.search, size: 18),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 10),
              isDense: true,
            ),
            style: const TextStyle(fontSize: 12),
          ),
        ),
        FilledButton.tonal(
          onPressed: _installing ? null : _loadPackages,
          style: FilledButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            textStyle: const TextStyle(fontSize: 12),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.refresh, size: 16),
              const SizedBox(width: 4),
              Text(tr('refresh')),
            ],
          ),
        ),
        if (!(_selectedSerial != null &&
            Device.isIosIdentity(_selectedSerial!)))
          FilledButton.tonal(
            onPressed: (_refreshingIcons || _installing) ? null : _refreshIcons,
            style: FilledButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              textStyle: const TextStyle(fontSize: 12),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                _refreshingIcons
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.photo_library, size: 16),
                const SizedBox(width: 4),
                Text(tr('refreshIcons')),
              ],
            ),
          ),
      ],
    );
  }

  Widget _buildPackageList(BuildContext context) {
    final theme = Theme.of(context);
    if (_filteredPackages.isEmpty) {
      return Center(
          child: Text(tr('noApps'),
              style: TextStyle(color: theme.colorScheme.onSurfaceVariant)));
    }
    return ListView.separated(
      itemCount: _filteredPackages.length,
      separatorBuilder: (_, __) => const Divider(height: 1),
      itemBuilder: (ctx, i) => _buildPackageRow(context, _filteredPackages[i]),
    );
  }

  Widget _buildPackageRow(BuildContext context, AppPackage pkg) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final apiBase = context.read<ApiClient>().baseUrl;
    final isIos =
        _selectedSerial != null && Device.isIosIdentity(_selectedSerial!);
    final iconEntry = _iconEntries.cast<Map<String, dynamic>?>().firstWhere(
          (e) => e?['package'] == pkg.packageName,
          orElse: () => null,
        );
    final hasIcon = iconEntry != null;
    return InkWell(
      onTap: _installing ? null : () => _showPackageDetail(context, pkg),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 9),
        child: Row(
          children: [
            hasIcon
                ? ClipRRect(
                    borderRadius: BorderRadius.circular(10),
                    child: Image.network(
                      '$apiBase${iconEntry['icon_url']}',
                      width: 36,
                      height: 36,
                      fit: BoxFit.cover,
                      errorBuilder: (_, __, ___) => _buildLetterAvatar(pkg),
                    ),
                  )
                : _buildLetterAvatar(pkg),
            const SizedBox(width: 12),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    pkg.shortName,
                    style: const TextStyle(
                        fontSize: 13, fontWeight: FontWeight.w600),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    pkg.packageName,
                    style: TextStyle(
                      fontSize: 11,
                      color: theme.colorScheme.onSurfaceVariant,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                    ),
                    overflow: TextOverflow.ellipsis,
                  ),
                ],
              ),
            ),
            PopupMenuButton<String>(
              enabled: !_installing,
              onSelected: (v) {
                if (v == 'forceStop') _forceStopApp(pkg);
                if (v == 'clearData') _clearAppData(pkg);
                if (v == 'uninstall') _uninstallPackage(pkg);
              },
              itemBuilder: (ctx) => [
                if (!isIos)
                  PopupMenuItem(
                      value: 'forceStop',
                      child: Row(
                        children: [
                          Icon(Icons.stop_circle_outlined,
                              size: 18, color: semantic.warning),
                          const SizedBox(width: 8),
                          Text(tr('forceStop'),
                              style: TextStyle(color: semantic.warning))
                        ],
                      )),
                if (!isIos)
                  PopupMenuItem(
                      value: 'clearData',
                      child: Row(
                        children: [
                          Icon(Icons.cleaning_services_outlined,
                              size: 18, color: semantic.warning),
                          const SizedBox(width: 8),
                          Text(tr('clearData'),
                              style: TextStyle(color: semantic.warning))
                        ],
                      )),
                PopupMenuItem(
                    value: 'uninstall',
                    child: Row(
                      children: [
                        Icon(Icons.delete_outline,
                            size: 18, color: semantic.danger),
                        const SizedBox(width: 8),
                        Text(tr('uninstall'),
                            style: TextStyle(color: semantic.danger))
                      ],
                    )),
              ],
            ),
          ],
        ),
      ),
    );
  }

  void _showPackageDetail(BuildContext context, AppPackage pkg) {
    final semantic = AppSemanticColors.of(context);
    final isIos =
        _selectedSerial != null && Device.isIosIdentity(_selectedSerial!);
    showModalBottomSheet(
      context: context,
      builder: (ctx) => Padding(
        padding: const EdgeInsets.all(24),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(pkg.shortName, style: Theme.of(context).textTheme.titleMedium),
            const SizedBox(height: 16),
            _detailRow(ctx, tr('packageName'), pkg.packageName),
            _detailRow(ctx, tr('path'), pkg.sourceDir),
            const SizedBox(height: 24),
            if (!isIos) ...[
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _forceStopApp(pkg);
                  },
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: Text(tr('forceStop')),
                  style:
                      FilledButton.styleFrom(foregroundColor: semantic.warning),
                ),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: FilledButton.tonalIcon(
                  onPressed: () {
                    Navigator.pop(ctx);
                    _clearAppData(pkg);
                  },
                  icon: const Icon(Icons.cleaning_services_outlined, size: 18),
                  label: Text(tr('clearData')),
                  style:
                      FilledButton.styleFrom(foregroundColor: semantic.warning),
                ),
              ),
              const SizedBox(height: 10),
            ],
            SizedBox(
              width: double.infinity,
              child: FilledButton.tonalIcon(
                onPressed: () {
                  Navigator.pop(ctx);
                  _uninstallPackage(pkg);
                },
                icon: const Icon(Icons.delete_outline, size: 18),
                label: Text(tr('uninstallApp')),
                style: FilledButton.styleFrom(foregroundColor: semantic.danger),
              ),
            ),
            const SizedBox(height: 16),
          ],
        ),
      ),
    );
  }

  Widget _detailRow(BuildContext context, String label, String value) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 60,
            child: Text(label,
                style: TextStyle(
                    fontSize: 12, color: theme.colorScheme.onSurfaceVariant)),
          ),
          Expanded(
            child: Text(value,
                style: TextStyle(fontSize: 12, fontFamily: AppFontFamily.mono)),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBar(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: semantic.surfaceElevated,
        border: Border(top: BorderSide(color: semantic.borderSubtle)),
      ),
      child: Row(children: [
        Text(tr('appCount', {'count': _filteredPackages.length.toString()}),
            style: const TextStyle(fontSize: 11)),
        if (_allPackages.length != _filteredPackages.length)
          Text(tr('totalCount', {'total': _allPackages.length.toString()}),
              style: TextStyle(
                  fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
      ]),
    );
  }

  Widget _buildDragOverlay() {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        border: Border.all(color: theme.colorScheme.primary, width: 3),
      ),
      child: Container(
        color: theme.colorScheme.primary.withAlpha(30),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.file_upload,
                  size: 64, color: theme.colorScheme.primary),
              const SizedBox(height: 12),
              Text(tr('dropHintApk'),
                  style: TextStyle(
                      fontSize: 16, color: theme.colorScheme.primary)),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildInstallingOverlay(TransferState state) {
    final theme = Theme.of(context);
    final progress = state.progress;
    final percent = progress == null
        ? tr('processing')
        : '${(progress * 100).clamp(0, 100).toStringAsFixed(1)}%';
    final phaseKeyCapitalized =
        'phase${state.phaseKey[0].toUpperCase()}${state.phaseKey.substring(1)}';
    final phaseText = tr(phaseKeyCapitalized);
    return Positioned.fill(
      child: AbsorbPointer(
        absorbing: false,
        child: Container(
          color: theme.colorScheme.scrim.withAlpha(80),
          child: Center(
            child: Container(
              width: 420,
              padding: const EdgeInsets.all(20),
              decoration: BoxDecoration(
                color: theme.colorScheme.surface,
                borderRadius: BorderRadius.circular(14),
                boxShadow: [
                  BoxShadow(
                    color: Colors.black.withAlpha(40),
                    blurRadius: 24,
                    offset: const Offset(0, 12),
                  ),
                ],
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Icon(Icons.android, color: theme.colorScheme.primary),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          tr('installingApk'),
                          style: theme.textTheme.titleMedium
                              ?.copyWith(fontWeight: FontWeight.w600),
                        ),
                      ),
                      Text(percent,
                          style: TextStyle(
                              fontFamily: AppFontFamily.mono,
                              fontWeight: FontWeight.w600)),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Text(
                    state.fileName,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style:
                        TextStyle(fontFamily: AppFontFamily.mono, fontSize: 12),
                  ),
                  const SizedBox(height: 12),
                  progress == null
                      ? const LinearProgressIndicator()
                      : LinearProgressIndicator(
                          value: progress.clamp(0.0, 1.0).toDouble()),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          phaseText,
                          style: TextStyle(
                              fontSize: 12,
                              color: theme.colorScheme.onSurfaceVariant),
                        ),
                      ),
                      Text(
                        '${formatBytes(state.sent)} / ${state.total > 0 ? formatBytes(state.total) : tr('unknownSize')}',
                        style: TextStyle(
                          fontSize: 11,
                          fontFamily: AppFontFamily.mono,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    tr('installingWarning'),
                    style: TextStyle(
                        fontSize: 11,
                        color: theme.colorScheme.onSurfaceVariant),
                  ),
                  const SizedBox(height: 14),
                  Align(
                    alignment: Alignment.centerRight,
                    child: FilledButton.tonalIcon(
                      onPressed: _cancelInstall,
                      icon: const Icon(Icons.close, size: 16),
                      label: Text(tr('cancel')),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildLetterAvatar(AppPackage pkg) {
    final initials =
        pkg.shortName.isNotEmpty ? pkg.shortName[0].toUpperCase() : '?';
    final colors = [
      Colors.blue,
      Colors.green,
      Colors.orange,
      Colors.purple,
      Colors.teal,
      Colors.deepOrange,
      Colors.indigo,
      Colors.pink,
    ];
    final color = colors[pkg.packageName.hashCode.abs() % colors.length];
    return Container(
      width: 36,
      height: 36,
      decoration: BoxDecoration(
        color: color.withAlpha(40),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Center(
        child: Text(initials,
            style: TextStyle(
                fontSize: 16,
                fontWeight: FontWeight.w600,
                color: color)),
      ),
    );
  }
}
