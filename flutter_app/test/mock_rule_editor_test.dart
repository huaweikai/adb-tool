import 'dart:convert';

import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/models/mock_rule.dart';
import 'package:adb_tool/models/proxy_session.dart';
import 'package:adb_tool/utils/json_path_utils.dart';
import 'package:adb_tool/widgets/json_body_viewer.dart';
import 'package:adb_tool/widgets/mock_rule_edit_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late String prevLang;

  setUp(() {
    prevLang = currentLang;
    setLang('en');
  });

  tearDown(() {
    setLang(prevLang);
  });

  group('json_path_utils', () {
    test('parses nested keys, quoted keys, indices, and wildcards', () {
      final segs = parseJsonPathSegments(r"$.data['meta-info'].items[*].price");
      expect(segs.length, 5);
      expect(segs[0].key, 'data');
      expect(segs[1].key, 'meta-info');
      expect(segs[2].key, 'items');
      expect(segs[3].kind, JsonPathSegmentKind.wildcard);
      expect(segs[4].key, 'price');
    });

    test('applyJsonPatchToDecoded sets, wildcards, and deletes without mutating input',
        () {
      final original = {
        'user': {'isVip': false, 'name': 'Alice'},
        'items': [
          {'id': 1, 'price': 99, 'tag': 'a'},
          {'id': 2, 'price': 199, 'tag': 'b'},
        ],
      };

      final step1 = applyJsonPatchToDecoded(
        original,
        const JsonPatchOp(
          path: r'$.user.isVip',
          op: 'set',
          value: 'true',
          valueType: 'bool',
        ),
      );
      expect((original['user'] as Map)['isVip'], isFalse); // original untouched
      expect((step1 as Map)['user']['isVip'], isTrue);

      final step2 = applyJsonPatchToDecoded(
        step1,
        const JsonPatchOp(
          path: r'$.items[*].price',
          op: 'set',
          value: '0',
          valueType: 'number',
        ),
      );
      expect((step2 as Map)['items'][0]['price'], 0);
      expect(step2['items'][1]['price'], 0);

      final step3 = applyJsonPatchToDecoded(
        step2,
        const JsonPatchOp(path: r'$.items[1].tag', op: 'delete'),
      );
      expect(((step3 as Map)['items'][1] as Map).containsKey('tag'), isFalse);
    });

    test('buildWildcardJsonPath converts array indices to wildcard', () {
      expect(
        buildWildcardJsonPath(r'$.data.items[0].price'),
        r'$.data.items[*].price',
      );
      expect(buildWildcardJsonPath(r'$.data.user.isVip'), isNull);
    });

    test('validateJsonSyntax, pretty format, and minify helpers work', () {
      expect(validateJsonSyntax('{"a": 1}'), isNull);
      expect(validateJsonSyntax('{"a": }'), isNotNull);
      expect(tryPrettyFormatJson('{"a":1}'), '{\n  "a": 1\n}');
      expect(tryMinifyJson('{\n  "a": 1\n}'), '{"a":1}');
    });

    test('MockRule serializes and deserializes jsonPatches and newStatus', () {
      const rule = MockRule(
        id: 'r1',
        name: 'VIP Patch',
        urlPattern: '/api/profile',
        action: 'json_patch',
        newStatus: 201,
        jsonPatches: [
          JsonPatchOp(
            path: r'$.data.isVip',
            op: 'set',
            value: 'true',
            valueType: 'bool',
          ),
        ],
      );
      final parsed = MockRule.fromJson(rule.toJson());
      expect(parsed.action, 'json_patch');
      expect(parsed.newStatus, 201);
      expect(parsed.jsonPatches.length, 1);
      expect(parsed.jsonPatches.first.path, r'$.data.isVip');
      expect(parsed.jsonPatches.first.valueType, 'bool');
    });
  });

  group('MockRuleEditDialog widget', () {
    testWidgets(
        'supports Tree Edit inline modification, Source Find, and JSON validation',
        (tester) async {
      setLang('en');
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      MockRule? savedRule;
      const initial = MockRule(
        id: 'r_mock',
        name: 'User Mock',
        urlPattern: '/api/user',
        method: 'GET',
        action: 'mock',
        mockStatus: 200,
        mockBody: '{"code":0,"user":{"name":"Alice","price":99}}',
      );

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  savedRule = await showMockRuleEditDialog(
                    ctx,
                    initial: initial,
                    onSave: (rule) async => rule,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // Opens in Tree Edit mode by default for valid JSON
      expect(find.text('Valid JSON'), findsOneWidget);
      expect(find.textContaining('Alice', findRichText: true), findsOneWidget);

      // Click leaf $.user.price to edit inline from 99 -> 0
      await tester.tap(
        find.byKey(const ValueKey(r'json_leaf_edit_$.user.price')),
      );
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('tree_inline_value_input')),
        '0',
      );
      await tester.tap(find.byKey(const ValueKey('tree_inline_value_save')));
      await tester.pumpAndSettle();

      // Switch to Source Edit mode and test inline Find
      await tester.tap(find.byKey(const ValueKey('mock_editor_tab_source')));
      await tester.pumpAndSettle();

      await tester.enterText(
        find.byKey(const ValueKey('mock_source_find_input')),
        'Alice',
      );
      await tester.pumpAndSettle();
      expect(find.text('1/1'), findsOneWidget);
      // Typing in Source Find must NOT steal focus into the body editor
      final bodyField = tester.widget<TextField>(
        find.byKey(const ValueKey('mock_body_source_field')),
      );
      expect(bodyField.focusNode?.hasFocus, isFalse);

      // Save rule and verify updated JSON body
      await tester.tap(find.byKey(const ValueKey('mock_rule_save_btn')));
      await tester.pumpAndSettle();

      expect(savedRule, isNotNull);
      final decoded = jsonDecode(savedRule!.mockBody) as Map<String, dynamic>;
      expect(decoded['user']['price'], 0);
      expect(decoded['user']['name'], 'Alice');
    });

    testWidgets('picks a field from sampleResponseJson in json_patch mode',
        (tester) async {
      setLang('en');
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      MockRule? savedRule;
      const sampleJson = '{"code":0,"data":{"isVip":false,"level":1}}';

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  savedRule = await showMockRuleEditDialog(
                    ctx,
                    initial: const MockRule(
                      id: 'r_patch',
                      name: 'Patch Profile',
                      urlPattern: '/api/profile',
                      method: 'GET',
                      action: 'json_patch',
                    ),
                    sampleResponseJson: sampleJson,
                    onSave: (rule) async => rule,
                  );
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();

      // Open sample JSON picker and tap $.data.isVip
      await tester.tap(find.byKey(const ValueKey('patch_pick_sample_btn')));
      await tester.pumpAndSettle();

      await tester.tap(
        find.byKey(const ValueKey(r'json_leaf_edit_$.data.isVip')),
      );
      await tester.pumpAndSettle();

      // Patch row auto-added with flipped bool value (true)
      expect(find.byKey(const ValueKey('patch_path_0')), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('mock_rule_save_btn')));
      await tester.pumpAndSettle();

      expect(savedRule, isNotNull);
      expect(savedRule!.action, 'json_patch');
      expect(savedRule!.jsonPatches.length, 1);
      expect(savedRule!.jsonPatches.first.path, r'$.data.isVip');
      expect(savedRule!.jsonPatches.first.value, 'true');
      expect(savedRule!.jsonPatches.first.valueType, 'bool');
    });
  });

  group('QuickFieldMockDialog widget', () {
    final sampleSession = ProxySession(
      id: 's1',
      timestamp: 0,
      method: 'GET',
      url: 'https://api.example.com/v1/shop?tab=hot',
      host: 'api.example.com',
      path: '/v1/shop',
      scheme: 'https',
      statusCode: 200,
      statusText: 'OK',
      durationMs: 30,
      reqHeaders: const {},
      reqBody: '',
      reqSize: 0,
      respHeaders: const {'Content-Type': 'application/json'},
      respBody:
          '{"isVip":false,"items":[{"id":1,"price":99},{"id":2,"price":199}]}',
      respSize: 64,
      isMocked: false,
      clientIP: '127.0.0.1',
    );

    testWidgets(
        'merges wildcard JSON Patch into existing rule and supports Full Mock mode',
        (tester) async {
      setLang('en');
      await tester.binding.setSurfaceSize(const Size(1280, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final tree = parseJsonTree(jsonDecode(sampleSession.respBody));
      final priceNode = tree.root.children
          .firstWhere((c) => c.keyLabel == 'items')
          .children[0]
          .children
          .firstWhere((c) => c.keyLabel == 'price');

      const existingPatchRule = MockRule(
        id: 'existing_1',
        name: 'Patch: /v1/shop',
        method: 'GET',
        urlPattern: '/v1/shop',
        action: 'json_patch',
        jsonPatches: [
          JsonPatchOp(
            path: r'$.isVip',
            op: 'set',
            value: 'true',
            valueType: 'bool',
          ),
        ],
      );

      QuickFieldMockResult? result;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () async {
                  result = await showQuickFieldMockDialog(
                    ctx,
                    session: sampleSession,
                    node: priceNode,
                    existingRules: const [existingPatchRule],
                  );
                },
                child: const Text('Mock Field'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Mock Field'));
      await tester.pumpAndSettle();

      // Wildcard checkbox & merge existing checkbox are shown
      expect(find.byKey(const ValueKey('quick_mock_wildcard_cb')), findsOneWidget);
      expect(find.byKey(const ValueKey('quick_mock_merge_cb')), findsOneWidget);

      // Enable wildcard ($.items[*].price) and set price to 0
      await tester.tap(find.byKey(const ValueKey('quick_mock_wildcard_cb')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('quick_mock_value_input')),
        '0',
      );
      await tester.tap(find.byKey(const ValueKey('quick_mock_save_btn')));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.isUpdatingExisting, isTrue);
      expect(result!.rule.id, 'existing_1');
      expect(result!.rule.jsonPatches.length, 2);
      expect(result!.rule.jsonPatches[1].path, r'$.items[*].price');
      expect(result!.rule.jsonPatches[1].value, '0');

      // Now open again and choose Full Mock mode -> mutates snapshot body
      result = null;
      await tester.tap(find.text('Mock Field'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('quick_mock_mode_mock')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('quick_mock_value_input')),
        '1',
      );
      await tester.tap(find.byKey(const ValueKey('quick_mock_save_btn')));
      await tester.pumpAndSettle();

      expect(result, isNotNull);
      expect(result!.rule.action, 'mock');
      final body = jsonDecode(result!.rule.mockBody) as Map<String, dynamic>;
      expect(body['items'][0]['price'], 1);
      expect(body['items'][1]['price'], 199);
    });

    testWidgets('dialogs render cleanly at narrow 460x560 window without overflow',
        (tester) async {
      setLang('en');
      await tester.binding.setSurfaceSize(const Size(460, 560));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => Column(
                children: [
                  ElevatedButton(
                    onPressed: () {
                      showMockRuleEditDialog(
                        ctx,
                        initial: const MockRule(
                          id: 'r_narrow',
                          name: 'Narrow Patch Rule',
                          urlPattern: '/v1/shop',
                          method: 'GET',
                          action: 'json_patch',
                          jsonPatches: [
                            JsonPatchOp(
                              path: r'$.items[*].price',
                              op: 'set',
                              value: '0',
                              valueType: 'number',
                            ),
                          ],
                        ),
                        onSave: (rule) async => rule,
                      );
                    },
                    child: const Text('Open Narrow Patch'),
                  ),
                  ElevatedButton(
                    onPressed: () {
                      final tree = parseJsonTree(
                        jsonDecode(sampleSession.respBody),
                      );
                      final priceNode = tree.root.children
                          .firstWhere((c) => c.keyLabel == 'items')
                          .children[0]
                          .children
                          .firstWhere((c) => c.keyLabel == 'price');
                      showQuickFieldMockDialog(
                        ctx,
                        session: sampleSession,
                        node: priceNode,
                        existingRules: const [],
                      );
                    },
                    child: const Text('Open Narrow Quick'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Narrow Patch'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Open Narrow Quick'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Fault rule editor configures faultType and delayMs preset',
        (tester) async {
      MockRule? savedRule;
      await tester.binding.setSurfaceSize(const Size(960, 760));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (ctx) => ElevatedButton(
                onPressed: () {
                  showMockRuleEditDialog(
                    ctx,
                    initial: const MockRule(
                      name: 'Timeout Test',
                      urlPattern: '/api/pay',
                      action: 'fault',
                      faultType: 'delay',
                      delayMs: 500,
                    ),
                    onSave: (r) async {
                      savedRule = r;
                      return r;
                    },
                  );
                },
                child: const Text('Open Fault'),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('Open Fault'));
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const ValueKey('fault_mode_timeout')));
      await tester.pumpAndSettle();

      await tester.tap(find.text('2s'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('Save'));
      await tester.pumpAndSettle();

      expect(savedRule, isNotNull);
      expect(savedRule!.action, 'fault');
      expect(savedRule!.faultType, 'timeout');
      expect(savedRule!.delayMs, 2000);
      expect(savedRule!.toJson()['faultType'], 'timeout');
      expect(savedRule!.toJson()['delayMs'], 2000);
    });
  });
}
