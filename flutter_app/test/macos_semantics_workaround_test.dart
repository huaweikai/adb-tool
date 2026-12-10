import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:adb_tool/utils/macos_safe_semantics_binding.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _RecordedNode {
  final int id;
  final ui.SemanticsFlags flags;
  final int actions;
  final int maxValueLength;
  final int currentValueLength;
  final int textSelectionBase;
  final int textSelectionExtent;
  final String label;
  final String value;
  final String hint;
  final ui.SemanticsInputType inputType;

  const _RecordedNode({
    required this.id,
    required this.flags,
    required this.actions,
    required this.maxValueLength,
    required this.currentValueLength,
    required this.textSelectionBase,
    required this.textSelectionExtent,
    required this.label,
    required this.value,
    required this.hint,
    required this.inputType,
  });
}

class _FakeSemanticsUpdate implements ui.SemanticsUpdate {
  @override
  void dispose() {}
}

class _RecordingSemanticsUpdateBuilder implements ui.SemanticsUpdateBuilder {
  _RecordingSemanticsUpdateBuilder({
    List<_RecordedNode>? nodes,
    this.buildUpdate,
  }) : nodes = nodes ?? [];

  final List<_RecordedNode> nodes;
  final ui.SemanticsUpdate Function()? buildUpdate;

  @override
  void updateNode({
    required int id,
    required ui.SemanticsFlags flags,
    required int actions,
    required int maxValueLength,
    required int currentValueLength,
    required int textSelectionBase,
    required int textSelectionExtent,
    required int platformViewId,
    required int scrollChildren,
    required int scrollIndex,
    required int traversalParent,
    required double scrollPosition,
    required double scrollExtentMax,
    required double scrollExtentMin,
    required ui.Rect rect,
    required String identifier,
    required String label,
    required List<ui.StringAttribute> labelAttributes,
    required String value,
    required List<ui.StringAttribute> valueAttributes,
    required String increasedValue,
    required List<ui.StringAttribute> increasedValueAttributes,
    required String decreasedValue,
    required List<ui.StringAttribute> decreasedValueAttributes,
    required String hint,
    required List<ui.StringAttribute> hintAttributes,
    required String tooltip,
    required ui.TextDirection? textDirection,
    required Float64List transform,
    required Float64List hitTestTransform,
    required Int32List childrenInTraversalOrder,
    required Int32List childrenInHitTestOrder,
    required Int32List additionalActions,
    int headingLevel = 0,
    String linkUrl = '',
    ui.SemanticsRole role = ui.SemanticsRole.none,
    required List<String>? controlsNodes,
    ui.SemanticsValidationResult validationResult =
        ui.SemanticsValidationResult.none,
    ui.SemanticsHitTestBehavior hitTestBehavior =
        ui.SemanticsHitTestBehavior.defer,
    required ui.SemanticsInputType inputType,
    required ui.Locale? locale,
    required String minValue,
    required String maxValue,
  }) {
    nodes.add(
      _RecordedNode(
        id: id,
        flags: flags,
        actions: actions,
        maxValueLength: maxValueLength,
        currentValueLength: currentValueLength,
        textSelectionBase: textSelectionBase,
        textSelectionExtent: textSelectionExtent,
        label: label,
        value: value,
        hint: hint,
        inputType: inputType,
      ),
    );
  }

  @override
  void updateCustomAction({
    required int id,
    String? label,
    String? hint,
    int overrideId = -1,
  }) {}

  @override
  ui.SemanticsUpdate build() => buildUpdate?.call() ?? _FakeSemanticsUpdate();
}

class _RecordingSemanticsBinding extends AutomatedTestWidgetsFlutterBinding {
  List<_RecordedNode>? publishedNodes;

  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() {
    final inner = super.createSemanticsUpdateBuilder();
    final nodes = publishedNodes;
    if (nodes == null) return inner;
    return wrapMacOsSemanticsUpdateBuilder(
      _RecordingSemanticsUpdateBuilder(nodes: nodes, buildUpdate: inner.build),
    );
  }
}

