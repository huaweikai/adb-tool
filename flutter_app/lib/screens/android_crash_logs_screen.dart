import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/android_crash.dart';
import '../providers/android_crash_watcher_provider.dart';
import '../providers/device_provider.dart'
    show DeviceSerialScope, DeviceScreenActiveScope;
import '../providers/locale_provider.dart';
import '../services/api_client.dart';
import '../widgets/empty_state.dart';
import '../widgets/page_header_bar.dart';

enum _CrashDetailTab { fullLog, stackOnly }

class AndroidCrashLogsScreen extends StatefulWidget {
  const AndroidCrashLogsScreen({super.key});

  @override
  State<AndroidCrashLogsScreen> createState() => _AndroidCrashLogsScreenState();
}

class _AndroidCrashLogsScreenState extends State<AndroidCrashLogsScreen> {
  final TextEditingController _searchController = TextEditingController();
  StreamSubscription<String>? _updatedSub;

  String? _selectedId;
  String? _loadedDetailId;
  String? _detailContent;
  String _detailLogPath = '';
  bool _loadingDetail = false;
  bool _busy = false;
  double _listWidth = 340;
  AndroidCrashKind? _kindFilter;
  String _searchQuery = '';
  _CrashDetailTab _detailTab = _CrashDetailTab.fullLog;

  // Memoize syntax-highlighted TextSpan so unrelated rebuilds don't re-split
  // and re-match hundreds of log lines on the UI thread.
  String? _cachedSpanText;
  String? _cachedSpanPackage;
  Brightness? _cachedSpanBrightness;
  TextSpan? _cachedLogSpan;

  @override
  void initState() {
    super.initState();
    _searchController.addListener(() {
      final next = _searchController.text.trim().toLowerCase();
      if (next != _searchQuery) {
        setState(() => _searchQuery = next);
      }
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final watcher = context.read<AndroidCrashWatcherProvider>();
    _updatedSub ??= watcher.onCrashUpdated.listen((updatedId) {
      if (!mounted || updatedId != _selectedId) return;
      final current = watcher.crashes.where((c) => c.id == updatedId).firstOrNull;
      if (current != null) {
        _loadDetail(current, force: true);
      }
    });

    final serial = context.read<DeviceSerialScope>().serial;
    bool isActive = true;
    try {
      isActive = context.read<DeviceScreenActiveScope>().active;
    } catch (_) {
      // Standalone widget tests may mount this screen without HomeScreen's scope.
    }
    if (isActive && serial != null && serial.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.read<AndroidCrashWatcherProvider>().markReadFor(serial);
      });
    }
  }

  @override
  void dispose() {
    _updatedSub?.cancel();
    _searchController.dispose();
    super.dispose();
  }

  Future<void> _loadDetail(AndroidCrashRecord record, {bool force = false}) async {
    if (!force && _loadedDetailId == record.id && _detailContent != null) return;
    setState(() {
      if (_selectedId != record.id) {
        _detailLogPath = '';
      }
      _selectedId = record.id;
      _loadingDetail = true;
    });
    try {
      final api = context.read<ApiClient>();
      final detail = await api.getAndroidCrashDetail(record.id);
      if (!mounted || _selectedId != record.id) return;
      setState(() {
        _loadedDetailId = record.id;
        _detailContent =
            detail.content.isNotEmpty ? detail.content : record.stackTrace;
        _detailLogPath = detail.logPath;
        _loadingDetail = false;
      });
    } catch (_) {
      if (!mounted || _selectedId != record.id) return;
      setState(() {
        _loadedDetailId = record.id;
        _detailContent = record.stackTrace;
        _detailLogPath = '';
        _loadingDetail = false;
      });
    }
  }

  void _selectRecord(AndroidCrashRecord record) {
    if (_selectedId == record.id && _loadedDetailId == record.id) return;
    _loadDetail(record);
  }

