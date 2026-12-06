import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../design/design_tokens.dart';
import '../../i18n.dart';
import '../../models/device.dart';
import '../../providers/logcat_state_provider.dart';
import '../page_header_bar.dart';

/// Shared responsive column widths for [LogcatList] and its column header bar,
/// scaled proportionally to [fontSize] so headers and rows align pixel-for-pixel
/// at every zoom level (10px–16px) in both compact and soft-wrap modes.
class LogcatColumnMetrics {
  const LogcatColumnMetrics({
    required this.checkboxWidth,
    required this.timeWidth,
    required this.tagWidth,
    required this.pidWidth,
    required this.levelWidth,
    required this.gap,
  });

  final double checkboxWidth;
  final double timeWidth;
  final double tagWidth;
  final double pidWidth;
  final double levelWidth;
  final double gap;

  double get prefixWidth =>
      checkboxWidth + timeWidth + tagWidth + pidWidth + levelWidth + gap * 4;

  static LogcatColumnMetrics forFont(double fontSize, bool compactTime) {
    final scale = (fontSize / 12.0).clamp(0.85, 1.4);
    return LogcatColumnMetrics(
      checkboxWidth: 20,
      timeWidth: (compactTime ? 92.0 : 178.0) * scale,
      tagWidth: 152.0 * scale,
      pidWidth: 92.0 * scale,
      levelWidth: 22.0 * scale,
      gap: 8.0,
    );
  }
}

/// Controller for in-page Logcat search (`Ctrl/Cmd + F`), keeping surrounding
/// context lines visible while stepping through matching [LogcatLine.id]s.
class LogFindController extends ChangeNotifier {
  bool _visible = false;
  String _query = '';
  List<int> _matchIds = const [];
  int _activeIndex = -1;

  bool get visible => _visible;
  String get query => _query;
  List<int> get matchIds => _matchIds;
  int get matchCount => _matchIds.length;
  int get activeIndex => _activeIndex;
  int? get activeLineId =>
      (_activeIndex >= 0 && _activeIndex < _matchIds.length)
          ? _matchIds[_activeIndex]
          : null;

  void open() {
    if (_visible) return;
    _visible = true;
    notifyListeners();
  }

  void close() {
    if (!_visible && _query.isEmpty) return;
    _visible = false;
    _query = '';
    _matchIds = const [];
    _activeIndex = -1;
    notifyListeners();
  }

  /// Updates the active query and recomputes matching line IDs from [lines].
  /// Returns the newly focused line ID (preferring the latest match when
  /// starting a new search, or preserving the current match if still valid).
  int? updateQuery(String query, LogcatLines lines) {
    final trimmed = query.trim();
    final previousId = activeLineId;
    _query = trimmed;
    _recomputeMatches(lines, preferredId: previousId);
    notifyListeners();
    return activeLineId;
  }

  /// Recomputes matches silently when [lines] changes (new logs / refilter).
  void syncWithLines(LogcatLines lines) {
    if (_query.isEmpty) {
      if (_matchIds.isNotEmpty) {
        _matchIds = const [];
        _activeIndex = -1;
        notifyListeners();
      }
      return;
    }
    final prevCount = _matchIds.length;
    final prevActive = activeLineId;
    _recomputeMatches(lines, preferredId: prevActive);
    if (_matchIds.length != prevCount || activeLineId != prevActive) {
      notifyListeners();
    }
  }

  int? step(int delta) {
    if (_matchIds.isEmpty) return null;
    if (_activeIndex < 0) {
      _activeIndex = delta >= 0 ? 0 : _matchIds.length - 1;
    } else {
      _activeIndex = (_activeIndex + delta) % _matchIds.length;
      if (_activeIndex < 0) _activeIndex += _matchIds.length;
    }
    notifyListeners();
    return _matchIds[_activeIndex];
  }

  void _recomputeMatches(LogcatLines lines, {int? preferredId}) {
    if (_query.isEmpty || lines.length == 0) {
      _matchIds = const [];
      _activeIndex = -1;
      return;
    }
    final qLower = _query.toLowerCase();
    final matches = <int>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (line.entry.raw.toLowerCase().contains(qLower) ||
          line.entry.message.toLowerCase().contains(qLower)) {
        matches.add(line.id);
      }
    }
    _matchIds = matches;
    if (matches.isEmpty) {
      _activeIndex = -1;
      return;
    }
    if (preferredId != null) {
      final kept = matches.indexOf(preferredId);
      if (kept >= 0) {
        _activeIndex = kept;
        return;
      }
    }
    // Default to the newest matching line since developers usually search
    // backwards from the latest logs.
    _activeIndex = matches.length - 1;
  }
}

