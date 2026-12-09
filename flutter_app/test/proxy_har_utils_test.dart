import 'dart:convert';

import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/utils/proxy_har_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final sample = ProxySession(
    id: 'sess_1',
    timestamp: DateTime.utc(2026, 12, 9, 10, 30, 0).millisecondsSinceEpoch,
    method: 'POST',
    url: 'https://api.example.com/v1/orders?env=staging',
    host: 'api.example.com',
    path: '/v1/orders',
    scheme: 'https',
    statusCode: 500,
    statusText: 'Internal Server Error',
    durationMs: 328,
    reqHeaders: const {
      'Content-Type': 'application/json',
      'X-Trace-Id': 'trace-123',
    },
    reqBody: '{"sku":"A1","qty":2}',
    reqSize: 20,
    respHeaders: const {
      'Content-Type': 'application/json; charset=utf-8',
    },
    respBody: '{"code":5001,"message":"stock empty"}',
    respSize: 37,
    isMocked: true,
    matchedRule: 'Empty Stock',
    clientIP: '192.168.1.20:54321',
  );

  group('buildBugSummaryMarkdown', () {
    test('includes status, duration, pretty JSON bodies, and cURL', () {
      final md = buildBugSummaryMarkdown(sample);
      expect(md, contains('### `POST` https://api.example.com/v1/orders?env=staging'));
      expect(md, contains('`500 Internal Server Error`'));
      expect(md, contains('`328 ms`'));
      expect(md, contains('`Empty Stock`'));
      expect(md, contains('"sku": "A1"'));
      expect(md, contains('"code": 5001'));
      expect(md, contains('curl -X POST'));
    });

    test('truncates oversized response bodies', () {
      final large = ProxySession(
        id: 'big',
        timestamp: 0,
        method: 'GET',
        url: 'https://api.example.com/big',
        host: 'api.example.com',
        path: '/big',
        scheme: 'https',
        statusCode: 200,
        statusText: 'OK',
        durationMs: 12,
        reqHeaders: const {},
        reqBody: '',
        reqSize: 0,
        respHeaders: const {},
        respBody: 'x' * 500,
        respSize: 500,
        isMocked: false,
        clientIP: '',
      );
      final md = buildBugSummaryMarkdown(large, maxBodyLength: 100);
      expect(md, contains('...(truncated, total 500 chars)'));
    });
  });

  group('HAR 1.2 export & import', () {
    test('exports valid HAR 1.2 and round-trips back to ProxySession', () {
      final tunnel = ProxySession(
        id: 'tunnel_1',
        timestamp: sample.timestamp,
        method: 'CONNECT',
        url: 'tunnel://api.example.com:443',
        host: 'api.example.com:443',
        path: '/',
        scheme: 'tunnel',
        statusCode: 200,
        statusText: 'Tunnel',
        durationMs: 5,
        reqHeaders: const {},
        reqBody: '',
        reqSize: 0,
        respHeaders: const {},
        respBody: '',
        respSize: 0,
        isMocked: false,
        clientIP: '',
      );

      final harJson = exportSessionsToHarJson([sample, tunnel]);
      final parsed = jsonDecode(harJson) as Map<String, dynamic>;
      final log = parsed['log'] as Map<String, dynamic>;
      expect(log['version'], '1.2');
      // CONNECT tunnel should be omitted from HAR entries
      expect((log['entries'] as List).length, 1);

      final imported = importSessionsFromHarJson(harJson);
      expect(imported.length, 1);
      final got = imported.first;
      expect(got.method, 'POST');
      expect(got.url, sample.url);
      expect(got.host, 'api.example.com');
      expect(got.statusCode, 500);
      expect(got.durationMs, 328);
      expect(got.reqBody, sample.reqBody);
      expect(got.respBody, sample.respBody);
      expect(got.reqHeaders['X-Trace-Id'], 'trace-123');
      expect(got.isMocked, isTrue);
      expect(got.matchedRule, 'Empty Stock');
    });

    test('throws FormatException on invalid HAR JSON', () {
      expect(
        () => importSessionsFromHarJson('{"foo":"bar"}'),
        throwsFormatException,
      );
    });

    test('decodes base64 UTF-8 response content from browser HAR exports', () {
      final encoded = base64.encode(utf8.encode('{"hello":"har"}'));
      final har = jsonEncode({
        'log': {
          'version': '1.2',
          'entries': [
            {
              'startedDateTime': '2026-12-09T10:00:00Z',
              'time': 50,
              'request': {
                'method': 'GET',
                'url': 'https://api.example.com/b64',
                'headers': [],
              },
              'response': {
                'status': 200,
                'statusText': 'OK',
                'headers': [
                  {'name': 'Content-Type', 'value': 'application/json'},
                ],
                'content': {
                  'size': 15,
                  'mimeType': 'application/json',
                  'encoding': 'base64',
                  'text': encoded,
                },
              },
            },
          ],
        },
      });
      final imported = importSessionsFromHarJson(har);
      expect(imported.length, 1);
      expect(imported.first.respBody, '{"hello":"har"}');
    });

    test('preserves base64 image responses across HAR export/import', () {
      const pngBase64 =
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAACklEQVR4nGMAAQAABQABDQottAAAAABJRU5ErkJggg==';
      const imgSession = ProxySession(
        id: 'qr_1',
        timestamp: 1700000000000,
        method: 'GET',
        url: 'https://www.dynadot.com/qr_code.html?cht=qr',
        host: 'www.dynadot.com',
        path: '/qr_code.html',
        scheme: 'https',
        statusCode: 200,
        statusText: 'OK',
        durationMs: 30,
        reqHeaders: {},
        reqBody: '',
        reqSize: 0,
        respHeaders: {'Content-Type': 'image/png'},
        respBody: pngBase64,
        respBodyEncoding: 'base64',
        respSize: 67,
        isMocked: false,
        clientIP: '127.0.0.1:50000',
      );

      final har = exportSessionsToHarJson([imgSession]);
      final imported = importSessionsFromHarJson(har);
      expect(imported.length, 1);
      expect(imported.first.respBodyEncoding, 'base64');
      expect(imported.first.respBody, pngBase64);

      final bugMd = buildBugSummaryMarkdown(imgSession);
      expect(bugMd, contains('base64 omitted'));
    });
  });
}
