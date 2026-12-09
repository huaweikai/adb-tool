import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';

enum BodyViewMode { tree, pretty, form, image, raw }

class _DetectedImageInfo {
  final String label;
  final String mime;
  final String ext;

  const _DetectedImageInfo({
    required this.label,
    required this.mime,
    required this.ext,
  });
}

_DetectedImageInfo _detectImageInfo(Uint8List bytes, String? contentType) {
  if (bytes.length >= 8 &&
      bytes[0] == 0x89 &&
      bytes[1] == 0x50 &&
      bytes[2] == 0x4E &&
      bytes[3] == 0x47) {
    return const _DetectedImageInfo(label: 'PNG', mime: 'image/png', ext: 'png');
  }
  if (bytes.length >= 3 &&
      bytes[0] == 0xFF &&
      bytes[1] == 0xD8 &&
      bytes[2] == 0xFF) {
    return const _DetectedImageInfo(
      label: 'JPEG',
      mime: 'image/jpeg',
      ext: 'jpg',
    );
  }
  if (bytes.length >= 6 &&
      bytes[0] == 0x47 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46) {
    return const _DetectedImageInfo(label: 'GIF', mime: 'image/gif', ext: 'gif');
  }
  if (bytes.length >= 12 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    return const _DetectedImageInfo(
      label: 'WEBP',
      mime: 'image/webp',
      ext: 'webp',
    );
  }
  if (bytes.length >= 2 && bytes[0] == 0x42 && bytes[1] == 0x4D) {
    return const _DetectedImageInfo(label: 'BMP', mime: 'image/bmp', ext: 'bmp');
  }
  final ct = (contentType ?? '').toLowerCase();
  if (ct.contains('jpeg') || ct.contains('jpg')) {
    return const _DetectedImageInfo(
      label: 'JPEG',
      mime: 'image/jpeg',
      ext: 'jpg',
    );
  }
  if (ct.contains('webp')) {
    return const _DetectedImageInfo(
      label: 'WEBP',
      mime: 'image/webp',
      ext: 'webp',
    );
  }
  if (ct.contains('gif')) {
    return const _DetectedImageInfo(label: 'GIF', mime: 'image/gif', ext: 'gif');
  }
  if (ct.contains('png')) {
    return const _DetectedImageInfo(label: 'PNG', mime: 'image/png', ext: 'png');
  }
  return const _DetectedImageInfo(
    label: 'IMAGE',
    mime: 'application/octet-stream',
    ext: 'bin',
  );
}

class JsonTreeNode {
  final String path;
  final String? keyLabel;
  final bool isArrayElement;
  final dynamic value;
  final int depth;
  final List<JsonTreeNode> children;

  const JsonTreeNode({
    required this.path,
    required this.keyLabel,
    required this.isArrayElement,
    required this.value,
    required this.depth,
    this.children = const [],
  });

  bool get isObject => value is Map;
  bool get isArray => value is List;
  bool get isContainer => isObject || isArray;
  int get childCount =>
      isObject ? (value as Map).length : (isArray ? (value as List).length : 0);
  bool get isCollapsible => isContainer && childCount > 0;

  String get copyableValue {
    if (value is String) return value as String;
    if (isContainer) {
      return const JsonEncoder.withIndent('  ').convert(value);
    }
    if (value == null) return 'null';
    return value.toString();
  }
}

class ParsedJsonTree {
  final JsonTreeNode root;
  final int totalNodes;
  final Set<String> allCollapsiblePaths;
  final Set<String> defaultCollapsedPaths;

  const ParsedJsonTree({
    required this.root,
    required this.totalNodes,
    required this.allCollapsiblePaths,
    required this.defaultCollapsedPaths,
  });
}

class VisibleJsonRow {
  final JsonTreeNode node;
  final bool isClosingBrace;
  final bool isCollapsed;
  final bool isMatch;
  final bool hasTrailingComma;

  const VisibleJsonRow({
    required this.node,
    this.isClosingBrace = false,
    this.isCollapsed = false,
    this.isMatch = false,
    this.hasTrailingComma = false,
  });
}

class FlattenedJsonResult {
  final List<VisibleJsonRow> rows;
  final int matchCount;

  const FlattenedJsonResult({
    required this.rows,
    required this.matchCount,
  });
}

/// Builds a [ParsedJsonTree] from a decoded JSON [Map] or [List].
/// For payloads with > 150 nodes, containers at depth >= 2 start collapsed
/// so large API responses remain immediately scannable.
ParsedJsonTree parseJsonTree(dynamic decoded) {
  int total = 0;
  final allCollapsible = <String>{};
  final deepContainers = <String>{};

  JsonTreeNode buildNode({
    required String path,
    required String? keyLabel,
    required bool isArrayElement,
    required dynamic value,
    required int depth,
  }) {
    total++;
    if (value is Map) {
      final children = <JsonTreeNode>[];
      value.forEach((k, v) {
        final keyStr = k.toString();
        final childPath = _appendObjectPath(path, keyStr);
        children.add(
          buildNode(
            path: childPath,
            keyLabel: keyStr,
            isArrayElement: false,
            value: v,
            depth: depth + 1,
          ),
        );
      });
      if (children.isNotEmpty) {
        allCollapsible.add(path);
        if (depth >= 2) {
          deepContainers.add(path);
        }
      }
      return JsonTreeNode(
        path: path,
        keyLabel: keyLabel,
        isArrayElement: isArrayElement,
        value: value,
        depth: depth,
        children: children,
      );
    }
    if (value is List) {
      final children = <JsonTreeNode>[];
      for (var i = 0; i < value.length; i++) {
        children.add(
          buildNode(
            path: '$path[$i]',
            keyLabel: '$i',
            isArrayElement: true,
            value: value[i],
            depth: depth + 1,
          ),
        );
      }
      if (children.isNotEmpty) {
        allCollapsible.add(path);
        if (depth >= 2) {
          deepContainers.add(path);
        }
      }
      return JsonTreeNode(
        path: path,
        keyLabel: keyLabel,
        isArrayElement: isArrayElement,
        value: value,
        depth: depth,
        children: children,
      );
    }
    return JsonTreeNode(
      path: path,
      keyLabel: keyLabel,
      isArrayElement: isArrayElement,
      value: value,
      depth: depth,
    );
  }

  final root = buildNode(
    path: r'$',
    keyLabel: null,
    isArrayElement: false,
    value: decoded,
    depth: 0,
  );

  return ParsedJsonTree(
    root: root,
    totalNodes: total,
    allCollapsiblePaths: allCollapsible,
    defaultCollapsedPaths: total > 150 ? deepContainers : const {},
  );
}

final _simpleIdentRegex = RegExp(r'^[A-Za-z_$][A-Za-z0-9_$]*$');

