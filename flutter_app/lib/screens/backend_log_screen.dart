import 'dart:async';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../design/design_tokens.dart';
import '../services/api_client.dart';
import '../i18n.dart';
import '../providers/device_provider.dart' show DeviceScreenActiveScope;
import '../providers/locale_provider.dart';
import '../widgets/page_header_bar.dart';

class BackendLogEntry {
  final String time;
  final String command;
  final String result;
  final String err;
  final String elapsed;

  BackendLogEntry({
    required this.time,
    required this.command,
    required this.result,
    required this.err,
    required this.elapsed,
  });

  factory BackendLogEntry.fromJson(Map<String, dynamic> json) {
    return BackendLogEntry(
      time: json['time'] ?? '',
      command: json['command'] ?? '',
      result: json['result'] ?? '',
      err: json['err'] ?? '',
      elapsed: json['elapsed'] ?? '',
    );
  }

  bool get isError => err.isNotEmpty;
  bool get isBinary => result.startsWith('<') && result.endsWith('>');
}

class BackendLogScreen extends StatefulWidget {
  const BackendLogScreen({super.key});

  @override
  State<BackendLogScreen> createState() => _BackendLogScreenState();
}

class _BackendLogScreenState extends State<BackendLogScreen> {
  List<BackendLogEntry> _logs = [];
  Timer? _pollTimer;
  bool _autoScroll = true;
  bool _serverOnline = false;
  String _serverInfo = '';
  final ScrollController _scrollCtrl = ScrollController();
  final TextEditingController _filterCtrl = TextEditingController();
  String _filterQuery = '';
  bool _showErrorsOnly = false;

  // Consecutive fetch failures. After [_maxConsecutiveErrors] in a row
  // the poll timer is cancelled and the status banner flips to offline —
  // the previous `catch (_) {}` silently retried forever, even with the
  // backend gone. Hitting Refresh after the backend recovers restarts it.
  int _consecutiveErrors = 0;
  static const int _maxConsecutiveErrors = 3;
  // Debounce for the filter text field — the previous per-keystroke
  // setState re-filtered (and rebuilt the whole log list) on every tap.
  Timer? _filterDebounce;
  bool _deactivated = false;