/// Tracks multi-line selection across a [LogcatList] by stable [LogcatLine.id].
///
/// Kept as a dedicated [ChangeNotifier] so live 12.5 Hz log arrivals never
/// trigger selection rebuilds, while user clicks / Shift+clicks / Ctrl+clicks
/// only repaint visible rows via per-row [ListenableBuilder]s without breaking
/// the `Expando<_LogRow>` widget cache.
class LogSelectionController extends ChangeNotifier {
  final Set<int> _selectedIds = <int>{};
  int? _anchorId;
  int? _focusId;

  Set<int> get selectedIds => _selectedIds;
  int? get anchorId => _anchorId;
  int? get focusId => _focusId;
  int get count => _selectedIds.length;
  bool get isEmpty => _selectedIds.isEmpty;
  bool get isNotEmpty => _selectedIds.isNotEmpty;

  bool isSelected(int id) => _selectedIds.contains(id);

  void selectSingle(int id) {
    if (_selectedIds.length == 1 &&
        _selectedIds.contains(id) &&
        _anchorId == id &&
        _focusId == id) {
      return;
    }
    _selectedIds
      ..clear()
      ..add(id);
    _anchorId = id;
    _focusId = id;
    notifyListeners();
  }

  void toggle(int id) {
    if (_selectedIds.contains(id)) {
      _selectedIds.remove(id);
      if (_focusId == id) {
        _focusId = _selectedIds.isEmpty ? null : _selectedIds.last;
      }
      if (_anchorId == id) {
        _anchorId = _focusId;
      }
    } else {
      _selectedIds.add(id);
      _anchorId = id;
      _focusId = id;
    }
    notifyListeners();
  }

  void add(int id) {
    if (_selectedIds.contains(id)) return;
    _selectedIds.add(id);
    _anchorId ??= id;
    _focusId = id;
    notifyListeners();
  }

  /// Selects all displayed lines between [anchorId] (inclusive) and [targetId]
  /// (inclusive) in chronological order. Falls back to [selectSingle] when no
  /// valid anchor is present.
  void selectRange(LogcatLines lines, int targetId, {bool additive = false}) {
    if (lines.length == 0) return;
    final targetIdx = _indexOfId(lines, targetId);
    if (targetIdx < 0) return;

    final anchor = _anchorId;
    final anchorIdx = anchor == null ? -1 : _indexOfId(lines, anchor);
    if (anchorIdx < 0) {
      selectSingle(targetId);
      return;
    }

    final start = math.min(anchorIdx, targetIdx);
    final end = math.max(anchorIdx, targetIdx);
    if (!additive) _selectedIds.clear();
    for (var i = start; i <= end; i++) {
      _selectedIds.add(lines[i].id);
    }
    _focusId = targetId;
    notifyListeners();
  }

  void selectAll(LogcatLines lines) {
    if (lines.length == 0) return;
    _selectedIds.clear();
    for (var i = 0; i < lines.length; i++) {
      _selectedIds.add(lines[i].id);
    }
    _anchorId = lines[0].id;
    _focusId = lines[lines.length - 1].id;
    notifyListeners();
  }

  /// Moves focus by [delta] rows (-1 up, +1 down). When [extend] is true
  /// (Shift+Arrow), extends the contiguous range from [anchorId].
  /// Returns the newly focused [LogcatLine.id], or null if [lines] is empty.
  int? moveFocus(LogcatLines lines, int delta, {required bool extend}) {
    if (lines.length == 0) return null;
    final currentId = _focusId ?? _anchorId;
    var currentIdx = currentId == null ? -1 : _indexOfId(lines, currentId);
    if (currentIdx < 0) {
      currentIdx = delta >= 0 ? 0 : lines.length - 1;
    } else {
      currentIdx = (currentIdx + delta).clamp(0, lines.length - 1);
    }
    final nextId = lines[currentIdx].id;
    if (extend) {
      _anchorId ??= currentId ?? nextId;
      selectRange(lines, nextId);
    } else {
      selectSingle(nextId);
    }
    return nextId;
  }

  void clear() {
    if (_selectedIds.isEmpty && _anchorId == null && _focusId == null) return;
    _selectedIds.clear();
    _anchorId = null;
    _focusId = null;
    notifyListeners();
  }

  /// Returns all currently displayed lines whose IDs are selected, ordered
  /// chronologically (oldest to newest).
  List<LogcatLine> resolveSelectedLines(LogcatLines lines) {
    if (_selectedIds.isEmpty || lines.length == 0) return const [];
    final result = <LogcatLine>[];
    for (var i = 0; i < lines.length; i++) {
      final line = lines[i];
      if (_selectedIds.contains(line.id)) {
        result.add(line);
      }
    }
    return result;
  }

