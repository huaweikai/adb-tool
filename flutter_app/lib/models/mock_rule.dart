class JsonPatchOp {
  final String path;
  final String op; // 'set' or 'delete'
  final String value;
  final String valueType; // 'auto', 'string', 'number', 'bool', 'null', 'json'

  const JsonPatchOp({
    required this.path,
    this.op = 'set',
    this.value = '',
    this.valueType = 'auto',
  });

  factory JsonPatchOp.fromJson(Map<String, dynamic> json) {
    return JsonPatchOp(
      path: json['path']?.toString() ?? '',
      op: (json['op']?.toString().isNotEmpty == true)
          ? json['op'].toString()
          : 'set',
      value: json['value']?.toString() ?? '',
      valueType: (json['valueType']?.toString().isNotEmpty == true)
          ? json['valueType'].toString()
          : 'auto',
    );
  }

  Map<String, dynamic> toJson() {
    return {
      'path': path,
      'op': op,
      if (op != 'delete') 'value': value,
      if (op != 'delete') 'valueType': valueType,
    };
  }

  JsonPatchOp copyWith({
    String? path,
    String? op,
    String? value,
    String? valueType,
  }) {
    return JsonPatchOp(
      path: path ?? this.path,
      op: op ?? this.op,
      value: value ?? this.value,
      valueType: valueType ?? this.valueType,
    );
  }
}

class MockRule {
  final String id;
  final String name;
  final bool enabled;
  final String method;
  final String urlPattern;
  final bool isRegex;
  final String action; // 'mock', 'json_patch', 'rewrite', or 'fault'
  final int mockStatus;
  final Map<String, String> mockHeaders;
  final String mockBody;
  final String findText;
  final String replaceText;
  final int newStatus;
  final List<JsonPatchOp> jsonPatches;
  final int delayMs;
  final String faultType; // 'delay', 'timeout', or 'drop'
  final int createdAt;
  final int updatedAt;

  const MockRule({
    this.id = '',
    required this.name,
    this.enabled = true,
    this.method = '',
    required this.urlPattern,
    this.isRegex = false,
    this.action = 'mock',
    this.mockStatus = 200,
    this.mockHeaders = const {'Content-Type': 'application/json'},
    this.mockBody = '',
    this.findText = '',
    this.replaceText = '',
    this.newStatus = 0,
    this.jsonPatches = const [],
    this.delayMs = 0,
    this.faultType = 'delay',
    this.createdAt = 0,
    this.updatedAt = 0,
  });

  factory MockRule.fromJson(Map<String, dynamic> json) {
    Map<String, String> headers = {};
    if (json['mockHeaders'] is Map) {
      (json['mockHeaders'] as Map).forEach((k, v) {
        headers[k.toString()] = v.toString();
      });
    }

    List<JsonPatchOp> patches = [];
    if (json['jsonPatches'] is List) {
      patches = (json['jsonPatches'] as List)
          .whereType<Map>()
          .map(
            (e) => JsonPatchOp.fromJson(
              e.map((k, v) => MapEntry(k.toString(), v)),
            ),
          )
          .toList();
    }

    return MockRule(
      id: json['id'] as String? ?? '',
      name: json['name'] as String? ?? '',
      enabled: json['enabled'] as bool? ?? true,
      method: json['method'] as String? ?? '',
      urlPattern: json['urlPattern'] as String? ?? '',
      isRegex: json['isRegex'] as bool? ?? false,
      action: json['action'] as String? ?? 'mock',
      mockStatus: (json['mockStatus'] as num?)?.toInt() ?? 200,
      mockHeaders: headers,
      mockBody: json['mockBody'] as String? ?? '',
      findText: json['findText'] as String? ?? '',
      replaceText: json['replaceText'] as String? ?? '',
      newStatus: (json['newStatus'] as num?)?.toInt() ?? 0,
      jsonPatches: patches,
      delayMs: (json['delayMs'] as num?)?.toInt() ?? 0,
      faultType: (json['faultType']?.toString().isNotEmpty == true)
          ? json['faultType'].toString()
          : 'delay',
      createdAt: (json['createdAt'] as num?)?.toInt() ?? 0,
      updatedAt: (json['updatedAt'] as num?)?.toInt() ?? 0,
    );
  }

  Map<String, dynamic> toJson() {
    return {
      if (id.isNotEmpty) 'id': id,
      'name': name,
      'enabled': enabled,
      'method': method,
      'urlPattern': urlPattern,
      'isRegex': isRegex,
      'action': action,
      'mockStatus': mockStatus,
      'mockHeaders': mockHeaders,
      'mockBody': mockBody,
      'findText': findText,
      'replaceText': replaceText,
      'newStatus': newStatus,
      if (jsonPatches.isNotEmpty)
        'jsonPatches': jsonPatches.map((p) => p.toJson()).toList(),
      if (delayMs > 0) 'delayMs': delayMs,
      if (action == 'fault' && faultType.isNotEmpty) 'faultType': faultType,
    };
  }

  MockRule copyWith({
    String? id,
    String? name,
    bool? enabled,
    String? method,
    String? urlPattern,
    bool? isRegex,
    String? action,
    int? mockStatus,
    Map<String, String>? mockHeaders,
    String? mockBody,
    String? findText,
    String? replaceText,
    int? newStatus,
    List<JsonPatchOp>? jsonPatches,
    int? delayMs,
    String? faultType,
  }) {
    return MockRule(
      id: id ?? this.id,
      name: name ?? this.name,
      enabled: enabled ?? this.enabled,
      method: method ?? this.method,
      urlPattern: urlPattern ?? this.urlPattern,
      isRegex: isRegex ?? this.isRegex,
      action: action ?? this.action,
      mockStatus: mockStatus ?? this.mockStatus,
      mockHeaders: mockHeaders ?? this.mockHeaders,
      mockBody: mockBody ?? this.mockBody,
      findText: findText ?? this.findText,
      replaceText: replaceText ?? this.replaceText,
      newStatus: newStatus ?? this.newStatus,
      jsonPatches: jsonPatches ?? this.jsonPatches,
      delayMs: delayMs ?? this.delayMs,
      faultType: faultType ?? this.faultType,
      createdAt: createdAt,
      updatedAt: updatedAt,
    );
  }
}
