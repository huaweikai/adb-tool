import 'dart:convert';

import '../models/mock_rule.dart';

enum JsonPathSegmentKind { key, arrayIndex, wildcard }

class JsonPathSegment {
  final JsonPathSegmentKind kind;
  final String key;
  final int index;

  const JsonPathSegment.key(this.key)
      : kind = JsonPathSegmentKind.key,
        index = 0;

  const JsonPathSegment.index(this.index)
      : kind = JsonPathSegmentKind.arrayIndex,
        key = '';

  const JsonPathSegment.wildcard()
      : kind = JsonPathSegmentKind.wildcard,
        key = '',
        index = 0;
}

/// Parses JSONPath strings like `$.data.user.isVip`, `$.items[0].price`,
/// `$.items[*].enabled`, and `$['meta-info'].flag`.
List<JsonPathSegment> parseJsonPathSegments(String raw) {
  var s = raw.trim();
  if (s.isEmpty) {
    throw const FormatException('Empty JSONPath');
  }
  if (s == r'$') return const [];
  if (s.startsWith(r'$')) s = s.substring(1);
  if (s.startsWith('.')) s = s.substring(1);

  final segs = <JsonPathSegment>[];
  var i = 0;
  final n = s.length;

  while (i < n) {
    final ch = s[i];
    if (ch == '.') {
      i++;
      continue;
    }
    if (ch == '[') {
      i++;
      if (i >= n) {
        throw FormatException('Unterminated "[" in path: $raw');
      }
      if (s[i] == "'" || s[i] == '"') {
        final quote = s[i];
        i++;
        final buf = StringBuffer();
        var closed = false;
        while (i < n) {
          if (s[i] == r'\' && i + 1 < n) {
            i++;
            buf.write(s[i]);
            i++;
            continue;
          }
          if (s[i] == quote) {
            i++;
            closed = true;
            break;
          }
          buf.write(s[i]);
          i++;
        }
        if (!closed || i >= n || s[i] != ']') {
          throw FormatException('Unterminated quoted key in path: $raw');
        }
        i++;
        segs.add(JsonPathSegment.key(buf.toString()));
      } else {
        final closeIdx = s.indexOf(']', i);
        if (closeIdx < 0) {
          throw FormatException('Unterminated "[" in path: $raw');
        }
        final inner = s.substring(i, closeIdx).trim();
        i = closeIdx + 1;
        if (inner == '*') {
          segs.add(const JsonPathSegment.wildcard());
        } else {
          final parsedIdx = int.tryParse(inner);
          if (parsedIdx == null) {
            throw FormatException('Invalid array index "$inner" in path: $raw');
          }
          segs.add(JsonPathSegment.index(parsedIdx));
        }
      }
    } else {
      final start = i;
      while (i < n && s[i] != '.' && s[i] != '[') {
        i++;
      }
      final key = s.substring(start, i);
      if (key == '*') {
        segs.add(const JsonPathSegment.wildcard());
      } else if (key.isNotEmpty) {
        segs.add(JsonPathSegment.key(key));
      }
    }
  }
  return segs;
}

String inferJsonValueType(dynamic value) {
  if (value == null) return 'null';
  if (value is bool) return 'bool';
  if (value is num) return 'number';
  if (value is String) return 'string';
  return 'json';
}

String formatValueForPatchInput(dynamic value) {
  if (value == null) return 'null';
  if (value is String) return value;
  if (value is bool || value is num) return value.toString();
  return const JsonEncoder.withIndent('  ').convert(value);
}

/// Converts string input + [valueType] into a JSON-compatible Dart value.
dynamic parsePatchInputValue(String raw, String valueType) {
  switch (valueType.trim().toLowerCase()) {
    case 'string':
      return raw;
    case 'null':
      return null;
    case 'bool':
    case 'boolean':
      final low = raw.trim().toLowerCase();
      if (low == 'true') return true;
      if (low == 'false') return false;
      throw FormatException('Invalid boolean: $raw');
    case 'number':
      final trimmed = raw.trim();
      final asInt = int.tryParse(trimmed);
      if (asInt != null) return asInt;
      final asDouble = double.tryParse(trimmed);
      if (asDouble != null && asDouble.isFinite) return asDouble;
      throw FormatException('Invalid number: $raw');
    case 'json':
      return jsonDecode(raw.trim());
    default: // 'auto'
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return '';
      try {
        return jsonDecode(trimmed);
      } catch (_) {
        return raw;
      }
  }
}

dynamic _deepCloneJson(dynamic node) {
  if (node is Map) {
    return <String, dynamic>{
      for (final entry in node.entries)
        entry.key.toString(): _deepCloneJson(entry.value),
    };
  }
  if (node is List) {
    return <dynamic>[for (final item in node) _deepCloneJson(item)];
  }
  return node;
}