  /// Drops IDs that are no longer present in [lines] (e.g. after clear or
  /// refilter) without firing redundant notifications when nothing changed.
  void pruneUnavailable(LogcatLines lines) {
    if (_selectedIds.isEmpty) return;
    final before = _selectedIds.length;
    _selectedIds.removeWhere((id) => !lines.containsId(id));
    if (_anchorId != null && !lines.containsId(_anchorId!)) _anchorId = null;
    if (_focusId != null && !lines.containsId(_focusId!)) _focusId = null;
    if (_selectedIds.length != before) {
      notifyListeners();
    }
  }

  int _indexOfId(LogcatLines lines, int id) {
    final idx = lines.indexAfter(id) - 1;
    if (idx >= 0 && idx < lines.length && lines[idx].id == id) return idx;
    return -1;
  }
}

/// Joins [lines] for clipboard export. When [messageOnly] is true, strips the
/// threadtime header and keeps only the message body (falling back to raw when
/// message is empty).
String formatLogLinesForCopy(
  List<LogcatLine> lines, {
  bool messageOnly = false,
}) {
  if (lines.isEmpty) return '';
  return lines
      .map((l) => messageOnly
          ? (l.entry.message.isNotEmpty ? l.entry.message : l.entry.raw)
          : l.entry.raw)
      .join('\n');
}

/// Attempts to locate and pretty-print an embedded JSON object or array inside
/// a log message (e.g. `Response body: {"code":0,"data":[...]}`). Returns null
/// when no valid JSON structure is found.
String? tryExtractPrettyJson(String message) {
  final trimmed = message.trim();
  if (trimmed.isEmpty) return null;

  final candidates = <int>[];
  for (var i = 0; i < trimmed.length; i++) {
    final ch = trimmed.codeUnitAt(i);
    if (ch == 0x7B /* { */ || ch == 0x5B /* [ */) {
      candidates.add(i);
      if (candidates.length >= 4) break;
    }
  }
  if (candidates.isEmpty) return null;

  const encoder = JsonEncoder.withIndent('  ');
  for (final start in candidates) {
    final open = trimmed.codeUnitAt(start);
    final close = open == 0x7B ? 0x7D : 0x5D;
    final end = trimmed.lastIndexOf(String.fromCharCode(close));
    if (end <= start) continue;
    final slice = trimmed.substring(start, end + 1);
    try {
      final decoded = json.decode(slice);
      if (decoded is Map || decoded is List) {
        return encoder.convert(decoded);
      }
    } catch (_) {
      // Not valid JSON from this opening bracket; try next candidate.
    }
  }
  return null;
}

