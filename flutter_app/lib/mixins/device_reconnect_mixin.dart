// Mixin for per-device screens that auto-reload data when the device
// transitions from offline to online. Screens that load data once in
// initState and have no poll timer can add this to automatically
// re-fetch when the device comes back.
//
// Usage:
//   1. Add `with DeviceReconnectMixin` to the State class
//   2. Implement `reconnectSerial` (usually returns context.read<DeviceSerialScope>().serial)
//   3. Implement `onDeviceReconnected()` to reload data
//
// The mixin listens while the screen's element is active and releases the
// provider before the element is removed from its widget tree.
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/device_provider.dart';

mixin DeviceReconnectMixin<T extends StatefulWidget> on State<T> {
  bool _dmWasConnected = false;
  bool _dmActive = true;
  DeviceProvider? _dmProvider;

  @override
  void initState() {
    super.initState();
    _dmSubscribeAfterFrame();
  }

  void _dmSubscribeAfterFrame() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_dmActive || _dmProvider != null) return;
      final provider = context.read<DeviceProvider>();
      _dmWasConnected = provider.isDeviceConnected(reconnectSerial ?? '');
      _dmProvider = provider;
      provider.addListener(_dmOnDeviceChange);
    });
  }

  /// The stable device serial for the screen this mixin is attached to.
  /// Usually returns `context.read<DeviceSerialScope>().serial`.
  String? get reconnectSerial;

  /// Called when the device transitions from offline to online.
  /// The screen should reload its data here.
  void onDeviceReconnected();

  void _dmOnDeviceChange() {
    final provider = _dmProvider;
    if (!mounted || provider == null) return;
    final s = reconnectSerial;
    if (s == null) return;
    final connected = provider.isDeviceConnected(s);
    if (connected && !_dmWasConnected) {
      onDeviceReconnected();
    }
    _dmWasConnected = connected;
  }

  @override
  void activate() {
    super.activate();
    _dmActive = true;
    _dmSubscribeAfterFrame();
  }

  @override
  void deactivate() {
    _dmActive = false;
    _dmProvider?.removeListener(_dmOnDeviceChange);
    _dmProvider = null;
    super.deactivate();
  }

  @override
  void dispose() {
    _dmProvider?.removeListener(_dmOnDeviceChange);
    super.dispose();
  }
}
