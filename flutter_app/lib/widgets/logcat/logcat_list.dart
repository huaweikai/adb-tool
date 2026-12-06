import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../../design/design_tokens.dart';
import '../../i18n.dart';
import '../../models/device.dart';
import '../../providers/locale_provider.dart';
import '../../providers/logcat_state_provider.dart';
import 'highlight_rule.dart';
import 'logcat_selection.dart';

/// A chronological fixed-row document in compact mode. Soft wraps use a
/// centered pair of slivers so appends can leave a variable-height anchor in place.
///
/// Supports multi-line selection (click, Shift+click range, Ctrl/Cmd+click toggle,
/// left-gutter checkbox + vertical drag-select, keyboard Shift+Arrow / Ctrl+C /
/// Ctrl+A / Esc), in-page find (`Ctrl/Cmd+F`) that preserves surrounding context,
/// right-click context menu, double-click JSON detail dialog, Shift+wheel
/// horizontal scroll, floating jump-to-bottom pill, and inline keyword highlighting.
class LogcatList extends StatefulWidget {
  const LogcatList({
    super.key,
    required this.deviceSerial,
    required this.active,
    required this.highlightRules,
    required this.highlightVersion,
    this.onFilterByTag,
    this.onFilterByPid,
    this.horizontalOffset,
    this.openFindTrigger,
  });

  final String deviceSerial;
  final bool active;
  final List<HighlightRule> highlightRules;
  final int highlightVersion;
  final void Function(String tag)? onFilterByTag;
  final void Function(String pid)? onFilterByPid;

  /// Optional notifier updated with horizontal scroll offset so an external
  /// column header stays aligned while scrolling horizontally in compact mode.
  final ValueNotifier<double>? horizontalOffset;

  /// Optional trigger incremented by the toolbar Find button to open and focus
  /// the in-page `Ctrl/Cmd+F` bar.
  final ValueListenable<int>? openFindTrigger;

  @override
  State<LogcatList> createState() => _LogcatListState();
}

class _LogcatListState extends State<LogcatList> {
  final _historyKey = GlobalKey();
  final _newerKey = GlobalKey();
  final _viewportKey = GlobalKey();
  final _horizontal = ScrollController();
  final _focusNode = FocusNode(debugLabel: 'LogcatListFocus');
  final _findFocusNode = FocusNode(debugLabel: 'LogcatFindFocus');
  final _findTextCtrl = TextEditingController();
  final _selection = LogSelectionController();
  final _find = LogFindController();
  final _rowBoxes = <_LogRowBox>{};

  int? _newerFirstId;
  int? _seenFilterRevision;
  bool? _seenWrap;
  double? _seenFontSize;
  bool? _seenCompactTime;
  String? _seenHighlightQuery;
  int _seenRemoved = 0;
  double? _seenRowHeight;
  bool _resetLiveViewport = true;

  late final _provider = context.read<LogcatStateProvider>();
  late final _deviceState = _provider.stateFor(widget.deviceSerial);
  late final _controller = _LogScrollController(
    _historyKey,
    onIdle: _scheduleFollow,
    restoreAtTail: () => _deviceState.followLatest.value,
  );
  Expando<_LogRow> _rows = Expando<_LogRow>();
  LogcatLines? _inactiveLines;
  LogcatLines _lastRenderedLines = LogcatLines();
  int _latestId = -1;
  int _newerCount = 0;
  int? _liveAfterId;
  bool _followScheduled = false;
  bool _movingTowardTail = false;

  // Instant single-click + manual double-click tracking (avoids Flutter's
  // 300ms kDoubleTapTimeout lag on single click).
  int? _lastTapId;
  DateTime? _lastTapAt;

  // Left-gutter vertical drag-select state.
  bool _gutterDragging = false;
  int? _lastDragHitId;

  @override
  void initState() {
    super.initState();
    _deviceState.followLatest.addListener(_onFollowChanged);
    _horizontal.addListener(_syncHorizontalOffset);
    widget.openFindTrigger?.addListener(_openFindBar);
  }

