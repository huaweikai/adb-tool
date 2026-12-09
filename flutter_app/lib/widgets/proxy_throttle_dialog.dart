import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../design/design_tokens.dart';
import '../i18n.dart';
import '../models/proxy_throttle.dart';

class ThrottleClientTargetOption {
  final String id;
  final String label;

  const ThrottleClientTargetOption({
    required this.id,
    required this.label,
  });
}

Future<ProxyThrottleProfile?> showProxyThrottleDialog(
  BuildContext context, {
  required ProxyThrottleProfile initialProfile,
  required List<ThrottleClientTargetOption> clientTargets,
  List<CustomThrottlePreset> customPresets = const [],
  ValueChanged<CustomThrottlePreset>? onSaveCustomPreset,
  ValueChanged<String>? onDeleteCustomPreset,
}) {
  return showDialog<ProxyThrottleProfile>(
    context: context,
    builder: (ctx) => ProxyThrottleDialog(
      initialProfile: initialProfile,
      clientTargets: clientTargets,
      customPresets: customPresets,
      onSaveCustomPreset: onSaveCustomPreset,
      onDeleteCustomPreset: onDeleteCustomPreset,
    ),
  );
}

class ProxyThrottleDialog extends StatefulWidget {
  final ProxyThrottleProfile initialProfile;
  final List<ThrottleClientTargetOption> clientTargets;
  final List<CustomThrottlePreset> customPresets;
  final ValueChanged<CustomThrottlePreset>? onSaveCustomPreset;
  final ValueChanged<String>? onDeleteCustomPreset;

  const ProxyThrottleDialog({
    super.key,
    required this.initialProfile,
    this.clientTargets = const [],
    this.customPresets = const [],
    this.onSaveCustomPreset,
    this.onDeleteCustomPreset,
  });

  @override
  State<ProxyThrottleDialog> createState() => _ProxyThrottleDialogState();
}

class _ProxyThrottleDialogState extends State<ProxyThrottleDialog> {
  late bool _enabled;
  late String _preset;
  late TextEditingController _minDelayCtrl;
  late TextEditingController _maxDelayCtrl;
  late TextEditingController _downKbpsCtrl;
  late TextEditingController _upKbpsCtrl;
  late TextEditingController _hostPatternCtrl;
  late int _dropRatePct;
  late String _dropMode;
  late bool _sharedBandwidth;
  late String _targetClientId;
  late String _hostMode;
  late List<CustomThrottlePreset> _customPresets;
  String? _validationError;

  @override
  void initState() {
    super.initState();
    final p = widget.initialProfile;
    _enabled = p.enabled;
    _preset = p.preset.isEmpty ? (p.enabled ? 'custom' : 'off') : p.preset;
    _minDelayCtrl = TextEditingController(text: '${p.minDelayMs}');
    _maxDelayCtrl = TextEditingController(text: '${p.maxDelayMs}');
    _downKbpsCtrl = TextEditingController(text: '${p.downloadKbps}');
    _upKbpsCtrl = TextEditingController(text: '${p.uploadKbps}');
    _hostPatternCtrl = TextEditingController(text: p.hostPattern);
    _dropRatePct = p.dropRatePct.clamp(0, 100);
    _dropMode = (p.dropMode == 'timeout' || p.dropMode == 'blackhole')
        ? p.dropMode
        : 'drop';
    _sharedBandwidth = p.sharedBandwidth;
    _targetClientId = p.targetClientId;
    _hostMode = p.hostMode == 'exclude' ? 'exclude' : 'include';
    _customPresets = List<CustomThrottlePreset>.from(widget.customPresets);
  }

  @override
  void dispose() {
    _minDelayCtrl.dispose();
    _maxDelayCtrl.dispose();
    _downKbpsCtrl.dispose();
    _upKbpsCtrl.dispose();
    _hostPatternCtrl.dispose();
    super.dispose();
  }

