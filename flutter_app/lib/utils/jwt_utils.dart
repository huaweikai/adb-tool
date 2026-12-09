import 'dart:convert';

class DecodedJwt {
  final String rawToken;
  final Map<String, dynamic> header;
  final Map<String, dynamic> payload;
  final DateTime? issuedAt;
  final DateTime? expiresAt;

  const DecodedJwt({
    required this.rawToken,
    required this.header,
    required this.payload,
    this.issuedAt,
    this.expiresAt,
  });

  bool isExpiredAt(DateTime now) {
    final exp = expiresAt;
    if (exp == null) return false;
    return now.isAfter(exp);
  }

  bool get isExpired => isExpiredAt(DateTime.now().toUtc());

  String get prettyHeader => const JsonEncoder.withIndent('  ').convert(header);
  String get prettyPayload =>
      const JsonEncoder.withIndent('  ').convert(payload);
}

DateTime? _parseEpochSeconds(dynamic raw) {
  if (raw is num) {
    return DateTime.fromMillisecondsSinceEpoch(
      (raw.toDouble() * 1000).round(),
      isUtc: true,
    );
  }
  return null;
}

Map<String, dynamic>? _decodeBase64UrlJsonObject(String segment) {
  if (segment.isEmpty) return null;
  try {
    final normalized = base64Url.normalize(segment);
    final bytes = base64Url.decode(normalized);
    final decoded = jsonDecode(utf8.decode(bytes));
    if (decoded is Map<String, dynamic>) {
      return decoded;
    }
    if (decoded is Map) {
      return decoded.map((k, v) => MapEntry(k.toString(), v));
    }
  } catch (_) {}
  return null;
}

/// Attempts to detect and decode a JWT token from a header or raw string value
/// (supports optional `Bearer ` or `JWT ` prefix). Returns null if invalid.
DecodedJwt? tryDecodeJwt(String rawValue) {
  var token = rawValue.trim();
  if (token.isEmpty) return null;

  final lower = token.toLowerCase();
  if (lower.startsWith('bearer ')) {
    token = token.substring(7).trim();
  } else if (lower.startsWith('jwt ')) {
    token = token.substring(4).trim();
  }

  final parts = token.split('.');
  if (parts.length != 3) return null;
  if (parts[0].length < 4 || parts[1].length < 4 || parts[2].isEmpty) {
    return null;
  }

  final header = _decodeBase64UrlJsonObject(parts[0]);
  final payload = _decodeBase64UrlJsonObject(parts[1]);
  if (header == null || payload == null) return null;

  // Require at least one standard JWT header field (alg/typ/kid) to avoid false positives.
  if (!header.containsKey('alg') &&
      !header.containsKey('typ') &&
      !header.containsKey('kid')) {
    return null;
  }

  return DecodedJwt(
    rawToken: token,
    header: header,
    payload: payload,
    issuedAt: _parseEpochSeconds(payload['iat']),
    expiresAt: _parseEpochSeconds(payload['exp']),
  );
}
