import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/widgets/request_replay_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

ProxySession _sampleSession() {
  return const ProxySession(
    id: 'orig_1',
    timestamp: 1700000000000,
    method: 'POST',
    url: 'https://api.example.com/v1/orders',
    host: 'api.example.com',
    path: '/v1/orders',
    scheme: 'https',
    statusCode: 200,
    statusText: 'OK',
    durationMs: 88,
    reqHeaders: {
      'Host': 'api.example.com',
      'Content-Length': '20',
      'Content-Type': 'application/json',
      'X-Trace': 't-1',
    },
    reqBody: '{"sku":"A1","qty":1}',
    reqSize: 20,
    respHeaders: {'Content-Type': 'application/json'},
    respBody: '{"ok":true}',
    respSize: 11,
    isMocked: false,
    clientIP: '127.0.0.1:50000',
  );
}

void main() {
  group('RequestReplayDialog', () {
    testWidgets('edits URL, headers, body, and followRedirects then sends',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(960, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      String? sentMethod;
      String? sentUrl;
      Map<String, String>? sentHeaders;
      String? sentBody;
      bool? sentFollowRedirects;
      ProxySession? returned;

      const replayedSession = ProxySession(
        id: 'replay_1',
        timestamp: 1700000001000,
        method: 'POST',
        url: 'https://api.example.com/v1/orders?retry=1',
        host: 'api.example.com',
        path: '/v1/orders',
        scheme: 'https',
        statusCode: 201,
        statusText: 'Created',
        durationMs: 45,
        reqHeaders: {},
        reqBody: '',
        reqSize: 0,
        respHeaders: {},
        respBody: '{"created":true}',
        respSize: 16,
        isMocked: false,
        clientIP: 'Replay',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  returned = await showRequestReplayDialog(
                    ctx,
                    initialSession: _sampleSession(),
                    onSend: ({
                      required String method,
                      required String url,
                      required Map<String, String> headers,
                      required String body,
                      required bool followRedirects,
                    }) async {
                      sentMethod = method;
                      sentUrl = url;
                      sentHeaders = headers;
                      sentBody = body;
                      sentFollowRedirects = followRedirects;
                      return replayedSession;
                    },
                  );
                },
                child: const Text('Open Replay'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Replay'));
      await tester.pumpAndSettle();

      // Update URL
      await tester.enterText(
        find.byKey(const ValueKey('replay_url_input')),
        'https://api.example.com/v1/orders?retry=1',
      );

      // Update JSON body (Body tab is active by default because session has body)
      await tester.enterText(
        find.byKey(const ValueKey('replay_body_input')),
        '{"sku":"A1","qty":5}',
      );

      // Switch to Headers tab and add a new header
      await tester.tap(find.byKey(const ValueKey('replay_tab_headers')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('replay_add_header_btn')));
      await tester.pumpAndSettle();

      // Auto-skipped Host & Content-Length -> 2 prefilled rows (index 0,1), new row is index 2
      await tester.enterText(
        find.byKey(const ValueKey('replay_header_key_2')),
        'X-Gray-Tag',
      );
      await tester.enterText(
        find.byKey(const ValueKey('replay_header_val_2')),
        'canary',
      );

      // Enable Follow Redirects
      await tester.tap(find.byKey(const ValueKey('replay_follow_redirects_cb')));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('replay_send_btn')));
      await tester.pumpAndSettle();

      expect(returned?.id, 'replay_1');
      expect(sentMethod, 'POST');
      expect(sentUrl, 'https://api.example.com/v1/orders?retry=1');
      expect(sentBody, '{"sku":"A1","qty":5}');
      expect(sentFollowRedirects, isTrue);
      expect(sentHeaders, isNotNull);
      expect(sentHeaders!.containsKey('Host'), isFalse);
      expect(sentHeaders!.containsKey('Content-Length'), isFalse);
      expect(sentHeaders!['X-Trace'], 't-1');
      expect(sentHeaders!['X-Gray-Tag'], 'canary');
    });

    testWidgets('validates URL and renders cleanly at narrow 460x560 window',
        (tester) async {
      await tester.binding.setSurfaceSize(const Size(460, 560));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      bool called = false;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () {
                  showRequestReplayDialog(
                    ctx,
                    initialSession: _sampleSession(),
                    onSend: ({
                      required String method,
                      required String url,
                      required Map<String, String> headers,
                      required String body,
                      required bool followRedirects,
                    }) async {
                      called = true;
                      return _sampleSession();
                    },
                  );
                },
                child: const Text('Open Narrow Replay'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Narrow Replay'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.enterText(
        find.byKey(const ValueKey('replay_url_input')),
        'ftp://invalid.example.com',
      );
      await tester.tap(find.byKey(const ValueKey('replay_send_btn')));
      await tester.pumpAndSettle();

      expect(called, isFalse);
      expect(tester.takeException(), isNull);
    });
  });
}
