import 'dart:convert';

import 'package:flutter/material.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/mock_rule.dart';
import '../models/proxy_session.dart';
import '../utils/json_path_utils.dart';
import 'json_body_viewer.dart';

class QuickFieldMockResult {
  final MockRule rule;
  final bool openAdvancedEditor;
  final bool isUpdatingExisting;

  const QuickFieldMockResult({
    required this.rule,
    required this.openAdvancedEditor,
    required this.isUpdatingExisting,
  });
}

String _patchTypeLabel(String type) {
  switch (type) {
    case 'string':
      return tr('networkProxy.patchTypeString');
    case 'number':
      return tr('networkProxy.patchTypeNumber');
    case 'bool':
      return tr('networkProxy.patchTypeBool');
    case 'null':
      return tr('networkProxy.patchTypeNull');
    case 'json':
      return tr('networkProxy.patchTypeJson');
    default:
      return tr('networkProxy.patchTypeAuto');
  }
}

/// Finds an existing rule whose action, method, and urlPattern match the
/// default pattern generated from [session].
MockRule? findMatchingExistingRule(
  List<MockRule> rules, {
  required String action,
  required String method,
  required String urlPattern,
}) {
  final upperMethod = method.trim().toUpperCase();
  for (final r in rules) {
    if (r.action != action) continue;
    if (r.isRegex) continue;
    if (r.urlPattern != urlPattern) continue;
    final ruleMethod = r.method.trim().toUpperCase();
    if (ruleMethod.isEmpty || ruleMethod == upperMethod) {
      return r;
    }
  }
  return null;
}

/// Opens a compact dialog triggered directly from a node in the Response JSON
/// tree so the user can patch or mock that specific field in seconds.
Future<QuickFieldMockResult?> showQuickFieldMockDialog(
  BuildContext context, {
  required ProxySession session,
  required JsonTreeNode node,
  required List<MockRule> existingRules,
}) {
  return showDialog<QuickFieldMockResult>(
    context: context,
    builder: (ctx) => _QuickFieldMockDialog(
      session: session,
      node: node,
      existingRules: existingRules,
    ),
  );
}

class _QuickFieldMockDialog extends StatefulWidget {
  final ProxySession session;
  final JsonTreeNode node;
  final List<MockRule> existingRules;

  const _QuickFieldMockDialog({
    required this.session,
    required this.node,
    required this.existingRules,
  });

  @override
  State<_QuickFieldMockDialog> createState() => _QuickFieldMockDialogState();
}

class _QuickFieldMockDialogState extends State<_QuickFieldMockDialog> {
  String _mode = 'json_patch'; // 'json_patch' or 'mock'
  String _op = 'set'; // 'set' or 'delete'
  late String _valueType;
  late bool _boolValue;
  late TextEditingController _valueCtrl;
  bool _useWildcard = false;
  bool _mergeExisting = true;
  String? _errorMsg;

  late final String _defaultPattern;
  late final String? _wildcardPath;

  @override
  void initState() {
    super.initState();
    final uri = Uri.tryParse(widget.session.url);
    _defaultPattern =
        (uri != null && uri.path.isNotEmpty) ? uri.path : widget.session.url;
    _wildcardPath = buildWildcardJsonPath(widget.node.path);

    final val = widget.node.value;
    _valueType = inferJsonValueType(val);
    if (val is bool) {
      _boolValue = !val; // Flip bool by default for fastest toggling
      _valueCtrl = TextEditingController(text: _boolValue.toString());
    } else {
      _boolValue = true;
      _valueCtrl = TextEditingController(
        text: val == null ? '' : formatValueForPatchInput(val),
      );
    }
  }

  @override
  void dispose() {
    _valueCtrl.dispose();
    super.dispose();
  }

  String get _effectivePath {
    final wc = _wildcardPath;
    return (_useWildcard && wc != null) ? wc : widget.node.path;
  }

  MockRule? get _matchingRule => findMatchingExistingRule(
        widget.existingRules,
        action: _mode,
        method: widget.session.method,
        urlPattern: _defaultPattern,
      );

  QuickFieldMockResult? _buildResult({required bool openAdvancedEditor}) {
    setState(() => _errorMsg = null);

    final rawValue = _valueType == 'bool'
        ? _boolValue.toString()
        : (_valueType == 'null' ? 'null' : _valueCtrl.text);

    if (_op == 'set') {
      try {
        parsePatchInputValue(rawValue, _valueType);
      } catch (e) {
        setState(() => _errorMsg = e.toString());
        return null;
      }
    }

    final patch = JsonPatchOp(
      path: _effectivePath,
      op: _op,
      value: _op == 'delete' ? '' : rawValue,
      valueType: _op == 'delete' ? 'auto' : _valueType,
    );

    final existing = _mergeExisting ? _matchingRule : null;

    if (_mode == 'json_patch') {
      if (existing != null) {
        final nextPatches = List<JsonPatchOp>.from(existing.jsonPatches);
        final idx = nextPatches.indexWhere((p) => p.path == patch.path);
        if (idx >= 0) {
          nextPatches[idx] = patch;
        } else {
          nextPatches.add(patch);
        }
        return QuickFieldMockResult(
          rule: existing.copyWith(enabled: true, jsonPatches: nextPatches),
          openAdvancedEditor: openAdvancedEditor,
          isUpdatingExisting: true,
        );
      }
      return QuickFieldMockResult(
        rule: MockRule(
          id: 'rule_${DateTime.now().millisecondsSinceEpoch}',
          name: 'Patch: $_defaultPattern',
          enabled: true,
          method: widget.session.method,
          urlPattern: _defaultPattern,
          isRegex: false,
          action: 'json_patch',
          jsonPatches: [patch],
        ),
        openAdvancedEditor: openAdvancedEditor,
        isUpdatingExisting: false,
      );
    }

    // Full response Mock mode: apply patch onto existing mock body or current session body
    final baseBody =
        (existing != null && existing.mockBody.trim().isNotEmpty)
            ? existing.mockBody
            : widget.session.responseBody;
    String updatedBody = baseBody;
    try {
      final decoded = jsonDecode(baseBody);
      final mutated = applyJsonPatchToDecoded(decoded, patch);
      updatedBody = const JsonEncoder.withIndent('  ').convert(mutated);
    } catch (e) {
      setState(() => _errorMsg = e.toString());
      return null;
    }

    if (existing != null) {
      return QuickFieldMockResult(
        rule: existing.copyWith(enabled: true, mockBody: updatedBody),
        openAdvancedEditor: openAdvancedEditor,
        isUpdatingExisting: true,
      );
    }

    return QuickFieldMockResult(
      rule: MockRule(
        id: 'rule_${DateTime.now().millisecondsSinceEpoch}',
        name: 'Mock: $_defaultPattern',
        enabled: true,
        method: widget.session.method,
        urlPattern: _defaultPattern,
        isRegex: false,
        action: 'mock',
        mockStatus:
            widget.session.statusCode > 0 ? widget.session.statusCode : 200,
        mockHeaders: widget.session.responseHeaders.isNotEmpty
            ? widget.session.responseHeaders
            : const {'Content-Type': 'application/json'},
        mockBody: updatedBody,
      ),
      openAdvancedEditor: openAdvancedEditor,
      isUpdatingExisting: false,
    );
  }

