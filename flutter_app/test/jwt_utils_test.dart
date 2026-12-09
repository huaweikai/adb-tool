import 'dart:convert';

import 'package:adb_tool/utils/jwt_utils.dart';
import 'package:flutter_test/flutter_test.dart';

String _b64UrlJson(Map<String, dynamic> obj) {
  return base64Url
      .encode(utf8.encode(jsonEncode(obj)))
      .replaceAll('=', '');
}

void main() {
  group('tryDecodeJwt', () {
    test('decodes Bearer JWT and checks expiration', () {
      final header = _b64UrlJson({'alg': 'HS256', 'typ': 'JWT'});
      final payload = _b64UrlJson({
        'sub': 'user_42',
        'role': 'qa',
        'iat': 1700000000,
        'exp': 1700003600,
      });
      final token = 'Bearer $header.$payload.signaturePart';

      final decoded = tryDecodeJwt(token);
      expect(decoded, isNotNull);
      expect(decoded!.header['alg'], 'HS256');
      expect(decoded.payload['sub'], 'user_42');
      expect(decoded.payload['role'], 'qa');
      expect(
        decoded.isExpiredAt(DateTime.fromMillisecondsSinceEpoch(1700001000 * 1000, isUtc: true)),
        isFalse,
      );
      expect(
        decoded.isExpiredAt(DateTime.fromMillisecondsSinceEpoch(1700004000 * 1000, isUtc: true)),
        isTrue,
      );
    });

    test('returns null for non-JWT strings', () {
      expect(tryDecodeJwt(''), isNull);
      expect(tryDecodeJwt('Basic dXNlcjpwYXNz'), isNull);
      expect(tryDecodeJwt('1.2.3'), isNull);
      expect(tryDecodeJwt('application/json; charset=utf-8'), isNull);
    });
  });
}