void _emitNode(
  ui.SemanticsUpdateBuilder builder, {
  required int id,
  required ui.SemanticsFlags flags,
  required int actions,
  String label = '',
  String value = '',
  String hint = '',
  int textSelectionBase = -1,
  int textSelectionExtent = -1,
  int maxValueLength = -1,
  int currentValueLength = -1,
  ui.SemanticsInputType inputType = ui.SemanticsInputType.none,
}) {
  final identity = Float64List(16)
    ..[0] = 1
    ..[5] = 1
    ..[10] = 1
    ..[15] = 1;
  builder.updateNode(
    id: id,
    flags: flags,
    actions: actions,
    maxValueLength: maxValueLength,
    currentValueLength: currentValueLength,
    textSelectionBase: textSelectionBase,
    textSelectionExtent: textSelectionExtent,
    platformViewId: -1,
    scrollChildren: 0,
    scrollIndex: 0,
    traversalParent: -1,
    scrollPosition: 0,
    scrollExtentMax: 0,
    scrollExtentMin: 0,
    rect: const ui.Rect.fromLTWH(0, 0, 120, 32),
    identifier: '',
    label: label,
    labelAttributes: const [],
    value: value,
    valueAttributes: const [],
    increasedValue: '',
    increasedValueAttributes: const [],
    decreasedValue: '',
    decreasedValueAttributes: const [],
    hint: hint,
    hintAttributes: const [],
    tooltip: '',
    textDirection: ui.TextDirection.ltr,
    transform: identity,
    hitTestTransform: identity,
    childrenInTraversalOrder: Int32List(0),
    childrenInHitTestOrder: Int32List(0),
    additionalActions: Int32List(0),
    controlsNodes: null,
    inputType: inputType,
    locale: null,
    minValue: '',
    maxValue: '',
  );
}