  Color _kindColor(
    AndroidCrashKind kind,
    AppSemanticColors semantic,
    ThemeData theme,
  ) {
    switch (kind) {
      case AndroidCrashKind.crash:
        return semantic.danger;
      case AndroidCrashKind.anr:
        return semantic.warning;
      case AndroidCrashKind.native:
        return theme.colorScheme.tertiary;
    }
  }

  String _formatTime(DateTime dt) {
    final y = dt.year.toString().padLeft(4, '0');
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm:$ss';
  }

  String _formatShortTime(DateTime dt) {
    final m = dt.month.toString().padLeft(2, '0');
    final d = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mm = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    return '$m-$d $hh:$mm:$ss';
  }

  String _activeViewText(AndroidCrashRecord record) {
    if (_detailTab == _CrashDetailTab.stackOnly) {
      return record.stackTrace.isNotEmpty ? record.stackTrace : record.summary;
    }
    final full = (_loadedDetailId == record.id && _detailContent != null)
        ? _detailContent!
        : record.stackTrace;
    return full.isNotEmpty ? full : record.summary;
  }

  Future<void> _copyLog(AndroidCrashRecord record) async {
    await Clipboard.setData(ClipboardData(text: _activeViewText(record)));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(tr('androidCrash.copied')),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  Future<void> _revealPath(String path, {bool isDirectory = false}) async {
    if (path.isEmpty) return;
    try {
      if (Platform.isWindows) {
        if (isDirectory) {
          await Process.run('explorer', [path]);
        } else {
          await Process.run('explorer', ['/select,', path]);
        }
      } else if (Platform.isMacOS) {
        if (isDirectory) {
          await Process.run('open', [path]);
        } else {
          await Process.run('open', ['-R', path]);
        }
      }
    } catch (_) {}
  }

  Future<void> _exportLog(AndroidCrashRecord record) async {
    if (_busy) return;
    final api = context.read<ApiClient>();
    setState(() => _busy = true);
    try {
      final suggested =
          record.logFile.isNotEmpty ? record.logFile : '${record.id}.log';
      final location = await getSaveLocation(suggestedName: suggested);
      if (location == null) return;

      Uint8List bytes;
      try {
        bytes = await api.downloadAndroidCrashLog(record.id);
      } catch (_) {
        final fallback =
            (_loadedDetailId == record.id && _detailContent != null)
                ? _detailContent!
                : record.stackTrace;
        bytes = Uint8List.fromList(utf8.encode(fallback));
      }
      await File(location.path).writeAsBytes(bytes);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(tr('androidCrash.exported', {'path': location.path})),
          duration: const Duration(seconds: 3),
        ),
      );
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('${tr('exportFailed')}: $e'),
          duration: const Duration(seconds: 3),
        ),
      );
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _deleteCrash(AndroidCrashRecord record) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('delete')),
        content: Text(tr('androidCrash.deleteConfirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('delete')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await context.read<AndroidCrashWatcherProvider>().deleteCrash(record.id);
      if (!mounted) return;
      if (_selectedId == record.id) {
        setState(() {
          _selectedId = null;
          _loadedDetailId = null;
          _detailContent = null;
          _detailLogPath = '';
        });
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _clearAll(String? serial) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(tr('androidCrash.clearAll')),
        content: Text(tr('androidCrash.clearConfirm')),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: Text(tr('cancel')),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: Text(tr('confirm')),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await context
          .read<AndroidCrashWatcherProvider>()
          .clearCrashes(serial: serial);
      if (!mounted) return;
      setState(() {
        _selectedId = null;
        _loadedDetailId = null;
        _detailContent = null;
        _detailLogPath = '';
      });
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  List<AndroidCrashRecord> _applyFilters(List<AndroidCrashRecord> all) {
    return all.where((c) {
      if (_kindFilter != null && c.type != _kindFilter) return false;
      if (_searchQuery.isEmpty) return true;
      return c.packageName.toLowerCase().contains(_searchQuery) ||
          c.summary.toLowerCase().contains(_searchQuery) ||
          c.stackTrace.toLowerCase().contains(_searchQuery) ||
          c.logFile.toLowerCase().contains(_searchQuery);
    }).toList();
  }

  @override
  Widget build(BuildContext context) {
    context.watch<LocaleProvider>();
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final serial = context.watch<DeviceSerialScope>().serial ?? '';
    final watcher = context.watch<AndroidCrashWatcherProvider>();
    final allCrashes = watcher.crashesFor(serial);
    final crashes = _applyFilters(allCrashes);

    bool isActive = true;
    try {
      isActive = context.watch<DeviceScreenActiveScope>().active;
    } catch (_) {}
    if (isActive && serial.isNotEmpty && watcher.unreadCountFor(serial) > 0) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        context.read<AndroidCrashWatcherProvider>().markReadFor(serial);
      });
    }

    AndroidCrashRecord? selected;
    if (crashes.isNotEmpty) {
      selected = crashes.where((c) => c.id == _selectedId).firstOrNull ??
          crashes.first;
      if (_selectedId != selected.id) {
        final target = selected;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted) return;
          _loadDetail(target);
        });
      }
    }

    return Column(
      children: [
        PageHeaderBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                Icons.bug_report_outlined,
                size: 18,
                color: allCrashes.isNotEmpty
                    ? semantic.danger
                    : theme.colorScheme.primary,
              ),
              const SizedBox(width: AppSpacing.sm),
              Text(
                tr('androidCrash.title'),
                style: const TextStyle(
                  fontSize: AppFontSize.title,
                  fontWeight: FontWeight.w600,
                ),
              ),
              const SizedBox(width: AppSpacing.sm),
              StatusPill(
                label: '${allCrashes.length}',
                color: allCrashes.isNotEmpty
                    ? semantic.danger
                    : theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
          children: [
            FilterChip(
              label: Text(
                tr('androidCrash.autoWatch'),
                style: const TextStyle(fontSize: AppFontSize.body),
              ),
              selected: watcher.enabled,
              visualDensity: VisualDensity.compact,
              onSelected: (value) => watcher.setEnabled(value),
            ),
            FilterChip(
              label: Text(
                tr('androidCrash.toastNotify'),
                style: const TextStyle(fontSize: AppFontSize.body),
              ),
              selected: watcher.toastEnabled,
              visualDensity: VisualDensity.compact,
              onSelected: (value) => watcher.setToastEnabled(value),
            ),
            if (watcher.storageDir.isNotEmpty)
              IconButton(
                icon: const Icon(Icons.folder_open_outlined, size: 18),
                tooltip: tr('androidCrash.openFolder'),
                visualDensity: VisualDensity.compact,
                onPressed: () =>
                    _revealPath(watcher.storageDir, isDirectory: true),
              ),
            IconButton(
              icon: const Icon(Icons.refresh, size: 18),
              tooltip: tr('refresh'),
              visualDensity: VisualDensity.compact,
              onPressed: watcher.loading ? null : () => watcher.refresh(),
            ),
            OutlinedButton.icon(
              onPressed: allCrashes.isEmpty || _busy
                  ? null
                  : () => _clearAll(serial.isEmpty ? null : serial),
              icon: const Icon(Icons.delete_sweep_outlined, size: 16),
              label: Text(tr('androidCrash.clearAll')),
              style: OutlinedButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.md,
                  vertical: AppSpacing.sm,
                ),
              ),
            ),
          ],
        ),
        _buildStatusStrip(theme, semantic, watcher),
        Expanded(
          child: allCrashes.isEmpty
              ? EmptyState(
                  icon: Icons.verified_user_outlined,
                  title: tr('androidCrash.emptyTitle'),
                  subtitle: tr('androidCrash.emptySubtitle'),
                )
              : LayoutBuilder(
                  builder: (context, constraints) {
                    final maxLeft =
                        (constraints.maxWidth * 0.55).clamp(240.0, 480.0);
                    final leftWidth = _listWidth.clamp(240.0, maxLeft);
                    return Row(
                      children: [
                        SizedBox(
                          width: leftWidth,
                          child: Column(
                            children: [
                              _buildLeftFilterBar(theme, semantic, allCrashes),
                              Expanded(
                                child: crashes.isEmpty
                                    ? Center(
                                        child: Text(
                                          tr('androidCrash.noMatch'),
                                          style: TextStyle(
                                            fontSize: AppFontSize.body,
                                            color: theme
                                                .colorScheme.onSurfaceVariant,
                                          ),
                                        ),
                                      )
                                    : _buildCrashList(
                                        theme,
                                        semantic,
                                        crashes,
                                        selected,
                                      ),
                              ),
                            ],
                          ),
                        ),
                        MouseRegion(
                          cursor: SystemMouseCursors.resizeLeftRight,
                          child: GestureDetector(
                            behavior: HitTestBehavior.translucent,
                            onHorizontalDragUpdate: (details) {
                              setState(() {
                                _listWidth = (_listWidth + details.delta.dx)
                                    .clamp(240.0, maxLeft);
                              });
                            },
                            child: Container(
                              width: 6,
                              color: Colors.transparent,
                              child: Center(
                                child: Container(
                                  width: 1,
                                  color: semantic.borderSubtle,
                                ),
                              ),
                            ),
                          ),
                        ),
                        Expanded(
                          child: selected == null
                              ? Center(
                                  child: Text(
                                    tr('androidCrash.selectItem'),
                                    style: TextStyle(
                                      color: theme.colorScheme.onSurfaceVariant,
                                      fontSize: AppFontSize.body,
                                    ),
                                  ),
                                )
                              : _buildDetailPane(theme, semantic, selected),
                        ),
                      ],
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildStatusStrip(
    ThemeData theme,
    AppSemanticColors semantic,
    AndroidCrashWatcherProvider watcher,
  ) {
    final active = watcher.enabled;
    final color =
        active ? semantic.success : theme.colorScheme.onSurfaceVariant;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.lg,
        vertical: 6,
      ),
      decoration: BoxDecoration(
        color: semantic.surfaceSubtle,
        border: Border(bottom: BorderSide(color: semantic.borderSubtle)),
      ),
      child: Row(
        children: [
          Container(
            width: 7,
            height: 7,
            decoration: BoxDecoration(
              color: color,
              shape: BoxShape.circle,
            ),
          ),
          const SizedBox(width: AppSpacing.sm),
          Expanded(
            child: Text(
              active
                  ? tr('androidCrash.watchingHint')
                  : tr('androidCrash.pausedHint'),
              style: TextStyle(
                fontSize: AppFontSize.md,
                color: theme.colorScheme.onSurfaceVariant,
              ),
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (watcher.loading)
            const SizedBox(
              width: 12,
              height: 12,
              child: CircularProgressIndicator(strokeWidth: 1.8),
            ),
        ],
      ),
    );
  }

  Widget _buildLeftFilterBar(
    ThemeData theme,
    AppSemanticColors semantic,
    List<AndroidCrashRecord> allCrashes,
  ) {
    final crashCount =
        allCrashes.where((c) => c.type == AndroidCrashKind.crash).length;
    final anrCount =
        allCrashes.where((c) => c.type == AndroidCrashKind.anr).length;
    final nativeCount =
        allCrashes.where((c) => c.type == AndroidCrashKind.native).length;

    Widget chip(String label, AndroidCrashKind? kind, Color color, int count) {
      final selected = _kindFilter == kind;
      return InkWell(
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: () => setState(() => _kindFilter = kind),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
          decoration: BoxDecoration(
            color: selected
                ? color.withValues(alpha: 0.18)
                : semantic.surfaceElevated,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(
              color: selected ? color : semantic.borderSubtle,
            ),
          ),
          child: Text(
            '$label $count',
            style: TextStyle(
              fontSize: AppFontSize.sm,
              fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
              color: selected ? color : theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.sm,
        AppSpacing.sm,
        AppSpacing.sm,
        AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: semantic.surfaceSubtle,
        border: Border(bottom: BorderSide(color: semantic.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SizedBox(
            height: 30,
            child: TextField(
              controller: _searchController,
              style: const TextStyle(fontSize: AppFontSize.body),
              decoration: InputDecoration(
                isDense: true,
                hintText: tr('androidCrash.searchHint'),
                hintStyle: TextStyle(
                  fontSize: AppFontSize.md,
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                prefixIcon: const Icon(Icons.search, size: 15),
                prefixIconConstraints: const BoxConstraints(minWidth: 30),
                suffixIcon: _searchQuery.isNotEmpty
                    ? IconButton(
                        icon: const Icon(Icons.close, size: 14),
                        padding: EdgeInsets.zero,
                        constraints: const BoxConstraints(minWidth: 26),
                        onPressed: () => _searchController.clear(),
                      )
                    : null,
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.sm,
                  vertical: 6,
                ),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  borderSide: BorderSide(color: semantic.borderSubtle),
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 5,
            runSpacing: 4,
            children: [
              chip(
                tr('androidCrash.filterAll'),
                null,
                theme.colorScheme.primary,
                allCrashes.length,
              ),
              if (crashCount > 0)
                chip('CRASH', AndroidCrashKind.crash, semantic.danger,
                    crashCount),
              if (anrCount > 0)
                chip('ANR', AndroidCrashKind.anr, semantic.warning, anrCount),
              if (nativeCount > 0)
                chip('NATIVE', AndroidCrashKind.native,
                    theme.colorScheme.tertiary, nativeCount),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildCrashList(
    ThemeData theme,
    AppSemanticColors semantic,
    List<AndroidCrashRecord> crashes,
    AndroidCrashRecord? selected,
  ) {
    return ListView.separated(
      padding: const EdgeInsets.all(AppSpacing.sm),
      itemCount: crashes.length,
      separatorBuilder: (_, __) => const SizedBox(height: 6),
      itemBuilder: (context, index) {
        final item = crashes[index];
        final isSelected = selected?.id == item.id;
        final kindColor = _kindColor(item.type, semantic, theme);
        final pkgLabel = item.packageName.isNotEmpty
            ? item.packageName
            : tr('androidCrash.unknownPackage');
        final appFrame = item.primaryAppFrame;

        return Material(
          color: isSelected
              ? theme.colorScheme.primary.withValues(alpha: 0.10)
              : semantic.surfaceElevated,
          borderRadius: BorderRadius.circular(AppRadius.md),
          child: InkWell(
            borderRadius: BorderRadius.circular(AppRadius.md),
            onTap: () => _selectRecord(item),
            child: Container(
              padding: const EdgeInsets.all(AppSpacing.md),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: isSelected
                      ? theme.colorScheme.primary
                      : semantic.borderSubtle,
                  width: isSelected ? 1.5 : 1,
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      StatusPill(
                        label: item.type.badgeLabel,
                        color: kindColor,
                      ),
                      const SizedBox(width: AppSpacing.sm),
                      Expanded(
                        child: Text(
                          _formatShortTime(item.detectedAt),
                          textAlign: TextAlign.right,
                          style: TextStyle(
                            fontSize: AppFontSize.sm,
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Text(
                    pkgLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppFontSize.body,
                      fontWeight: FontWeight.w600,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  if (item.summary.isNotEmpty) ...[
                    const SizedBox(height: 4),
                    Text(
                      item.summary,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: AppFontSize.md,
                        color: theme.colorScheme.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                  if (appFrame != null) ...[
                    const SizedBox(height: 5),
                    Row(
                      children: [
                        Icon(
                          Icons.code,
                          size: 12,
                          color: theme.colorScheme.primary,
                        ),
                        const SizedBox(width: 4),
                        Expanded(
                          child: Text(
                            appFrame,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: AppFontSize.sm,
                              fontFamily: AppFontFamily.mono,
                              fontFamilyFallback: AppFontFamily.monoFallback,
                              fontWeight: FontWeight.w600,
                              color: theme.colorScheme.primary,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
        );
      },
    );
  }

  Widget _buildDetailPane(
    ThemeData theme,
    AppSemanticColors semantic,
    AndroidCrashRecord record,
  ) {
    final kindColor = _kindColor(record.type, semantic, theme);
    final pkgLabel = record.packageName.isNotEmpty
        ? record.packageName
        : tr('androidCrash.unknownPackage');
    final appFrame = record.primaryAppFrame;
    final viewText = _activeViewText(record);
    final hasContext = (_loadedDetailId == record.id && _detailContent != null) &&
        _detailContent!.contains('--- Recent Logcat Context ---');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Container(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.lg,
            vertical: AppSpacing.md,
          ),
          decoration: BoxDecoration(
            color: semantic.surfaceElevated,
            border: Border(bottom: BorderSide(color: semantic.borderSubtle)),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: AppSpacing.sm,
                runSpacing: AppSpacing.sm,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  StatusPill(label: record.type.badgeLabel, color: kindColor),
                  SelectableText(
                    pkgLabel,
                    style: TextStyle(
                      fontSize: AppFontSize.title,
                      fontWeight: FontWeight.w600,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                    ),
                  ),
                  if (appFrame != null)
                    StatusPill(
                      label: appFrame,
                      color: theme.colorScheme.primary,
                      icon: Icons.code,
                    ),
                  OutlinedButton.icon(
                    onPressed: () => _copyLog(record),
                    icon: const Icon(Icons.copy, size: 14),
                    label: Text(tr('androidCrash.copyStack')),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  OutlinedButton.icon(
                    onPressed: _busy ? null : () => _exportLog(record),
                    icon: const Icon(Icons.download_outlined, size: 14),
                    label: Text(tr('androidCrash.exportLog')),
                    style: OutlinedButton.styleFrom(
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                  if (_detailLogPath.isNotEmpty)
                    OutlinedButton.icon(
                      onPressed: () => _revealPath(_detailLogPath),
                      icon: const Icon(Icons.folder_open_outlined, size: 14),
                      label: Text(tr('androidCrash.revealFile')),
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  IconButton(
                    icon: Icon(
                      Icons.delete_outline,
                      size: 18,
                      color: semantic.danger,
                    ),
                    tooltip: tr('delete'),
                    visualDensity: VisualDensity.compact,
                    onPressed: _busy ? null : () => _deleteCrash(record),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.sm),
              Wrap(
                spacing: AppSpacing.md,
                runSpacing: 6,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  ChoiceChip(
                    label: Text(
                      tr('androidCrash.tabFullLog'),
                      style: const TextStyle(fontSize: AppFontSize.md),
                    ),
                    selected: _detailTab == _CrashDetailTab.fullLog,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) =>
                        setState(() => _detailTab = _CrashDetailTab.fullLog),
                  ),
                  ChoiceChip(
                    label: Text(
                      tr('androidCrash.tabStack'),
                      style: const TextStyle(fontSize: AppFontSize.md),
                    ),
                    selected: _detailTab == _CrashDetailTab.stackOnly,
                    visualDensity: VisualDensity.compact,
                    onSelected: (_) =>
                        setState(() => _detailTab = _CrashDetailTab.stackOnly),
                  ),
                  if (hasContext)
                    StatusPill(
                      label: tr('androidCrash.contextReady'),
                      color: semantic.success,
                      showDot: true,
                    ),
                  Text(
                    _formatTime(record.detectedAt),
                    style: TextStyle(
                      fontSize: AppFontSize.md,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  if (record.logFile.isNotEmpty)
                    Text(
                      '${tr('androidCrash.logFile')}: ${record.logFile}',
                      style: TextStyle(
                        fontSize: AppFontSize.md,
                        fontFamily: AppFontFamily.mono,
                        fontFamilyFallback: AppFontFamily.monoFallback,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                ],
              ),
            ],
          ),
        ),
        if (_loadingDetail) const LinearProgressIndicator(minHeight: 2),
        Expanded(
          child: Container(
            color: semantic.surfaceSubtle,
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(AppSpacing.lg),
              child: SelectableText.rich(
                _buildHighlightedLogSpan(
                  viewText,
                  record.packageName,
                  theme,
                  semantic,
                ),
                style: TextStyle(
                  fontSize: AppFontSize.body,
                  height: 1.55,
                  fontFamily: AppFontFamily.mono,
                  fontFamilyFallback: AppFontFamily.monoFallback,
                  color: theme.colorScheme.onSurface,
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }

  TextSpan _buildHighlightedLogSpan(
    String text,
    String packageName,
    ThemeData theme,
    AppSemanticColors semantic,
  ) {
    if (_cachedLogSpan != null &&
        _cachedSpanText == text &&
        _cachedSpanPackage == packageName &&
        _cachedSpanBrightness == theme.brightness) {
      return _cachedLogSpan!;
    }
    final lines = text.split('\n');
    final spans = <TextSpan>[];
    final appFrameMarker = packageName.isNotEmpty ? 'at $packageName.' : '';
    bool inContextSection = false;

    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      final suffix = i == lines.length - 1 ? '' : '\n';
      final trimmed = line.trim();

      if (trimmed.startsWith('--- Recent Logcat Context ---')) {
        inContextSection = true;
      }

      TextStyle? lineStyle;
      if (trimmed.startsWith('=== ') || trimmed.startsWith('--- ')) {
        lineStyle = TextStyle(
          color: semantic.info,
          fontWeight: FontWeight.w700,
        );
      } else if (!inContextSection &&
          (trimmed.contains('FATAL EXCEPTION') ||
              trimmed.contains('Fatal signal ') ||
              trimmed.contains('Abort message:') ||
              _looksLikeExceptionLine(trimmed))) {
        lineStyle = TextStyle(
          color: semantic.danger,
          fontWeight: FontWeight.w700,
        );
      } else if (trimmed.contains('Caused by:') ||
          trimmed.contains('ANR in ') ||
          trimmed.contains('Input dispatching timed out') ||
          trimmed.startsWith('Reason:')) {
        lineStyle = TextStyle(
          color: semantic.warning,
          fontWeight: FontWeight.w700,
        );
      } else if (appFrameMarker.isNotEmpty && line.contains(appFrameMarker)) {
        lineStyle = TextStyle(
          color: theme.colorScheme.primary,
          fontWeight: FontWeight.w700,
          backgroundColor: theme.colorScheme.primary.withValues(alpha: 0.10),
        );
      } else if (!inContextSection && _isFrameworkStackFrame(trimmed)) {
        lineStyle = TextStyle(
          color: theme.colorScheme.onSurfaceVariant.withValues(alpha: 0.8),
        );
      } else if (inContextSection) {
        if (line.contains(' E ') || line.contains(' F ')) {
          lineStyle = TextStyle(color: semantic.danger);
        } else if (line.contains(' W ')) {
          lineStyle = TextStyle(color: semantic.warning);
        } else {
          lineStyle = TextStyle(
            color: theme.colorScheme.onSurfaceVariant,
          );
        }
      }

      spans.add(TextSpan(text: '$line$suffix', style: lineStyle));
    }
    final built = TextSpan(children: spans);
    _cachedSpanText = text;
    _cachedSpanPackage = packageName;
    _cachedSpanBrightness = theme.brightness;
    _cachedLogSpan = built;
    return built;
  }

  static final _exceptionHighlightRe = RegExp(
    r'(?:^|\s)[a-zA-Z0-9_$.]+(?:Exception|Error|Throwable)(?::|\s|$)',
  );

  bool _looksLikeExceptionLine(String trimmed) {
    if (trimmed.startsWith('at ')) return false;
    return _exceptionHighlightRe.hasMatch(trimmed);
  }

  bool _isFrameworkStackFrame(String trimmed) {
    return trimmed.contains('at android.') ||
        trimmed.contains('at java.') ||
        trimmed.contains('at javax.') ||
        trimmed.contains('at com.android.') ||
        trimmed.contains('at dalvik.') ||
        trimmed.contains('at androidx.') ||
        trimmed.contains('at kotlin.');
  }
}
