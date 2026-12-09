import 'dart:convert';

import '../models/proxy_session.dart';

/// Builds a copy-ready cURL command for a captured [ProxySession].
String buildCurlCommandForSession(ProxySession session) {
  final buf = StringBuffer(
    "curl -X ${session.method} '${session.url.replaceAll("'", "'\\''")}'",
  );
  session.requestHeaders.forEach((k, v) {
    final lower = k.toLowerCase();
    if (lower == 'host' || lower == 'content-length') return;
    final escaped = v.replaceAll("'", "'\\''");
    buf.write(" \\\n  -H '$k: $escaped'");
  });
  if (session.requestBody.isNotEmpty) {
    final escapedBody = session.requestBody.replaceAll("'", "'\\''");
    buf.write(" \\\n  --data-raw '$escapedBody'");
  }
  return buf.toString();
}

String _prettyAndTruncate(String body, int maxLength) {
  String text = body.trim();
  if (text.isEmpty) return '';
  if (text.startsWith('{') || text.startsWith('[')) {
    try {
      final decoded = jsonDecode(text);
      text = const JsonEncoder.withIndent('  ').convert(decoded);
    } catch (_) {}
  }
  if (text.length > maxLength) {
    return '${text.substring(0, maxLength)}\n...(truncated, total ${text.length} chars)';
  }
  return text;
}

String _findHeader(Map<String, String> headers, String keyLower) {
  for (final e in headers.entries) {
    if (e.key.toLowerCase() == keyLower) return e.value;
  }
  return '';
}

/// Formats a [ProxySession] into a concise Markdown summary suitable for
/// pasting directly into Jira / Lark / GitHub bug reports.
String buildBugSummaryMarkdown(
  ProxySession session, {
  int maxBodyLength = 4000,
}) {
  final buf = StringBuffer();
  final ts = session.timestamp > 0
      ? DateTime.fromMillisecondsSinceEpoch(session.timestamp).toIso8601String()
      : '';
  final statusLine = session.statusCode > 0
      ? (session.statusText.isNotEmpty
          ? '${session.statusCode} ${session.statusText}'
          : '${session.statusCode}')
      : 'Pending';

  buf.writeln('### `${session.method}` ${session.url}');
  buf.writeln('');
  buf.writeln('- **Status**: `$statusLine`');
  buf.writeln('- **Duration**: `${session.durationMs} ms`');
  if (ts.isNotEmpty) {
    buf.writeln('- **Time**: `$ts`');
  }
  buf.writeln(
    '- **Size**: req `${session.requestSize} B` / resp `${session.responseSize} B`',
  );
  if (session.isMocked) {
    buf.writeln(
      '- **Mocked**: `true`${session.matchedRule != null && session.matchedRule!.isNotEmpty ? ' (`${session.matchedRule}`)' : ''}',
    );
  }

  final reqBody = _prettyAndTruncate(session.requestBody, maxBodyLength);
  if (reqBody.isNotEmpty) {
    buf.writeln('');
    buf.writeln('#### Request Body');
    buf.writeln('```json');
    buf.writeln(reqBody);
    buf.writeln('```');
  }

  if (session.isBase64Response) {
    buf.writeln('');
    buf.writeln('#### Response Body');
    buf.writeln(
      '*(binary/image response, `${session.responseSize} B`, base64 omitted)*',
    );
  } else {
    final respBody = _prettyAndTruncate(session.responseBody, maxBodyLength);
    if (respBody.isNotEmpty) {
      buf.writeln('');
      buf.writeln('#### Response Body');
      buf.writeln('```json');
      buf.writeln(respBody);
      buf.writeln('```');
    }
  }

  if (session.method.toUpperCase() != 'CONNECT') {
    buf.writeln('');
    buf.writeln('#### cURL');
    buf.writeln('```bash');
    buf.writeln(buildCurlCommandForSession(session));
    buf.writeln('```');
  }

  return buf.toString().trimRight();
}

