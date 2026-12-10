import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cross_file/cross_file.dart';

class MacDropDoneDetails {
  final List<XFile> files;
  MacDropDoneDetails(this.files);
}

class _MacDropTargetData {
  final VoidCallback? onDragEntered;
  final VoidCallback? onDragExited;
  final void Function(MacDropDoneDetails)? onDragDone;

  _MacDropTargetData({
    this.onDragEntered,
    this.onDragExited,
    this.onDragDone,
  });
}

class _MacDropChannel {
  static const _channel = MethodChannel('mac_drop');
  static final Map<Object, _MacDropTargetData> _targets = {};
  static bool _handlerSet = false;

  static void _ensureHandler() {
    if (_handlerSet) return;
    _handlerSet = true;
    _channel.setMethodCallHandler(_handleCall);
  }

  static Future<dynamic> _handleCall(MethodCall call) async {
    final targetIds = _targets.keys.toList();
    switch (call.method) {
      case 'dragEntered':
        for (final id in targetIds) {
          _targets[id]?.onDragEntered?.call();
        }
      case 'dragExited':
        for (final id in targetIds) {
          _targets[id]?.onDragExited?.call();
        }
      case 'dragDone':
        final paths = List<String>.from(call.arguments as List);
        final files = paths.map((p) => XFile(p)).toList();
        for (final id in targetIds) {
          _targets[id]?.onDragDone?.call(MacDropDoneDetails(files));
        }
    }
  }

  static void register(Object id, _MacDropTargetData data) {
    if (defaultTargetPlatform != TargetPlatform.macOS) return;
    _ensureHandler();
    final wasEmpty = _targets.isEmpty;
    _targets[id] = data;
    if (wasEmpty) {
      _channel.invokeMethod('setActive', true);
    }
  }

  static void unregister(Object id) {
    if (_targets.remove(id) != null && _targets.isEmpty) {
      _channel.invokeMethod('setActive', false);
    }
  }
}

class MacDropTarget extends StatefulWidget {
  final Widget child;
  final VoidCallback? onDragEntered;
  final VoidCallback? onDragExited;
  final void Function(MacDropDoneDetails)? onDragDone;

  const MacDropTarget({
    super.key,
    required this.child,
    this.onDragEntered,
    this.onDragExited,
    this.onDragDone,
  });

  @override
  State<MacDropTarget> createState() => _MacDropTargetState();
}

class _MacDropTargetState extends State<MacDropTarget> {
  final Object _id = Object();

  void _register() {
    _MacDropChannel.register(
      _id,
      _MacDropTargetData(
        onDragEntered: widget.onDragEntered,
        onDragExited: widget.onDragExited,
        onDragDone: widget.onDragDone,
      ),
    );
  }

  @override
  void initState() {
    super.initState();
    _register();
  }

  @override
  void didUpdateWidget(MacDropTarget oldWidget) {
    super.didUpdateWidget(oldWidget);
    _register();
  }

  @override
  void activate() {
    super.activate();
    _register();
  }

  @override
  void deactivate() {
    _MacDropChannel.unregister(_id);
    super.deactivate();
  }

  @override
  void dispose() {
    _MacDropChannel.unregister(_id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
