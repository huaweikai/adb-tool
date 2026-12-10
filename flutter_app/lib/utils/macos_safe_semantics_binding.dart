import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart'
    show defaultTargetPlatform, kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Bitmask of semantics actions specific to native text-field accessibility
/// bridges (`FlutterTextField` on macOS).
final int _kTextFieldOnlyActionsMask =
    ui.SemanticsAction.setText.index |
    ui.SemanticsAction.setSelection.index |
    ui.SemanticsAction.moveCursorForwardByCharacter.index |
    ui.SemanticsAction.moveCursorBackwardByCharacter.index |
    ui.SemanticsAction.moveCursorForwardByWord.index |
    ui.SemanticsAction.moveCursorBackwardByWord.index;

/// Wraps a [ui.SemanticsUpdateBuilder] on macOS to prevent `FlutterMacOS` from
/// instantiating native `FlutterTextField` `NSView`s when VoiceOver is inactive
/// (e.g. when background macOS utilities like window managers, launchers, or
/// IDEs probe accessibility APIs) or for hidden/off-screen text fields.
///
/// Workaround for a Flutter macOS engine crash where AppKit's mouse tracking
/// (`_NSTrackingAreaAKManager _mouseMoved:`) queries `-[FlutterTextField frame]`
/// -> `flutter::FlutterTextPlatformNode::GetFrame()` ->
/// `ui::AXTree::RelativeToTreeBoundsInternal(nullptr, ...)` (SIGSEGV at 0x124)
/// when a [TextField] unmounts while macOS accessibility semantics are active.
///
/// When macOS VoiceOver IS active ([voiceOverEnabled] == true), visible text
/// fields retain their full `isTextField` / `isMultiline` flags, text
/// selection ranges, and cursor movement semantics so VoiceOver text editing
/// and selection remain intact.
class MacOsSafeSemanticsUpdateBuilder implements ui.SemanticsUpdateBuilder {
  MacOsSafeSemanticsUpdateBuilder(
    this._inner, {
    required this.voiceOverEnabled,
  });

  final ui.SemanticsUpdateBuilder _inner;
  final bool voiceOverEnabled;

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
    final stripTextField =
        flags.isTextField && (!voiceOverEnabled || flags.isHidden);
    final safeFlags = stripTextField
        ? flags.copyWith(isTextField: false, isMultiline: false)
        : flags;
    final safeActions =
        stripTextField ? (actions & ~_kTextFieldOnlyActionsMask) : actions;
    _inner.updateNode(
      id: id,
      flags: safeFlags,
      actions: safeActions,
      maxValueLength: stripTextField ? -1 : maxValueLength,
      currentValueLength: stripTextField ? -1 : currentValueLength,
      textSelectionBase: stripTextField ? -1 : textSelectionBase,
      textSelectionExtent: stripTextField ? -1 : textSelectionExtent,
      platformViewId: platformViewId,
      scrollChildren: scrollChildren,
      scrollIndex: scrollIndex,
      traversalParent: traversalParent,
      scrollPosition: scrollPosition,
      scrollExtentMax: scrollExtentMax,
      scrollExtentMin: scrollExtentMin,
      rect: rect,
      identifier: identifier,
      label: label,
      labelAttributes: labelAttributes,
      value: value,
      valueAttributes: valueAttributes,
      increasedValue: increasedValue,
      increasedValueAttributes: increasedValueAttributes,
      decreasedValue: decreasedValue,
      decreasedValueAttributes: decreasedValueAttributes,
      hint: hint,
      hintAttributes: hintAttributes,
      tooltip: tooltip,
      textDirection: textDirection,
      transform: transform,
      hitTestTransform: hitTestTransform,
      childrenInTraversalOrder: childrenInTraversalOrder,
      childrenInHitTestOrder: childrenInHitTestOrder,
      additionalActions: additionalActions,
      headingLevel: headingLevel,
      linkUrl: linkUrl,
      role: role,
      controlsNodes: controlsNodes,
      validationResult: validationResult,
      hitTestBehavior: hitTestBehavior,
      inputType: stripTextField ? ui.SemanticsInputType.none : inputType,
      locale: locale,
      minValue: minValue,
      maxValue: maxValue,
    );
  }

  @override
  void updateCustomAction({
    required int id,
    String? label,
    String? hint,
    int overrideId = -1,
  }) {
    _inner.updateCustomAction(
      id: id,
      label: label,
      hint: hint,
      overrideId: overrideId,
    );
  }

  @override
  ui.SemanticsUpdate build() => _inner.build();
}

/// Returns [MacOsSafeSemanticsUpdateBuilder] on macOS and [inner] unchanged on
/// all other platforms.
@visibleForTesting
ui.SemanticsUpdateBuilder wrapMacOsSemanticsUpdateBuilder(
  ui.SemanticsUpdateBuilder inner, {
  bool? voiceOverEnabled,
}) {
  if (!kIsWeb && defaultTargetPlatform == TargetPlatform.macOS) {
    return MacOsSafeSemanticsUpdateBuilder(
      inner,
      voiceOverEnabled:
          voiceOverEnabled ?? MacOsSafeWidgetsFlutterBinding.isVoiceOverEnabled,
    );
  }
  return inner;
}

/// Custom [WidgetsFlutterBinding] that installs [MacOsSafeSemanticsUpdateBuilder]
/// on macOS and synchronizes live macOS VoiceOver status from `MainFlutterWindow`
/// so VoiceOver keeps full editable text semantics while non-VoiceOver macOS
/// sessions never instantiate the buggy native `FlutterTextField` view.
class MacOsSafeWidgetsFlutterBinding extends WidgetsFlutterBinding {
  static const MethodChannel _accessibilityChannel =
      MethodChannel('mac_accessibility');

  static bool _voiceOverEnabled = false;
  static bool _channelWired = false;

  static bool get isVoiceOverEnabled => _voiceOverEnabled;

  static WidgetsBinding ensureInitialized() {
    try {
      return WidgetsBinding.instance;
    } catch (_) {
      return MacOsSafeWidgetsFlutterBinding();
    }
  }

  /// Queries initial `NSWorkspace.shared.isVoiceOverEnabled` on macOS and
  /// subscribes to live VoiceOver toggle notifications.
  static Future<void> syncVoiceOverState() async {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.macOS) {
      return;
    }
    if (!_channelWired) {
      _channelWired = true;
      _accessibilityChannel.setMethodCallHandler((call) async {
        if (call.method == 'voiceOverChanged' && call.arguments is bool) {
          setVoiceOverEnabled(call.arguments as bool);
        }
      });
    }
    try {
      final enabled = await _accessibilityChannel
          .invokeMethod<bool>('isVoiceOverEnabled')
          .timeout(const Duration(milliseconds: 500));
      if (enabled != null) {
        setVoiceOverEnabled(enabled);
      }
    } catch (_) {
      // Safe fallback when native channel is unavailable (e.g. unit tests).
    }
  }

  @visibleForTesting
  static void setVoiceOverEnabled(bool enabled) {
    if (_voiceOverEnabled == enabled) return;
    _voiceOverEnabled = enabled;
    final binding = WidgetsBinding.instance;
    for (final view in binding.renderViews) {
      if (view.owner?.semanticsOwner == null) continue;
      // VoiceOver changes the semantics sent to the engine, even when every
      // widget's underlying semantics configuration is unchanged.
      view.clearSemantics();
      view.scheduleInitialSemantics();
    }
  }

  @override
  ui.SemanticsUpdateBuilder createSemanticsUpdateBuilder() {
    return wrapMacOsSemanticsUpdateBuilder(super.createSemanticsUpdateBuilder());
  }
}