  @override
  void initState() {
    super.initState();
    _fetch();
    _pollTimer = Timer.periodic(const Duration(seconds: 2), (_) => _fetch());
  }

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
    if (_consecutiveErrors < _maxConsecutiveErrors) {
      _pollTimer ??=
          Timer.periodic(const Duration(seconds: 2), (_) => _fetch());
    }
  }

  @override
  void dispose() {
    _deactivated = true;
    _pollTimer?.cancel();
    _pollTimer = null;
    _filterDebounce?.cancel();
    _scrollCtrl.dispose();
    _filterCtrl.dispose();
    super.dispose();
  }

  Future<void> _fetch() async {
    if (!mounted || _deactivated) return;
    // Skip the HTTP round-trip while this tab isn't the active one in
    // the IndexedStack — the screen stays mounted, so without this
    // guard the 2s poll keeps hitting the backend from the background.
    try {
      if (!context.read<DeviceScreenActiveScope>().active) return;
    } on ProviderNotFoundException {
      // Standalone screen (e.g. tests) without DeviceScreenActiveScope.
    }
    try {
      final api = context.read<ApiClient>();
      final identity = await api.getServerIdentity();
      final list = await api.getBackendLogs();
      final logs = list.map((e) => BackendLogEntry.fromJson(e)).toList();
      if (!mounted || _deactivated) return;
      final wasAtBottom = _scrollCtrl.hasClients &&
          _scrollCtrl.position.pixels >=
              _scrollCtrl.position.maxScrollExtent - 30;
      setState(() {
        _logs = logs;
        _serverOnline = identity != null;
        if (identity != null) {
          final pid = identity['pid']?.toString() ?? '?';
          final started = identity['started']?.toString() ?? '';
          _serverInfo =
              tr('backendServerOnline', {'pid': pid, 'started': started});
        } else {
          _serverInfo = tr('backendServerOffline');
        }
      });
      // Success: reset the failure streak and, if the timer had been
      // stopped (e.g. user hit Refresh after a recovery), restart it.
      _consecutiveErrors = 0;
      if (!_deactivated) {
        _pollTimer ??=
            Timer.periodic(const Duration(seconds: 2), (_) => _fetch());
      }
      if (_autoScroll && wasAtBottom) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_scrollCtrl.hasClients) {
            _scrollCtrl.jumpTo(_scrollCtrl.position.maxScrollExtent);
          }
        });
      }
    } catch (_) {
      if (!mounted || _deactivated) return;
      _consecutiveErrors++;
      if (_consecutiveErrors >= _maxConsecutiveErrors) {
        _pollTimer?.cancel();
        _pollTimer = null;
        setState(() {
          _serverOnline = false;
          _serverInfo = tr('backendServerOffline');
        });
      }
    }
  }

  List<BackendLogEntry> get _filteredLogs {
    var list = _logs;
    if (_showErrorsOnly) {
      list = list.where((l) => l.isError).toList();
    }
    if (_filterQuery.isNotEmpty) {
      final q = _filterQuery.toLowerCase();
      list = list
          .where((l) =>
              l.command.toLowerCase().contains(q) ||
              l.result.toLowerCase().contains(q))
          .toList();
    }
    return list;
  }

  @override
  Widget build(BuildContext context) {
    context.watch<LocaleProvider>();
    final entries = _filteredLogs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        _buildServerStatus(context),
        _buildToolbar(context),
        Expanded(child: _buildLogList(context, entries)),
        _buildStatusBar(context),
      ],
    );
  }

  Widget _buildServerStatus(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final color = _serverOnline ? semantic.success : semantic.danger;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.lg, vertical: 8),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.09),
        border: Border(bottom: BorderSide(color: semantic.borderSubtle)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              StatusPill(
                label: _serverOnline ? 'ONLINE' : 'OFFLINE',
                color: color,
                showDot: true,
              ),
              const SizedBox(width: AppSpacing.sm),
              Expanded(
                child: Text(
                  _serverInfo.isEmpty
                      ? tr('backendServerChecking')
                      : _serverInfo,
                  style: TextStyle(
                    fontSize: AppFontSize.md,
                    fontFamily: AppFontFamily.mono,
                    fontFamilyFallback: AppFontFamily.monoFallback,
                    color: color,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            tr('backendLogsContextHint'),
            style: TextStyle(
              fontSize: AppFontSize.sm,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildToolbar(BuildContext context) {
    final semantic = AppSemanticColors.of(context);
    return PageHeaderBar(
      children: [
        FilledButton.tonal(
          onPressed: _fetch,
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
        SizedBox(
          width: 220,
          child: TextField(
            controller: _filterCtrl,
            onChanged: (v) {
              _filterDebounce?.cancel();
              _filterDebounce = Timer(const Duration(milliseconds: 200), () {
                if (mounted) setState(() => _filterQuery = v);
              });
            },
            decoration: InputDecoration(
              hintText: tr('filterCommand'),
              hintStyle: const TextStyle(fontSize: 12),
              prefixIcon: const Icon(Icons.search, size: 16),
              contentPadding:
                  const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
              isDense: true,
            ),
            style: const TextStyle(fontSize: 12),
          ),
        ),
        FilterChip(
          label: Text(tr('errorsOnly')),
          selected: _showErrorsOnly,
          onSelected: (v) => setState(() => _showErrorsOnly = v),
          avatar: Icon(
            Icons.error_outline,
            size: 15,
            color: semantic.danger,
          ),
        ),
        FilterChip(
          label: Text(tr('autoScroll')),
          selected: _autoScroll,
          onSelected: (v) => setState(() => _autoScroll = v),
          avatar: Icon(
            Icons.vertical_align_bottom,
            size: 15,
            color: semantic.info,
          ),
        ),
      ],
    );
  }

  Widget _buildLogList(BuildContext context, List<BackendLogEntry> entries) {
    if (entries.isEmpty) {
      return Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.terminal, size: 48, color: Colors.grey),
            const SizedBox(height: 12),
            Text(tr('noLogs'), style: const TextStyle(color: Colors.grey)),
            const SizedBox(height: 4),
            Text(tr('backendLogsHint'),
                style: const TextStyle(fontSize: 11, color: Colors.grey)),
          ],
        ),
      );
    }
    return ListView.builder(
      controller: _scrollCtrl,
      itemCount: entries.length,
      padding: EdgeInsets.zero,
      itemBuilder: (ctx, i) => _buildLogRow(context, entries[i]),
    );
  }

  Widget _buildLogRow(BuildContext context, BackendLogEntry entry) {
    final theme = Theme.of(context);
    final bg = entry.isError
        ? Colors.red.withAlpha(15)
        : (entry.isBinary ? Colors.blue.withAlpha(10) : Colors.transparent);

    return Container(
      color: bg,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: InkWell(
        onTap: () => _showDetail(context, entry),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 84,
              child: Text(entry.time,
                  style: TextStyle(
                      fontSize: 11,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      color: theme.colorScheme.onSurfaceVariant)),
            ),
            SizedBox(
              width: 54,
              child: Text(entry.elapsed,
                  style: TextStyle(
                      fontSize: 11,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      color: entry.elapsed.startsWith('-')
                          ? AppSemanticColors.of(context).danger
                          : AppSemanticColors.of(context).success)),
            ),
            if (entry.isError)
              SizedBox(
                width: 44,
                child: Text('ERROR',
                    style: TextStyle(
                        fontSize: 10,
                        fontWeight: FontWeight.w600,
                        color: AppSemanticColors.of(context).danger)),
              ),
            Expanded(
              child: Text(
                entry.command,
                style: TextStyle(
                  fontSize: 11.5,
                  fontFamily: AppFontFamily.mono,
                  fontFamilyFallback: AppFontFamily.monoFallback,
                  color: entry.isError
                      ? AppSemanticColors.of(context).danger
                      : theme.colorScheme.onSurface,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _showDetail(BuildContext context, BackendLogEntry entry) {
    showDialog(
      context: context,
      builder: (ctx) {
        final size = MediaQuery.sizeOf(ctx);
        return Dialog(
          child: ConstrainedBox(
            constraints: BoxConstraints(
              maxWidth: 700,
              maxHeight: size.height * 0.85,
            ),
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(children: [
                    Text(entry.time,
                        style: TextStyle(
                            fontSize: 11.5,
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback)),
                    const Spacer(),
                    Text(entry.elapsed,
                        style: TextStyle(
                            fontSize: 11.5,
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback)),
                    const SizedBox(width: 8),
                    IconButton(
                      icon: const Icon(Icons.close, size: 18),
                      onPressed: () => Navigator.pop(ctx),
                      padding: EdgeInsets.zero,
                      constraints: const BoxConstraints(),
                    ),
                  ]),
                  const Divider(),
                  const SizedBox(height: 4),
                  Text(tr('command'),
                      style: Theme.of(ctx).textTheme.labelSmall),
                  const SizedBox(height: 4),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: Theme.of(ctx).colorScheme.surfaceContainer,
                      borderRadius: BorderRadius.circular(4),
                    ),
                    child: SelectableText(
                      entry.command,
                      style: TextStyle(
                          fontFamily: AppFontFamily.mono,
                          fontFamilyFallback: AppFontFamily.monoFallback,
                          fontSize: 11.5),
                    ),
                  ),
                  if (entry.isError) ...[
                    const SizedBox(height: 8),
                    Text(tr('error'),
                        style: Theme.of(ctx)
                            .textTheme
                            .labelSmall
                            ?.copyWith(color: Colors.red)),
                    const SizedBox(height: 4),
                    SingleChildScrollView(
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Colors.red.withAlpha(15),
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: SelectableText(
                          entry.err,
                          style: TextStyle(
                              fontFamily: AppFontFamily.mono,
                              fontFamilyFallback: AppFontFamily.monoFallback,
                              fontSize: 11.5,
                              color: AppSemanticColors.of(ctx).danger),
                        ),
                      ),
                    ),
                  ],
                  if (entry.result.isNotEmpty && !entry.isError) ...[
                    const SizedBox(height: 8),
                    Text(tr('output'),
                        style: Theme.of(ctx).textTheme.labelSmall),
                    const SizedBox(height: 4),
                    Expanded(
                      child: Container(
                        width: double.infinity,
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: Theme.of(ctx).colorScheme.surfaceContainer,
                          borderRadius: BorderRadius.circular(4),
                        ),
                        child: SingleChildScrollView(
                          child: SelectableText(
                            entry.result,
                            style: TextStyle(
                                fontFamily: AppFontFamily.mono,
                                fontFamilyFallback: AppFontFamily.monoFallback,
                                fontSize: 11.5),
                          ),
                        ),
                      ),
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

  Widget _buildStatusBar(BuildContext context) {
    final theme = Theme.of(context);
    final entries = _filteredLogs;
    return Container(
      height: 28,
      padding: const EdgeInsets.symmetric(horizontal: 16),
      decoration: BoxDecoration(
        color: theme.colorScheme.surfaceContainerLow,
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      child: Row(children: [
        Text(tr('logCount', {'count': entries.length.toString()}),
            style: const TextStyle(fontSize: 11)),
        if (entries.length != _logs.length)
          Text(tr('totalCountLogs', {'total': _logs.length.toString()}),
              style: TextStyle(
                  fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
      ]),
    );
  }
}