  @override
  void didUpdateWidget(LogcatList oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.openFindTrigger != widget.openFindTrigger) {
      oldWidget.openFindTrigger?.removeListener(_openFindBar);
      widget.openFindTrigger?.addListener(_openFindBar);
    }
    if (widget.highlightVersion != oldWidget.highlightVersion ||
        widget.highlightRules != oldWidget.highlightRules) {
      _rows = Expando<_LogRow>();
    }
    if (widget.active != oldWidget.active) {
      _stopFollowAnimation();
      // Reopen a live tab at its current tail. A tab in review keeps its
      // original scroll coordinates while background collection continues.
      _liveAfterId = null;
      _resetLiveViewport = true;
    }
  }

  @override
  void dispose() {
    widget.openFindTrigger?.removeListener(_openFindBar);
    _horizontal.removeListener(_syncHorizontalOffset);
    _deviceState.followLatest.removeListener(_onFollowChanged);
    _selection.dispose();
    _find.dispose();
    _findTextCtrl.dispose();
    _findFocusNode.dispose();
    _focusNode.dispose();
    _controller.dispose();
    _horizontal.dispose();
    super.dispose();
  }

  void _syncHorizontalOffset() {
    final notifier = widget.horizontalOffset;
    if (notifier == null || !_horizontal.hasClients) return;
    final offset = _horizontal.offset;
    if ((notifier.value - offset).abs() > 0.25) {
      notifier.value = offset;
    }
  }

  void _openFindBar() {
    _find.open();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _findFocusNode.requestFocus();
      _findTextCtrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: _findTextCtrl.text.length,
      );
    });
  }

  void _closeFindBar() {
    _findTextCtrl.clear();
    _find.close();
    _focusNode.requestFocus();
  }

  void _onFindQueryChanged(String value) {
    final targetId = _find.updateQuery(value, _lastRenderedLines);
    if (targetId != null) {
      _jumpToLineId(targetId, centerInViewport: true);
    }
  }

  void _stepFind(int delta) {
    final targetId = _find.step(delta);
    if (targetId != null) {
      _jumpToLineId(targetId, centerInViewport: true);
    }
  }

  void _onFollowChanged() {
    _movingTowardTail = false;
    _stopFollowAnimation();
    setState(() {
      if (_deviceState.followLatest.value) {
        _deviceState.reviewAfterId = null;
        if (_seenWrap ?? _deviceState.softWrap.value) {
          _rebaseLiveOrigin(_latestId);
        } else if (_controller.hasClients) {
          _controller.position.rebaseOnLayout(toTail: true);
        }
      } else {
        _deviceState.reviewAfterId = _liveAfterId ?? _latestId;
        if (_controller.hasClients) _controller.position.rememberOffset();
      }
    });
  }

  void _stopFollowAnimation() {
    if (_controller.hasClients) _controller.position.stopFollowingTail();
  }

  void _rebaseLiveOrigin(int id, {double? offsetShift}) {
    _liveAfterId = id;
    if (_controller.hasClients) {
      _controller.position.rebaseOnLayout(offsetShift: offsetShift);
    }
  }

  void _scheduleFollow() {
    if (!mounted ||
        !widget.active ||
        !_deviceState.followLatest.value ||
        _followScheduled) {
      return;
    }
    _followScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _followScheduled = false;
      if (!mounted ||
          !widget.active ||
          !_deviceState.followLatest.value ||
          !_controller.hasClients) {
        return;
      }
      final position = _controller.position;
      if (!position.hasContentDimensions ||
          (!position.isIdle && !position.isFollowingTail)) {
        return;
      }
      final distance = position.distanceToTail;
      if (distance > 0 && MediaQuery.disableAnimationsOf(context)) {
        _stopFollowAnimation();
        setState(() {
          if (position.tailAtMax) {
            position.rebaseOnLayout(toTail: true);
          } else {
            _rebaseLiveOrigin(_latestId);
          }
        });
        return;
      }
      if (_newerCount >= 64 &&
          distance <= position.viewportDimension / 2 &&
          _laidOutLatestLine) {
        // Swap to a short origin without changing any row's screen position.
        // Use the measured tail so this also works during sustained output,
        // when the animation may never settle between batches.
        setState(() {
          _rebaseLiveOrigin(_latestId, offsetShift: -position.minScrollExtent);
        });
      }
      if (distance > 0 && position.isIdle) {
        position.followTail();
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool _onMetrics(ScrollMetricsNotification notification) {
    if (notification.depth == 0) _scheduleFollow();
    return false;
  }

  void _pauseFollow() => _deviceState.followLatest.value = false;

  void _jumpToTop() {
    if (!_controller.hasClients) return;
    _pauseFollow();
    final pos = _controller.position;
    final target = pos.tailAtMax ? pos.minScrollExtent : pos.maxScrollExtent;
    pos.jumpTo(target);
  }

  /// Scrolls [lineId] into view (either gently keeping it visible during
  /// keyboard navigation, or centering it when jumping to a `Ctrl+F` match).
  void _jumpToLineId(int lineId, {bool centerInViewport = false}) {
    if (!_controller.hasClients || _lastRenderedLines.length == 0) return;
    _pauseFollow();

    final position = _controller.position;
    final viewport = _viewportKey.currentContext?.findRenderObject();
    final viewportHeight =
        viewport is RenderBox && viewport.hasSize ? viewport.size.height : 0.0;

    // 1) If the row is already laid out on screen, check whether we need to move.
    if (viewport is RenderBox && viewport.hasSize) {
      final viewportTop = viewport.localToGlobal(Offset.zero).dy;
      for (final row in _rowBoxes) {
        if (row.id != lineId || !row.hasSize) continue;
        final top = row.localToGlobal(Offset.zero).dy - viewportTop;
        final bottom = top + row.size.height;
        if (!centerInViewport && top >= 0 && bottom <= viewportHeight) {
          return; // Already fully visible.
        }
        double delta;
        if (centerInViewport) {
          delta = top - (viewportHeight * 0.35);
        } else if (top < 0) {
          delta = top - 4;
        } else {
          delta = bottom - viewportHeight + 4;
        }
        final nextPixels = position.tailAtMax
            ? (position.pixels + delta)
                .clamp(position.minScrollExtent, position.maxScrollExtent)
            : (position.pixels - delta)
                .clamp(position.minScrollExtent, position.maxScrollExtent);
        position.jumpTo(nextPixels);
        return;
      }
    }

    // 2) Off-screen in compact (fixed-extent) mode: exact O(log N) pixel jump.
    final wrap = _deviceState.softWrap.value;
    final index = _lastRenderedLines.indexAfter(lineId) - 1;
    if (index < 0 ||
        index >= _lastRenderedLines.length ||
        _lastRenderedLines[index].id != lineId) {
      return;
    }

    if (!wrap) {
      final rowHeight = _seenRowHeight ?? 18.0;
      final anchorRatio = centerInViewport ? 0.35 : 0.5;
      final target = (index * rowHeight - viewportHeight * anchorRatio)
          .clamp(position.minScrollExtent, position.maxScrollExtent);
      position.jumpTo(target);
      return;
    }

    // 3) Off-screen in soft-wrap mode: recenter the split sliver on lineId.
    setState(() {
      _deviceState.reviewAfterId = lineId;
      position.rebaseOnLayout(
        absoluteOffset: -viewportHeight * (centerInViewport ? 0.45 : 0.35),
      );
    });
  }

  void _handlePointerSignal(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    if (_deviceState.softWrap.value || !_horizontal.hasClients) return;
    if (!HardwareKeyboard.instance.isShiftPressed) return;
    final delta =
        event.scrollDelta.dy != 0 ? event.scrollDelta.dy : event.scrollDelta.dx;
    if (delta == 0) return;
    final pos = _horizontal.position;
    if (pos.maxScrollExtent <= 0) return;
    final target = (_horizontal.offset + delta * 1.4)
        .clamp(pos.minScrollExtent, pos.maxScrollExtent);
    _horizontal.jumpTo(target);
  }

  void _onGutterPointerDown(LogcatLine line, PointerDownEvent event) {
    if (event.buttons != kPrimaryMouseButton) return;
    if (!_focusNode.hasFocus) {
      _focusNode.requestFocus();
    }
    _pauseFollow();
    _gutterDragging = true;
    _lastDragHitId = line.id;

    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isShiftPressed) {
      _selection.selectRange(_lastRenderedLines, line.id, additive: true);
    } else {
      _selection.toggle(line.id);
    }
  }

  void _handlePointerMove(PointerMoveEvent event) {
    if (!_gutterDragging) return;
    final dy = event.position.dy;
    int? hitId;
    for (final row in _rowBoxes) {
      if (!row.hasSize) continue;
      final top = row.localToGlobal(Offset.zero).dy;
      if (dy >= top && dy <= top + row.size.height) {
        hitId = row.id;
        break;
      }
    }
    if (hitId != null && hitId != _lastDragHitId) {
      _lastDragHitId = hitId;
      _selection.selectRange(_lastRenderedLines, hitId);
    }
  }

  void _endGutterDrag() {
    _gutterDragging = false;
    _lastDragHitId = null;
  }

  bool _onScroll(ScrollNotification notification) {
    if (notification.depth != 0 ||
        !widget.active ||
        _controller.position.isFollowingTail) {
      return false;
    }
    if (notification is ScrollUpdateNotification) {
      final delta = notification.scrollDelta ?? 0;
      if (delta == 0) return false;
      final towardTail =
          notification.metrics.axisDirection == AxisDirection.down
              ? delta > 0
              : delta < 0;
      if (!towardTail && _deviceState.followLatest.value) _pauseFollow();
      _movingTowardTail = towardTail;
    } else if (notification is ScrollEndNotification && _movingTowardTail) {
      _movingTowardTail = false;
      // Variable-height slivers may estimate their extent while scrolling.
      // Check after the final layout, once the actual tail is in view.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted ||
            !widget.active ||
            _deviceState.followLatest.value ||
            !_controller.hasClients) {
          return;
        }
        final position = _controller.position;
        if (!position.isScrollingNotifier.value &&
            position.distanceToTail <= 0 &&
            _laidOutLatestLine) {
          _deviceState.followLatest.value = true;
        }
      });
    }
    return false;
  }

  bool get _laidOutLatestLine {
    if (_newerCount == 0) return true;
    final sliver = _newerKey.currentContext?.findRenderObject()
        as RenderSliverMultiBoxAdaptor?;
    final lastChild = sliver?.lastChild;
    return lastChild != null && sliver!.indexOf(lastChild) == _newerCount - 1;
  }

  void _onRowTap(LogcatLine line) {
    if (!_focusNode.hasFocus) {
      _focusNode.requestFocus();
    }
    _pauseFollow();

    final keyboard = HardwareKeyboard.instance;
    final isShift = keyboard.isShiftPressed;
    final isToggle = keyboard.isControlPressed || keyboard.isMetaPressed;

    if (isShift) {
      _selection.selectRange(
        _lastRenderedLines,
        line.id,
        additive: isToggle,
      );
      _lastTapId = null;
      return;
    }

    if (isToggle) {
      _selection.toggle(line.id);
      _lastTapId = null;
      return;
    }

    final now = DateTime.now();
    final isDoubleClick = _lastTapId == line.id &&
        _lastTapAt != null &&
        now.difference(_lastTapAt!) < const Duration(milliseconds: 320);
    _lastTapId = line.id;
    _lastTapAt = now;

    if (isDoubleClick) {
      _lastTapId = null;
      _openLineDetail(line);
      return;
    }

    // Single click selects this row as anchor and copies its raw line so
    // quick single-line copy keeps working with zero extra clicks.
    _selection.selectSingle(line.id);
    Clipboard.setData(ClipboardData(text: line.entry.raw));
  }

  void _copySelected({bool messageOnly = false, bool showFeedback = true}) {
    final picked = _selection.resolveSelectedLines(_lastRenderedLines);
    if (picked.isEmpty) return;
    final payload = formatLogLinesForCopy(picked, messageOnly: messageOnly);
    Clipboard.setData(ClipboardData(text: payload));
    if (!showFeedback || !mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          picked.length == 1
              ? tr('logcatCopiedSingle')
              : tr('logcatCopiedRows', {'count': '${picked.length}'}),
        ),
        behavior: SnackBarBehavior.floating,
        duration: const Duration(seconds: 2),
      ),
    );
  }

  void _openLineDetail(LogcatLine line) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    showLogEntryDetailDialog(
      context,
      line.entry,
      priorityColor: _priorityColor(line.entry.priority, theme, semantic),
      onFilterTag: widget.onFilterByTag != null && line.entry.tag.isNotEmpty
          ? () => widget.onFilterByTag!(line.entry.tag)
          : null,
      onFilterPid: widget.onFilterByPid != null && line.entry.pid.isNotEmpty
          ? () => widget.onFilterByPid!(line.entry.pid)
          : null,
    );
  }

  Future<void> _onRowContextMenu(
    LogcatLine line,
    TapDownDetails details,
  ) async {
    _pauseFollow();
    if (!_selection.isSelected(line.id)) {
      _selection.selectSingle(line.id);
    }
    final selectedCount = _selection.count;
    final overlay =
        Overlay.of(context).context.findRenderObject() as RenderBox?;
    if (overlay == null) return;
    final pos = details.globalPosition;
    final action = await showMenu<String>(
      context: context,
      position: RelativeRect.fromRect(
        Rect.fromLTWH(pos.dx, pos.dy, 1, 1),
        Offset.zero & overlay.size,
      ),
      items: [
        PopupMenuItem(
          value: 'copy_raw',
          child: Row(
            children: [
              const Icon(Icons.copy, size: 15),
              const SizedBox(width: 8),
              Text(
                selectedCount > 1
                    ? '${tr('logcatCopySelected')} ($selectedCount)'
                    : tr('logcatCopyRaw'),
                style: const TextStyle(fontSize: AppFontSize.body),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'copy_msg',
          child: Row(
            children: [
              const Icon(Icons.short_text, size: 15),
              const SizedBox(width: 8),
              Text(
                selectedCount > 1
                    ? '${tr('logcatCopyMessageOnly')} ($selectedCount)'
                    : tr('logcatCopyMessageOnly'),
                style: const TextStyle(fontSize: AppFontSize.body),
              ),
            ],
          ),
        ),
        PopupMenuItem(
          value: 'inspect',
          child: Row(
            children: [
              const Icon(Icons.article_outlined, size: 15),
              const SizedBox(width: 8),
              Text(
                tr('logcatInspectLine'),
                style: const TextStyle(fontSize: AppFontSize.body),
              ),
            ],
          ),
        ),
        if (widget.onFilterByTag != null && line.entry.tag.isNotEmpty) ...[
          const PopupMenuDivider(height: 8),
          PopupMenuItem(
            value: 'filter_tag',
            child: Row(
              children: [
                const Icon(Icons.filter_alt_outlined, size: 15),
                const SizedBox(width: 8),
                Flexible(
                  child: Text(
                    '${tr('logcatFilterByTag')}: ${line.entry.tag}',
                    style: const TextStyle(fontSize: AppFontSize.body),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
            ),
          ),
        ],
        if (widget.onFilterByPid != null && line.entry.pid.isNotEmpty)
          PopupMenuItem(
            value: 'filter_pid',
            child: Row(
              children: [
                const Icon(Icons.memory_outlined, size: 15),
                const SizedBox(width: 8),
                Text(
                  '${tr('logcatFilterByPid')}: ${line.entry.pid}',
                  style: const TextStyle(fontSize: AppFontSize.body),
                ),
              ],
            ),
          ),
      ],
    );
    if (!mounted || action == null) return;
    switch (action) {
      case 'copy_raw':
        _copySelected(messageOnly: false);
      case 'copy_msg':
        _copySelected(messageOnly: true);
      case 'inspect':
        _openLineDetail(line);
      case 'filter_tag':
        widget.onFilterByTag?.call(line.entry.tag);
      case 'filter_pid':
        widget.onFilterByPid?.call(line.entry.pid);
    }
  }

  int _historyEnd(LogcatLines lines, int latestId, bool layoutChanged) {
    if (!_deviceState.followLatest.value) {
      final boundary = lines.indexAfter(_deviceState.reviewAfterId ?? latestId);
      final firstNewer = boundary < lines.length ? lines[boundary].id : null;
      if (layoutChanged ||
          (_newerFirstId != null && firstNewer != _newerFirstId)) {
        final anchor = _visibleAnchor(lines);
        if (anchor != null) {
          _deviceState.reviewAfterId = anchor.id;
          _controller.position.rebaseOnLayout(
              absoluteOffset: anchor.bottom - anchor.viewportHeight);
          return lines.indexAfter(anchor.id);
        }
      }
      return boundary;
    }
    final origin = _liveAfterId;
    if (origin == null || _latestId < 0 || latestId < _latestId) {
      _rebaseLiveOrigin(latestId);
      return lines.length;
    }
    final historyEnd = lines.indexAfter(origin);
    if (lines.length - historyEnd > 240) {
      // A suspended consumer can deliver thousands of lines at once.
      // Scroll the final part of such a burst instead of animating through
      // the entire buffer. The full retained history remains scrollable.
      final cutoff = lines.length - 12;
      _rebaseLiveOrigin(lines[cutoff - 1].id);
      return cutoff;
    }
    return historyEnd;
  }

  /// The reverse viewport's center is just below the history sliver.
  /// Recenter it on the first surviving painted row at the same screen Y.
  ({int id, double top, double bottom, double viewportHeight})? _visibleAnchor(
      LogcatLines lines) {
    final viewport = _viewportKey.currentContext?.findRenderObject();
    if (!_controller.hasClients ||
        viewport is! RenderBox ||
        !viewport.hasSize) {
      return null;
    }
    final viewportTop = viewport.localToGlobal(Offset.zero).dy;
    final height = viewport.size.height;
    var topmost = height;
    ({int id, double top, double bottom, double viewportHeight})? anchor;
    for (final row in _rowBoxes) {
      if (!row.hasSize) continue;
      final top = row.localToGlobal(Offset.zero).dy - viewportTop;
      final bottom = top + row.size.height;
      if (top < topmost && bottom > 0 && lines.containsId(row.id)) {
        topmost = top;
        anchor = (id: row.id, top: top, bottom: bottom, viewportHeight: height);
      }
    }
    return anchor;
  }

  void _updateFixedViewport(LogcatLines lines, double rowHeight,
      {required bool layoutChanged}) {
    if (!_controller.hasClients) return;
    final position = _controller.position;
    position.updateFixedDocument(lines.length, rowHeight);
    if (_deviceState.followLatest.value &&
        (_resetLiveViewport ||
            layoutChanged ||
            _latestId < 0 ||
            position.willJumpToTail)) {
      position.rebaseOnLayout(toTail: true);
      return;
    }
    if (layoutChanged ||
        (_seenRowHeight != null && rowHeight != _seenRowHeight)) {
      final anchor = _visibleAnchor(lines);
      if (anchor != null) {
        final index = lines.indexAfter(anchor.id) - 1;
        position.rebaseOnLayout(absoluteOffset: index * rowHeight - anchor.top);
      }
    } else if (lines.removed != _seenRemoved) {
      // Indices move after FIFO eviction, but a retained row's screen Y
      // stays the same when its known prefix height is subtracted.
      position.rebaseOnLayout(
          offsetShift: (_seenRemoved - lines.removed) * rowHeight);
    }
  }

  @override
  Widget build(BuildContext context) {
    final isMacOS = defaultTargetPlatform == TargetPlatform.macOS;
    return ListenableBuilder(
      listenable: Listenable.merge([
        _deviceState.softWrap,
        _provider.fontSize,
        _provider.compactTime,
        _find,
      ]),
      builder: (context, _) {
        final wrap = _deviceState.softWrap.value;
        final prefFontSize = _provider.fontSize.value;
        final compactTime = _provider.compactTime.value;
        final findQuery = _find.query;

        return Selector<LogcatStateProvider, int>(
          selector: (_, provider) => widget.active
              ? provider.stateFor(widget.deviceSerial).displayedVersion
              : -1,
          builder: (context, _, child) {
            final live = _deviceState.displayed;
            if (widget.active) _inactiveLines = null;
            final lines =
                widget.active ? live : (_inactiveLines ??= live.snapshot());
            _lastRenderedLines = lines;
            final count = lines.length;
            final latestId = count == 0 ? -1 : lines[count - 1].id;
            final highlightQuery =
                findQuery.isNotEmpty ? findQuery : _deviceState.appliedKeyword;

            final wrapChanged = _seenWrap != null && _seenWrap != wrap;
            final fontChanged =
                _seenFontSize != null && _seenFontSize != prefFontSize;
            final compactTimeChanged =
                _seenCompactTime != null && _seenCompactTime != compactTime;
            final highlightChanged = _seenHighlightQuery != null &&
                _seenHighlightQuery != highlightQuery;
            if (wrapChanged ||
                fontChanged ||
                compactTimeChanged ||
                highlightChanged) {
              _rows = Expando<_LogRow>();
            }

            final filterRevision = _deviceState.filterRevision;
            final filterChanged = _seenFilterRevision != null &&
                _seenFilterRevision != filterRevision;
            // Highlight color changes never alter vertical row height, so they
            // must not rebase scroll position away from a Ctrl+F jump target.
            final layoutChanged = wrapChanged ||
                fontChanged ||
                (wrap && compactTimeChanged) ||
                filterChanged;

            if (wrap &&
                widget.horizontalOffset != null &&
                widget.horizontalOffset!.value != 0) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                widget.horizontalOffset?.value = 0;
              });
            }

            if ((filterChanged && _selection.isNotEmpty) ||
                findQuery.isNotEmpty) {
              WidgetsBinding.instance.addPostFrameCallback((_) {
                if (!mounted) return;
                if (filterChanged && _selection.isNotEmpty) {
                  _selection.pruneUnavailable(_lastRenderedLines);
                }
                if (_find.query.isNotEmpty) {
                  _find.syncWithLines(_lastRenderedLines);
                }
              });
            }

            final fontSize = MediaQuery.textScalerOf(context).scale(prefFontSize);
            final rowHeight = math.max(18.0, fontSize * 1.5);
            final metrics = LogcatColumnMetrics.forFont(
              prefFontSize,
              compactTime,
            );

            if (wrapChanged && _deviceState.followLatest.value) {
              _liveAfterId = null;
            }
            if (!wrap) {
              _updateFixedViewport(lines, rowHeight,
                  layoutChanged: layoutChanged);
            }
            final boundary =
                wrap ? _historyEnd(lines, latestId, layoutChanged) : 0;
            _resetLiveViewport = false;
            _seenRemoved = lines.removed;
            _seenRowHeight = rowHeight;
            _seenWrap = wrap;
            _seenFontSize = prefFontSize;
            _seenCompactTime = compactTime;
            _seenHighlightQuery = highlightQuery;
            _seenFilterRevision = filterRevision;
            _latestId = latestId;
            _newerCount = wrap ? count - boundary : 0;
            _newerFirstId = _newerCount == 0 ? null : lines[boundary].id;
            if (count > 0) _scheduleFollow();

            return CallbackShortcuts(
              bindings: {
                SingleActivator(
                  LogicalKeyboardKey.keyF,
                  meta: isMacOS,
                  control: !isMacOS,
                ): _openFindBar,
                SingleActivator(
                  LogicalKeyboardKey.keyC,
                  meta: isMacOS,
                  control: !isMacOS,
                ): () => _copySelected(messageOnly: false),
                SingleActivator(
                  LogicalKeyboardKey.keyC,
                  meta: isMacOS,
                  control: !isMacOS,
                  shift: true,
                ): () => _copySelected(messageOnly: true),
                SingleActivator(
                  LogicalKeyboardKey.keyA,
                  meta: isMacOS,
                  control: !isMacOS,
                ): () {
                  _pauseFollow();
                  _selection.selectAll(_lastRenderedLines);
                },
                const SingleActivator(LogicalKeyboardKey.escape): () {
                  if (_find.visible) {
                    _closeFindBar();
                  } else {
                    _selection.clear();
                  }
                },
                const SingleActivator(LogicalKeyboardKey.arrowUp): () {
                  _pauseFollow();
                  final nextId =
                      _selection.moveFocus(_lastRenderedLines, -1, extend: false);
                  if (nextId != null) _jumpToLineId(nextId);
                },
                const SingleActivator(LogicalKeyboardKey.arrowDown): () {
                  _pauseFollow();
                  final nextId =
                      _selection.moveFocus(_lastRenderedLines, 1, extend: false);
                  if (nextId != null) _jumpToLineId(nextId);
                },
                const SingleActivator(LogicalKeyboardKey.arrowUp, shift: true):
                    () {
                  _pauseFollow();
                  final nextId =
                      _selection.moveFocus(_lastRenderedLines, -1, extend: true);
                  if (nextId != null) _jumpToLineId(nextId);
                },
                const SingleActivator(LogicalKeyboardKey.arrowDown,
                    shift: true): () {
                  _pauseFollow();
                  final nextId =
                      _selection.moveFocus(_lastRenderedLines, 1, extend: true);
                  if (nextId != null) _jumpToLineId(nextId);
                },
              },
              child: Focus(
                focusNode: _focusNode,
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    LayoutBuilder(builder: (context, constraints) {
                      final width = wrap
                          ? constraints.maxWidth
                          : math.max(
                              constraints.maxWidth,
                              metrics.prefixWidth +
                                  80 +
                                  lines.widestColumns * fontSize * 0.65,
                            );
                      return Listener(
                        onPointerSignal: _handlePointerSignal,
                        onPointerMove: _handlePointerMove,
                        onPointerUp: (_) => _endGutterDrag(),
                        onPointerCancel: (_) => _endGutterDrag(),
                        child: Scrollbar(
                          controller: _controller,
                          thumbVisibility: count > 0,
                          interactive: true,
                          notificationPredicate: (notice) =>
                              notice.metrics.axis == Axis.vertical,
                          child: Scrollbar(
                            controller: _horizontal,
                            thumbVisibility: !wrap && count > 0,
                            interactive: true,
                            notificationPredicate: (notice) =>
                                notice.metrics.axis == Axis.horizontal,
                            child: ScrollConfiguration(
                              behavior: ScrollConfiguration.of(context)
                                  .copyWith(scrollbars: false),
                              child: SingleChildScrollView(
                                controller: _horizontal,
                                scrollDirection: Axis.horizontal,
                                child: SizedBox(
                                  width: width,
                                  height: constraints.maxHeight,
                                  child: NotificationListener<
                                      ScrollMetricsNotification>(
                                    onNotification: _onMetrics,
                                    child: NotificationListener<
                                        ScrollNotification>(
                                      key: _viewportKey,
                                      onNotification: _onScroll,
                                      child: CustomScrollView(
                                        key: PageStorageKey(
                                            'logcat:${widget.deviceSerial}'),
                                        controller: _controller,
                                        reverse: wrap,
                                        center: wrap ? _historyKey : null,
                                        physics: const ClampingScrollPhysics(),
                                        slivers: [
                                          if (wrap) ...[
                                            _buildSliver(
                                              lines,
                                              key: _newerKey,
                                              start: boundary,
                                              end: count,
                                              wrap: true,
                                              rowHeight: rowHeight,
                                              fontSize: prefFontSize,
                                              compactTime: compactTime,
                                              metrics: metrics,
                                              highlightQuery: highlightQuery,
                                            ),
                                            _buildSliver(
                                              lines,
                                              key: _historyKey,
                                              start: 0,
                                              end: boundary,
                                              newestFirst: true,
                                              wrap: true,
                                              rowHeight: rowHeight,
                                              fontSize: prefFontSize,
                                              compactTime: compactTime,
                                              metrics: metrics,
                                              highlightQuery: highlightQuery,
                                            ),
                                          ] else
                                            _buildSliver(
                                              lines,
                                              key: _historyKey,
                                              start: 0,
                                              end: count,
                                              wrap: false,
                                              rowHeight: rowHeight,
                                              fontSize: prefFontSize,
                                              compactTime: compactTime,
                                              metrics: metrics,
                                              highlightQuery: highlightQuery,
                                            ),
                                        ],
                                      ),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      );
                    }),
                    if (count == 0) const _EmptyLogList(),
                    if (_find.visible)
                      _InPageFindOverlay(
                        controller: _findTextCtrl,
                        focusNode: _findFocusNode,
                        find: _find,
                        onChanged: _onFindQueryChanged,
                        onPrev: () => _stepFind(-1),
                        onNext: () => _stepFind(1),
                        onClose: _closeFindBar,
                      ),
                    if (count > 0)
                      _SelectionActionBar(
                        selection: _selection,
                        topOffset: _find.visible ? 56 : 8,
                        onCopyRaw: () => _copySelected(messageOnly: false),
                        onCopyMessage: () => _copySelected(messageOnly: true),
                        onSelectAll: () {
                          _pauseFollow();
                          _selection.selectAll(_lastRenderedLines);
                        },
                        onClear: _selection.clear,
                      ),
                    if (count > 0)
                      _ScrollJumpOverlay(
                        followLatest: _deviceState.followLatest,
                        unseenRows: _deviceState.unseenRows,
                        onJumpTop: _jumpToTop,
                        onJumpBottom: () =>
                            _deviceState.followLatest.value = true,
                      ),
                  ],
                ),
              ),
            );
          },
        );
      },
    );
  }

  Widget _buildSliver(
    LogcatLines lines, {
    required Key key,
    required int start,
    required int end,
    required bool wrap,
    required double rowHeight,
    required double fontSize,
    required bool compactTime,
    required LogcatColumnMetrics metrics,
    required String highlightQuery,
    bool newestFirst = false,
  }) {
    final delegate = SliverChildBuilderDelegate(
      (context, index) {
        final line = lines[newestFirst ? end - 1 - index : start + index];
        return _rows[line] ??= _LogRow(
          key: ValueKey(line.id),
          line: line,
          rowBoxes: _rowBoxes,
          softWrap: wrap,
          fontSize: fontSize,
          compactTime: compactTime,
          metrics: metrics,
          highlightQuery: highlightQuery,
          highlightRules: widget.highlightRules,
          highlightVersion: widget.highlightVersion,
          selection: _selection,
          find: _find,
          onTap: () => _onRowTap(line),
          onGutterPointerDown: (e) => _onGutterPointerDown(line, e),
          onSecondaryTapDown: (d) => _onRowContextMenu(line, d),
        );
      },
      childCount: end - start,
      addAutomaticKeepAlives: false,
      findChildIndexCallback: (key) {
        final id = (key as ValueKey<int>).value;
        final index = lines.indexAfter(id) - 1;
        if (index < start || index >= end || lines[index].id != id) return null;
        return newestFirst ? end - 1 - index : index - start;
      },
    );
    return wrap
        ? SliverList(key: key, delegate: delegate)
        : SliverFixedExtentList(
            key: key, itemExtent: rowHeight, delegate: delegate);
  }
}

/// Floating `Ctrl/Cmd+F` in-page search overlay that keeps surrounding log
/// context visible while jumping between matches.
class _InPageFindOverlay extends StatelessWidget {
  const _InPageFindOverlay({
    required this.controller,
    required this.focusNode,
    required this.find,
    required this.onChanged,
    required this.onPrev,
    required this.onNext,
    required this.onClose,
  });

  final TextEditingController controller;
  final FocusNode focusNode;
  final LogFindController find;
  final ValueChanged<String> onChanged;
  final VoidCallback onPrev;
  final VoidCallback onNext;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final hasQuery = find.query.isNotEmpty;
    final countText = !hasQuery
        ? ''
        : (find.matchCount == 0
            ? tr('logcatFindNoMatch')
            : '${find.activeIndex + 1} / ${find.matchCount}');

    return Positioned(
      top: 8,
      right: 18,
      child: Material(
        elevation: 6,
        color: semantic.surfaceElevated,
        borderRadius: BorderRadius.circular(AppRadius.md),
        child: Container(
          width: 360,
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 5),
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(AppRadius.md),
            border: Border.all(
              color: theme.colorScheme.primary.withValues(alpha: 0.45),
            ),
          ),
          child: Row(
            children: [
              Icon(Icons.search,
                  size: 16, color: theme.colorScheme.onSurfaceVariant),
              const SizedBox(width: 6),
              Expanded(
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.escape): onClose,
                  },
                  child: TextField(
                    controller: controller,
                    focusNode: focusNode,
                    onChanged: onChanged,
                    onSubmitted: (_) {
                      if (HardwareKeyboard.instance.isShiftPressed) {
                        onPrev();
                      } else {
                        onNext();
                      }
                      focusNode.requestFocus();
                    },
                    style: const TextStyle(fontSize: AppFontSize.body),
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: tr('logcatFindHint'),
                      hintStyle: TextStyle(
                        fontSize: AppFontSize.md,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                      border: InputBorder.none,
                      contentPadding: const EdgeInsets.symmetric(vertical: 6),
                    ),
                  ),
                ),
              ),
              if (countText.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 6),
                  child: Text(
                    countText,
                    style: TextStyle(
                      fontSize: AppFontSize.sm,
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      fontWeight: FontWeight.w600,
                      color: find.matchCount == 0
                          ? semantic.danger
                          : theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              IconButton(
                tooltip: tr('logcatFindPrev'),
                icon: const Icon(Icons.keyboard_arrow_up, size: 17),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                padding: EdgeInsets.zero,
                onPressed: find.matchCount > 0 ? onPrev : null,
              ),
              IconButton(
                tooltip: tr('logcatFindNext'),
                icon: const Icon(Icons.keyboard_arrow_down, size: 17),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                padding: EdgeInsets.zero,
                onPressed: find.matchCount > 0 ? onNext : null,
              ),
              IconButton(
                tooltip: tr('close'),
                icon: const Icon(Icons.close, size: 15),
                visualDensity: VisualDensity.compact,
                constraints: const BoxConstraints(minWidth: 26, minHeight: 26),
                padding: EdgeInsets.zero,
                onPressed: onClose,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Floating multi-line selection action bar overlaid at top-right of LogcatList.
class _SelectionActionBar extends StatelessWidget {
  const _SelectionActionBar({
    required this.selection,
    required this.topOffset,
    required this.onCopyRaw,
    required this.onCopyMessage,
    required this.onSelectAll,
    required this.onClear,
  });

  final LogSelectionController selection;
  final double topOffset;
  final VoidCallback onCopyRaw;
  final VoidCallback onCopyMessage;
  final VoidCallback onSelectAll;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: selection,
      builder: (context, _) {
        if (selection.isEmpty) return const SizedBox.shrink();
        final theme = Theme.of(context);
        final semantic = AppSemanticColors.of(context);
        final count = selection.count;
        final label = count == 1
            ? tr('logcatSelectedSingleHint')
            : tr('logcatSelectedCount', {'count': '$count'});

        return Positioned(
          top: topOffset,
          right: 18,
          child: Material(
            elevation: 4,
            color: semantic.surfaceElevated,
            borderRadius: BorderRadius.circular(AppRadius.md),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(AppRadius.md),
                border: Border.all(
                  color: theme.colorScheme.primary.withValues(alpha: 0.45),
                ),
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    Icons.checklist_rtl,
                    size: 14,
                    color: theme.colorScheme.primary,
                  ),
                  const SizedBox(width: 6),
                  Text(
                    label,
                    style: TextStyle(
                      fontSize: AppFontSize.md,
                      fontWeight: FontWeight.w600,
                      color: theme.colorScheme.onSurface,
                    ),
                  ),
                  const SizedBox(width: 10),
                  FilledButton.icon(
                    onPressed: onCopyRaw,
                    icon: const Icon(Icons.copy, size: 13),
                    label: Text(
                      tr('logcatCopySelected'),
                      style: const TextStyle(fontSize: AppFontSize.md),
                    ),
                    style: FilledButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 10, vertical: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                  const SizedBox(width: 6),
                  OutlinedButton.icon(
                    onPressed: onCopyMessage,
                    icon: const Icon(Icons.short_text, size: 13),
                    label: Text(
                      tr('logcatCopyMessageOnly'),
                      style: const TextStyle(fontSize: AppFontSize.md),
                    ),
                    style: OutlinedButton.styleFrom(
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(
                          horizontal: 8, vertical: 6),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                  ),
                  const SizedBox(width: 4),
                  IconButton(
                    icon: const Icon(Icons.select_all, size: 15),
                    tooltip: tr('logcatSelectAll'),
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 26, minHeight: 26),
                    padding: EdgeInsets.zero,
                    onPressed: onSelectAll,
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 15),
                    tooltip: tr('logcatClearSelection'),
                    visualDensity: VisualDensity.compact,
                    constraints:
                        const BoxConstraints(minWidth: 26, minHeight: 26),
                    padding: EdgeInsets.zero,
                    onPressed: onClear,
                  ),
                ],
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Floating bottom-right pill when scrolled away from live tail.
class _ScrollJumpOverlay extends StatelessWidget {
  const _ScrollJumpOverlay({
    required this.followLatest,
    required this.unseenRows,
    required this.onJumpTop,
    required this.onJumpBottom,
  });

  final ValueNotifier<bool> followLatest;
  final ValueNotifier<int> unseenRows;
  final VoidCallback onJumpTop;
  final VoidCallback onJumpBottom;

  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: followLatest,
      builder: (context, following, _) {
        if (following) return const SizedBox.shrink();
        final theme = Theme.of(context);
        final semantic = AppSemanticColors.of(context);
        return Positioned(
          bottom: 14,
          right: 18,
          child: ValueListenableBuilder<int>(
            valueListenable: unseenRows,
            builder: (context, unseen, _) {
              final label = unseen > 0
                  ? tr('logcatNewRows', {'count': '$unseen'})
                  : tr('logcatJumpBottom');
              return Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Material(
                    elevation: 3,
                    color: semantic.surfaceElevated,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                    child: Tooltip(
                      message: tr('logcatJumpTop'),
                      child: InkWell(
                        borderRadius: BorderRadius.circular(AppRadius.full),
                        onTap: onJumpTop,
                        child: Container(
                          padding: const EdgeInsets.all(7),
                          decoration: BoxDecoration(
                            borderRadius: BorderRadius.circular(AppRadius.full),
                            border: Border.all(color: semantic.borderSubtle),
                          ),
                          child: Icon(
                            Icons.vertical_align_top,
                            size: 15,
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Material(
                    elevation: 4,
                    color: theme.colorScheme.primary,
                    borderRadius: BorderRadius.circular(AppRadius.full),
                    child: InkWell(
                      borderRadius: BorderRadius.circular(AppRadius.full),
                      onTap: onJumpBottom,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 12, vertical: 7),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.arrow_downward,
                              size: 14,
                              color: theme.colorScheme.onPrimary,
                            ),
                            const SizedBox(width: 5),
                            Text(
                              label,
                              style: TextStyle(
                                fontSize: AppFontSize.md,
                                fontWeight: FontWeight.w600,
                                color: theme.colorScheme.onPrimary,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ],
              );
            },
          ),
        );
      },
    );
  }
}

class _LogRowMarker extends SingleChildRenderObjectWidget {
  const _LogRowMarker(this.id, this.rows, {required super.child});

  final int id;
  final Set<_LogRowBox> rows;

  @override
  _LogRowBox createRenderObject(BuildContext context) => _LogRowBox(id, rows);
}

class _LogRowBox extends RenderProxyBox {
  _LogRowBox(this.id, this.rows);

  final int id;
  final Set<_LogRowBox> rows;

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    rows.add(this);
  }

  @override
  void detach() {
    rows.remove(this);
    super.detach();
  }
}

class _LogScrollController extends ScrollController {
  _LogScrollController(
    this.historyKey, {
    required this.onIdle,
    required this.restoreAtTail,
  });

  final GlobalKey historyKey;
  final VoidCallback onIdle;
  final bool Function() restoreAtTail;

  @override
  _LogScrollPosition get position => super.position as _LogScrollPosition;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) {
    return _LogScrollPosition(
      historyKey: historyKey,
      physics: physics,
      context: context,
      oldPosition: oldPosition,
      onIdle: onIdle,
      rebase: oldPosition == null && restoreAtTail(),
    );
  }
}

class _LogScrollPosition extends ScrollPositionWithSingleContext {
  _LogScrollPosition({
    required this.historyKey,
    required super.physics,
    required super.context,
    super.oldPosition,
    required this.onIdle,
    required bool rebase,
  })  : _rebase = rebase,
        _toTail = rebase;

  final GlobalKey historyKey;
  final VoidCallback onIdle;
  bool _rebase;
  double? _offsetShift;
  double? _absoluteOffset;
  bool _toTail;
  int _fixedCount = 0;
  double? _fixedExtent;

  bool get willJumpToTail => _rebase && _toTail;
  bool get tailAtMax => axisDirection == AxisDirection.down;
  double get tail => tailAtMax ? maxScrollExtent : minScrollExtent;
  double get distanceToTail => tailAtMax ? tail - pixels : pixels - tail;

  bool get isIdle => activity is IdleScrollActivity;
  bool get isFollowingTail => activity is _FollowTailActivity;

  void rebaseOnLayout({
    double? offsetShift,
    double? absoluteOffset,
    bool toTail = false,
  }) {
    _rebase = true;
    _offsetShift = offsetShift;
    _absoluteOffset = absoluteOffset;
    _toTail = toTail;
  }

  void rememberOffset() => saveScrollOffset();

  void followTail() => beginActivity(_FollowTailActivity(this));

  void stopFollowingTail() {
    if (isFollowingTail) goIdle();
  }

  @override
  void beginActivity(ScrollActivity? newActivity) {
    super.beginActivity(newActivity);
    if (newActivity is IdleScrollActivity) onIdle();
  }

  void updateFixedDocument(int count, double extent) {
    _fixedCount = count;
    _fixedExtent = extent;
  }

  @override
  bool applyViewportDimension(double viewportDimension) {
    final result = super.applyViewportDimension(viewportDimension);
    final extent = _fixedExtent;
    if (_rebase && tailAtMax && extent != null) {
      // Known dimensions let the viewport correct its origin before the
      // sliver constructs any children for the old scroll position.
      _applyRebase(0, math.max(0, _fixedCount * extent - viewportDimension));
    }
    return result;
  }

  bool _applyRebase(double minScrollExtent, double maxScrollExtent) {
    if (!_rebase) return false;
    _rebase = false;
    final target = _toTail
        ? (tailAtMax ? maxScrollExtent : minScrollExtent)
        : _absoluteOffset ?? 0;
    final shift = _offsetShift ?? target - pixels;
    final corrected = tailAtMax
        ? (pixels + shift).clamp(minScrollExtent, maxScrollExtent)
        : pixels + shift;
    _offsetShift = null;
    _absoluteOffset = null;
    _toTail = false;
    if (corrected == pixels) return false;
    correctBy(corrected - pixels);
    return true;
  }

  @override
  bool applyContentDimensions(double minScrollExtent, double maxScrollExtent) {
    if (_applyRebase(minScrollExtent, maxScrollExtent)) return false;
    if (!tailAtMax && maxScrollExtent == 0) {
      final history =
          historyKey.currentContext?.findRenderObject() as RenderSliver?;
      final extent = history?.geometry?.scrollExtent;
      if (extent != null) {
        maxScrollExtent = extent - viewportDimension;
        // Underfilled logs grow from the top like an editor. This also
        // prevents a blank viewport if all rows before the origin expire.
        minScrollExtent = math.min(minScrollExtent, maxScrollExtent);
      }
    }
    return super.applyContentDimensions(minScrollExtent, maxScrollExtent);
  }
}

/// Follows the changing laid-out tail with one damped motion. A new batch
/// updates the target without restarting the animation or losing velocity.
/// Flutter replaces this activity when a wheel, drag or scrollbar takes over.
class _FollowTailActivity extends ScrollActivity {
  _FollowTailActivity(_LogScrollPosition position) : super(position) {
    _ticker = position.context.vsync.createTicker(_tick)..start();
  }

  late final Ticker _ticker;
  Duration _lastTick = Duration.zero;
  double _velocity = 0;

  @override
  bool get shouldIgnorePointer => false;

  @override
  bool get isScrolling => true;

  @override
  double get velocity =>
      (delegate as _LogScrollPosition).tailAtMax ? -_velocity : _velocity;

  void _tick(Duration elapsed) {
    final position = delegate as _LogScrollPosition;
    final target = position.tail;
    final distance = position.distanceToTail;
    final seconds =
        (elapsed - _lastTick).inMicroseconds / Duration.microsecondsPerSecond;
    _lastTick = elapsed;
    if (distance <= 0.25) {
      position.setPixels(target);
      position.goIdle();
      return;
    }

    const frequency = 35.0;
    final coefficient = _velocity + frequency * distance;
    final damping = math.exp(-frequency * seconds);
    final remaining = (distance + coefficient * seconds) * damping;
    // Bound a single frame's layout work even with exceptionally long rows.
    final step = (distance - remaining).clamp(
      0.0,
      math.min(
          distance, position.viewportDimension / (position.tailAtMax ? 1 : 3)),
    );
    if (seconds > 0) {
      _velocity = step < distance - remaining
          ? -step / seconds
          : (_velocity - frequency * coefficient * seconds) * damping;
    }
    position.setPixels(position.pixels + (position.tailAtMax ? step : -step));
  }

  @override
  void dispose() {
    _ticker.dispose();
    super.dispose();
  }
}

class _EmptyLogList extends StatelessWidget {
  const _EmptyLogList();

  @override
  Widget build(BuildContext context) {
    context.watch<LocaleProvider?>();
    final theme = Theme.of(context);
    final color = theme.colorScheme.onSurfaceVariant;
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.article_outlined, size: 48, color: color.withAlpha(80)),
          const SizedBox(height: 12),
          Text(tr('logcatSelectDevice'),
              style: theme.textTheme.bodyMedium?.copyWith(color: color)),
          const SizedBox(height: 4),
          Text(tr('logsHint'),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: color.withAlpha(150))),
        ],
      ),
    );
  }
}

Color _priorityColor(
  String prio,
  ThemeData theme,
  AppSemanticColors semantic,
) {
  final isDark = theme.brightness == Brightness.dark;
  switch (prio) {
    case 'V':
      return theme.colorScheme.onSurfaceVariant;
    case 'D':
      return semantic.info;
    case 'I':
      return semantic.success;
    case 'W':
      return semantic.warning;
    case 'E':
      return semantic.danger;
    case 'F':
      return isDark ? const Color(0xFFFF7B72) : const Color(0xFFA40E26);
    default:
      return theme.colorScheme.onSurfaceVariant;
  }
}

class _LogRow extends StatefulWidget {
  const _LogRow({
    required super.key,
    required this.line,
    required this.rowBoxes,
    required this.softWrap,
    required this.fontSize,
    required this.compactTime,
    required this.metrics,
    required this.highlightQuery,
    required this.highlightRules,
    required this.highlightVersion,
    required this.selection,
    required this.find,
    required this.onTap,
    required this.onGutterPointerDown,
    required this.onSecondaryTapDown,
  });

  final LogcatLine line;
  final Set<_LogRowBox> rowBoxes;
  final bool softWrap;
  final double fontSize;
  final bool compactTime;
  final LogcatColumnMetrics metrics;
  final String highlightQuery;
  final List<HighlightRule> highlightRules;
  final int highlightVersion;
  final LogSelectionController selection;
  final LogFindController find;
  final VoidCallback onTap;
  final void Function(PointerDownEvent event) onGutterPointerDown;
  final void Function(TapDownDetails details) onSecondaryTapDown;

  @override
  State<_LogRow> createState() => _LogRowState();
}

class _LogRowState extends State<_LogRow> {
  // ValueNotifier instead of setState so hovering rows only repaints the outer
  // background/checkbox decorator and NEVER rebuilds _buildLogEntryContent or
  // re-runs HighlightRules.match.
  final ValueNotifier<bool> _hovered = ValueNotifier<bool>(false);
  late Listenable _rowListenable;
  Color? _matchedRuleColor;

  @override
  void initState() {
    super.initState();
    _rowListenable =
        Listenable.merge([widget.selection, widget.find, _hovered]);
    _matchedRuleColor =
        HighlightRules.match(widget.highlightRules, widget.line.entry, tr)
            ?.color;
  }

  @override
  void didUpdateWidget(_LogRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.selection != widget.selection ||
        oldWidget.find != widget.find) {
      _rowListenable =
          Listenable.merge([widget.selection, widget.find, _hovered]);
    }
    if (oldWidget.line != widget.line ||
        oldWidget.highlightVersion != widget.highlightVersion ||
        oldWidget.highlightRules != widget.highlightRules) {
      _matchedRuleColor =
          HighlightRules.match(widget.highlightRules, widget.line.entry, tr)
              ?.color;
    }
  }

  @override
  void dispose() {
    _hovered.dispose();
    super.dispose();
  }

  Color? _adaptiveRuleColor(Color? raw, ThemeData theme) {
    if (raw == null) return null;
    final isDark = theme.brightness == Brightness.dark;
    // Standard Material Colors.cyan is washed out on white backgrounds.
    if (!isDark && raw == Colors.cyan) return const Color(0xFF0E7490);
    if (!isDark && raw == Colors.lightBlue) return const Color(0xFF0369A1);
    return raw;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final isDark = theme.brightness == Brightness.dark;
    final mono = TextStyle(
      fontFamily: AppFontFamily.mono,
      fontFamilyFallback: AppFontFamily.monoFallback,
      height: 1.5,
    );
    final entry = widget.line.entry;
    final highlightColor = _adaptiveRuleColor(_matchedRuleColor, theme);
    final prio = entry.priority;

    Color? baseAccent;
    Color? baseBg;
    if (prio == 'E' || prio == 'F') {
      baseAccent = semantic.danger;
      baseBg = semantic.danger.withValues(alpha: isDark ? 0.13 : 0.07);
    } else if (prio == 'W') {
      baseAccent = semantic.warning;
      baseBg = semantic.warning.withValues(alpha: isDark ? 0.10 : 0.06);
    } else if (highlightColor != null) {
      baseAccent = highlightColor;
      baseBg = highlightColor.withValues(alpha: isDark ? 0.11 : 0.07);
    } else if (widget.line.id.isOdd) {
      baseBg = theme.colorScheme.onSurface.withValues(alpha: 0.018);
    }

    final messageColor = highlightColor ??
        ((prio == 'E' || prio == 'F')
            ? semantic.danger
            : (prio == 'W'
                ? semantic.warning
                : theme.colorScheme.onSurface));

    return _LogRowMarker(
      widget.line.id,
      widget.rowBoxes,
      child: MouseRegion(
        onEnter: (_) => _hovered.value = true,
        onExit: (_) => _hovered.value = false,
        child: ListenableBuilder(
          listenable: _rowListenable,
          builder: (context, child) {
            final selected = widget.selection.isSelected(widget.line.id);
            final isActiveFind = widget.find.activeLineId == widget.line.id;
            final hovered = _hovered.value;
            final anySelected = widget.selection.isNotEmpty;
            final showCheckbox = selected || hovered || anySelected;

            final bg = selected
                ? theme.colorScheme.primary
                    .withValues(alpha: isDark ? 0.24 : 0.14)
                : isActiveFind
                    ? semantic.warning
                        .withValues(alpha: isDark ? 0.28 : 0.20)
                    : hovered
                        ? theme.colorScheme.onSurface
                            .withValues(alpha: isDark ? 0.06 : 0.04)
                        : baseBg;

            final leftAccent = selected
                ? theme.colorScheme.primary
                : isActiveFind
                    ? semantic.warning
                    : (baseAccent ?? Colors.transparent);

            return GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onTap,
              onSecondaryTapDown: widget.onSecondaryTapDown,
              child: Container(
                decoration: BoxDecoration(
                  color: bg,
                  border: Border(
                    left: BorderSide(
                      color: leftAccent,
                      width: 3,
                    ),
                  ),
                ),
                padding: const EdgeInsets.only(left: 4, right: 16),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Listener(
                      behavior: HitTestBehavior.opaque,
                      onPointerDown: widget.onGutterPointerDown,
                      child: MouseRegion(
                        cursor: SystemMouseCursors.click,
                        child: SizedBox(
                          width: widget.metrics.checkboxWidth,
                          height: math.max(18.0, widget.fontSize * 1.5),
                          child: Center(
                            child: showCheckbox
                                ? Icon(
                                    selected
                                        ? Icons.check_box
                                        : Icons.check_box_outline_blank,
                                    size: 13,
                                    color: selected
                                        ? theme.colorScheme.primary
                                        : theme.colorScheme.onSurfaceVariant
                                            .withValues(alpha: 0.45),
                                  )
                                : const SizedBox.shrink(),
                          ),
                        ),
                      ),
                    ),
                    Expanded(child: child!),
                  ],
                ),
              ),
            );
          },
          child: _buildLogEntryContent(
            entry,
            theme,
            semantic,
            mono,
            messageColor,
            highlightColor,
          ),
        ),
      ),
    );
  }

  Widget _message(
    String text,
    TextStyle style,
    AppSemanticColors semantic,
  ) {
    final normalized = text.replaceAll('\n', '↵ ');
    final kw = widget.highlightQuery.trim();
    if (kw.isEmpty) {
      return Text(
        normalized,
        style: style,
        maxLines: widget.softWrap ? null : 1,
        softWrap: widget.softWrap,
      );
    }
    return Text.rich(
      _highlightKeywordSpan(normalized, kw, style, semantic),
      style: style,
      maxLines: widget.softWrap ? null : 1,
      softWrap: widget.softWrap,
    );
  }

  TextSpan _highlightKeywordSpan(
    String text,
    String keyword,
    TextStyle baseStyle,
    AppSemanticColors semantic,
  ) {
    final lower = text.toLowerCase();
    final kwLower = keyword.toLowerCase();
    if (!lower.contains(kwLower)) {
      return TextSpan(text: text);
    }
    final spans = <TextSpan>[];
    var start = 0;
    while (start < text.length) {
      final idx = lower.indexOf(kwLower, start);
      if (idx < 0) {
        spans.add(TextSpan(text: text.substring(start)));
        break;
      }
      if (idx > start) {
        spans.add(TextSpan(text: text.substring(start, idx)));
      }
      spans.add(TextSpan(
        text: text.substring(idx, idx + keyword.length),
        style: baseStyle.copyWith(
          backgroundColor: semantic.warning.withValues(alpha: 0.40),
          fontWeight: FontWeight.w700,
        ),
      ));
      start = idx + keyword.length;
    }
    return TextSpan(children: spans);
  }

  Widget _buildLogEntryContent(
    LogEntry entry,
    ThemeData theme,
    AppSemanticColors semantic,
    TextStyle mono,
    Color messageColor,
    Color? highlightColor,
  ) {
    final bodySize = widget.fontSize;
    final metaSize = math.max(9.5, widget.fontSize - 1.0);

    if (entry.isContinuation) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text('│ ',
              style:
                  mono.copyWith(fontSize: bodySize, color: theme.dividerColor)),
          Expanded(
            child: _message(
              entry.message,
              mono.copyWith(
                fontSize: bodySize,
                color: highlightColor ?? theme.colorScheme.onSurfaceVariant,
              ),
              semantic,
            ),
          ),
        ],
      );
    }
    if (entry.time.isEmpty) {
      return _message(
        entry.raw,
        mono.copyWith(fontSize: bodySize, color: messageColor),
        semantic,
      );
    }

    final m = widget.metrics;
    final prioColor = _priorityColor(entry.priority, theme, semantic);
    final displayTime = _formatDisplayTime(entry.time, widget.compactTime);
    final pidTid = '${entry.pid}-${entry.tid}';
    final tagText = entry.tag.replaceAll('\n', '↵ ');
    final tagWidget = Text(
      tagText,
      style: mono.copyWith(
        fontSize: metaSize,
        color: theme.colorScheme.primary,
        fontWeight: FontWeight.w500,
      ),
      overflow: TextOverflow.ellipsis,
      softWrap: false,
      maxLines: 1,
    );

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: m.timeWidth,
          child: Text(
            displayTime,
            style: mono.copyWith(
                fontSize: metaSize, color: theme.colorScheme.onSurfaceVariant),
            softWrap: false,
            maxLines: 1,
            overflow: TextOverflow.clip,
          ),
        ),
        SizedBox(width: m.gap),
        SizedBox(
          width: m.tagWidth,
          child: tagText.length > 20
              ? Tooltip(
                  message: entry.tag,
                  waitDuration: const Duration(milliseconds: 450),
                  child: tagWidget,
                )
              : tagWidget,
        ),
        SizedBox(width: m.gap),
        SizedBox(
          width: m.pidWidth,
          child: Text(
            pidTid,
            style: mono.copyWith(fontSize: metaSize, color: semantic.success),
            softWrap: false,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        SizedBox(width: m.gap),
        Container(
          width: m.levelWidth,
          alignment: Alignment.center,
          decoration: BoxDecoration(
              color: prioColor.withValues(alpha: 0.16),
              borderRadius: BorderRadius.circular(3)),
          child: Text(
            entry.priority,
            style: mono.copyWith(
              fontSize: metaSize,
              fontWeight: FontWeight.w700,
              color: prioColor,
            ),
            maxLines: 1,
          ),
        ),
        SizedBox(width: m.gap),
        Expanded(
          child: _message(
            entry.message,
            mono.copyWith(fontSize: bodySize, color: messageColor),
            semantic,
          ),
        ),
      ],
    );
  }

  static final _timePattern =
      RegExp(r'^(\d{2})-(\d{2})\s+(\d{2}:\d{2}:\d{2}\.\d+)$');
  static final _yearTimePattern =
      RegExp(r'^\d{4}-\d{2}-\d{2}\s+(\d{2}:\d{2}:\d{2}\.\d+)$');

  String _formatDisplayTime(String raw, bool compact) {
    final trimmed = raw.trim();
    if (compact) {
      final mYear = _yearTimePattern.firstMatch(trimmed);
      final clock =
          mYear?.group(1) ?? _timePattern.firstMatch(trimmed)?.group(3);
      if (clock != null) {
        // Trim microsecond precision (6 digits) to millisecond (3 digits) for compact view.
        return clock.length > 12 ? clock.substring(0, 12) : clock;
      }
      return trimmed;
    }
    final m = _timePattern.firstMatch(trimmed);
    if (m == null) return trimmed;
    final month = int.parse(m.group(1)!);
    final day = int.parse(m.group(2)!);
    final now = DateTime.now();
    var year = now.year;
    final parsedThisYear = DateTime(year, month, day);
    if (parsedThisYear.difference(now).inDays > 30) {
      year -= 1;
    }
    return '$year-$trimmed';
  }
}