  Widget _buildModeOption({
    required String mode,
    required String title,
    required String desc,
    required IconData icon,
    required Color color,
    required ThemeData theme,
    required AppSemanticColors semantic,
  }) {
    final selected = _mode == mode;
    return InkWell(
      key: ValueKey('quick_mock_mode_$mode'),
      borderRadius: BorderRadius.circular(AppRadius.md),
      onTap: () => setState(() => _mode = mode),
      child: Container(
        padding: const EdgeInsets.all(10),
        decoration: BoxDecoration(
          color: selected
              ? color.withValues(alpha: 0.1)
              : semantic.surfaceSubtle,
          borderRadius: BorderRadius.circular(AppRadius.md),
          border: Border.all(
            color: selected
                ? color.withValues(alpha: 0.6)
                : semantic.borderSubtle,
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(icon, size: 15, color: selected ? color : theme.hintColor),
                const SizedBox(width: 6),
                Expanded(
                  child: Text(
                    title,
                    style: TextStyle(
                      fontSize: AppFontSize.body,
                      fontWeight: FontWeight.w600,
                      color: selected ? color : theme.colorScheme.onSurface,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              desc,
              style: TextStyle(
                fontSize: AppFontSize.md,
                color: theme.hintColor,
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
    final matchingRule = _matchingRule;
    final currentValPreview = formatValueForPatchInput(widget.node.value);

    return LayoutBuilder(
      builder: (context, viewport) {
        final maxW = viewport.maxWidth.isFinite
            ? viewport.maxWidth
            : MediaQuery.sizeOf(context).width;
        final hInset = maxW < 520 ? 16.0 : 40.0;
        final dialogWidth = (maxW - hInset * 2 - 48).clamp(240.0, 560.0);
        final isNarrow = dialogWidth < 380;

        final patchModeCard = _buildModeOption(
          mode: 'json_patch',
          title: tr('networkProxy.quickFieldModePatch'),
          desc: tr('networkProxy.quickFieldModePatchDesc'),
          icon: Icons.tune,
          color: Colors.teal,
          theme: theme,
          semantic: semantic,
        );
        final fullMockModeCard = _buildModeOption(
          mode: 'mock',
          title: tr('networkProxy.quickFieldModeFullMock'),
          desc: tr('networkProxy.quickFieldModeFullMockDesc'),
          icon: Icons.reply_all,
          color: Colors.purple,
          theme: theme,
          semantic: semantic,
        );

        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: hInset,
            vertical: 20,
          ),
          title: Row(
            children: [
              Icon(Icons.auto_fix_high, color: Colors.purple.shade400, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr('networkProxy.quickFieldMockTitle'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: dialogWidth,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Endpoint & target JSONPath card
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: semantic.surfaceSubtle,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(color: semantic.borderSubtle),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          '${widget.session.method} $_defaultPattern',
                          style: TextStyle(
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            fontSize: AppFontSize.md,
                            color: theme.hintColor,
                          ),
                        ),
                        const SizedBox(height: 4),
                        SelectableText(
                          _effectivePath,
                          style: TextStyle(
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            fontSize: AppFontSize.body,
                            fontWeight: FontWeight.bold,
                            color: semantic.jsonKey,
                          ),
                        ),
                        const SizedBox(height: 4),
                        Text(
                          '${tr('networkProxy.quickFieldCurrentValue')}: $currentValPreview',
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: TextStyle(
                            fontFamily: AppFontFamily.mono,
                            fontFamilyFallback: AppFontFamily.monoFallback,
                            fontSize: AppFontSize.md,
                            color: theme.hintColor,
                          ),
                        ),
                      ],
                    ),
                  ),

                  if (_wildcardPath case final wc?) ...[
                    const SizedBox(height: 6),
                    CheckboxListTile(
                      key: const ValueKey('quick_mock_wildcard_cb'),
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: _useWildcard,
                      onChanged: (v) => setState(() => _useWildcard = v ?? false),
                      title: Text(
                        tr(
                          'networkProxy.quickFieldApplyToAllItems',
                          {'path': wc},
                        ),
                        style: const TextStyle(fontSize: AppFontSize.body),
                      ),
                    ),
                  ],

                  const SizedBox(height: 10),
                  // Mode selection: JSON Patch vs Full Mock
                  if (isNarrow)
                    Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        patchModeCard,
                        const SizedBox(height: 8),
                        fullMockModeCard,
                      ],
                    )
                  else
                    IntrinsicHeight(
                      child: Row(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          Expanded(child: patchModeCard),
                          const SizedBox(width: 10),
                          Expanded(child: fullMockModeCard),
                        ],
                      ),
                    ),

              if (matchingRule != null) ...[
                const SizedBox(height: 8),
                CheckboxListTile(
                  key: const ValueKey('quick_mock_merge_cb'),
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: _mergeExisting,
                  onChanged: (v) => setState(() => _mergeExisting = v ?? true),
                  title: Text(
                    _mode == 'json_patch'
                        ? tr(
                            'networkProxy.quickFieldMergeExisting',
                            {'name': matchingRule.name},
                          )
                        : tr(
                            'networkProxy.quickFieldUpdateExistingMock',
                            {'name': matchingRule.name},
                          ),
                    style: const TextStyle(fontSize: AppFontSize.body),
                  ),
                ),
              ],

              const SizedBox(height: 12),
              // Operation + Value Type row
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  SizedBox(
                    width: 140,
                    child: DropdownButtonFormField<String>(
                      key: const ValueKey('quick_mock_op'),
                      initialValue: _op,
                      isDense: true,
                      isExpanded: true,
                      decoration: InputDecoration(
                        labelText: tr('networkProxy.quickFieldOp'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                      items: [
                        DropdownMenuItem(
                          value: 'set',
                          child: Text(
                            tr('networkProxy.patchOpSet'),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (widget.node.path != r'$')
                          DropdownMenuItem(
                            value: 'delete',
                            child: Text(
                              tr('networkProxy.patchOpDelete'),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: (v) {
                        if (v != null) setState(() => _op = v);
                      },
                    ),
                  ),
                  if (_op == 'set')
                    SizedBox(
                      width: 160,
                      child: DropdownButtonFormField<String>(
                        key: const ValueKey('quick_mock_type'),
                        initialValue: _valueType,
                        isDense: true,
                        isExpanded: true,
                        decoration: InputDecoration(
                          labelText: tr('networkProxy.patchValueType'),
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        items: const [
                          'string',
                          'number',
                          'bool',
                          'null',
                          'json',
                          'auto',
                        ]
                            .map(
                              (t) => DropdownMenuItem(
                                value: t,
                                child: Text(
                                  _patchTypeLabel(t),
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                            )
                            .toList(),
                        onChanged: (v) {
                          if (v != null) setState(() => _valueType = v);
                        },
                      ),
                    ),
                ],
              ),

              if (_op == 'set' && _valueType != 'null') ...[
                const SizedBox(height: 12),
                if (_valueType == 'bool')
                  Row(
                    children: [
                      Text(
                        '${tr('networkProxy.quickFieldNewValue')}:',
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(width: 12),
                      ChoiceChip(
                        label: const Text('true'),
                        selected: _boolValue,
                        onSelected: (_) => setState(() => _boolValue = true),
                      ),
                      const SizedBox(width: 8),
                      ChoiceChip(
                        label: const Text('false'),
                        selected: !_boolValue,
                        onSelected: (_) => setState(() => _boolValue = false),
                      ),
                    ],
                  )
                else
                  TextField(
                    key: const ValueKey('quick_mock_value_input'),
                    controller: _valueCtrl,
                    autofocus: true,
                    maxLines: _valueType == 'json' ? 5 : 1,
                    style: TextStyle(
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      fontSize: AppFontSize.body,
                    ),
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.quickFieldNewValue'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    onSubmitted: _valueType == 'json'
                        ? null
                        : (_) {
                            final res =
                                _buildResult(openAdvancedEditor: false);
                            if (res != null) Navigator.pop(context, res);
                          },
                  ),
              ],

              if (_errorMsg != null) ...[
                const SizedBox(height: 8),
                Text(
                  _errorMsg!,
                  style: TextStyle(
                    fontSize: AppFontSize.body,
                    color: semantic.danger,
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('networkProxy.cancel')),
        ),
        OutlinedButton(
          onPressed: () {
            final res = _buildResult(openAdvancedEditor: true);
            if (res != null) Navigator.pop(context, res);
          },
          child: Text(tr('networkProxy.quickFieldAdvancedEdit')),
        ),
        ElevatedButton(
          key: const ValueKey('quick_mock_save_btn'),
          onPressed: () {
            final res = _buildResult(openAdvancedEditor: false);
            if (res != null) Navigator.pop(context, res);
          },
          child: Text(tr('networkProxy.save')),
        ),
      ],
    );
      },
    );
  }
}

/// Upgraded Mock / JSON Patch / Rewrite rule editor dialog featuring:
/// - Auto-formatted JSON body with Tree Edit (search + click to edit/delete)
///   and Source Edit (Find + Prev/Next jump + Format/Minify + Live Validation)
/// - Structured JSONPath patch list editor (with optional Response JSON picker)
Future<MockRule?> showMockRuleEditDialog(
  BuildContext context, {
  MockRule? initial,
  String? sampleResponseJson,
  required Future<MockRule> Function(MockRule rule) onSave,
}) {
  return showDialog<MockRule>(
    context: context,
    builder: (ctx) => MockRuleEditDialog(
      initial: initial,
      sampleResponseJson: sampleResponseJson,
      onSave: onSave,
    ),
  );
}

class _EditablePatchRow {
  final TextEditingController pathCtrl;
  final TextEditingController valueCtrl;
  String op;
  String valueType;
  bool boolValue;

  _EditablePatchRow({
    required String path,
    required this.op,
    required String value,
    required this.valueType,
  })  : pathCtrl = TextEditingController(text: path),
        valueCtrl = TextEditingController(text: value),
        boolValue = value.trim().toLowerCase() != 'false';

  void dispose() {
    pathCtrl.dispose();
    valueCtrl.dispose();
  }

  JsonPatchOp toPatchOp() {
    final val = valueType == 'bool'
        ? boolValue.toString()
        : (valueType == 'null' ? 'null' : valueCtrl.text);
    return JsonPatchOp(
      path: pathCtrl.text.trim(),
      op: op,
      value: op == 'delete' ? '' : val,
      valueType: op == 'delete' ? 'auto' : valueType,
    );
  }
}

class MockRuleEditDialog extends StatefulWidget {
  final MockRule? initial;
  final String? sampleResponseJson;
  final Future<MockRule> Function(MockRule rule) onSave;

  const MockRuleEditDialog({
    super.key,
    this.initial,
    this.sampleResponseJson,
    required this.onSave,
  });

  @override
  State<MockRuleEditDialog> createState() => _MockRuleEditDialogState();
}

class _MockRuleEditDialogState extends State<MockRuleEditDialog> {
  late final bool _isNew;
  late final TextEditingController _nameCtrl;
  late final TextEditingController _patternCtrl;
  late final TextEditingController _methodCtrl;
  late final TextEditingController _statusCtrl;
  late final TextEditingController _newStatusCtrl;
  late final TextEditingController _headersCtrl;
  late final TextEditingController _bodyCtrl;
  late final TextEditingController _findCtrl;
  late final TextEditingController _replaceCtrl;
  late final TextEditingController _delayCtrl;
  final TextEditingController _sourceFindCtrl = TextEditingController();
  final FocusNode _bodyFocusNode = FocusNode();

  late String _action;
  late String _faultType;
  late bool _isRegex;
  late bool _enabled;

  // Mock body editor state: 0 = Tree Edit, 1 = Source Edit
  int _mockBodyTab = 0;
  String _lastBodyText = '';
  bool _canTreeEdit = false;
  String? _jsonValidationError;
  List<int> _sourceMatchOffsets = const [];
  int _sourceMatchIndex = -1;

  final List<_EditablePatchRow> _patchRows = [];
  bool _saving = false;
  String? _saveError;

  @override
  void initState() {
    super.initState();
    final initial = widget.initial;
    _isNew = initial == null;
    _nameCtrl = TextEditingController(text: initial?.name ?? 'Mock Rule');
    _patternCtrl = TextEditingController(text: initial?.urlPattern ?? '');
    _methodCtrl = TextEditingController(text: initial?.method ?? '');
    _statusCtrl = TextEditingController(
      text: (initial?.mockStatus ?? 200).toString(),
    );
    _newStatusCtrl = TextEditingController(
      text: (initial != null && initial.newStatus > 0)
          ? initial.newStatus.toString()
          : '',
    );
    _headersCtrl = TextEditingController(
      text: initial?.mockHeaders.isNotEmpty == true
          ? const JsonEncoder.withIndent('  ').convert(initial!.mockHeaders)
          : '{\n  "Content-Type": "application/json"\n}',
    );

    final rawBody = initial?.mockBody ?? '{"code": 0, "message": "success"}';
    final formattedBody = tryPrettyFormatJson(rawBody);
    _bodyCtrl = TextEditingController(text: formattedBody);
    _bodyCtrl.addListener(_onBodyTextChanged);

    _findCtrl = TextEditingController(text: initial?.findText ?? '');
    _replaceCtrl = TextEditingController(text: initial?.replaceText ?? '');
    _delayCtrl = TextEditingController(
      text: (initial != null && initial.delayMs > 0)
          ? initial.delayMs.toString()
          : '',
    );

    _action = initial?.action ?? 'mock';
    _faultType = initial?.faultType ?? 'delay';
    _isRegex = initial?.isRegex ?? false;
    _enabled = initial?.enabled ?? true;

    if (initial != null && initial.jsonPatches.isNotEmpty) {
      for (final p in initial.jsonPatches) {
        _patchRows.add(
          _EditablePatchRow(
            path: p.path,
            op: p.op,
            value: p.value,
            valueType: p.valueType,
          ),
        );
      }
    }

    _lastBodyText = _bodyCtrl.text;
    _refreshJsonValidation();
    // Default to Tree Edit when body is a valid JSON object/array, else Source
    _mockBodyTab = _canTreeEdit ? 0 : 1;
  }

  @override
  void dispose() {
    _bodyCtrl.removeListener(_onBodyTextChanged);
    _nameCtrl.dispose();
    _patternCtrl.dispose();
    _methodCtrl.dispose();
    _statusCtrl.dispose();
    _newStatusCtrl.dispose();
    _headersCtrl.dispose();
    _bodyCtrl.dispose();
    _findCtrl.dispose();
    _replaceCtrl.dispose();
    _delayCtrl.dispose();
    _sourceFindCtrl.dispose();
    _bodyFocusNode.dispose();
    for (final row in _patchRows) {
      row.dispose();
    }
    super.dispose();
  }

  void _onBodyTextChanged() {
    if (_bodyCtrl.text == _lastBodyText) return;
    _lastBodyText = _bodyCtrl.text;
    _refreshJsonValidation();
    _recomputeSourceMatches(focusAndSelect: false);
    if (mounted) setState(() {});
  }

  void _refreshJsonValidation() {
    final trimmed = _bodyCtrl.text.trim();
    if (trimmed.isEmpty) {
      _jsonValidationError = null;
      _canTreeEdit = false;
      return;
    }
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        final decoded = jsonDecode(trimmed);
        _jsonValidationError = null;
        _canTreeEdit = decoded is Map || decoded is List;
      } on FormatException catch (e) {
        _jsonValidationError = e.message;
        _canTreeEdit = false;
      } catch (e) {
        _jsonValidationError = e.toString();
        _canTreeEdit = false;
      }
    } else {
      _jsonValidationError = null;
      _canTreeEdit = false;
    }
  }

  void _recomputeSourceMatches({required bool focusAndSelect}) {
    final query = _sourceFindCtrl.text;
    if (query.isEmpty) {
      _sourceMatchOffsets = const [];
      _sourceMatchIndex = -1;
      return;
    }
    final text = _bodyCtrl.text.toLowerCase();
    final lowerQ = query.toLowerCase();
    final offsets = <int>[];
    var cursor = 0;
    while (true) {
      final idx = text.indexOf(lowerQ, cursor);
      if (idx < 0) break;
      offsets.add(idx);
      cursor = idx + lowerQ.length;
    }
    _sourceMatchOffsets = offsets;
    if (offsets.isEmpty) {
      _sourceMatchIndex = -1;
    } else if (_sourceMatchIndex < 0 || _sourceMatchIndex >= offsets.length) {
      _sourceMatchIndex = 0;
    }
    if (focusAndSelect && offsets.isNotEmpty) {
      _selectSourceMatch(_sourceMatchIndex);
    }
  }

  void _selectSourceMatch(int index) {
    if (_sourceMatchOffsets.isEmpty) return;
    final safeIdx = index % _sourceMatchOffsets.length;
    final start = _sourceMatchOffsets[safeIdx];
    final end = (start + _sourceFindCtrl.text.length)
        .clamp(start, _bodyCtrl.text.length);
    setState(() => _sourceMatchIndex = safeIdx);
    _bodyFocusNode.requestFocus();
    _bodyCtrl.selection = TextSelection(baseOffset: start, extentOffset: end);
  }

  void _formatSourceBody() {
    final formatted = tryPrettyFormatJson(_bodyCtrl.text);
    if (formatted != _bodyCtrl.text) {
      _bodyCtrl.text = formatted;
    }
  }

  void _minifySourceBody() {
    final minified = tryMinifyJson(_bodyCtrl.text);
    if (minified != _bodyCtrl.text) {
      _bodyCtrl.text = minified;
    }
  }

  Future<void> _editTreeNode(JsonTreeNode node) async {
    final applied = await showDialog<JsonPatchOp>(
      context: context,
      builder: (ctx) => _InlineFieldValueDialog(node: node),
    );
    if (applied == null || !mounted) return;

    try {
      final decoded = jsonDecode(_bodyCtrl.text);
      final mutated = applyJsonPatchToDecoded(decoded, applied);
      _bodyCtrl.text = const JsonEncoder.withIndent('  ').convert(mutated);
    } catch (e) {
      setState(() => _saveError = e.toString());
    }
  }

  void _deleteTreeNode(JsonTreeNode node) {
    if (node.path == r'$') return;
    try {
      final decoded = jsonDecode(_bodyCtrl.text);
      final mutated = applyJsonPatchToDecoded(
        decoded,
        JsonPatchOp(path: node.path, op: 'delete'),
      );
      _bodyCtrl.text = const JsonEncoder.withIndent('  ').convert(mutated);
    } catch (e) {
      setState(() => _saveError = e.toString());
    }
  }

  Future<void> _pickPatchFieldFromSample() async {
    final sample = widget.sampleResponseJson;
    if (sample == null || sample.trim().isEmpty) return;

    final picked = await showDialog<JsonTreeNode>(
      context: context,
      builder: (ctx) => LayoutBuilder(
        builder: (ctx, viewport) {
          final maxW = viewport.maxWidth.isFinite
              ? viewport.maxWidth
              : MediaQuery.sizeOf(ctx).width;
          final maxH = viewport.maxHeight.isFinite
              ? viewport.maxHeight
              : MediaQuery.sizeOf(ctx).height;
          final hInset = maxW < 520 ? 16.0 : 40.0;
          return AlertDialog(
            insetPadding: EdgeInsets.symmetric(
              horizontal: hInset,
              vertical: 20,
            ),
            title: Text(tr('networkProxy.patchPickFromSample')),
            content: SizedBox(
              width: (maxW - hInset * 2 - 48).clamp(240.0, 640.0),
              height: (maxH - 220).clamp(200.0, 440.0),
              child: JsonBodyViewer(
                rawBody: sample,
                contentType: 'application/json',
                treeOnly: true,
                onEditNode: (node) => Navigator.pop(ctx, node),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: Text(tr('networkProxy.cancel')),
              ),
            ],
          );
        },
      ),
    );

    if (picked == null || !mounted) return;
    final inferredType = inferJsonValueType(picked.value);
    final initValue = picked.value is bool
        ? (!picked.value).toString()
        : formatValueForPatchInput(picked.value);

    setState(() {
      final existingIdx =
          _patchRows.indexWhere((r) => r.pathCtrl.text.trim() == picked.path);
      if (existingIdx >= 0) {
        _patchRows[existingIdx].valueType = inferredType;
        _patchRows[existingIdx].valueCtrl.text = initValue;
        _patchRows[existingIdx].boolValue = initValue == 'true';
      } else {
        _patchRows.add(
          _EditablePatchRow(
            path: picked.path,
            op: 'set',
            value: initValue,
            valueType: inferredType,
          ),
        );
      }
    });
  }

  Future<void> _handleSave() async {
    setState(() {
      _saving = true;
      _saveError = null;
    });
    try {
      Map<String, String> parsedHeaders = {};
      try {
        final hMap =
            jsonDecode(_headersCtrl.text.trim()) as Map<String, dynamic>;
        parsedHeaders = hMap.map((k, v) => MapEntry(k, v.toString()));
      } catch (_) {}

      final patches = _patchRows
          .map((r) => r.toPatchOp())
          .where((p) => p.path.isNotEmpty)
          .toList();

      if (_action == 'json_patch') {
        for (final p in patches) {
          parseJsonPathSegments(p.path);
          if (p.op != 'delete') {
            parsePatchInputValue(p.value, p.valueType);
          }
        }
      }

      final parsedDelay = (int.tryParse(_delayCtrl.text.trim()) ?? 0)
          .clamp(0, 120000);

      final rule = MockRule(
        id: widget.initial?.id ??
            'rule_${DateTime.now().millisecondsSinceEpoch}',
        name: _nameCtrl.text.trim(),
        enabled: _enabled,
        urlPattern: _patternCtrl.text.trim(),
        isRegex: _isRegex,
        method: _methodCtrl.text.trim().toUpperCase(),
        action: _action,
        mockStatus: int.tryParse(_statusCtrl.text.trim()) ?? 200,
        mockHeaders: parsedHeaders,
        mockBody: _bodyCtrl.text,
        findText: _findCtrl.text,
        replaceText: _replaceCtrl.text,
        newStatus: int.tryParse(_newStatusCtrl.text.trim()) ?? 0,
        jsonPatches: _action == 'json_patch' ? patches : const [],
        delayMs: parsedDelay,
        faultType: _action == 'fault' ? _faultType : 'delay',
      );

      final saved = await widget.onSave(rule);
      if (mounted) Navigator.pop(context, saved);
    } catch (e) {
      if (mounted) {
        setState(() => _saveError = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _saving = false);
      }
    }
  }

  Widget _buildMockBodyEditor(ThemeData theme, AppSemanticColors semantic) {
    final canTreeEdit = _canTreeEdit;
    final effectiveTab = (canTreeEdit && _mockBodyTab == 0) ? 0 : 1;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // Collapsible Headers
        Material(
            color: semantic.surfaceSubtle,
            shape: RoundedRectangleBorder(
              borderRadius: BorderRadius.circular(AppRadius.sm),
              side: BorderSide(color: semantic.borderSubtle),
            ),
            clipBehavior: Clip.antiAlias,
            child: Theme(
              data: theme.copyWith(dividerColor: Colors.transparent),
              child: ExpansionTile(
                dense: true,
                visualDensity: VisualDensity.compact,
                initiallyExpanded: false,
                tilePadding: const EdgeInsets.symmetric(horizontal: 10),
                childrenPadding: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                title: Text(
                  tr('networkProxy.ruleMockHeaders'),
                  style: const TextStyle(
                    fontSize: AppFontSize.body,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                children: [
                  TextField(
                    controller: _headersCtrl,
                    maxLines: 3,
                    style: TextStyle(
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      fontSize: AppFontSize.md,
                    ),
                    decoration: const InputDecoration(
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 10),

          // Editor Mode Bar (Tree Edit vs Source Edit + Tools)
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                tr('networkProxy.ruleMockBody'),
                style: const TextStyle(
                  fontWeight: FontWeight.bold,
                  fontSize: AppFontSize.subtitle,
                ),
              ),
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
                    _buildTabPill(
                      key: const ValueKey('mock_editor_tab_tree'),
                      label: tr('networkProxy.editorTabTree'),
                      icon: Icons.account_tree_outlined,
                      selected: effectiveTab == 0,
                      enabled: canTreeEdit,
                      onTap: canTreeEdit
                          ? () => setState(() => _mockBodyTab = 0)
                          : null,
                      theme: theme,
                    ),
                    _buildTabPill(
                      key: const ValueKey('mock_editor_tab_source'),
                      label: tr('networkProxy.editorTabSource'),
                      icon: Icons.code,
                      selected: effectiveTab == 1,
                      enabled: true,
                      onTap: () => setState(() => _mockBodyTab = 1),
                      theme: theme,
                    ),
                  ],
                ),
              ),

              if (effectiveTab == 1) ...[
                // Inline source search + Prev/Next
                SizedBox(
                  width: 170,
                  height: 28,
                  child: TextField(
                    key: const ValueKey('mock_source_find_input'),
                    controller: _sourceFindCtrl,
                    style: const TextStyle(fontSize: AppFontSize.md),
                    onChanged: (_) => setState(
                      () => _recomputeSourceMatches(focusAndSelect: false),
                    ),
                    onSubmitted: (_) {
                      if (_sourceMatchOffsets.isNotEmpty) {
                        _selectSourceMatch(_sourceMatchIndex);
                      }
                    },
                    decoration: InputDecoration(
                      isDense: true,
                      hintText: tr('networkProxy.sourceFindHint'),
                      hintStyle: const TextStyle(fontSize: AppFontSize.md),
                      prefixIcon: const Icon(Icons.search, size: 14),
                      prefixIconConstraints:
                          const BoxConstraints(minWidth: 26, minHeight: 26),
                      contentPadding: const EdgeInsets.symmetric(vertical: 4),
                      border: OutlineInputBorder(
                        borderRadius: BorderRadius.circular(AppRadius.sm),
                      ),
                    ),
                  ),
                ),
                if (_sourceFindCtrl.text.isNotEmpty) ...[
                  Text(
                    _sourceMatchOffsets.isEmpty
                        ? tr('networkProxy.bodySearchNoMatch')
                        : tr(
                            'networkProxy.sourceFindCount',
                            {
                              'current': '${_sourceMatchIndex + 1}',
                              'total': '${_sourceMatchOffsets.length}',
                            },
                          ),
                    style: TextStyle(
                      fontSize: AppFontSize.sm,
                      fontWeight: FontWeight.w600,
                      color: _sourceMatchOffsets.isEmpty
                          ? semantic.danger
                          : semantic.warning,
                    ),
                  ),
                  IconButton(
                    tooltip: tr('networkProxy.findPrev'),
                    icon: const Icon(Icons.keyboard_arrow_up, size: 16),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 24, minHeight: 24),
                    onPressed: _sourceMatchOffsets.isEmpty
                        ? null
                        : () => _selectSourceMatch(
                              (_sourceMatchIndex - 1 + _sourceMatchOffsets.length) %
                                  _sourceMatchOffsets.length,
                            ),
                  ),
                  IconButton(
                    tooltip: tr('networkProxy.findNext'),
                    icon: const Icon(Icons.keyboard_arrow_down, size: 16),
                    visualDensity: VisualDensity.compact,
                    padding: EdgeInsets.zero,
                    constraints:
                        const BoxConstraints(minWidth: 24, minHeight: 24),
                    onPressed: _sourceMatchOffsets.isEmpty
                        ? null
                        : () => _selectSourceMatch(_sourceMatchIndex + 1),
                  ),
                ],
                TextButton.icon(
                  onPressed: _formatSourceBody,
                  icon: const Icon(Icons.format_align_left, size: 14),
                  label: Text(
                    tr('networkProxy.formatJson'),
                    style: const TextStyle(fontSize: AppFontSize.md),
                  ),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                  ),
                ),
                TextButton.icon(
                  onPressed: _minifySourceBody,
                  icon: const Icon(Icons.compress, size: 14),
                  label: Text(
                    tr('networkProxy.minifyJson'),
                    style: const TextStyle(fontSize: AppFontSize.md),
                  ),
                  style: TextButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    padding: const EdgeInsets.symmetric(horizontal: 6),
                  ),
                ),
              ],

              // Live JSON syntax status
              if (_bodyCtrl.text.trim().startsWith('{') ||
                  _bodyCtrl.text.trim().startsWith('['))
                Container(
                  padding:
                      const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                  decoration: BoxDecoration(
                    color: (_jsonValidationError == null
                            ? semantic.success
                            : semantic.danger)
                        .withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(AppRadius.xs),
                  ),
                  child: Text(
                    _jsonValidationError == null
                        ? tr('networkProxy.jsonValid')
                        : tr(
                            'networkProxy.jsonInvalid',
                            {'error': _jsonValidationError!},
                          ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontSize: AppFontSize.sm,
                      fontWeight: FontWeight.w600,
                      color: _jsonValidationError == null
                          ? semantic.success
                          : semantic.danger,
                    ),
                  ),
                ),
            ],
          ),
          const SizedBox(height: 6),

          if (effectiveTab == 0) ...[
            Text(
              tr('networkProxy.treeEditClickHint'),
              style: TextStyle(
                fontSize: AppFontSize.md,
                color: theme.hintColor,
              ),
            ),
            const SizedBox(height: 6),
            Expanded(
              child: JsonBodyViewer(
                rawBody: _bodyCtrl.text,
                contentType: 'application/json',
                treeOnly: true,
                preserveCollapseOnBodyChange: true,
                onEditNode: _editTreeNode,
                onDeleteNode: _deleteTreeNode,
              ),
            ),
          ] else
            Expanded(
              child: TextField(
                key: const ValueKey('mock_body_source_field'),
                controller: _bodyCtrl,
                focusNode: _bodyFocusNode,
                expands: true,
                maxLines: null,
                minLines: null,
                textAlignVertical: TextAlignVertical.top,
                style: TextStyle(
                  fontFamily: AppFontFamily.mono,
                  fontFamilyFallback: AppFontFamily.monoFallback,
                  fontSize: AppFontSize.body,
                  height: 1.45,
                ),
                decoration: const InputDecoration(
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.all(10),
                ),
              ),
            ),
        ],
    );
  }

  Widget _buildTabPill({
    Key? key,
    required String label,
    required IconData icon,
    required bool selected,
    required bool enabled,
    required VoidCallback? onTap,
    required ThemeData theme,
  }) {
    final primary = theme.colorScheme.primary;
    final color = !enabled
        ? theme.disabledColor
        : (selected ? primary : theme.colorScheme.onSurfaceVariant);
    return InkWell(
      key: key,
      borderRadius: BorderRadius.circular(AppRadius.xs),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? primary.withValues(alpha: 0.14) : Colors.transparent,
          borderRadius: BorderRadius.circular(AppRadius.xs),
          border: Border.all(
            color:
                selected ? primary.withValues(alpha: 0.45) : Colors.transparent,
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: 13, color: color),
            const SizedBox(width: 4),
            Text(
              label,
              style: TextStyle(
                fontSize: AppFontSize.md,
                fontWeight: selected ? FontWeight.w600 : FontWeight.normal,
                color: color,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildJsonPatchEditor(
    ThemeData theme,
    AppSemanticColors semantic, {
    required bool isNarrowDialog,
  }) {
    final hasSampleJson = widget.sampleResponseJson != null &&
        (widget.sampleResponseJson!.trim().startsWith('{') ||
            widget.sampleResponseJson!.trim().startsWith('['));

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ElevatedButton.icon(
                key: const ValueKey('patch_add_row_btn'),
                onPressed: () {
                  setState(() {
                    _patchRows.add(
                      _EditablePatchRow(
                        path: r'$.',
                        op: 'set',
                        value: '',
                        valueType: 'auto',
                      ),
                    );
                  });
                },
                icon: const Icon(Icons.add, size: 15),
                label: Text(tr('networkProxy.patchAddRow')),
              ),
              if (hasSampleJson)
                OutlinedButton.icon(
                  key: const ValueKey('patch_pick_sample_btn'),
                  onPressed: _pickPatchFieldFromSample,
                  icon: const Icon(Icons.account_tree_outlined, size: 15),
                  label: Text(tr('networkProxy.patchPickFromSample')),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Expanded(
            child: _patchRows.isEmpty
                ? Container(
                    width: double.infinity,
                    alignment: Alignment.center,
                    padding: const EdgeInsets.all(20),
                    decoration: BoxDecoration(
                      color: semantic.surfaceSubtle,
                      borderRadius: BorderRadius.circular(AppRadius.sm),
                      border: Border.all(color: semantic.borderSubtle),
                    ),
                    child: Text(
                      tr('networkProxy.patchEmptyHint'),
                      style: TextStyle(
                        fontSize: AppFontSize.body,
                        color: theme.hintColor,
                      ),
                    ),
                  )
                : ListView.separated(
                    itemCount: _patchRows.length,
                    separatorBuilder: (_, __) => const SizedBox(height: 8),
                    itemBuilder: (ctx, i) {
                      final row = _patchRows[i];
                      final pathField = TextField(
                        key: ValueKey('patch_path_$i'),
                        controller: row.pathCtrl,
                        style: TextStyle(
                          fontFamily: AppFontFamily.mono,
                          fontFamilyFallback: AppFontFamily.monoFallback,
                          fontSize: AppFontSize.md,
                        ),
                        decoration: InputDecoration(
                          hintText: tr('networkProxy.patchPathHint'),
                          border: const OutlineInputBorder(),
                          isDense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 8,
                          ),
                        ),
                      );
                      final opDropdown = SizedBox(
                        width: 100,
                        child: DropdownButtonFormField<String>(
                          initialValue: row.op,
                          isDense: true,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 6,
                            ),
                          ),
                          items: [
                            DropdownMenuItem(
                              value: 'set',
                              child: Text(
                                tr('networkProxy.patchOpSet'),
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: AppFontSize.md,
                                ),
                              ),
                            ),
                            DropdownMenuItem(
                              value: 'delete',
                              child: Text(
                                tr('networkProxy.patchOpDelete'),
                                overflow: TextOverflow.ellipsis,
                                style: const TextStyle(
                                  fontSize: AppFontSize.md,
                                ),
                              ),
                            ),
                          ],
                          onChanged: (v) {
                            if (v != null) setState(() => row.op = v);
                          },
                        ),
                      );
                      final typeDropdown = SizedBox(
                        width: 108,
                        child: DropdownButtonFormField<String>(
                          initialValue: row.valueType,
                          isDense: true,
                          isExpanded: true,
                          decoration: const InputDecoration(
                            border: OutlineInputBorder(),
                            isDense: true,
                            contentPadding: EdgeInsets.symmetric(
                              horizontal: 6,
                              vertical: 6,
                            ),
                          ),
                          items: const [
                            'auto',
                            'string',
                            'number',
                            'bool',
                            'null',
                            'json',
                          ]
                              .map(
                                (t) => DropdownMenuItem(
                                  value: t,
                                  child: Text(
                                    _patchTypeLabel(t),
                                    overflow: TextOverflow.ellipsis,
                                    style: const TextStyle(
                                      fontSize: AppFontSize.md,
                                    ),
                                  ),
                                ),
                              )
                              .toList(),
                          onChanged: (v) {
                            if (v != null) setState(() => row.valueType = v);
                          },
                        ),
                      );
                      final valueEditor = row.valueType == 'bool'
                          ? Row(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Switch(
                                  value: row.boolValue,
                                  onChanged: (v) =>
                                      setState(() => row.boolValue = v),
                                ),
                                Text(
                                  row.boolValue.toString(),
                                  style: TextStyle(
                                    fontFamily: AppFontFamily.mono,
                                    fontSize: AppFontSize.md,
                                  ),
                                ),
                              ],
                            )
                          : row.valueType == 'null'
                              ? Text(
                                  'null',
                                  style: TextStyle(
                                    fontFamily: AppFontFamily.mono,
                                    fontStyle: FontStyle.italic,
                                    color: theme.hintColor,
                                  ),
                                )
                              : TextField(
                                  key: ValueKey('patch_value_$i'),
                                  controller: row.valueCtrl,
                                  style: TextStyle(
                                    fontFamily: AppFontFamily.mono,
                                    fontFamilyFallback:
                                        AppFontFamily.monoFallback,
                                    fontSize: AppFontSize.md,
                                  ),
                                  decoration: InputDecoration(
                                    hintText:
                                        tr('networkProxy.patchValueHint'),
                                    border: const OutlineInputBorder(),
                                    isDense: true,
                                    contentPadding: const EdgeInsets.symmetric(
                                      horizontal: 8,
                                      vertical: 8,
                                    ),
                                  ),
                                );
                      final deleteBtn = IconButton(
                        tooltip: tr('networkProxy.delete'),
                        icon: Icon(
                          Icons.delete_outline,
                          size: 17,
                          color: semantic.danger,
                        ),
                        visualDensity: VisualDensity.compact,
                        onPressed: () {
                          setState(() {
                            final removed = _patchRows.removeAt(i);
                            removed.dispose();
                          });
                        },
                      );

                      return Container(
                        padding: const EdgeInsets.all(8),
                        decoration: BoxDecoration(
                          color: semantic.surfaceSubtle,
                          borderRadius: BorderRadius.circular(AppRadius.sm),
                          border: Border.all(color: semantic.borderSubtle),
                        ),
                        child: isNarrowDialog
                            ? Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Row(
                                    children: [
                                      Expanded(child: pathField),
                                      deleteBtn,
                                    ],
                                  ),
                                  const SizedBox(height: 6),
                                  Wrap(
                                    spacing: 6,
                                    runSpacing: 6,
                                    crossAxisAlignment:
                                        WrapCrossAlignment.center,
                                    children: [
                                      opDropdown,
                                      if (row.op == 'set') typeDropdown,
                                    ],
                                  ),
                                  if (row.op == 'set') ...[
                                    const SizedBox(height: 6),
                                    valueEditor,
                                  ],
                                ],
                              )
                            : Row(
                                children: [
                                  Expanded(flex: 3, child: pathField),
                                  const SizedBox(width: 6),
                                  opDropdown,
                                  if (row.op == 'set') ...[
                                    const SizedBox(width: 6),
                                    typeDropdown,
                                    const SizedBox(width: 6),
                                    Expanded(flex: 2, child: valueEditor),
                                  ] else
                                    const Spacer(flex: 2),
                                  deleteBtn,
                                ],
                              ),
                      );
                    },
                  ),
          ),
        ],
    );
  }

  Widget _buildRewriteEditor() {
    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TextField(
            controller: _findCtrl,
            maxLines: 3,
            style: TextStyle(
              fontFamily: AppFontFamily.mono,
              fontFamilyFallback: AppFontFamily.monoFallback,
              fontSize: AppFontSize.body,
            ),
            decoration: InputDecoration(
              labelText: tr('networkProxy.ruleFind'),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _replaceCtrl,
            maxLines: 3,
            style: TextStyle(
              fontFamily: AppFontFamily.mono,
              fontFamilyFallback: AppFontFamily.monoFallback,
              fontSize: AppFontSize.body,
            ),
            decoration: InputDecoration(
              labelText: tr('networkProxy.ruleReplace'),
              border: const OutlineInputBorder(),
              isDense: true,
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildFaultEditor(ThemeData theme, AppSemanticColors semantic) {
    Widget buildOption({
      required String value,
      required String title,
      required String desc,
      required IconData icon,
      required Color color,
    }) {
      final selected = _faultType == value;
      return InkWell(
        key: ValueKey('fault_mode_$value'),
        borderRadius: BorderRadius.circular(AppRadius.sm),
        onTap: () => setState(() => _faultType = value),
        child: Container(
          width: double.infinity,
          padding: const EdgeInsets.all(10),
          decoration: BoxDecoration(
            color: selected ? color.withValues(alpha: 0.1) : semantic.surfaceSubtle,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(
              color: selected ? color : semantic.borderSubtle,
              width: selected ? 1.5 : 1,
            ),
          ),
          child: Row(
            children: [
              Icon(icon, size: 18, color: selected ? color : theme.hintColor),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontWeight: FontWeight.w600,
                        fontSize: AppFontSize.body,
                        color: selected ? color : null,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      desc,
                      style: TextStyle(
                        fontSize: AppFontSize.sm,
                        color: theme.hintColor,
                      ),
                    ),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.radio_button_checked : Icons.radio_button_off,
                size: 18,
                color: selected ? color : theme.hintColor,
              ),
            ],
          ),
        ),
      );
    }

    return SingleChildScrollView(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            tr('networkProxy.faultTypeLabel'),
            style: const TextStyle(
              fontWeight: FontWeight.bold,
              fontSize: AppFontSize.subtitle,
            ),
          ),
          const SizedBox(height: 8),
          buildOption(
            value: 'delay',
            title: tr('networkProxy.faultDelay'),
            desc: tr('networkProxy.faultDelayDesc'),
            icon: Icons.hourglass_bottom,
            color: semantic.warning,
          ),
          const SizedBox(height: 8),
          buildOption(
            value: 'timeout',
            title: tr('networkProxy.faultTimeout'),
            desc: tr('networkProxy.faultTimeoutDesc'),
            icon: Icons.timer_off_outlined,
            color: Colors.deepOrange,
          ),
          const SizedBox(height: 8),
          buildOption(
            value: 'drop',
            title: tr('networkProxy.faultDrop'),
            desc: tr('networkProxy.faultDropDesc'),
            icon: Icons.wifi_off,
            color: semantic.danger,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              SizedBox(
                width: 180,
                child: TextField(
                  key: const ValueKey('rule_delay_ms_input'),
                  controller: _delayCtrl,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(
                    labelText: tr('networkProxy.ruleDelayMs'),
                    hintText: '0',
                    suffixText: 'ms',
                    border: const OutlineInputBorder(),
                    isDense: true,
                  ),
                ),
              ),
              for (final preset in const [0, 500, 2000, 5000])
                ActionChip(
                  label: Text(preset == 0 ? '0ms' : (preset >= 1000 ? '${preset ~/ 1000}s' : '${preset}ms')),
                  visualDensity: VisualDensity.compact,
                  onPressed: () {
                    setState(() {
                      _delayCtrl.text = preset == 0 ? '' : '$preset';
                    });
                  },
                ),
            ],
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);

    return LayoutBuilder(
      builder: (context, viewport) {
        final maxW = viewport.maxWidth.isFinite
            ? viewport.maxWidth
            : MediaQuery.sizeOf(context).width;
        final maxH = viewport.maxHeight.isFinite
            ? viewport.maxHeight
            : MediaQuery.sizeOf(context).height;
        final horizontalInset = maxW < 520 ? 16.0 : 40.0;
        final verticalInset = maxH < 640 ? 16.0 : 24.0;
        final dialogWidth =
            (maxW - horizontalInset * 2 - 48).clamp(240.0, 780.0);
        final dialogHeight =
            (maxH - verticalInset * 2 - 160).clamp(200.0, 560.0);
        final isNarrowDialog = dialogWidth < 560;
        final isCompactHeight = isNarrowDialog || dialogHeight < 420;

        final editorSection = _action == 'mock'
            ? _buildMockBodyEditor(theme, semantic)
            : _action == 'json_patch'
                ? _buildJsonPatchEditor(
                    theme,
                    semantic,
                    isNarrowDialog: isNarrowDialog,
                  )
                : _action == 'fault'
                    ? _buildFaultEditor(theme, semantic)
                    : _buildRewriteEditor();

        final formFields = <Widget>[
          // Row 1: Rule name + Action + Enabled
          if (isNarrowDialog) ...[
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _nameCtrl,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.ruleName'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Switch(
                  value: _enabled,
                  onChanged: (v) => setState(() => _enabled = v),
                ),
              ],
            ),
            const SizedBox(height: 8),
            DropdownButtonFormField<String>(
              key: const ValueKey('rule_action_dropdown'),
              initialValue: _action,
              isExpanded: true,
              decoration: InputDecoration(
                labelText: tr('networkProxy.ruleAction'),
                border: const OutlineInputBorder(),
                isDense: true,
              ),
              items: [
                DropdownMenuItem(
                  value: 'mock',
                  child: Text(
                    tr('networkProxy.actionMock'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: 'json_patch',
                  child: Text(
                    tr('networkProxy.actionJsonPatch'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: 'rewrite',
                  child: Text(
                    tr('networkProxy.actionRewrite'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                DropdownMenuItem(
                  value: 'fault',
                  child: Text(
                    tr('networkProxy.actionFault'),
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ],
              onChanged: (val) {
                if (val != null) setState(() => _action = val);
              },
            ),
          ] else
            Row(
              children: [
                Expanded(
                  flex: 2,
                  child: TextField(
                    controller: _nameCtrl,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.ruleName'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  flex: 3,
                  child: DropdownButtonFormField<String>(
                    key: const ValueKey('rule_action_dropdown'),
                    initialValue: _action,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.ruleAction'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: [
                      DropdownMenuItem(
                        value: 'mock',
                        child: Text(
                          tr('networkProxy.actionMock'),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'json_patch',
                        child: Text(
                          tr('networkProxy.actionJsonPatch'),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'rewrite',
                        child: Text(
                          tr('networkProxy.actionRewrite'),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      DropdownMenuItem(
                        value: 'fault',
                        child: Text(
                          tr('networkProxy.actionFault'),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                    onChanged: (val) {
                      if (val != null) setState(() => _action = val);
                    },
                  ),
                ),
                const SizedBox(width: 10),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      tr('networkProxy.ruleEnable'),
                      style: const TextStyle(fontSize: AppFontSize.body),
                    ),
                    Switch(
                      value: _enabled,
                      onChanged: (v) => setState(() => _enabled = v),
                    ),
                  ],
                ),
              ],
            ),
          const SizedBox(height: 10),

          // Row 2: Method + URL Pattern + Status + Regex
          if (isNarrowDialog) ...[
            Row(
              children: [
                SizedBox(
                  width: 84,
                  child: TextField(
                    controller: _methodCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Method',
                      hintText: 'GET/POST',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _patternCtrl,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.ruleUrlPattern'),
                      hintText: '/api/v1/user',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (_action != 'fault')
                  SizedBox(
                    width: 150,
                    child: TextField(
                      controller:
                          _action == 'mock' ? _statusCtrl : _newStatusCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: _action == 'mock'
                            ? tr('networkProxy.ruleMockStatus')
                            : tr('networkProxy.ruleNewStatus'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                if (_action != 'fault')
                  SizedBox(
                    width: 140,
                    child: TextField(
                      controller: _delayCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: tr('networkProxy.ruleDelayMs'),
                        hintText: '0',
                        suffixText: 'ms',
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Checkbox(
                      value: _isRegex,
                      onChanged: (v) => setState(() => _isRegex = v ?? false),
                    ),
                    Text(
                      tr('networkProxy.ruleIsRegex'),
                      style: const TextStyle(fontSize: AppFontSize.body),
                    ),
                  ],
                ),
              ],
            ),
          ] else
            Row(
              children: [
                SizedBox(
                  width: 90,
                  child: TextField(
                    controller: _methodCtrl,
                    decoration: const InputDecoration(
                      labelText: 'Method',
                      hintText: 'GET/POST',
                      border: OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    controller: _patternCtrl,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.ruleUrlPattern'),
                      hintText: '/api/v1/user',
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),
                ),
                if (_action != 'fault') ...[
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 135,
                    child: TextField(
                      controller:
                          _action == 'mock' ? _statusCtrl : _newStatusCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: _action == 'mock'
                            ? tr('networkProxy.ruleMockStatus')
                            : tr('networkProxy.ruleNewStatus'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                  const SizedBox(width: 8),
                  SizedBox(
                    width: 140,
                    child: TextField(
                      controller: _delayCtrl,
                      keyboardType: TextInputType.number,
                      decoration: InputDecoration(
                        labelText: tr('networkProxy.ruleDelayMs'),
                        hintText: '0',
                        suffixText: 'ms',
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                    ),
                  ),
                ],
                const SizedBox(width: 4),
                Checkbox(
                  value: _isRegex,
                  onChanged: (v) => setState(() => _isRegex = v ?? false),
                ),
                Text(
                  tr('networkProxy.ruleIsRegex'),
                  style: const TextStyle(fontSize: AppFontSize.body),
                ),
              ],
            ),
          const SizedBox(height: 12),

          if (_saveError != null)
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              margin: const EdgeInsets.only(bottom: 8),
              decoration: BoxDecoration(
                color: semantic.danger.withValues(alpha: 0.1),
                borderRadius: BorderRadius.circular(AppRadius.xs),
                border: Border.all(
                  color: semantic.danger.withValues(alpha: 0.35),
                ),
              ),
              child: Text(
                _saveError!,
                style: TextStyle(
                  fontSize: AppFontSize.body,
                  color: semantic.danger,
                ),
              ),
            ),
        ];

        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: horizontalInset,
            vertical: verticalInset,
          ),
          title: Text(
            _isNew ? tr('networkProxy.addRule') : tr('networkProxy.editRule'),
          ),
          content: SizedBox(
            width: dialogWidth,
            height: dialogHeight,
            child: isCompactHeight
                ? SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        ...formFields,
                        SizedBox(height: 240, child: editorSection),
                      ],
                    ),
                  )
                : Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      ...formFields,
                      Expanded(child: editorSection),
                    ],
                  ),
          ),
          actions: [
            TextButton(
              onPressed: _saving ? null : () => Navigator.pop(context),
              child: Text(tr('networkProxy.cancel')),
            ),
            ElevatedButton(
              key: const ValueKey('mock_rule_save_btn'),
              onPressed: _saving ? null : _handleSave,
              child: Text(tr('networkProxy.save')),
            ),
          ],
        );
      },
    );
  }
}

class _InlineFieldValueDialog extends StatefulWidget {
  final JsonTreeNode node;

  const _InlineFieldValueDialog({required this.node});

  @override
  State<_InlineFieldValueDialog> createState() =>
      _InlineFieldValueDialogState();
}

class _InlineFieldValueDialogState extends State<_InlineFieldValueDialog> {
  late String _selectedType;
  late bool _boolVal;
  late final TextEditingController _ctrl;
  String? _err;

  @override
  void initState() {
    super.initState();
    final initVal = widget.node.value;
    _selectedType = inferJsonValueType(initVal);
    _boolVal = initVal is bool ? initVal : true;
    _ctrl = TextEditingController(
      text: initVal == null ? '' : formatValueForPatchInput(initVal),
    );
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final raw = _selectedType == 'bool'
        ? _boolVal.toString()
        : (_selectedType == 'null' ? 'null' : _ctrl.text);
    try {
      parsePatchInputValue(raw, _selectedType);
      Navigator.pop(
        context,
        JsonPatchOp(
          path: widget.node.path,
          op: 'set',
          value: raw,
          valueType: _selectedType,
        ),
      );
    } catch (e) {
      setState(() => _err = e.toString());
    }
  }

  @override
  Widget build(BuildContext context) {
    final semantic = AppSemanticColors.of(context);
    return LayoutBuilder(
      builder: (context, viewport) {
        final maxW = viewport.maxWidth.isFinite
            ? viewport.maxWidth
            : MediaQuery.sizeOf(context).width;
        final hInset = maxW < 520 ? 16.0 : 40.0;
        final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 440.0);
        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: hInset,
            vertical: 20,
          ),
          title: Text(tr('networkProxy.editField')),
          content: SizedBox(
            width: dialogW,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  SelectableText(
                    widget.node.path,
                    style: TextStyle(
                      fontFamily: AppFontFamily.mono,
                      fontFamilyFallback: AppFontFamily.monoFallback,
                      fontSize: AppFontSize.body,
                      fontWeight: FontWeight.bold,
                      color: semantic.jsonKey,
                    ),
                  ),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    initialValue: _selectedType,
                    isDense: true,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.patchValueType'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: const ['string', 'number', 'bool', 'null', 'json']
                        .map(
                          (t) => DropdownMenuItem(
                            value: t,
                            child: Text(
                              _patchTypeLabel(t),
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (v) {
                      if (v != null) {
                        setState(() {
                          _selectedType = v;
                          _err = null;
                        });
                      }
                    },
                  ),
                  if (_selectedType != 'null') ...[
                    const SizedBox(height: 12),
                    if (_selectedType == 'bool')
                      Row(
                        children: [
                          ChoiceChip(
                            label: const Text('true'),
                            selected: _boolVal,
                            onSelected: (_) => setState(() => _boolVal = true),
                          ),
                          const SizedBox(width: 8),
                          ChoiceChip(
                            label: const Text('false'),
                            selected: !_boolVal,
                            onSelected: (_) => setState(() => _boolVal = false),
                          ),
                        ],
                      )
                    else
                      TextField(
                        key: const ValueKey('tree_inline_value_input'),
                        controller: _ctrl,
                        autofocus: true,
                        maxLines: _selectedType == 'json' ? 6 : 1,
                        style: TextStyle(
                          fontFamily: AppFontFamily.mono,
                          fontFamilyFallback: AppFontFamily.monoFallback,
                          fontSize: AppFontSize.body,
                        ),
                        decoration: InputDecoration(
                          labelText: tr('networkProxy.quickFieldNewValue'),
                          border: const OutlineInputBorder(),
                          isDense: true,
                        ),
                        onSubmitted:
                            _selectedType == 'json' ? null : (_) => _submit(),
                      ),
                  ],
                  if (_err != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      _err!,
                      style: TextStyle(
                        fontSize: AppFontSize.body,
                        color: semantic.danger,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context),
              child: Text(tr('networkProxy.cancel')),
            ),
            ElevatedButton(
              key: const ValueKey('tree_inline_value_save'),
              onPressed: _submit,
              child: Text(tr('networkProxy.save')),
            ),
          ],
        );
      },
    );
  }
}