  void _applyPreset(String presetId) {
    final p = ProxyThrottleProfile.forPreset(
      presetId,
      targetClientId: _targetClientId,
      hostPattern: _hostPatternCtrl.text.trim(),
      hostMode: _hostMode,
    );
    setState(() {
      _enabled = p.enabled;
      _preset = p.preset;
      _minDelayCtrl.text = '${p.minDelayMs}';
      _maxDelayCtrl.text = '${p.maxDelayMs}';
      _downKbpsCtrl.text = '${p.downloadKbps}';
      _upKbpsCtrl.text = '${p.uploadKbps}';
      _sharedBandwidth = p.sharedBandwidth;
      _dropRatePct = p.dropRatePct;
      _dropMode = p.dropMode;
      _validationError = null;
    });
  }

  void _applyCustomPreset(CustomThrottlePreset item) {
    final p = item.profile;
    setState(() {
      _enabled = true;
      _preset = 'custom';
      _minDelayCtrl.text = '${p.minDelayMs}';
      _maxDelayCtrl.text = '${p.maxDelayMs}';
      _downKbpsCtrl.text = '${p.downloadKbps}';
      _upKbpsCtrl.text = '${p.uploadKbps}';
      _sharedBandwidth = p.sharedBandwidth;
      _dropRatePct = p.dropRatePct.clamp(0, 100);
      _dropMode = (p.dropMode == 'timeout' || p.dropMode == 'blackhole')
          ? p.dropMode
          : 'drop';
      if (p.hostPattern.isNotEmpty) {
        _hostPatternCtrl.text = p.hostPattern;
        _hostMode = p.hostMode == 'exclude' ? 'exclude' : 'include';
      }
      _validationError = null;
    });
  }

  Future<void> _promptSaveCustomPreset() async {
    final minMs = _parseNonNegInt(_minDelayCtrl).clamp(0, 120000);
    final maxMs = _parseNonNegInt(_maxDelayCtrl).clamp(0, 120000);
    if (maxMs < minMs) {
      setState(() {
        _validationError = tr('networkProxy.throttleInvalidDelayRange');
      });
      return;
    }
    final downKbps = _parseNonNegInt(_downKbpsCtrl).clamp(0, 1024000);
    final upKbps = _parseNonNegInt(_upKbpsCtrl).clamp(0, 1024000);
    if (maxMs == 0 && downKbps == 0 && upKbps == 0 && _dropRatePct == 0) {
      setState(() {
        _validationError = tr('networkProxy.throttleEmptyConfig');
      });
      return;
    }

    final name = await showDialog<String>(
      context: context,
      builder: (_) => const _PresetNameDialog(),
    );
    if (name == null || name.isEmpty || !mounted) return;

    final preset = CustomThrottlePreset(
      id: 'cp_${DateTime.now().millisecondsSinceEpoch}',
      name: name,
      profile: ProxyThrottleProfile(
        enabled: true,
        preset: 'custom',
        minDelayMs: minMs,
        maxDelayMs: maxMs,
        downloadKbps: downKbps,
        uploadKbps: upKbps,
        sharedBandwidth: _sharedBandwidth,
        dropRatePct: _dropRatePct,
        dropMode: _dropMode,
        targetClientId: _targetClientId,
        hostPattern: _hostPatternCtrl.text.trim(),
        hostMode: _hostMode,
      ),
    );
    setState(() {
      _customPresets = [..._customPresets, preset];
      _validationError = null;
    });
    widget.onSaveCustomPreset?.call(preset);
  }

  void _markCustom() {
    if (_preset != 'custom') {
      setState(() {
        _preset = 'custom';
        _enabled = true;
        _validationError = null;
      });
    } else if (!_enabled || _validationError != null) {
      setState(() {
        _enabled = true;
        _validationError = null;
      });
    }
  }

  int _parseNonNegInt(TextEditingController ctrl) {
    final v = int.tryParse(ctrl.text.trim()) ?? 0;
    return v < 0 ? 0 : v;
  }