String _appendObjectPath(String parent, String key) {
  if (_simpleIdentRegex.hasMatch(key)) {
    return '$parent.$key';
  }
  final escaped = key.replaceAll("'", r"\'");
  return "$parent['$escaped']";
}

bool _nodeMatchesQuery(JsonTreeNode node, String lowerQuery) {
  if (lowerQuery.isEmpty) return false;
  if (!node.isArrayElement &&
      node.keyLabel != null &&
      node.keyLabel!.toLowerCase().contains(lowerQuery)) {
    return true;
  }
  if (!node.isContainer) {
    final valStr = node.value == null ? 'null' : node.value.toString();
    if (valStr.toLowerCase().contains(lowerQuery)) return true;
  }
  return false;
}

/// Flattens [root] into visible rows respecting [collapsedPaths],
/// auto-expanding ancestor paths when [searchQuery] matches inside collapsed nodes.
FlattenedJsonResult flattenJsonTree(
  JsonTreeNode root, {
  required Set<String> collapsedPaths,
  Set<String> manualSearchCollapsed = const {},
  Set<String> manualSearchExpanded = const {},
  String searchQuery = '',
  bool onlyMatches = false,
}) {
  final lowerQuery = searchQuery.trim().toLowerCase();
  final matchedPaths = <String>{};
  final ancestorPaths = <String>{};

  if (lowerQuery.isNotEmpty) {
    bool scan(JsonTreeNode node) {
      final selfMatch = _nodeMatchesQuery(node, lowerQuery);
      if (selfMatch) {
        matchedPaths.add(node.path);
      }
      var descendantMatch = false;
      for (final child in node.children) {
        if (scan(child)) {
          descendantMatch = true;
        }
      }
      if (descendantMatch) {
        ancestorPaths.add(node.path);
      }
      return selfMatch || descendantMatch;
    }

    scan(root);
  }

  final rows = <VisibleJsonRow>[];

  void visit(JsonTreeNode node, bool hasTrailingComma) {
    final isMatch = matchedPaths.contains(node.path);
    final hasDescendantMatch = ancestorPaths.contains(node.path);

    if (lowerQuery.isNotEmpty &&
        onlyMatches &&
        !isMatch &&
        !hasDescendantMatch) {
      return;
    }

    if (!node.isCollapsible) {
      rows.add(
        VisibleJsonRow(
          node: node,
          isMatch: isMatch,
          hasTrailingComma: hasTrailingComma,
        ),
      );
      return;
    }

    final bool isCollapsed;
    if (lowerQuery.isNotEmpty) {
      if (manualSearchExpanded.contains(node.path)) {
        isCollapsed = false;
      } else if (manualSearchCollapsed.contains(node.path)) {
        isCollapsed = true;
      } else {
        isCollapsed = collapsedPaths.contains(node.path) && !hasDescendantMatch;
      }
    } else {
      isCollapsed = collapsedPaths.contains(node.path);
    }
    rows.add(
      VisibleJsonRow(
        node: node,
        isCollapsed: isCollapsed,
        isMatch: isMatch,
        hasTrailingComma: hasTrailingComma,
      ),
    );

    if (!isCollapsed) {
      final visibleChildren = (lowerQuery.isNotEmpty && onlyMatches)
          ? node.children
              .where(
                (c) =>
                    matchedPaths.contains(c.path) ||
                    ancestorPaths.contains(c.path),
              )
              .toList()
          : node.children;
      for (var i = 0; i < visibleChildren.length; i++) {
        visit(visibleChildren[i], i < visibleChildren.length - 1);
      }
      rows.add(
        VisibleJsonRow(
          node: node,
          isClosingBrace: true,
          hasTrailingComma: hasTrailingComma,
        ),
      );
    }
  }

  visit(root, false);
  return FlattenedJsonResult(rows: rows, matchCount: matchedPaths.length);
}

/// Compact inline summary shown next to collapsed JSON objects/arrays.
String buildCollapsedPreview(JsonTreeNode node) {
  if (node.isObject) {
    final map = node.value as Map;
    final parts = <String>[];
    var totalLen = 0;
    for (final entry in map.entries) {
      final v = entry.value;
      final valPreview = v is Map
          ? '{…}'
          : v is List
              ? '[…]'
              : v is String
                  ? '"${v.length > 16 ? '${v.substring(0, 16)}…' : v}"'
                  : '$v';
      final piece = '${entry.key}: $valPreview';
      if (parts.isNotEmpty && totalLen + piece.length > 48) {
        parts.add('…');
        break;
      }
      parts.add(piece);
      totalLen += piece.length + 2;
      if (parts.length >= 3 && map.length > 3) {
        parts.add('…');
        break;
      }
    }
    return '{ ${parts.join(', ')} }';
  }
  if (node.isArray) {
    final list = node.value as List;
    final parts = <String>[];
    var totalLen = 0;
    for (final item in list) {
      final itemPreview = item is Map
          ? '{…}'
          : item is List
              ? '[…]'
              : item is String
                  ? '"${item.length > 16 ? '${item.substring(0, 16)}…' : item}"'
                  : '$item';
      if (parts.isNotEmpty && totalLen + itemPreview.length > 44) {
        parts.add('…');
        break;
      }
      parts.add(itemPreview);
      totalLen += itemPreview.length + 2;
      if (parts.length >= 3 && list.length > 3) {
        parts.add('…');
        break;
      }
    }
    return '[ ${parts.join(', ')} ]';
  }
  return '';
}

final _formKeyRegex = RegExp(r'^[A-Za-z0-9_.\-\[\]]+$');
final _whitespaceRegex = RegExp(r'\s');