void main() {
  final binding = _RecordingSemanticsBinding();

  testWidgets(
    'macOS strips isTextField only when VoiceOver is OFF while keeping buttons and labels intact',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      final inner = _RecordingSemanticsUpdateBuilder();
      final wrapped =
          wrapMacOsSemanticsUpdateBuilder(inner, voiceOverEnabled: false);
      expect(wrapped, isA<MacOsSafeSemanticsUpdateBuilder>());

      _emitNode(
        wrapped,
        id: 1,
        flags: ui.SemanticsFlags(
          isButton: true,
          isEnabled: ui.Tristate.isTrue,
        ),
        actions: ui.SemanticsAction.tap.index,
        label: 'Apply Settings',
      );

      _emitNode(
        wrapped,
        id: 2,
        flags: ui.SemanticsFlags(
          isTextField: true,
          isMultiline: true,
          isEnabled: ui.Tristate.isTrue,
          isFocused: ui.Tristate.isTrue,
        ),
        actions: ui.SemanticsAction.tap.index |
            ui.SemanticsAction.focus.index |
            ui.SemanticsAction.setText.index |
            ui.SemanticsAction.setSelection.index,
        label: 'Proxy Host',
        value: '127.0.0.1',
        hint: 'Enter host',
        textSelectionBase: 0,
        textSelectionExtent: 9,
        maxValueLength: 64,
        currentValueLength: 9,
        inputType: ui.SemanticsInputType.text,
      );

      expect(inner.nodes, hasLength(2));
      expect(inner.nodes[0].flags.isButton, isTrue);
      expect(inner.nodes[0].label, 'Apply Settings');

      final field = inner.nodes[1];
      expect(field.flags.isTextField, isFalse);
      expect(field.flags.isMultiline, isFalse);
      expect(field.label, 'Proxy Host');
      expect(field.value, '127.0.0.1');
      expect(field.textSelectionBase, -1);
      expect(field.actions & ui.SemanticsAction.tap.index, isNonZero);
      expect(field.actions & ui.SemanticsAction.setText.index, 0);
    },
  );

  testWidgets(
    'macOS preserves full editable text-field semantics, selection, and cursor actions when VoiceOver is ON',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      final inner = _RecordingSemanticsUpdateBuilder();
      final wrapped =
          wrapMacOsSemanticsUpdateBuilder(inner, voiceOverEnabled: true);

      final textActions = ui.SemanticsAction.tap.index |
          ui.SemanticsAction.focus.index |
          ui.SemanticsAction.setText.index |
          ui.SemanticsAction.setSelection.index |
          ui.SemanticsAction.moveCursorForwardByCharacter.index;

      // Visible TextField retains full editable semantics when VoiceOver is ON.
      _emitNode(
        wrapped,
        id: 10,
        flags: ui.SemanticsFlags(
          isTextField: true,
          isMultiline: true,
          isEnabled: ui.Tristate.isTrue,
          isFocused: ui.Tristate.isTrue,
        ),
        actions: textActions,
        label: 'Proxy Host',
        value: '127.0.0.1',
        textSelectionBase: 0,
        textSelectionExtent: 9,
        maxValueLength: 64,
        currentValueLength: 9,
        inputType: ui.SemanticsInputType.text,
      );

      // Hidden/off-screen TextField still strips isTextField even when VoiceOver is ON.
      _emitNode(
        wrapped,
        id: 11,
        flags: ui.SemanticsFlags(
          isTextField: true,
          isHidden: true,
        ),
        actions: textActions,
        label: 'Hidden Field',
      );

      expect(inner.nodes, hasLength(2));

      final visible = inner.nodes[0];
      expect(visible.flags.isTextField, isTrue);
      expect(visible.flags.isMultiline, isTrue);
      expect(visible.textSelectionBase, 0);
      expect(visible.textSelectionExtent, 9);
      expect(visible.maxValueLength, 64);
      expect(visible.inputType, ui.SemanticsInputType.text);
      expect(visible.actions, textActions);

      final hidden = inner.nodes[1];
      expect(hidden.flags.isTextField, isFalse);
      expect(hidden.actions & ui.SemanticsAction.setText.index, 0);
    },
  );

  testWidgets(
    'syncVoiceOverState reads mac_accessibility channel and updates live state',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      addTearDown(() => MacOsSafeWidgetsFlutterBinding.setVoiceOverEnabled(false));
      const channel = MethodChannel('mac_accessibility');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async {
          if (call.method == 'isVoiceOverEnabled') return true;
          return null;
        },
      );
      addTearDown(() {
        tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      await MacOsSafeWidgetsFlutterBinding.syncVoiceOverState();
      expect(MacOsSafeWidgetsFlutterBinding.isVoiceOverEnabled, isTrue);
    },
  );

  testWidgets(
    'toggling VoiceOver republishes an already mounted text field',
    variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    (tester) async {
      final semantics = tester.ensureSemantics();
      final nodes = <_RecordedNode>[];
      binding.publishedNodes = nodes;
      const fieldLabel = 'Visible editable';

      bool textFieldWasPublished({required bool editable}) => nodes.any(
            (node) =>
                node.label == fieldLabel && node.flags.isTextField == editable,
          );

      try {
        MacOsSafeWidgetsFlutterBinding.setVoiceOverEnabled(false);
        await tester.pumpWidget(MaterialApp(
          home: Scaffold(
            body: Semantics(
              container: true,
              textField: true,
              label: fieldLabel,
              child: const SizedBox(width: 200, height: 30),
            ),
          ),
        ));
        expect(textFieldWasPublished(editable: false), isTrue);

        nodes.clear();
        MacOsSafeWidgetsFlutterBinding.setVoiceOverEnabled(true);
        await tester.pump();
        expect(textFieldWasPublished(editable: true), isTrue);

        nodes.clear();
        MacOsSafeWidgetsFlutterBinding.setVoiceOverEnabled(false);
        await tester.pump();
        expect(textFieldWasPublished(editable: false), isTrue);
      } finally {
        binding.publishedNodes = null;
        semantics.dispose();
        MacOsSafeWidgetsFlutterBinding.setVoiceOverEnabled(false);
      }
    },
  );

  testWidgets(
    'non-macOS platforms keep the native SemanticsUpdateBuilder unchanged',
    variant: TargetPlatformVariant.only(TargetPlatform.windows),
    (tester) async {
      final inner = _RecordingSemanticsUpdateBuilder();
      final wrapped = wrapMacOsSemanticsUpdateBuilder(inner);
      expect(identical(wrapped, inner), isTrue);
    },
  );
}