  void _submit({bool forceDisable = false}) {
    final minMs = _parseNonNegInt(_minDelayCtrl).clamp(0, 120000);
    final maxMs = _parseNonNegInt(_maxDelayCtrl).clamp(0, 120000);
    if (!forceDisable && _enabled && maxMs < minMs) {
      setState(() {
        _validationError = tr('networkProxy.throttleInvalidDelayRange');
      });
      return;
    }
    final downKbps = _parseNonNegInt(_downKbpsCtrl).clamp(0, 1024000);
    final upKbps = _parseNonNegInt(_upKbpsCtrl).clamp(0, 1024000);
    if (!forceDisable &&
        _enabled &&
        maxMs == 0 &&
        downKbps == 0 &&
        upKbps == 0 &&
        _dropRatePct == 0) {
      setState(() {
        _validationError = tr('networkProxy.throttleEmptyConfig');
      });
      return;
    }
    final effectiveEnabled = forceDisable ? false : _enabled;
    final profile = ProxyThrottleProfile(
      enabled: effectiveEnabled,
      preset: effectiveEnabled ? _preset : 'off',
      minDelayMs: minMs,
      maxDelayMs: maxMs < minMs ? minMs : maxMs,
      downloadKbps: downKbps,
      uploadKbps: upKbps,
      sharedBandwidth: _sharedBandwidth,
      dropRatePct: _dropRatePct,
      dropMode: _dropMode,
      targetClientId: _targetClientId,
      hostPattern: _hostPatternCtrl.text.trim(),
      hostMode: _hostMode,
    );
    Navigator.pop(context, profile);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);

    final presets = <({String id, String label, IconData icon})>[
      (
        id: 'slow_fixed',
        label: tr('networkProxy.throttlePresetSlowFixed'),
        icon: Icons.hourglass_bottom,
      ),
      (
        id: '3g',
        label: tr('networkProxy.throttlePreset3g'),
        icon: Icons.signal_cellular_alt_2_bar,
      ),
      (
        id: '2g',
        label: tr('networkProxy.throttlePreset2g'),
        icon: Icons.signal_cellular_alt_1_bar,
      ),
      (
        id: 'elevator',
        label: tr('networkProxy.throttlePresetElevator'),
        icon: Icons.signal_cellular_connected_no_internet_4_bar,
      ),
      (
        id: 'offline',
        label: tr('networkProxy.throttlePresetOffline'),
        icon: Icons.wifi_off,
      ),
    ];

    final dropdownItems = <ThrottleClientTargetOption>[
      ThrottleClientTargetOption(
        id: '',
        label: tr('networkProxy.throttleScopeAllClients'),
      ),
      ...widget.clientTargets,
    ];
    final hasSelectedTarget =
        dropdownItems.any((e) => e.id == _targetClientId);
    if (!hasSelectedTarget && _targetClientId.isNotEmpty) {
      dropdownItems.add(
        ThrottleClientTargetOption(
          id: _targetClientId,
          label: _targetClientId,
        ),
      );
    }