/// Exports captured sessions as a standard HAR 1.2 JSON string compatible with
/// Chrome DevTools, Charles, Proxyman, and this tool's HAR importer.
String exportSessionsToHarJson(
  List<ProxySession> sessions, {
  String creatorVersion = '1.5.0',
}) {
  final entries = <Map<String, dynamic>>[];

  for (final s in sessions) {
    if (s.method.toUpperCase() == 'CONNECT') continue;

    final started = s.timestamp > 0
        ? DateTime.fromMillisecondsSinceEpoch(s.timestamp, isUtc: true)
            .toIso8601String()
        : DateTime.now().toUtc().toIso8601String();

    final uri = Uri.tryParse(s.url);
    final queryParams = <Map<String, String>>[];
    if (uri != null) {
      uri.queryParametersAll.forEach((k, values) {
        for (final v in values) {
          queryParams.add({'name': k, 'value': v});
        }
      });
    }

    final reqHeaders = s.requestHeaders.entries
        .map((e) => {'name': e.key, 'value': e.value})
        .toList();
    final respHeaders = s.responseHeaders.entries
        .map((e) => {'name': e.key, 'value': e.value})
        .toList();

    final reqMime = _findHeader(s.requestHeaders, 'content-type');
    final respMime = _findHeader(s.responseHeaders, 'content-type');

    final requestObj = <String, dynamic>{
      'method': s.method,
      'url': s.url,
      'httpVersion': 'HTTP/1.1',
      'cookies': const [],
      'headers': reqHeaders,
      'queryString': queryParams,
      'headersSize': -1,
      'bodySize': s.requestSize,
      if (s.requestBody.isNotEmpty)
        'postData': {
          'mimeType': reqMime.isNotEmpty ? reqMime : 'text/plain',
          'text': s.requestBody,
        },
    };

    final responseObj = <String, dynamic>{
      'status': s.statusCode,
      'statusText': s.statusText,
      'httpVersion': 'HTTP/1.1',
      'cookies': const [],
      'headers': respHeaders,
      'content': {
        'size': s.responseSize,
        'mimeType': respMime.isNotEmpty ? respMime : 'application/octet-stream',
        'text': s.responseBody,
        if (s.isBase64Response) 'encoding': 'base64',
      },
      'redirectURL': _findHeader(s.responseHeaders, 'location'),
      'headersSize': -1,
      'bodySize': s.responseSize,
    };

    entries.add({
      'startedDateTime': started,
      'time': s.durationMs,
      'request': requestObj,
      'response': responseObj,
      'cache': const {},
      'timings': {
        'send': 0,
        'wait': s.durationMs,
        'receive': 0,
      },
      '_adbTool': {
        'id': s.id,
        'isMocked': s.isMocked,
        if (s.matchedRule != null && s.matchedRule!.isNotEmpty)
          'matchedRule': s.matchedRule,
        if (s.clientIP.isNotEmpty) 'clientIP': s.clientIP,
        if (s.clientId.isNotEmpty) 'clientId': s.clientId,
        if (s.clientName.isNotEmpty) 'clientName': s.clientName,
      },
    });
  }

  final har = {
    'log': {
      'version': '1.2',
      'creator': {
        'name': 'ADB Tool Proxy',
        'version': creatorVersion,
      },
      'entries': entries,
    },
  };

  return const JsonEncoder.withIndent('  ').convert(har);
}

Map<String, String> _parseHarHeaders(dynamic rawHeaders) {
  final map = <String, String>{};
  if (rawHeaders is List) {
    for (final item in rawHeaders) {
      if (item is Map) {
        final name = item['name']?.toString() ?? '';
        final value = item['value']?.toString() ?? '';
        if (name.isEmpty) continue;
        if (map.containsKey(name)) {
          map[name] = '${map[name]}, $value';
        } else {
          map[name] = value;
        }
      }
    }
  }
  return map;
}