/// Inspect dialog opened on double-clicking a logcat line or choosing
/// "Inspect Details" from the right-click context menu.
Future<void> showLogEntryDetailDialog(
  BuildContext context,
  LogEntry entry, {
  Color? priorityColor,
  VoidCallback? onFilterTag,
  VoidCallback? onFilterPid,
}) {
  final prettyJson = tryExtractPrettyJson(entry.message);
  return showDialog<void>(
    context: context,
    builder: (dialogCtx) {
      final theme = Theme.of(dialogCtx);
      final semantic = AppSemanticColors.of(dialogCtx);
      final mono = TextStyle(
        fontFamily: AppFontFamily.mono,
        fontFamilyFallback: AppFontFamily.monoFallback,
        fontSize: AppFontSize.body,
        height: 1.5,
      );
      final prioColor = priorityColor ?? theme.colorScheme.primary;

      void copyText(String text) {
        Clipboard.setData(ClipboardData(text: text));
        ScaffoldMessenger.maybeOf(context)?.showSnackBar(
          SnackBar(
            content: Text(tr('logcatCopiedSingle')),
            behavior: SnackBarBehavior.floating,
            duration: const Duration(seconds: 2),
          ),
        );
      }

      return AlertDialog(
        titlePadding: const EdgeInsets.fromLTRB(20, 16, 16, 12),
        contentPadding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
        title: Row(
          children: [
            Icon(Icons.article_outlined,
                size: 18, color: theme.colorScheme.primary),
            const SizedBox(width: AppSpacing.sm),
            Expanded(
              child: Text(
                tr('logcatLineDetailTitle'),
                style: const TextStyle(
                    fontSize: AppFontSize.headline,
                    fontWeight: FontWeight.w600),
              ),
            ),
            if (entry.priority.isNotEmpty)
              StatusPill(label: entry.priority, color: prioColor),
          ],
        ),
        content: SizedBox(
          width: 680,
          child: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              mainAxisSize: MainAxisSize.min,
              children: [
                Wrap(
                  spacing: AppSpacing.sm,
                  runSpacing: AppSpacing.xs,
                  children: [
                    if (entry.time.isNotEmpty)
                      StatusPill(
                        label: entry.time,
                        color: theme.colorScheme.onSurfaceVariant,
                        icon: Icons.schedule,
                      ),
                    if (entry.tag.isNotEmpty)
                      StatusPill(
                        label: entry.tag,
                        color: theme.colorScheme.primary,
                        icon: Icons.label_outline,
                      ),
                    if (entry.pid.isNotEmpty)
                      StatusPill(
                        label: 'PID ${entry.pid}-${entry.tid}',
                        color: semantic.success,
                      ),
                  ],
                ),
                const SizedBox(height: AppSpacing.md),
                Text(
                  tr('logcatColMessage'),
                  style: TextStyle(
                    fontSize: AppFontSize.md,
                    fontWeight: FontWeight.w600,
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 6),
                Container(
                  constraints: const BoxConstraints(maxHeight: 220),
                  padding: const EdgeInsets.all(AppSpacing.md),
                  decoration: BoxDecoration(
                    color: semantic.surfaceSubtle,
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    border: Border.all(color: semantic.borderSubtle),
                  ),
                  child: SingleChildScrollView(
                    child: SelectableText(
                      entry.message.isNotEmpty ? entry.message : entry.raw,
                      style: mono.copyWith(color: theme.colorScheme.onSurface),
                    ),
                  ),
                ),
                if (prettyJson != null) ...[
                  const SizedBox(height: AppSpacing.md),
                  Row(
                    children: [
                      Text(
                        tr('logcatFormattedJson'),
                        style: TextStyle(
                          fontSize: AppFontSize.md,
                          fontWeight: FontWeight.w600,
                          color: semantic.info,
                        ),
                      ),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: () => copyText(prettyJson),
                        icon: const Icon(Icons.copy, size: 13),
                        label: Text(tr('logcatCopySelected'),
                            style: const TextStyle(fontSize: AppFontSize.md)),
                        style: TextButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 4),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 260),
                    padding: const EdgeInsets.all(AppSpacing.md),
                    decoration: BoxDecoration(
                      color: semantic.surfaceSubtle,
                      borderRadius: BorderRadius.circular(AppRadius.md),
                      border: Border.all(
                          color: semantic.info.withValues(alpha: 0.35)),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        prettyJson,
                        style: mono.copyWith(color: semantic.jsonString),
                      ),
                    ),
                  ),
                ],
                if (entry.raw != entry.message && entry.raw.isNotEmpty) ...[
                  const SizedBox(height: AppSpacing.md),
                  Text(
                    tr('logcatRawLog'),
                    style: TextStyle(
                      fontSize: AppFontSize.md,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                  const SizedBox(height: 6),
                  Container(
                    constraints: const BoxConstraints(maxHeight: 120),
                    padding: const EdgeInsets.all(AppSpacing.sm),
                    decoration: BoxDecoration(
                      color: semantic.surfaceSubtle,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(color: semantic.borderSubtle),
                    ),
                    child: SingleChildScrollView(
                      child: SelectableText(
                        entry.raw,
                        style: mono.copyWith(
                          fontSize: AppFontSize.md,
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          if (onFilterTag != null && entry.tag.isNotEmpty)
            TextButton.icon(
              onPressed: () {
                Navigator.of(dialogCtx).pop();
                onFilterTag();
              },
              icon: const Icon(Icons.filter_alt_outlined, size: 15),
              label: Text(tr('logcatFilterByTag')),
            ),
          if (onFilterPid != null && entry.pid.isNotEmpty)
            TextButton.icon(
              onPressed: () {
                Navigator.of(dialogCtx).pop();
                onFilterPid();
              },
              icon: const Icon(Icons.memory_outlined, size: 15),
              label: Text(tr('logcatFilterByPid')),
            ),
          OutlinedButton.icon(
            onPressed: () => copyText(
                entry.message.isNotEmpty ? entry.message : entry.raw),
            icon: const Icon(Icons.short_text, size: 15),
            label: Text(tr('logcatCopyMessageOnly')),
          ),
          FilledButton.icon(
            onPressed: () => copyText(entry.raw),
            icon: const Icon(Icons.copy, size: 15),
            label: Text(tr('logcatCopyRaw')),
          ),
          TextButton(
            onPressed: () => Navigator.of(dialogCtx).pop(),
            child: Text(tr('close')),
          ),
        ],
      );
    },
  );
}