/// Attempts to parse `application/x-www-form-urlencoded` body into key/value entries.
List<MapEntry<String, String>>? tryParseFormBody(
  String raw, {
  String? contentType,
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final isExplicitForm = contentType != null &&
      contentType.toLowerCase().contains('application/x-www-form-urlencoded');
  if (!isExplicitForm) {
    if (trimmed.startsWith('{') ||
        trimmed.startsWith('[') ||
        trimmed.startsWith('<') ||
        _whitespaceRegex.hasMatch(trimmed)) {
      return null;
    }
    if (!trimmed.contains('=')) return null;
  }

  try {
    final segments = trimmed.split('&');
    final entries = <MapEntry<String, String>>[];
    for (final seg in segments) {
      if (seg.isEmpty) continue;
      final eq = seg.indexOf('=');
      if (eq < 0) {
        if (!isExplicitForm) return null;
        entries.add(MapEntry(Uri.decodeQueryComponent(seg), ''));
      } else {
        final k = Uri.decodeQueryComponent(seg.substring(0, eq));
        final v = Uri.decodeQueryComponent(seg.substring(eq + 1));
        if (!isExplicitForm) {
          if (k.isEmpty || !_formKeyRegex.hasMatch(k)) return null;
          // Avoid misclassifying bare Base64 strings ending with '=' or '=='
          if (segments.length == 1 && (v.isEmpty || v.startsWith('='))) {
            return null;
          }
        }
        entries.add(MapEntry(k, v));
      }
    }
    return entries.isEmpty ? null : entries;
  } catch (_) {
    return null;
  }
}

class JsonBodyViewer extends StatefulWidget {
  final String rawBody;
  final String? contentType;
  final String bodyEncoding;
  final String? title;
  final String? sessionKey;

  /// Optional callback invoked when the user clicks "Save Image" on a decoded image response.
  final void Function(Uint8List bytes, String ext)? onSaveImage;

  /// Optional callback invoked when the user clicks "Mock / Patch this field"
  /// on a node in the JSON tree (e.g. from the Response inspector).
  final ValueChanged<JsonTreeNode>? onMockField;

  /// Optional callback invoked when clicking a leaf value or the edit button
  /// in editable tree mode (e.g. inside the Mock rule editor).
  final ValueChanged<JsonTreeNode>? onEditNode;

  /// Optional callback invoked when deleting a node in editable tree mode.
  final ValueChanged<JsonTreeNode>? onDeleteNode;

  /// When true, renders only the Tree view toolbar (search + expand/collapse)
  /// without Pretty/Raw mode toggles.
  final bool treeOnly;

  /// Keeps current collapse state when [rawBody] updates for the same
  /// [sessionKey] (ideal for inline tree editing).
  final bool preserveCollapseOnBodyChange;

  const JsonBodyViewer({
    super.key,
    required this.rawBody,
    this.contentType,
    this.bodyEncoding = '',
    this.title,
    this.sessionKey,
    this.onSaveImage,
    this.onMockField,
    this.onEditNode,
    this.onDeleteNode,
    this.treeOnly = false,
    this.preserveCollapseOnBodyChange = false,
  });

  @override
  State<JsonBodyViewer> createState() => _JsonBodyViewerState();
}

class _JsonBodyViewerState extends State<JsonBodyViewer> {
  static const int _maxAutoParseBytes = 2 * 1024 * 1024;
  static const int _maxHighlightBytes = 128 * 1024;

  ParsedJsonTree? _parsedTree;
  String? _prettyJsonText;
  List<MapEntry<String, String>>? _formEntries;
  Uint8List? _imageBytes;
  _DetectedImageInfo? _imageInfo;
  int _bodyByteLength = 0;

  BodyViewMode _preferredJsonMode = BodyViewMode.tree;
  BodyViewMode _activeMode = BodyViewMode.raw;

  Set<String> _collapsedPaths = {};
  final Set<String> _manualSearchCollapsed = {};
  final Set<String> _manualSearchExpanded = {};
  final TextEditingController _searchCtrl = TextEditingController();
  String _searchQuery = '';
  bool _onlyMatches = false;

  FlattenedJsonResult? _cachedFlatResult;
  bool _flatCacheDirty = true;

  @override
  void initState() {
    super.initState();
    _analyzeBody(resetCollapse: true);
  }

  @override
  void didUpdateWidget(covariant JsonBodyViewer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final sessionChanged = oldWidget.sessionKey != widget.sessionKey;
    if (sessionChanged) {
      _searchCtrl.clear();
      _searchQuery = '';
      _onlyMatches = false;
      _manualSearchCollapsed.clear();
      _manualSearchExpanded.clear();
    }
    if (sessionChanged ||
        oldWidget.rawBody != widget.rawBody ||
        oldWidget.contentType != widget.contentType ||
        oldWidget.bodyEncoding != widget.bodyEncoding) {
      _analyzeBody(
        resetCollapse: sessionChanged || !widget.preserveCollapseOnBodyChange,
      );
    }
  }

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  void _invalidateFlatCache() {
    _flatCacheDirty = true;
  }

  FlattenedJsonResult? _getFlattenedTree() {
    if (_parsedTree == null) return null;
    if (_flatCacheDirty || _cachedFlatResult == null) {
      _cachedFlatResult = flattenJsonTree(
        _parsedTree!.root,
        collapsedPaths: _collapsedPaths,
        manualSearchCollapsed: _manualSearchCollapsed,
        manualSearchExpanded: _manualSearchExpanded,
        searchQuery: _searchQuery,
        onlyMatches: _onlyMatches,
      );
      _flatCacheDirty = false;
    }
    return _cachedFlatResult;
  }

  void _analyzeBody({required bool resetCollapse}) {
    _parsedTree = null;
    _prettyJsonText = null;
    _formEntries = null;
    _imageBytes = null;
    _imageInfo = null;
    _cachedFlatResult = null;
    _flatCacheDirty = true;

    final raw = widget.rawBody;
    final trimmed = raw.trim();

    if (widget.bodyEncoding == 'base64' && trimmed.isNotEmpty) {
      try {
        final decoded = base64.decode(trimmed);
        if (decoded.isNotEmpty) {
          _imageBytes = decoded;
          _imageInfo = _detectImageInfo(decoded, widget.contentType);
          _bodyByteLength = decoded.length;
          _activeMode = BodyViewMode.image;
          if (resetCollapse) {
            _collapsedPaths = {};
            _manualSearchCollapsed.clear();
            _manualSearchExpanded.clear();
          }
          return;
        }
      } catch (_) {}
    }

    _bodyByteLength = raw.isEmpty ? 0 : utf8.encode(raw).length;
    if (trimmed.isNotEmpty && raw.length <= _maxAutoParseBytes) {
      if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
        try {
          final decoded = jsonDecode(trimmed);
          if (decoded is Map || decoded is List) {
            final tree = parseJsonTree(decoded);
            _parsedTree = tree;
            _prettyJsonText =
                const JsonEncoder.withIndent('  ').convert(decoded);
            if (resetCollapse) {
              _collapsedPaths = Set<String>.from(tree.defaultCollapsedPaths);
              _manualSearchCollapsed.clear();
              _manualSearchExpanded.clear();
            } else {
              _collapsedPaths
                  .removeWhere((p) => !tree.allCollapsiblePaths.contains(p));
              _manualSearchCollapsed
                  .removeWhere((p) => !tree.allCollapsiblePaths.contains(p));
              _manualSearchExpanded
                  .removeWhere((p) => !tree.allCollapsiblePaths.contains(p));
            }
            _activeMode = widget.treeOnly ? BodyViewMode.tree : _preferredJsonMode;
            return;
          }
        } catch (_) {}
      }

      final form = tryParseFormBody(raw, contentType: widget.contentType);
      if (form != null) {
        _formEntries = form;
        _activeMode = BodyViewMode.form;
        if (resetCollapse) {
          _collapsedPaths = {};
          _manualSearchCollapsed.clear();
          _manualSearchExpanded.clear();
        }
        return;
      }
    }

    _activeMode = BodyViewMode.raw;
    if (resetCollapse) {
      _collapsedPaths = {};
      _manualSearchCollapsed.clear();
      _manualSearchExpanded.clear();
    }
  }

  bool get _hasJson => _parsedTree != null;
  bool get _hasForm => _formEntries != null;
  bool get _hasImage => _imageBytes != null;

  void _setMode(BodyViewMode mode) {
    setState(() {
      _activeMode = mode;
      if (_hasJson &&
          (mode == BodyViewMode.tree ||
              mode == BodyViewMode.pretty ||
              mode == BodyViewMode.raw)) {
        _preferredJsonMode = mode;
      }
    });
  }

  void _toggleNode(String path, {required bool currentlyCollapsed}) {
    setState(() {
      if (_searchQuery.trim().isNotEmpty) {
        if (currentlyCollapsed) {
          _manualSearchCollapsed.remove(path);
          _manualSearchExpanded.add(path);
        } else {
          _manualSearchExpanded.remove(path);
          _manualSearchCollapsed.add(path);
        }
      } else {
        if (currentlyCollapsed) {
          _collapsedPaths.remove(path);
        } else {
          _collapsedPaths.add(path);
        }
      }
      _invalidateFlatCache();
    });
  }

  void _expandAll() {
    setState(() {
      _collapsedPaths.clear();
      _manualSearchCollapsed.clear();
      _manualSearchExpanded.clear();
      _invalidateFlatCache();
    });
  }

  void _collapseAll() {
    final tree = _parsedTree;
    if (tree == null) return;
    setState(() {
      // Keep root expanded so top-level keys remain visible, collapse children;
      // if all child containers are already collapsed, collapse root too.
      final childContainers = tree.allCollapsiblePaths
          .where((p) => p != tree.root.path)
          .toSet();
      final targetCollapsed = (childContainers.isEmpty ||
              childContainers.every(_collapsedPaths.contains))
          ? Set<String>.from(tree.allCollapsiblePaths)
          : childContainers;
      if (_searchQuery.trim().isNotEmpty) {
        _manualSearchExpanded.clear();
        _manualSearchCollapsed
          ..clear()
          ..addAll(targetCollapsed);
      } else {
        _collapsedPaths = targetCollapsed;
      }
      _invalidateFlatCache();
    });
  }

  void _copyToClipboard(String text, {String? customMessage}) {
    Clipboard.setData(ClipboardData(text: text));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(customMessage ?? tr('networkProxy.copied')),
        duration: const Duration(seconds: 2),
      ),
    );
  }

  String _formatBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
  }

  int _countTextMatches(String text, String query) {
    final q = query.trim().toLowerCase();
    if (q.isEmpty || text.isEmpty) return 0;
    final lower = text.toLowerCase();
    var count = 0;
    var index = 0;
    while (true) {
      final found = lower.indexOf(q, index);
      if (found < 0) break;
      count++;
      index = found + q.length;
    }
    return count;
  }

  Widget _buildModeChip({
    required BodyViewMode mode,
    required String label,
    required IconData icon,
    required ThemeData theme,
  }) {
    final selected = _activeMode == mode;
    final primary = theme.colorScheme.primary;
    return InkWell(
      key: ValueKey('body_mode_${mode.name}'),
      borderRadius: BorderRadius.circular(AppRadius.xs),
      onTap: () => _setMode(mode),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? primary.withValues(alpha: 0.14) : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.xs),
          border: Border.all(
            color: selected
                ? primary.withValues(alpha: 0.45)
                : Colors.transparent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              icon,
              size: 13,
              color: selected ? primary : theme.colorScheme.onSurfaceVariant,
            ),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: AppFontSize.md,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                color: selected ? primary : theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);

    if (widget.rawBody.isEmpty) {
      return Container(
        width: double.infinity,
        alignment: Alignment.center,
        padding: const EdgeInsets.all(AppSpacing.lg),
        decoration: BoxDecoration(
          color: semantic.surfaceSubtle,
          borderRadius: BorderRadius.circular(AppRadius.sm),
          border: Border.all(color: semantic.borderSubtle),
        ),
        child: Text(
          tr('networkProxy.emptyBody'),
          style: TextStyle(
            fontFamily: AppFontFamily.mono,
            fontSize: AppFontSize.body,
            color: theme.hintColor,
          ),
        ),
      );
    }

    FlattenedJsonResult? flatResult;
    int matchCount = 0;

    if (_activeMode == BodyViewMode.tree && _parsedTree != null) {
      flatResult = _getFlattenedTree();
      matchCount = flatResult?.matchCount ?? 0;
    } else if (_activeMode == BodyViewMode.pretty && _prettyJsonText != null) {
      matchCount = _countTextMatches(_prettyJsonText!, _searchQuery);
    } else if (_activeMode == BodyViewMode.form && _formEntries != null) {
      final q = _searchQuery.trim().toLowerCase();
      if (q.isNotEmpty) {
        matchCount = _formEntries!
            .where(
              (e) =>
                  e.key.toLowerCase().contains(q) ||
                  e.value.toLowerCase().contains(q),
            )
            .length;
      }
    } else {
      matchCount = _countTextMatches(widget.rawBody, _searchQuery);
    }

    final formatLabel = _hasImage
        ? (_imageInfo?.label ?? 'IMAGE')
        : (_hasJson ? 'JSON' : (_hasForm ? 'FORM' : 'TEXT'));
    final formatColor = _hasImage
        ? semantic.success
        : (_hasJson
            ? semantic.info
            : (_hasForm ? semantic.warning : theme.hintColor));

    final copyPayload = (_activeMode == BodyViewMode.image && _hasImage)
        ? 'data:${_imageInfo?.mime ?? 'image/png'};base64,${widget.rawBody.trim()}'
        : ((_activeMode == BodyViewMode.raw || _prettyJsonText == null)
            ? widget.rawBody
            : _prettyJsonText!);

    final toolbar = Wrap(
      spacing: AppSpacing.sm,
      runSpacing: 6,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
            if (widget.title != null)
              Text(
                widget.title!,
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: AppFontSize.subtitle,
                ),
              ),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
              decoration: BoxDecoration(
                color: formatColor.withValues(alpha: 0.12),
                borderRadius: BorderRadius.circular(AppRadius.xs),
              ),
              child: Text(
                '$formatLabel · ${_formatBytes(_bodyByteLength)}',
                style: TextStyle(
                  fontSize: AppFontSize.sm,
                  fontWeight: FontWeight.w600,
                  color: formatColor,
                ),
              ),
            ),
            if (_hasJson && !widget.treeOnly)
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: semantic.surfaceSubtle,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: semantic.borderSubtle),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildModeChip(
                      mode: BodyViewMode.tree,
                      label: tr('networkProxy.viewTree'),
                      icon: Icons.account_tree_outlined,
                      theme: theme,
                    ),
                    _buildModeChip(
                      mode: BodyViewMode.pretty,
                      label: tr('networkProxy.viewPretty'),
                      icon: Icons.data_object,
                      theme: theme,
                    ),
                    _buildModeChip(
                      mode: BodyViewMode.raw,
                      label: tr('networkProxy.viewRaw'),
                      icon: Icons.notes,
                      theme: theme,
                    ),
                  ],
                ),
              )
            else if (_hasImage && !widget.treeOnly)
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: semantic.surfaceSubtle,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: semantic.borderSubtle),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildModeChip(
                      mode: BodyViewMode.image,
                      label: tr('networkProxy.viewImage'),
                      icon: Icons.image_outlined,
                      theme: theme,
                    ),
                    _buildModeChip(
                      mode: BodyViewMode.raw,
                      label: tr('networkProxy.viewBase64'),
                      icon: Icons.code,
                      theme: theme,
                    ),
                  ],
                ),
              )
            else if (_hasForm && !widget.treeOnly)
              Container(
                padding: const EdgeInsets.all(2),
                decoration: BoxDecoration(
                  color: semantic.surfaceSubtle,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  border: Border.all(color: semantic.borderSubtle),
                ),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    _buildModeChip(
                      mode: BodyViewMode.form,
                      label: tr('networkProxy.viewForm'),
                      icon: Icons.table_rows_outlined,
                      theme: theme,
                    ),
                    _buildModeChip(
                      mode: BodyViewMode.raw,
                      label: tr('networkProxy.viewRaw'),
                      icon: Icons.notes,
                      theme: theme,
                    ),
                  ],
                ),
              ),

            if (_activeMode == BodyViewMode.tree && _hasJson) ...[
              Tooltip(
                message: tr('networkProxy.expandAll'),
                child: IconButton(
                  key: const ValueKey('json_expand_all'),
                  icon: const Icon(Icons.unfold_more, size: 16),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: _expandAll,
                ),
              ),
              Tooltip(
                message: tr('networkProxy.collapseAll'),
                child: IconButton(
                  key: const ValueKey('json_collapse_all'),
                  icon: const Icon(Icons.unfold_less, size: 16),
                  visualDensity: VisualDensity.compact,
                  padding: const EdgeInsets.all(4),
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  onPressed: _collapseAll,
                ),
              ),
            ],

            // Inline search field (hidden when viewing binary image preview)
            if (_activeMode != BodyViewMode.image)
              SizedBox(
                width: 175,
                height: 28,
                child: TextField(
                key: const ValueKey('json_body_search'),
                controller: _searchCtrl,
                style: const TextStyle(fontSize: AppFontSize.md),
                onChanged: (val) => setState(() {
                  _searchQuery = val;
                  _manualSearchCollapsed.clear();
                  _manualSearchExpanded.clear();
                  _invalidateFlatCache();
                }),
                decoration: InputDecoration(
                  isDense: true,
                  hintText: tr('networkProxy.bodySearchHint'),
                  hintStyle: const TextStyle(fontSize: AppFontSize.md),
                  prefixIcon: const Icon(Icons.search, size: 14),
                  prefixIconConstraints:
                      const BoxConstraints(minWidth: 26, minHeight: 26),
                  contentPadding: const EdgeInsets.symmetric(vertical: 4),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                  ),
                  suffixIcon: _searchQuery.isNotEmpty
                      ? IconButton(
                          icon: const Icon(Icons.close, size: 13),
                          padding: EdgeInsets.zero,
                          constraints: const BoxConstraints(
                            minWidth: 24,
                            minHeight: 24,
                          ),
                          onPressed: () {
                            _searchCtrl.clear();
                            setState(() {
                              _searchQuery = '';
                              _onlyMatches = false;
                              _manualSearchCollapsed.clear();
                              _manualSearchExpanded.clear();
                              _invalidateFlatCache();
                            });
                          },
                        )
                      : null,
                ),
              ),
            ),

            if (_activeMode != BodyViewMode.image &&
                _searchQuery.trim().isNotEmpty) ...[
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: (matchCount > 0 ? semantic.warning : semantic.danger)
                      .withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                ),
                child: Text(
                  matchCount > 0
                      ? tr(
                          'networkProxy.bodySearchMatches',
                          {'count': '$matchCount'},
                        )
                      : tr('networkProxy.bodySearchNoMatch'),
                  style: TextStyle(
                    fontSize: AppFontSize.sm,
                    fontWeight: FontWeight.w600,
                    color: matchCount > 0 ? semantic.warning : semantic.danger,
                  ),
                ),
              ),
              if (_activeMode == BodyViewMode.tree)
                FilterChip(
                  label: Text(
                    tr('networkProxy.onlyMatches'),
                    style: const TextStyle(fontSize: AppFontSize.sm),
                  ),
                  selected: _onlyMatches,
                  visualDensity: VisualDensity.compact,
                  materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  padding: const EdgeInsets.symmetric(horizontal: 4),
                  onSelected: (v) => setState(() {
                    _onlyMatches = v;
                    _invalidateFlatCache();
                  }),
                ),
            ],

        if (_hasImage && widget.onSaveImage != null)
          Tooltip(
            message: tr('networkProxy.saveImage'),
            child: IconButton(
              key: const ValueKey('json_body_save_image'),
              icon: const Icon(Icons.save_alt, size: 15),
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.all(4),
              constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
              onPressed: () => widget.onSaveImage!(
                _imageBytes!,
                _imageInfo?.ext ?? 'png',
              ),
            ),
          ),
        Tooltip(
          message: tr('networkProxy.copy'),
          child: IconButton(
            key: const ValueKey('json_body_copy'),
            icon: const Icon(Icons.copy, size: 15),
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.all(4),
            constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
            onPressed: () => _copyToClipboard(copyPayload),
          ),
        ),
      ],
    );

    final bodyContainer = Container(
      width: double.infinity,
      decoration: BoxDecoration(
        color: theme.cardColor,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        border: Border.all(color: semantic.borderSubtle),
      ),
      clipBehavior: Clip.antiAlias,
      child: _buildBodyContent(
        context,
        theme: theme,
        semantic: semantic,
        flatResult: flatResult,
      ),
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        if (constraints.maxHeight < 160) {
          return SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                toolbar,
                const SizedBox(height: 6),
                SizedBox(height: 140, child: bodyContainer),
              ],
            ),
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            toolbar,
            const SizedBox(height: 6),
            Expanded(child: bodyContainer),
          ],
        );
      },
    );
  }

  Widget _buildBodyContent(
    BuildContext context, {
    required ThemeData theme,
    required AppSemanticColors semantic,
    required FlattenedJsonResult? flatResult,
  }) {
    switch (_activeMode) {
      case BodyViewMode.image:
        return _buildImageView(context, theme: theme, semantic: semantic);
      case BodyViewMode.tree:
        if (flatResult == null) {
          return _buildPlainScrollableText(
            context,
            widget.rawBody,
            highlightJson: false,
          );
        }
        if (flatResult.rows.isEmpty) {
          return Center(
            child: Text(
              tr('networkProxy.bodySearchNoMatch'),
              style: TextStyle(color: theme.hintColor),
            ),
          );
        }
        return SelectionArea(
          child: ListView.builder(
            padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 6),
            itemCount: flatResult.rows.length,
            itemBuilder: (ctx, index) {
              final row = flatResult.rows[index];
              return _JsonTreeRowWidget(
                row: row,
                searchQuery: _searchQuery.trim(),
                semantic: semantic,
                onToggle: () => _toggleNode(
                  row.node.path,
                  currentlyCollapsed: row.isCollapsed,
                ),
                onCopyValue: () => _copyToClipboard(row.node.copyableValue),
                onCopyPath: () => _copyToClipboard(
                  row.node.path,
                  customMessage: tr(
                    'networkProxy.pathCopied',
                    {'path': row.node.path},
                  ),
                ),
                onMockField: widget.onMockField != null
                    ? () => widget.onMockField!(row.node)
                    : null,
                onEditNode: widget.onEditNode != null
                    ? () => widget.onEditNode!(row.node)
                    : null,
                onDeleteNode: (widget.onDeleteNode != null &&
                        row.node.path != r'$')
                    ? () => widget.onDeleteNode!(row.node)
                    : null,
              );
            },
          ),
        );

      case BodyViewMode.pretty:
        return _buildPlainScrollableText(
          context,
          _prettyJsonText ?? widget.rawBody,
          highlightJson: true,
        );

      case BodyViewMode.form:
        final entries = _formEntries ?? const [];
        final q = _searchQuery.trim().toLowerCase();
        final visible = q.isEmpty
            ? entries
            : entries
                .where(
                  (e) =>
                      e.key.toLowerCase().contains(q) ||
                      e.value.toLowerCase().contains(q),
                )
                .toList();
        if (visible.isEmpty) {
          return Center(
            child: Text(
              tr('networkProxy.bodySearchNoMatch'),
              style: TextStyle(color: theme.hintColor),
            ),
          );
        }
        return ListView.separated(
          padding: const EdgeInsets.symmetric(vertical: 4),
          itemCount: visible.length,
          separatorBuilder: (_, __) => Divider(
            height: 1,
            color: semantic.borderSubtle.withValues(alpha: 0.5),
          ),
          itemBuilder: (ctx, i) {
            final entry = visible[i];
            return Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    flex: 2,
                    child: SelectableText(
                      entry.key,
                      style: TextStyle(
                        fontFamily: AppFontFamily.mono,
                        fontFamilyFallback: AppFontFamily.monoFallback,
                        fontSize: AppFontSize.md,
                        fontWeight: FontWeight.w600,
                        color: semantic.jsonKey,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    flex: 3,
                    child: SelectableText(
                      entry.value,
                      style: TextStyle(
                        fontFamily: AppFontFamily.mono,
                        fontFamilyFallback: AppFontFamily.monoFallback,
                        fontSize: AppFontSize.md,
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr('networkProxy.copy'),
                    icon: const Icon(Icons.copy, size: 13),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 24, minHeight: 24),
                    onPressed: () => _copyToClipboard(entry.value),
                  ),
                ],
              ),
            );
          },
        );

      case BodyViewMode.raw:
        return _buildPlainScrollableText(
          context,
          widget.rawBody,
          highlightJson: false,
        );
    }
  }

  Widget _buildImageView(
    BuildContext context, {
    required ThemeData theme,
    required AppSemanticColors semantic,
  }) {
    final bytes = _imageBytes;
    if (bytes == null) {
      return _buildPlainScrollableText(
        context,
        widget.rawBody,
        highlightJson: false,
      );
    }
    return Container(
      key: const ValueKey('json_body_image_preview'),
      color: semantic.surfaceSubtle,
      child: Stack(
        children: [
          Positioned.fill(
            child: InteractiveViewer(
              minScale: 0.25,
              maxScale: 6.0,
              boundaryMargin: const EdgeInsets.all(64),
              child: Center(
                child: Container(
                  margin: const EdgeInsets.all(16),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    // White backing canvas ensures transparent-background QR codes
                    // remain scannable even in dark mode.
                    color: Colors.white,
                    borderRadius: BorderRadius.circular(AppRadius.sm),
                    border: Border.all(color: semantic.borderSubtle),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: 0.08),
                        blurRadius: 8,
                        offset: const Offset(0, 2),
                      ),
                    ],
                  ),
                  child: Image.memory(
                    bytes,
                    fit: BoxFit.contain,
                    gaplessPlayback: true,
                    errorBuilder: (ctx, err, _) => Padding(
                      padding: const EdgeInsets.all(16),
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.broken_image_outlined,
                            size: 32,
                            color: semantic.danger,
                          ),
                          const SizedBox(height: 8),
                          Text(
                            tr('networkProxy.imageLoadFailed'),
                            style: TextStyle(
                              fontSize: AppFontSize.body,
                              color: theme.hintColor,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          Positioned(
            right: 10,
            bottom: 8,
            child: IgnorePointer(
              child: Container(
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                decoration: BoxDecoration(
                  color: theme.cardColor.withValues(alpha: 0.85),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                  border: Border.all(color: semantic.borderSubtle),
                ),
                child: Text(
                  tr('networkProxy.imageZoomHint'),
                  style: TextStyle(
                    fontSize: AppFontSize.sm,
                    color: theme.hintColor,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildPlainScrollableText(
    BuildContext context,
    String text, {
    required bool highlightJson,
  }) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final baseStyle = TextStyle(
      fontFamily: AppFontFamily.mono,
      fontFamilyFallback: AppFontFamily.monoFallback,
      fontSize: AppFontSize.body,
      height: 1.48,
      color: theme.colorScheme.onSurface,
    );

    final query = _searchQuery.trim();
    Widget child;
    if (query.isNotEmpty && text.length <= _maxHighlightBytes) {
      child = SelectableText.rich(
        TextSpan(
          style: baseStyle,
          children: _buildSearchHighlightedSpans(
            text,
            query,
            baseStyle: baseStyle,
            highlightBg: semantic.warning.withValues(alpha: 0.32),
          ),
        ),
      );
    } else if (highlightJson && text.length <= _maxHighlightBytes) {
      child = SelectableText.rich(
        TextSpan(
          style: baseStyle,
          children: _buildJsonSyntaxSpans(text, semantic),
        ),
      );
    } else {
      child = SelectableText(text, style: baseStyle);
    }

    return SingleChildScrollView(
      padding: const EdgeInsets.all(AppSpacing.md),
      child: child,
    );
  }
}

final _jsonTokenRegex = RegExp(
  r'("(?:\\.|[^"\\])*")(\s*:)?|\b(true|false|null)\b|(-?\d+(?:\.\d+)?(?:[eE][+-]?\d+)?)',
);

List<TextSpan> _buildJsonSyntaxSpans(String text, AppSemanticColors semantic) {
  final spans = <TextSpan>[];
  int lastEnd = 0;
  for (final match in _jsonTokenRegex.allMatches(text)) {
    if (match.start > lastEnd) {
      spans.add(TextSpan(text: text.substring(lastEnd, match.start)));
    }
    final strVal = match.group(1);
    final colon = match.group(2);
    final boolOrNull = match.group(3);
    final numVal = match.group(4);
    if (strVal != null) {
      if (colon != null) {
        spans.add(
          TextSpan(
            text: strVal,
            style: TextStyle(
              color: semantic.jsonKey,
              fontWeight: FontWeight.w500,
            ),
          ),
        );
        spans.add(TextSpan(text: colon));
      } else {
        spans.add(
          TextSpan(
            text: strVal,
            style: TextStyle(color: semantic.jsonString),
          ),
        );
      }
    } else if (boolOrNull != null) {
      spans.add(
        TextSpan(
          text: boolOrNull,
          style: TextStyle(
            color: semantic.jsonBool,
            fontWeight: FontWeight.w600,
          ),
        ),
      );
    } else if (numVal != null) {
      spans.add(
        TextSpan(
          text: numVal,
          style: TextStyle(color: semantic.jsonNumber),
        ),
      );
    }
    lastEnd = match.end;
  }
  if (lastEnd < text.length) {
    spans.add(TextSpan(text: text.substring(lastEnd)));
  }
  return spans;
}

List<TextSpan> _buildSearchHighlightedSpans(
  String text,
  String query, {
  required TextStyle baseStyle,
  required Color highlightBg,
}) {
  if (query.isEmpty) return [TextSpan(text: text, style: baseStyle)];
  final lowerText = text.toLowerCase();
  final lowerQuery = query.toLowerCase();
  if (lowerQuery.isEmpty) return [TextSpan(text: text, style: baseStyle)];
  // Guard against Unicode case-folding length mismatches (e.g. 'İ').
  if (lowerText.length != text.length) {
    return [TextSpan(text: text, style: baseStyle)];
  }
  final spans = <TextSpan>[];
  var cursor = 0;
  while (true) {
    final idx = lowerText.indexOf(lowerQuery, cursor);
    if (idx < 0) {
      if (cursor < text.length) {
        spans.add(TextSpan(text: text.substring(cursor), style: baseStyle));
      }
      break;
    }
    final end = (idx + lowerQuery.length).clamp(idx, text.length);
    if (idx > cursor) {
      spans.add(TextSpan(text: text.substring(cursor, idx), style: baseStyle));
    }
    spans.add(
      TextSpan(
        text: text.substring(idx, end),
        style: baseStyle.copyWith(
          backgroundColor: highlightBg,
          fontWeight: FontWeight.w700,
        ),
      ),
    );
    cursor = end;
  }
  return spans;
}

class _JsonTreeRowWidget extends StatefulWidget {
  final VisibleJsonRow row;
  final String searchQuery;
  final AppSemanticColors semantic;
  final VoidCallback onToggle;
  final VoidCallback onCopyValue;
  final VoidCallback onCopyPath;
  final VoidCallback? onMockField;
  final VoidCallback? onEditNode;
  final VoidCallback? onDeleteNode;

  const _JsonTreeRowWidget({
    required this.row,
    required this.searchQuery,
    required this.semantic,
    required this.onToggle,
    required this.onCopyValue,
    required this.onCopyPath,
    this.onMockField,
    this.onEditNode,
    this.onDeleteNode,
  });

  @override
  State<_JsonTreeRowWidget> createState() => _JsonTreeRowWidgetState();
}

class _JsonTreeRowWidgetState extends State<_JsonTreeRowWidget> {
  bool _hovered = false;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = widget.semantic;
    final row = widget.row;
    final node = row.node;
    final q = widget.searchQuery;

    final monoBase = TextStyle(
      fontFamily: AppFontFamily.mono,
      fontFamilyFallback: AppFontFamily.monoFallback,
      fontSize: AppFontSize.body,
      height: 1.45,
      color: theme.colorScheme.onSurface,
    );
    final punctStyle = monoBase.copyWith(color: theme.hintColor);
    final highlightBg = semantic.warning.withValues(alpha: 0.34);

    final bgColor = row.isMatch
        ? semantic.warning.withValues(alpha: 0.14)
        : (_hovered
            ? theme.colorScheme.primary.withValues(alpha: 0.06)
            : Colors.transparent);

    final canToggle = !row.isClosingBrace && node.isCollapsible;

    final spans = <InlineSpan>[];

    if (row.isClosingBrace) {
      spans.add(
        TextSpan(
          text: '${node.isObject ? '}' : ']'}${row.hasTrailingComma ? ',' : ''}',
          style: punctStyle,
        ),
      );
    } else {
      // Key or array index prefix
      if (node.keyLabel != null) {
        if (node.isArrayElement) {
          spans.add(
            TextSpan(
              text: '${node.keyLabel}: ',
              style: monoBase.copyWith(
                color: theme.hintColor.withValues(alpha: 0.75),
                fontSize: AppFontSize.md,
              ),
            ),
          );
        } else {
          final keyStyle = monoBase.copyWith(
            color: semantic.jsonKey,
            fontWeight: FontWeight.w500,
          );
          spans.add(TextSpan(text: '"', style: keyStyle));
          spans.addAll(
            _buildSearchHighlightedSpans(
              node.keyLabel!,
              q,
              baseStyle: keyStyle,
              highlightBg: highlightBg,
            ),
          );
          spans.add(TextSpan(text: '"', style: keyStyle));
          spans.add(TextSpan(text: ': ', style: punctStyle));
        }
      }

      // Value or container header
      if (node.isContainer) {
        if (!node.isCollapsible) {
          // Empty {} or []
          spans.add(
            TextSpan(
              text:
                  '${node.isObject ? '{}' : '[]'}${row.hasTrailingComma ? ',' : ''}',
              style: punctStyle,
            ),
          );
        } else if (row.isCollapsed) {
          final preview = buildCollapsedPreview(node);
          spans.add(
            TextSpan(
              text: preview,
              style: monoBase.copyWith(color: theme.hintColor),
            ),
          );
          if (row.hasTrailingComma) {
            spans.add(TextSpan(text: ',', style: punctStyle));
          }
          spans.add(
            TextSpan(
              text:
                  '  // ${node.isObject ? tr('networkProxy.keysCount', {'count': '${node.childCount}'}) : tr('networkProxy.itemsCount', {'count': '${node.childCount}'})}',
              style: monoBase.copyWith(
                fontSize: AppFontSize.md,
                color: theme.hintColor.withValues(alpha: 0.65),
              ),
            ),
          );
        } else {
          spans.add(
            TextSpan(
              text: node.isObject ? '{' : '[',
              style: punctStyle,
            ),
          );
          spans.add(
            TextSpan(
              text:
                  '  // ${node.isObject ? tr('networkProxy.keysCount', {'count': '${node.childCount}'}) : tr('networkProxy.itemsCount', {'count': '${node.childCount}'})}',
              style: monoBase.copyWith(
                fontSize: AppFontSize.md,
                color: theme.hintColor.withValues(alpha: 0.65),
              ),
            ),
          );
        }
      } else {
        // Primitive value
        final dynamic val = node.value;
        if (val is String) {
          final strStyle = monoBase.copyWith(color: semantic.jsonString);
          spans.add(TextSpan(text: '"', style: strStyle));
          spans.addAll(
            _buildSearchHighlightedSpans(
              val,
              q,
              baseStyle: strStyle,
              highlightBg: highlightBg,
            ),
          );
          spans.add(TextSpan(text: '"', style: strStyle));
        } else if (val is num) {
          final numStyle = monoBase.copyWith(color: semantic.jsonNumber);
          spans.addAll(
            _buildSearchHighlightedSpans(
              val.toString(),
              q,
              baseStyle: numStyle,
              highlightBg: highlightBg,
            ),
          );
        } else if (val is bool) {
          final boolStyle = monoBase.copyWith(
            color: semantic.jsonBool,
            fontWeight: FontWeight.w600,
          );
          spans.addAll(
            _buildSearchHighlightedSpans(
              val.toString(),
              q,
              baseStyle: boolStyle,
              highlightBg: highlightBg,
            ),
          );
        } else {
          final nullStyle = monoBase.copyWith(
            color: theme.hintColor,
            fontStyle: FontStyle.italic,
          );
          spans.addAll(
            _buildSearchHighlightedSpans(
              'null',
              q,
              baseStyle: nullStyle,
              highlightBg: highlightBg,
            ),
          );
        }
        if (row.hasTrailingComma) {
          spans.add(TextSpan(text: ',', style: punctStyle));
        }
      }
    }

    return MouseRegion(
      onEnter: (_) => setState(() => _hovered = true),
      onExit: (_) => setState(() => _hovered = false),
      child: Container(
        decoration: BoxDecoration(
          color: bgColor,
          borderRadius: BorderRadius.circular(3),
        ),
        padding: const EdgeInsets.symmetric(vertical: 1.5, horizontal: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // Vertical indent guides (cap visual depth so deep JSON stays readable in narrow panes)
            for (var level = 0; level < node.depth.clamp(0, 8); level++)
              Container(
                width: 14,
                height: 20,
                alignment: Alignment.centerLeft,
                padding: const EdgeInsets.only(left: 6),
                child: Container(
                  width: 1,
                  height: 20,
                  color: semantic.borderSubtle.withValues(alpha: 0.65),
                ),
              ),

            // Expand/collapse chevron slot
            SizedBox(
              width: 18,
              height: 20,
              child: canToggle
                  ? InkWell(
                      key: ValueKey('json_toggle_${node.path}'),
                      borderRadius: BorderRadius.circular(3),
                      onTap: widget.onToggle,
                      child: Icon(
                        row.isCollapsed
                            ? Icons.keyboard_arrow_right
                            : Icons.keyboard_arrow_down,
                        size: 16,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    )
                  : null,
            ),

            // Main JSON text (clicking container row toggles fold; clicking a
            // leaf node in editable mode opens inline editor)
            Expanded(
              child: canToggle
                  ? GestureDetector(
                      behavior: HitTestBehavior.opaque,
                      onTap: widget.onToggle,
                      child: Text.rich(TextSpan(children: spans)),
                    )
                  : (!row.isClosingBrace && widget.onEditNode != null)
                      ? MouseRegion(
                          cursor: SystemMouseCursors.click,
                          child: GestureDetector(
                            key: ValueKey('json_leaf_edit_${node.path}'),
                            behavior: HitTestBehavior.opaque,
                            onTap: widget.onEditNode,
                            child: Text.rich(TextSpan(children: spans)),
                          ),
                        )
                      : Text.rich(TextSpan(children: spans)),
            ),

            // Quick actions on hover (for non-closing rows)
            if (!row.isClosingBrace && _hovered) ...[
              if (widget.onEditNode != null)
                Tooltip(
                  message: tr('networkProxy.editField'),
                  child: InkWell(
                    key: ValueKey('json_edit_${node.path}'),
                    borderRadius: BorderRadius.circular(3),
                    onTap: widget.onEditNode,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(
                        Icons.edit,
                        size: 13,
                        color: theme.colorScheme.primary,
                      ),
                    ),
                  ),
                ),
              if (widget.onDeleteNode != null)
                Tooltip(
                  message: tr('networkProxy.deleteField'),
                  child: InkWell(
                    key: ValueKey('json_delete_${node.path}'),
                    borderRadius: BorderRadius.circular(3),
                    onTap: widget.onDeleteNode,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(
                        Icons.delete_outline,
                        size: 13,
                        color: semantic.danger,
                      ),
                    ),
                  ),
                ),
              if (widget.onMockField != null)
                Tooltip(
                  message: tr('networkProxy.mockField'),
                  child: InkWell(
                    key: ValueKey('json_mock_${node.path}'),
                    borderRadius: BorderRadius.circular(3),
                    onTap: widget.onMockField,
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 4),
                      child: Icon(
                        Icons.auto_fix_high,
                        size: 13,
                        color: Colors.purple.shade400,
                      ),
                    ),
                  ),
                ),
              Tooltip(
                message: tr('networkProxy.copyValue'),
                child: InkWell(
                  borderRadius: BorderRadius.circular(3),
                  onTap: widget.onCopyValue,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Icon(
                      Icons.copy,
                      size: 13,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
              Tooltip(
                message: '${tr('networkProxy.copyPath')} (${node.path})',
                child: InkWell(
                  borderRadius: BorderRadius.circular(3),
                  onTap: widget.onCopyPath,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 4),
                    child: Icon(
                      Icons.route,
                      size: 13,
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}