/// Parses a HAR 1.2 JSON file into a list of [ProxySession] objects for offline inspection.
List<ProxySession> importSessionsFromHarJson(String rawJson) {
  final decoded = jsonDecode(rawJson);
  if (decoded is! Map) {
    throw const FormatException('Invalid HAR file: root must be a JSON object');
  }
  final log = decoded['log'];
  if (log is! Map || log['entries'] is! List) {
    throw const FormatException('Invalid HAR file: missing log.entries');
  }

  final entries = log['entries'] as List;
  final result = <ProxySession>[];
  final now = DateTime.now().millisecondsSinceEpoch;

  for (var i = 0; i < entries.length; i++) {
    final entry = entries[i];
    if (entry is! Map) continue;

    final req = entry['request'] is Map ? entry['request'] as Map : const {};
    final resp = entry['response'] is Map ? entry['response'] as Map : const {};
    final meta = entry['_adbTool'] is Map ? entry['_adbTool'] as Map : const {};

    final url = req['url']?.toString() ?? '';
    final uri = Uri.tryParse(url);
    final method = (req['method']?.toString() ?? 'GET').toUpperCase();

    int timestamp = now - i;
    final startedStr = entry['startedDateTime']?.toString() ?? '';
    if (startedStr.isNotEmpty) {
      final dt = DateTime.tryParse(startedStr);
      if (dt != null) timestamp = dt.millisecondsSinceEpoch;
    }

    final reqHeaders = _parseHarHeaders(req['headers']);
    final respHeaders = _parseHarHeaders(resp['headers']);

    String reqBody = '';
    if (req['postData'] is Map) {
      final pd = req['postData'] as Map;
      reqBody = pd['text']?.toString() ?? '';
    }

    String respBody = '';
    String respBodyEncoding = '';
    int respSize = (resp['bodySize'] as num?)?.toInt() ?? 0;
    if (resp['content'] is Map) {
      final content = resp['content'] as Map;
      respBody = content['text']?.toString() ?? '';
      final mime = (content['mimeType']?.toString() ?? '').toLowerCase();
      final isBinaryImage =
          mime.startsWith('image/') && !mime.contains('svg');
      if (respBody.isNotEmpty &&
          content['encoding']?.toString().toLowerCase() == 'base64') {
        if (isBinaryImage) {
          respBodyEncoding = 'base64';
        } else {
          try {
            respBody =
                utf8.decode(base64.decode(respBody), allowMalformed: false);
          } catch (_) {
            respBodyEncoding = 'base64';
          }
        }
      }
      final contentSize = (content['size'] as num?)?.toInt() ?? 0;
      if (contentSize > 0) respSize = contentSize;
    }
    if (respSize <= 0 && respBody.isNotEmpty) {
      respSize = utf8.encode(respBody).length;
    }

    int reqSize = (req['bodySize'] as num?)?.toInt() ?? 0;
    if (reqSize <= 0 && reqBody.isNotEmpty) {
      reqSize = utf8.encode(reqBody).length;
    }

    final durationMs = (entry['time'] as num?)?.round() ?? 0;
    final id = meta['id']?.toString().isNotEmpty == true
        ? meta['id'].toString()
        : 'har_${now}_$i';

    result.add(
      ProxySession(
        id: id,
        timestamp: timestamp,
        method: method,
        url: url,
        host: uri?.host ?? '',
        path: uri?.path.isNotEmpty == true ? uri!.path : '/',
        scheme: uri?.scheme.isNotEmpty == true ? uri!.scheme : 'https',
        statusCode: (resp['status'] as num?)?.toInt() ?? 0,
        statusText: resp['statusText']?.toString() ?? '',
        durationMs: durationMs < 0 ? 0 : durationMs,
        reqHeaders: reqHeaders,
        reqBody: reqBody,
        reqSize: reqSize,
        respHeaders: respHeaders,
        respBody: respBody,
        respBodyEncoding: respBodyEncoding,
        respSize: respSize,
        isMocked: meta['isMocked'] == true,
        matchedRule: meta['matchedRule']?.toString(),
        clientIP: meta['clientIP']?.toString() ?? 'HAR import',
        clientId: meta['clientId']?.toString() ?? '',
        clientName: meta['clientName']?.toString() ?? '',
      ),
    );
  }

  return result;
}