/// Applies [patch] to a cloned copy of [root] and returns the updated JSON tree.
dynamic applyJsonPatchToDecoded(dynamic root, JsonPatchOp patch) {
  final segs = parseJsonPathSegments(patch.path);
  final cloned = _deepCloneJson(root);
  final op = patch.op.trim().toLowerCase();

  if (op == 'delete') {
    if (segs.isEmpty) return cloned;
    return _applyDelete(cloned, segs);
  }

  final val = parsePatchInputValue(patch.value, patch.valueType);
  if (segs.isEmpty) return val;
  return _applySet(cloned, segs, val);
}

int? _resolveIndex(int idx, int length) {
  final resolved = idx < 0 ? length + idx : idx;
  if (resolved < 0 || resolved >= length) return null;
  return resolved;
}

dynamic _applySet(dynamic cur, List<JsonPathSegment> segs, dynamic val) {
  if (segs.isEmpty) return val;
  final head = segs.first;
  final rest = segs.sublist(1);

  switch (head.kind) {
    case JsonPathSegmentKind.key:
      if (cur is! Map<String, dynamic>) return cur;
      if (rest.isEmpty) {
        cur[head.key] = val;
        return cur;
      }
      if (!cur.containsKey(head.key)) return cur;
      cur[head.key] = _applySet(cur[head.key], rest, val);
      return cur;

    case JsonPathSegmentKind.arrayIndex:
      if (cur is! List) return cur;
      final idx = _resolveIndex(head.index, cur.length);
      if (idx == null) return cur;
      if (rest.isEmpty) {
        cur[idx] = val;
        return cur;
      }
      cur[idx] = _applySet(cur[idx], rest, val);
      return cur;

    case JsonPathSegmentKind.wildcard:
      if (cur is List) {
        for (var i = 0; i < cur.length; i++) {
          cur[i] = rest.isEmpty ? val : _applySet(cur[i], rest, val);
        }
        return cur;
      }
      if (cur is Map<String, dynamic>) {
        for (final k in cur.keys.toList()) {
          cur[k] = rest.isEmpty ? val : _applySet(cur[k], rest, val);
        }
        return cur;
      }
      return cur;
  }
}

dynamic _applyDelete(dynamic cur, List<JsonPathSegment> segs) {
  if (segs.isEmpty) return cur;
  final head = segs.first;
  final rest = segs.sublist(1);

  switch (head.kind) {
    case JsonPathSegmentKind.key:
      if (cur is! Map<String, dynamic>) return cur;
      if (!cur.containsKey(head.key)) return cur;
      if (rest.isEmpty) {
        cur.remove(head.key);
        return cur;
      }
      cur[head.key] = _applyDelete(cur[head.key], rest);
      return cur;

    case JsonPathSegmentKind.arrayIndex:
      if (cur is! List) return cur;
      final idx = _resolveIndex(head.index, cur.length);
      if (idx == null) return cur;
      if (rest.isEmpty) {
        cur.removeAt(idx);
        return cur;
      }
      cur[idx] = _applyDelete(cur[idx], rest);
      return cur;

    case JsonPathSegmentKind.wildcard:
      if (cur is List) {
        if (rest.isEmpty) {
          cur.clear();
          return cur;
        }
        for (var i = 0; i < cur.length; i++) {
          cur[i] = _applyDelete(cur[i], rest);
        }
        return cur;
      }
      if (cur is Map<String, dynamic>) {
        if (rest.isEmpty) {
          cur.clear();
          return cur;
        }
        for (final k in cur.keys.toList()) {
          cur[k] = _applyDelete(cur[k], rest);
        }
        return cur;
      }
      return cur;
  }
}

/// Returns pretty-printed JSON if [raw] is valid JSON, otherwise returns [raw].
String tryPrettyFormatJson(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return raw;
  try {
    final decoded = jsonDecode(trimmed);
    return const JsonEncoder.withIndent('  ').convert(decoded);
  } catch (_) {
    return raw;
  }
}

/// Returns minified JSON if [raw] is valid JSON, otherwise returns [raw].
String tryMinifyJson(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return raw;
  try {
    final decoded = jsonDecode(trimmed);
    return jsonEncode(decoded);
  } catch (_) {
    return raw;
  }
}

/// Returns null if [raw] is valid JSON (or empty), or a concise error message.
String? validateJsonSyntax(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  try {
    jsonDecode(trimmed);
    return null;
  } on FormatException catch (e) {
    return e.message;
  } catch (e) {
    return e.toString();
  }
}

/// Replaces array indices with `[*]` to create a wildcard suggestion, e.g.
/// `$.data.items[0].price` -> `$.data.items[*].price`, or null if no index exists.
String? buildWildcardJsonPath(String path) {
  final replaced = path.replaceAll(RegExp(r'\[\d+\]'), '[*]');
  return replaced == path ? null : replaced;
}