    return LayoutBuilder(
      builder: (ctx, viewport) {
        final maxW = viewport.maxWidth.isFinite
            ? viewport.maxWidth
            : MediaQuery.sizeOf(ctx).width;
        final hInset = maxW < 520 ? 16.0 : 40.0;
        final dialogW = (maxW - hInset * 2 - 48).clamp(260.0, 560.0);

        return AlertDialog(
          insetPadding: EdgeInsets.symmetric(horizontal: hInset, vertical: 20),
          title: Row(
            children: [
              Icon(
                _enabled ? Icons.network_check : Icons.speed,
                color: _enabled ? semantic.warning : theme.colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  tr('networkProxy.throttleTitle'),
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          content: SizedBox(
            width: dialogW,
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  // Master enable switch
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: _enabled
                          ? semantic.warning.withValues(alpha: 0.1)
                          : theme.colorScheme.surfaceContainerHighest
                              .withValues(alpha: 0.5),
                      borderRadius: BorderRadius.circular(8),
                      border: Border.all(
                        color: _enabled
                            ? semantic.warning.withValues(alpha: 0.45)
                            : theme.dividerColor.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Row(
                      children: [
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                tr('networkProxy.throttleEnableSwitch'),
                                style: const TextStyle(
                                  fontWeight: FontWeight.w600,
                                  fontSize: 13.5,
                                ),
                              ),
                              const SizedBox(height: 2),
                              Text(
                                tr('networkProxy.throttleDesc'),
                                style: TextStyle(
                                  fontSize: 11.5,
                                  color: theme.hintColor,
                                ),
                              ),
                            ],
                          ),
                        ),
                        Switch(
                          key: const ValueKey('proxy_throttle_enable_switch'),
                          value: _enabled,
                          onChanged: (val) {
                            if (val && _preset == 'off') {
                              final minMs = _parseNonNegInt(_minDelayCtrl);
                              final maxMs = _parseNonNegInt(_maxDelayCtrl);
                              final down = _parseNonNegInt(_downKbpsCtrl);
                              final up = _parseNonNegInt(_upKbpsCtrl);
                              if (minMs == 0 &&
                                  maxMs == 0 &&
                                  down == 0 &&
                                  up == 0 &&
                                  _dropRatePct == 0) {
                                // Default to 3G preset when turning on from blank state
                                _applyPreset('3g');
                                return;
                              }
                            }
                            setState(() {
                              _enabled = val;
                              _validationError = null;
                              if (val && _preset == 'off') {
                                _preset = 'custom';
                              }
                            });
                          },
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(height: 14),

                  // Quick presets
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          tr('networkProxy.throttlePresets'),
                          style: const TextStyle(
                            fontWeight: FontWeight.w600,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
                      if (widget.onSaveCustomPreset != null)
                        TextButton.icon(
                          key: const ValueKey('throttle_save_custom_preset_btn'),
                          onPressed: _promptSaveCustomPreset,
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          icon: const Icon(Icons.bookmark_add_outlined, size: 15),
                          label: Text(
                            tr('networkProxy.throttleSaveCustomPreset'),
                            style: const TextStyle(fontSize: 11.5),
                          ),
                        ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: [
                      ...presets.map(
                        (preset) => ChoiceChip(
                          key: ValueKey('throttle_preset_${preset.id}'),
                          avatar: Icon(preset.icon, size: 15),
                          label: Text(preset.label),
                          selected: _enabled && _preset == preset.id,
                          onSelected: (_) => _applyPreset(preset.id),
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                      ..._customPresets.map(
                        (cp) => InputChip(
                          key: ValueKey('throttle_custom_preset_${cp.id}'),
                          avatar: const Icon(Icons.bookmark, size: 14),
                          label: Text(cp.name),
                          onPressed: () => _applyCustomPreset(cp),
                          onDeleted: widget.onDeleteCustomPreset != null
                              ? () {
                                  setState(() {
                                    _customPresets = _customPresets
                                        .where((e) => e.id != cp.id)
                                        .toList();
                                  });
                                  widget.onDeleteCustomPreset?.call(cp.id);
                                }
                              : null,
                          visualDensity: VisualDensity.compact,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // Random / Fixed Delay Range
                  Text(
                    tr('networkProxy.throttleDelaySection'),
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    tr('networkProxy.throttleDelayHint'),
                    style: TextStyle(fontSize: 11.5, color: theme.hintColor),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('throttle_min_delay_field'),
                          controller: _minDelayCtrl,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          onChanged: (_) => _markCustom(),
                          decoration: InputDecoration(
                            labelText: tr('networkProxy.throttleMinDelay'),
                            suffixText: 'ms',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const Padding(
                        padding: EdgeInsets.symmetric(horizontal: 8),
                        child: Text('~'),
                      ),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('throttle_max_delay_field'),
                          controller: _maxDelayCtrl,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          onChanged: (_) => _markCustom(),
                          decoration: InputDecoration(
                            labelText: tr('networkProxy.throttleMaxDelay'),
                            suffixText: 'ms',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),

                  // Bandwidth throttling (Downstream / Upstream)
                  Text(
                    tr('networkProxy.throttleBandwidthSection'),
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    tr('networkProxy.throttleBandwidthHint'),
                    style: TextStyle(fontSize: 11.5, color: theme.hintColor),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('throttle_down_kbps_field'),
                          controller: _downKbpsCtrl,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          onChanged: (_) => _markCustom(),
                          decoration: InputDecoration(
                            labelText: tr('networkProxy.throttleDownloadKbps'),
                            suffixText: 'KB/s',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        child: TextField(
                          key: const ValueKey('throttle_up_kbps_field'),
                          controller: _upKbpsCtrl,
                          keyboardType: TextInputType.number,
                          inputFormatters: [
                            FilteringTextInputFormatter.digitsOnly,
                          ],
                          onChanged: (_) => _markCustom(),
                          decoration: InputDecoration(
                            labelText: tr('networkProxy.throttleUploadKbps'),
                            suffixText: 'KB/s',
                            border: const OutlineInputBorder(),
                            isDense: true,
                          ),
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 6),
                  CheckboxListTile(
                    key: const ValueKey('throttle_shared_bandwidth_checkbox'),
                    value: _sharedBandwidth,
                    onChanged: (v) {
                      setState(() {
                        _sharedBandwidth = v ?? false;
                        _preset = 'custom';
                      });
                    },
                    controlAffinity: ListTileControlAffinity.leading,
                    contentPadding: EdgeInsets.zero,
                    dense: true,
                    visualDensity: VisualDensity.compact,
                    title: Text(
                      tr('networkProxy.throttleSharedBandwidth'),
                      style: const TextStyle(fontSize: 12),
                    ),
                  ),
                  const SizedBox(height: 10),

                  // Packet Loss / Failure Probability
                  Wrap(
                    spacing: 8,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        tr('networkProxy.throttleDropRateSection', {
                          'pct': '$_dropRatePct',
                        }),
                        style: const TextStyle(
                          fontWeight: FontWeight.w600,
                          fontSize: 12.5,
                        ),
                      ),
                      ChoiceChip(
                        key: const ValueKey('throttle_drop_mode_drop'),
                        label: Text(tr('networkProxy.throttleDropModeDrop')),
                        selected: _dropMode == 'drop',
                        onSelected: _dropRatePct > 0
                            ? (_) {
                                setState(() {
                                  _dropMode = 'drop';
                                  _preset = 'custom';
                                  _validationError = null;
                                });
                              }
                            : null,
                        visualDensity: VisualDensity.compact,
                      ),
                      ChoiceChip(
                        key: const ValueKey('throttle_drop_mode_timeout'),
                        label: Text(tr('networkProxy.throttleDropModeTimeout')),
                        selected: _dropMode == 'timeout',
                        onSelected: _dropRatePct > 0
                            ? (_) {
                                setState(() {
                                  _dropMode = 'timeout';
                                  _preset = 'custom';
                                  _validationError = null;
                                });
                              }
                            : null,
                        visualDensity: VisualDensity.compact,
                      ),
                      ChoiceChip(
                        key: const ValueKey('throttle_drop_mode_blackhole'),
                        label: Text(
                          tr('networkProxy.throttleDropModeBlackhole'),
                        ),
                        selected: _dropMode == 'blackhole',
                        onSelected: _dropRatePct > 0
                            ? (_) {
                                setState(() {
                                  _dropMode = 'blackhole';
                                  _preset = 'custom';
                                  _validationError = null;
                                });
                              }
                            : null,
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ),
                  Slider(
                    key: const ValueKey('throttle_drop_rate_slider'),
                    value: _dropRatePct.toDouble(),
                    min: 0,
                    max: 100,
                    divisions: 100,
                    label: '$_dropRatePct%',
                    onChanged: (v) {
                      setState(() {
                        _dropRatePct = v.round();
                        _preset = 'custom';
                        _validationError = null;
                        if (_dropRatePct > 0) _enabled = true;
                      });
                    },
                  ),
                  const SizedBox(height: 8),

                  // Optional Scope (Device + Host Pattern)
                  Text(
                    tr('networkProxy.throttleScopeSection'),
                    style: const TextStyle(
                      fontWeight: FontWeight.w600,
                      fontSize: 12.5,
                    ),
                  ),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<String>(
                    key: const ValueKey('throttle_target_client_dropdown'),
                    initialValue: _targetClientId,
                    isExpanded: true,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.throttleScopeClient'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                    items: dropdownItems
                        .map(
                          (opt) => DropdownMenuItem<String>(
                            value: opt.id,
                            child: Text(
                              opt.label,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        )
                        .toList(),
                    onChanged: (val) {
                      setState(() => _targetClientId = val ?? '');
                    },
                  ),
                  const SizedBox(height: 10),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ChoiceChip(
                        key: const ValueKey('throttle_host_mode_include'),
                        label: Text(
                          tr('networkProxy.throttleScopeHostModeInclude'),
                        ),
                        selected: _hostMode != 'exclude',
                        onSelected: (_) {
                          setState(() => _hostMode = 'include');
                        },
                        visualDensity: VisualDensity.compact,
                      ),
                      ChoiceChip(
                        key: const ValueKey('throttle_host_mode_exclude'),
                        label: Text(
                          tr('networkProxy.throttleScopeHostModeExclude'),
                        ),
                        selected: _hostMode == 'exclude',
                        onSelected: (_) {
                          setState(() => _hostMode = 'exclude');
                        },
                        visualDensity: VisualDensity.compact,
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    key: const ValueKey('throttle_host_pattern_field'),
                    controller: _hostPatternCtrl,
                    decoration: InputDecoration(
                      labelText: tr('networkProxy.throttleScopeHost'),
                      hintText: tr('networkProxy.throttleScopeHostHint'),
                      border: const OutlineInputBorder(),
                      isDense: true,
                    ),
                  ),

                  if (_validationError != null) ...[
                    const SizedBox(height: 10),
                    Text(
                      _validationError!,
                      style: TextStyle(
                        color: semantic.danger,
                        fontSize: 12,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: Text(tr('networkProxy.cancel')),
            ),
            if (widget.initialProfile.enabled)
              TextButton(
                onPressed: () => _submit(forceDisable: true),
                style: TextButton.styleFrom(foregroundColor: semantic.danger),
                child: Text(tr('networkProxy.throttleDisableNow')),
              ),
            ElevatedButton(
              key: const ValueKey('proxy_throttle_apply_btn'),
              onPressed: () => _submit(),
              child: Text(tr('networkProxy.throttleApply')),
            ),
          ],
        );
      },
    );
  }
}

class _PresetNameDialog extends StatefulWidget {
  const _PresetNameDialog();

  @override
  State<_PresetNameDialog> createState() => _PresetNameDialogState();
}

class _PresetNameDialogState extends State<_PresetNameDialog> {
  final TextEditingController _ctrl = TextEditingController();

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(tr('networkProxy.throttleCustomPresetNameTitle')),
      content: TextField(
        key: const ValueKey('throttle_custom_preset_name_field'),
        controller: _ctrl,
        autofocus: true,
        decoration: InputDecoration(
          hintText: tr('networkProxy.throttleCustomPresetNameHint'),
          border: const OutlineInputBorder(),
          isDense: true,
        ),
        onSubmitted: (val) => Navigator.pop(context, val.trim()),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(tr('networkProxy.cancel')),
        ),
        ElevatedButton(
          key: const ValueKey('throttle_custom_preset_save_confirm_btn'),
          onPressed: () => Navigator.pop(context, _ctrl.text.trim()),
          child: Text(tr('networkProxy.throttleSaveCustomPreset')),
        ),
      ],
    );
  }
}
