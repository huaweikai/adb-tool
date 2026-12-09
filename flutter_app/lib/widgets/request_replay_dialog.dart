import 'dart:convert';

import 'package:flutter/material.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/proxy_session.dart';
import '../utils/json_path_utils.dart';

typedef ReplayExecutor = Future<ProxySession> Function({
  required String method,
  required String url,
  required Map<String, String> headers,
  required String body,
  required bool followRedirects,
});

const List<String> _replayMethods = [
  'GET',
  'POST',
  'PUT',
  'PATCH',
  'DELETE',
  'HEAD',
  'OPTIONS',
];

const Set<String> _autoSkippedReplayHeaders = {
  'host',
  'content-length',
  'transfer-encoding',
  'connection',
  'proxy-connection',
  'keep-alive',
  'accept-encoding',
};

Future<ProxySession?> showRequestReplayDialog(
  BuildContext context, {
  required ProxySession initialSession,
  required ReplayExecutor onSend,
}) {
  return showDialog<ProxySession>(
    context: context,
    builder: (ctx) => RequestReplayDialog(
      initialSession: initialSession,
      onSend: onSend,
    ),
  );
}

class _EditableHeaderRow {
  bool enabled = true;
  final TextEditingController keyCtrl;
  final TextEditingController valueCtrl;

  _EditableHeaderRow({
    required String key,
    required String value,
  })  : keyCtrl = TextEditingController(text: key),
        valueCtrl = TextEditingController(text: value);

  void dispose() {
    keyCtrl.dispose();
    valueCtrl.dispose();
  }
}

class RequestReplayDialog extends StatefulWidget {
  final ProxySession initialSession;
  final ReplayExecutor onSend;

  const RequestReplayDialog({
    super.key,
    required this.initialSession,
    required this.onSend,
  });

  @override
  State<RequestReplayDialog> createState() => _RequestReplayDialogState();
}

class _RequestReplayDialogState extends State<RequestReplayDialog> {
  late String _method;
  late final TextEditingController _urlCtrl;
  late final TextEditingController _bodyCtrl;
  final List<_EditableHeaderRow> _headerRows = [];

  int _activeTab = 0; // 0: Body (if has body) or Headers
  bool _followRedirects = false;
  bool _sending = false;
  String? _errorMsg;
  String? _jsonError;

  @override
  void initState() {
    super.initState();
    final sess = widget.initialSession;
    final upper = sess.method.toUpperCase();
    _method = _replayMethods.contains(upper) ? upper : 'GET';
    _urlCtrl = TextEditingController(text: sess.url);

    final formattedBody = tryPrettyFormatJson(sess.requestBody);
    _bodyCtrl = TextEditingController(text: formattedBody);
    _bodyCtrl.addListener(_validateBodyJson);

    sess.requestHeaders.forEach((k, v) {
      if (_autoSkippedReplayHeaders.contains(k.toLowerCase().trim())) return;
      _headerRows.add(_EditableHeaderRow(key: k, value: v));
    });
    if (_headerRows.isEmpty) {
      _headerRows.add(_EditableHeaderRow(key: '', value: ''));
    }

    // Default to Body tab if request already has a body, otherwise Headers tab
    _activeTab = sess.requestBody.trim().isNotEmpty ? 1 : 0;
    _validateBodyJson();
  }

  @override
  void dispose() {
    _bodyCtrl.removeListener(_validateBodyJson);
    _urlCtrl.dispose();
    _bodyCtrl.dispose();
    for (final row in _headerRows) {
      row.dispose();
    }
    super.dispose();
  }

