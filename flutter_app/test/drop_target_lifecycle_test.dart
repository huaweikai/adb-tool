import 'package:adb_tool/services/drop_target.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const channels = {
    TargetPlatform.windows: 'win_drop',
    TargetPlatform.macOS: 'mac_drop',
  };

  for (final entry in channels.entries) {
    testWidgets('${entry.key.name} drops reach only active targets',
        (tester) async {
      final channel = MethodChannel(entry.value);
      final messenger = tester.binding.defaultBinaryMessenger;
      final nativeStates = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'setActive');
        nativeStates.add(call.arguments as bool);
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

      Future<void> sendDrop() => messenger.handlePlatformMessage(
            channel.name,
            const StandardMethodCodec().encodeMethodCall(
              const MethodCall('dragDone', ['test.apk']),
            ),
            null,
          );

      final key = GlobalKey();
      final pendingDrops = <Future<void>>[];
      var delivered = 0;
      final target = DropTarget(
        key: key,
        onDragDone: (_) => delivered++,
        child: _OnDeactivate(() => pendingDrops.add(sendDrop())),
      );

      Widget layout({required bool moved}) => Row(
            textDirection: TextDirection.ltr,
            children: [
              SizedBox(child: moved ? null : target),
              SizedBox(child: moved ? target : null),
            ],
          );

      await tester.pumpWidget(layout(moved: false));
      await sendDrop();
      expect(delivered, 1);

      await tester.pumpWidget(layout(moved: true));
      expect(pendingDrops, hasLength(1));
      await Future.wait(pendingDrops);
      expect(delivered, 1);
      await sendDrop();
      expect(delivered, 2);

      await tester.pumpWidget(const SizedBox());
      expect(pendingDrops, hasLength(2));
      await Future.wait(pendingDrops);
      await sendDrop();
      expect(delivered, 2);
      expect(nativeStates, [true, false, true, false]);
    }, variant: TargetPlatformVariant.only(entry.key));
  }
}

class _OnDeactivate extends StatefulWidget {
  const _OnDeactivate(this.onDeactivate);

  final VoidCallback onDeactivate;

  @override
  State<_OnDeactivate> createState() => _OnDeactivateState();
}

class _OnDeactivateState extends State<_OnDeactivate> {
  @override
  void deactivate() {
    widget.onDeactivate();
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) => const SizedBox();
}
