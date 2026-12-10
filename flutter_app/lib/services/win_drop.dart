import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:cross_file/cross_file.dart';

class WinDropDoneDetails {
  final List<XFile> files;
  WinDropDoneDetails(this.files);
}

class _WinDropTargetData {
  final VoidCallback? onDragEntered;
  final VoidCallback? onDragExited;
  final void Function(WinDropDoneDetails)? onDragDone;

  _WinDropTargetData({
    this.onDragEntered,
    this.onDragExited,
    this.onDragDone,
  });
}

class _WinDropChannel {
  static const _channel = MethodChannel('win_drop');
  static final Map<Object, _WinDropTargetData> _targets = {};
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
          _targets[id]?.onDragDone?.call(WinDropDoneDetails(files));
        }
    }
  }

  static void register(Object id, _WinDropTargetData data) {
    if (defaultTargetPlatform != TargetPlatform.windows) return;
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

class WinDropTarget extends StatefulWidget {
  final Widget child;
  final VoidCallback? onDragEntered;
  final VoidCallback? onDragExited;
  final void Function(WinDropDoneDetails)? onDragDone;

  const WinDropTarget({
    super.key,
    required this.child,
    this.onDragEntered,
    this.onDragExited,
    this.onDragDone,
  });

  @override
  State<WinDropTarget> createState() => _WinDropTargetState();
}

class _WinDropTargetState extends State<WinDropTarget> {
  final Object _id = Object();

  void _register() {
    _WinDropChannel.register(
      _id,
      _WinDropTargetData(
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
  void didUpdateWidget(WinDropTarget oldWidget) {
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
    _WinDropChannel.unregister(_id);
    super.deactivate();
  }

  @override
  void dispose() {
    _WinDropChannel.unregister(_id);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return widget.child;
  }
}