  void _validateBodyJson() {
    final trimmed = _bodyCtrl.text.trim();
    String? nextErr;
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) {
      try {
        jsonDecode(trimmed);
      } on FormatException catch (e) {
        nextErr = e.message;
      } catch (e) {
        nextErr = e.toString();
      }
    }
    if (nextErr != _jsonError && mounted) {
      setState(() => _jsonError = nextErr);
    } else {
      _jsonError = nextErr;
    }
  }

  void _formatBodyJson() {
    final formatted = tryPrettyFormatJson(_bodyCtrl.text);
    if (formatted != _bodyCtrl.text) {
      _bodyCtrl.text = formatted;
    }
  }

  void _minifyBodyJson() {
    final minified = tryMinifyJson(_bodyCtrl.text);
    if (minified != _bodyCtrl.text) {
      _bodyCtrl.text = minified;
    }
  }

  Future<void> _handleSend() async {
    final rawUrl = _urlCtrl.text.trim();
    final parsed = Uri.tryParse(rawUrl);
    if (parsed == null ||
        (parsed.scheme != 'http' && parsed.scheme != 'https') ||
        parsed.host.isEmpty) {
      setState(() => _errorMsg = tr('networkProxy.replayUrlRequired'));
      return;
    }

    final headers = <String, String>{};
    for (final row in _headerRows) {
      if (!row.enabled) continue;
      final k = row.keyCtrl.text.trim();
      if (k.isEmpty) continue;
      headers[k] = row.valueCtrl.text;
    }

    setState(() {
      _sending = true;
      _errorMsg = null;
    });
    try {
      final result = await widget.onSend(
        method: _method,
        url: rawUrl,
        headers: headers,
        body: _bodyCtrl.text,
        followRedirects: _followRedirects,
      );
      if (mounted) {
        Navigator.pop(context, result);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _errorMsg = e.toString());
      }
    } finally {
      if (mounted) {
        setState(() => _sending = false);
      }
    }
  }

  Widget _buildHeadersEditor(ThemeData theme, AppSemanticColors semantic) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: ListView.separated(
            itemCount: _headerRows.length,
            separatorBuilder: (_, __) => const SizedBox(height: 6),
            itemBuilder: (ctx, i) {
              final row = _headerRows[i];
              return Row(
                children: [
                  SizedBox(
                    width: 28,
                    height: 28,
                    child: Checkbox(
                      value: row.enabled,
                      visualDensity: VisualDensity.compact,
                      onChanged: _sending
                          ? null
                          : (v) => setState(() => row.enabled = v ?? true),
                    ),
                  ),
                  const SizedBox(width: 4),
                  Expanded(
                    flex: 2,
                    child: TextField(
                      key: ValueKey('replay_header_key_$i'),
                      controller: row.keyCtrl,
                      enabled: !_sending && row.enabled,
                      onChanged: (_) => setState(() {}),
                      style: TextStyle(
                        fontFamily: AppFontFamily.mono,
                        fontFamilyFallback: AppFontFamily.monoFallback,
                        fontSize: AppFontSize.md,
                      ),
                      decoration: InputDecoration(
                        hintText: tr('networkProxy.replayHeaderKey'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 6),
                  Expanded(
                    flex: 3,
                    child: TextField(
                      key: ValueKey('replay_header_val_$i'),
                      controller: row.valueCtrl,
                      enabled: !_sending && row.enabled,
                      style: TextStyle(
                        fontFamily: AppFontFamily.mono,
                        fontFamilyFallback: AppFontFamily.monoFallback,
                        fontSize: AppFontSize.md,
                      ),
                      decoration: InputDecoration(
                        hintText: tr('networkProxy.replayHeaderValue'),
                        border: const OutlineInputBorder(),
                        isDense: true,
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 8,
                        ),
                      ),
                    ),
                  ),
                  IconButton(
                    tooltip: tr('networkProxy.delete'),
                    icon: Icon(
                      Icons.close,
                      size: 16,
                      color: theme.hintColor,
                    ),
                    visualDensity: VisualDensity.compact,
                    onPressed: _sending
                        ? null
                        : () {
                            setState(() {
                              final removed = _headerRows.removeAt(i);
                              removed.dispose();
                            });
                          },
                  ),
                ],
              );
            },
          ),
        ),
        const SizedBox(height: 6),
        TextButton.icon(
          key: const ValueKey('replay_add_header_btn'),
          onPressed: _sending
              ? null
              : () => setState(() {
                    _headerRows.add(_EditableHeaderRow(key: '', value: ''));
                  }),
          icon: const Icon(Icons.add, size: 16),
          label: Text(tr('networkProxy.replayAddHeader')),
        ),
      ],
    );
  }

  Widget _buildBodyEditor(ThemeData theme, AppSemanticColors semantic) {
    final trimmed = _bodyCtrl.text.trim();
    final isJsonLike = trimmed.startsWith('{') || trimmed.startsWith('[');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Wrap(
          spacing: 8,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            TextButton.icon(
              onPressed: _sending ? null : _formatBodyJson,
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
              onPressed: _sending ? null : _minifyBodyJson,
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
            if (isJsonLike)
              Container(
                padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
                decoration: BoxDecoration(
                  color: (_jsonError == null ? semantic.success : semantic.danger)
                      .withValues(alpha: 0.14),
                  borderRadius: BorderRadius.circular(AppRadius.xs),
                ),
                child: Text(
                  _jsonError == null
                      ? tr('networkProxy.jsonValid')
                      : tr('networkProxy.jsonInvalid', {'error': _jsonError!}),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontSize: AppFontSize.sm,
                    fontWeight: FontWeight.w600,
                    color: _jsonError == null ? semantic.success : semantic.danger,
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(height: 6),
        Expanded(
          child: TextField(
            key: const ValueKey('replay_body_input'),
            controller: _bodyCtrl,
            enabled: !_sending,
            maxLines: null,
            expands: true,
            textAlignVertical: TextAlignVertical.top,
            style: TextStyle(
              fontFamily: AppFontFamily.mono,
              fontFamilyFallback: AppFontFamily.monoFallback,
              fontSize: AppFontSize.body,
            ),
            decoration: InputDecoration(
              hintText: tr('networkProxy.replayBodyHint'),
              border: const OutlineInputBorder(),
              contentPadding: const EdgeInsets.all(10),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final activeHeaderCount = _headerRows
        .where((r) => r.enabled && r.keyCtrl.text.trim().isNotEmpty)
        .length;

    return LayoutBuilder(
      builder: (ctx, viewport) {
        final maxW = viewport.maxWidth.isFinite
            ? viewport.maxWidth
            : MediaQuery.sizeOf(ctx).width;
        final maxH = viewport.maxHeight.isFinite
            ? viewport.maxHeight
            : MediaQuery.sizeOf(ctx).height;
        final hInset = maxW < 520 ? 16.0 : 40.0;
        final vInset = maxH < 640 ? 16.0 : 24.0;
        final dialogW = (maxW - hInset * 2 - 48).clamp(240.0, 760.0);
        final dialogH = (maxH - vInset * 2 - 160).clamp(220.0, 520.0);
        final isNarrow = dialogW < 480;

        final methodField = SizedBox(
          width: 132,
          child: DropdownButtonFormField<String>(
            key: const ValueKey('replay_method_dropdown'),
            initialValue: _method,
            isDense: true,
            isExpanded: true,
            decoration: const InputDecoration(
              border: OutlineInputBorder(),
              contentPadding: EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            ),
            items: _replayMethods
                .map(
                  (m) => DropdownMenuItem(
                    value: m,
                    child: Text(
                      m,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        fontWeight: FontWeight.bold,
                        fontSize: 12.5,
                      ),
                    ),
                  ),
                )
                .toList(),
            onChanged: _sending
                ? null
                : (v) {
                    if (v != null) setState(() => _method = v);
                  },
          ),
        );

        final urlField = TextField(
          key: const ValueKey('replay_url_input'),
          controller: _urlCtrl,
          enabled: !_sending,
          style: TextStyle(
            fontFamily: AppFontFamily.mono,
            fontFamilyFallback: AppFontFamily.monoFallback,
            fontSize: AppFontSize.body,
          ),
          decoration: InputDecoration(
            hintText: tr('networkProxy.replayUrlHint'),
            border: const OutlineInputBorder(),
            isDense: true,
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 10,
              vertical: 10,
            ),
          ),
        );

        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(
            horizontal: hInset,
            vertical: vInset,
          ),
          title: Row(
            children: [
              Icon(Icons.send_outlined, color: theme.colorScheme.primary, size: 20),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr('networkProxy.replayDialogTitle'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: dialogW,
            height: dialogH,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (isNarrow) ...[
                  methodField,
                  const SizedBox(height: 8),
                  urlField,
                ] else
                  Row(
                    children: [
                      methodField,
                      const SizedBox(width: 8),
                      Expanded(child: urlField),
                    ],
                  ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    ChoiceChip(
                      key: const ValueKey('replay_tab_headers'),
                      label: Text('${tr('networkProxy.headers')} ($activeHeaderCount)'),
                      selected: _activeTab == 0,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() => _activeTab = 0),
                    ),
                    ChoiceChip(
                      key: const ValueKey('replay_tab_body'),
                      label: Text(tr('networkProxy.body')),
                      selected: _activeTab == 1,
                      visualDensity: VisualDensity.compact,
                      onSelected: (_) => setState(() => _activeTab = 1),
                    ),
                    Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Checkbox(
                          key: const ValueKey('replay_follow_redirects_cb'),
                          value: _followRedirects,
                          visualDensity: VisualDensity.compact,
                          onChanged: _sending
                              ? null
                              : (v) => setState(
                                    () => _followRedirects = v ?? false,
                                  ),
                        ),
                        Text(
                          tr('networkProxy.replayFollowRedirects'),
                          style: const TextStyle(fontSize: AppFontSize.md),
                        ),
                      ],
                    ),
                  ],
                ),
                if (_errorMsg != null) ...[
                  const SizedBox(height: 6),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(8),
                    decoration: BoxDecoration(
                      color: semantic.danger.withValues(alpha: 0.1),
                      borderRadius: BorderRadius.circular(AppRadius.xs),
                      border: Border.all(
                        color: semantic.danger.withValues(alpha: 0.3),
                      ),
                    ),
                    child: Text(
                      _errorMsg!,
                      style: TextStyle(
                        fontSize: AppFontSize.md,
                        color: semantic.danger,
                      ),
                    ),
                  ),
                ],
                const SizedBox(height: 8),
                Expanded(
                  child: _activeTab == 0
                      ? _buildHeadersEditor(theme, semantic)
                      : _buildBodyEditor(theme, semantic),
                ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: _sending ? null : () => Navigator.pop(ctx),
              child: Text(tr('networkProxy.cancel')),
            ),
            ElevatedButton.icon(
              key: const ValueKey('replay_send_btn'),
              onPressed: _sending ? null : _handleSend,
              icon: _sending
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.send, size: 15),
              label: Text(
                _sending
                    ? tr('networkProxy.replaySending')
                    : tr('networkProxy.replaySend'),
              ),
            ),
          ],
        );
      },
    );
  }
}
