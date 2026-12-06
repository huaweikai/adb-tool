import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../design/design_tokens.dart';
import '../mixins/device_reconnect_mixin.dart';
import '../db/database.dart';
import '../models/device.dart';
import '../services/api_client.dart';
import '../i18n.dart';
import '../providers/locale_provider.dart';
import '../providers/device_provider.dart';
import '../providers/clipboard_history_provider.dart';
import '../widgets/empty_state.dart';
import '../widgets/offline_guard.dart';
import '../widgets/page_header_bar.dart';

class ClipboardScreen extends StatefulWidget {
  const ClipboardScreen({super.key});

  @override
  State<ClipboardScreen> createState() => _ClipboardScreenState();
}

class _ClipboardScreenState extends State<ClipboardScreen>
    with DeviceReconnectMixin<ClipboardScreen> {
  /// Stable device identity (ro.serialno) — what the screen is
  /// "about". Survives wireless reconnects. Handed directly to
  /// `ApiClient`; the API boundary resolves it to the current
  /// adb address on demand.
  String? get _selectedSerial => context.read<DeviceSerialScope>().serial;

  final TextEditingController _textCtrl = TextEditingController();
  final FocusNode _focusNode = FocusNode();
  bool _helperInstalled = false;
  bool _checkingInstalled = true;
  bool _sending = false;
  bool _installing = false;
  bool _uninstalling = false;
  String? _status;
  bool _success = false;

  @override
  void initState() {
    super.initState();
    _checkInstalled();
  }

  // ── DeviceReconnectMixin 实现 ─────────────────────────────────

  @override
  String? get reconnectSerial => _selectedSerial;

  @override
  void onDeviceReconnected() {
    if (!_helperInstalled && !_checkingInstalled) {
      _checkInstalled();
    }
  }

  @override
  void dispose() {
    _textCtrl.dispose();
    _focusNode.dispose();
    super.dispose();
  }

  Future<void> _checkInstalled() async {
    if (_selectedSerial == null) {
      setState(() {
        _checkingInstalled = false;
        _helperInstalled = false;
      });
      return;
    }
    setState(() => _checkingInstalled = true);
    try {
      final installed = await context
          .read<ApiClient>()
          .checkClipboardInstalled(_selectedSerial!);
      if (!mounted) return;
      setState(() {
        _helperInstalled = installed;
        _checkingInstalled = false;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _helperInstalled = false;
        _checkingInstalled = false;
      });
    }
  }

  Future<bool> _ensureInstalled() async {
    if (_helperInstalled) return true;
    final stable = _selectedSerial;
    if (stable == null) return false;

    setState(() {
      _installing = true;
      _status = tr('installing');
    });

    try {
      await context.read<ApiClient>().installClipboardHelper(stable);
      if (!mounted) return false;
      setState(() {
        _helperInstalled = true;
        _installing = false;
        _status = null;
      });
      return true;
    } catch (e) {
      if (!mounted) return false;
      setState(() {
        _installing = false;
        _status = '${tr('installFailed')}: ${e.toString()}';
        _success = false;
      });
      return false;
    }
  }

  Future<void> _sendToClipboard() async {
    final text = _textCtrl.text;
    if (text.isEmpty) return;
    final stable = _selectedSerial;
    if (stable == null) return;

    final installed = await _ensureInstalled();
    if (!installed || !mounted) return;

    setState(() {
      _sending = true;
      _status = null;
    });

    try {
      await context.read<ApiClient>().sendClipboard(stable, text);
      if (!mounted) return;
      // Persist to history (DB-backed). Dedup + favorite-preserve is
      // handled inside the DAO; we just fire and forget.
      await context.read<ClipboardHistoryProvider>().recordSent(text);
      if (!mounted) return;
      setState(() {
        _sending = false;
        _status = tr('sentToClipboard');
        _success = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _sending = false;
        _status = '${tr('sendFailed')}: ${e.toString()}';
        _success = false;
      });
    }
  }

  Future<void> _uninstallHelper() async {
    final stable = _selectedSerial;
    if (stable == null) return;

    setState(() {
      _uninstalling = true;
      _status = null;
    });

    try {
      await context.read<ApiClient>().uninstallClipboardHelper(stable);
      if (!mounted) return;
      setState(() {
        _helperInstalled = false;
        _uninstalling = false;
        _status = tr('uninstalled');
        _success = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _uninstalling = false;
        _status = '${tr('uninstallFailed')}: ${e.toString()}';
        _success = false;
      });
    }
  }

  void _clearInput() {
    _textCtrl.clear();
    _focusNode.requestFocus();
  }

  void _useHistory(String text) {
    _textCtrl.text = text;
    _textCtrl.selection = TextSelection.fromPosition(
      TextPosition(offset: text.length),
    );
    _focusNode.requestFocus();
  }

  Future<void> _toggleFavorite(SentClipboardEntryData item) async {
    await context.read<ClipboardHistoryProvider>().toggleFavorite(item.id);
  }

  @override
  Widget build(BuildContext context) {
    context.watch<DeviceSerialScope>();
    context.watch<LocaleProvider>();
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    final entries =
        context.select<ClipboardHistoryProvider, List<SentClipboardEntryData>>(
            (p) => p.entries);

    if (_selectedSerial == null) {
      return EmptyState(
        icon: Icons.content_paste_outlined,
        title: tr('sendToDeviceClipboard'),
        subtitle: tr('selectDevice'),
      );
    }

    // Watch device connection so the input card / buttons reflect the
    // disabled state when the device goes offline mid-edit. `select`
    // narrows to this device's connection bool so the screen doesn't
    // rebuild on every 5s DeviceProvider poll when state is unchanged.
    // Read the serial outside the selector callback — calling
    // context.read inside a select callback is forbidden by Provider.
    final serial = _selectedSerial!;
    final isIos = Device.isIosIdentity(serial);
    final isOnline = context
        .select<DeviceProvider, bool>((p) => p.isDeviceConnected(serial));
    final isIosWifi = isIos &&
        context.select<DeviceProvider, bool>(
          (p) =>
              p.devices
                  .where((d) => d.matchesIdentity(serial))
                  .firstOrNull
                  ?.transport ==
              'wifi',
        );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        OfflineBanner(serial: serial),
        PageHeaderBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.content_paste,
                  size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: AppSpacing.sm),
              Text(
                tr('sendToDeviceClipboard'),
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ],
          ),
          children: [
            if (isIos)
              StatusPill(
                label: tr('clipboardIosRequirementBadge'),
                color: isIosWifi ? semantic.warning : semantic.info,
                icon: isIosWifi ? Icons.wifi_off : Icons.usb,
              )
            else
              _buildServiceStatus(theme, semantic),
          ],
        ),
        Expanded(
          child: CustomScrollView(
            slivers: [
              if (isIos)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 20, 0),
                  sliver: SliverToBoxAdapter(
                    child: _buildIosNotice(theme, semantic, isWifi: isIosWifi),
                  ),
                ),
              SliverPadding(
                padding: EdgeInsets.fromLTRB(20, isIos ? 12 : 16, 20, 0),
                sliver: SliverToBoxAdapter(
                  child: _buildInputCard(theme, semantic,
                      isOnline: isOnline && !isIosWifi),
                ),
              ),
              SliverPadding(
                padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                sliver: SliverToBoxAdapter(
                  child: _buildButtonsAndStatus(theme, semantic,
                      isOnline: isOnline, isIosWifi: isIosWifi),
                ),
              ),
              if (entries.isNotEmpty)
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
                  sliver: SliverToBoxAdapter(
                    child: _buildSentHistory(theme, semantic, entries),
                  ),
                ),
              const SliverPadding(padding: EdgeInsets.only(bottom: 20)),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildIosNotice(ThemeData theme, AppSemanticColors semantic,
      {required bool isWifi}) {
    final accent = isWifi ? semantic.warning : semantic.info;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: accent.withValues(alpha: 0.1),
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: accent.withValues(alpha: 0.4)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            isWifi ? Icons.warning_amber_rounded : Icons.info_outline,
            size: 18,
            color: accent,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (isWifi) ...[
                  Text(
                    tr('clipboardIosWifiTitle'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: accent,
                    ),
                  ),
                  const SizedBox(height: 2),
                ],
                Text(
                  isWifi
                      ? tr('clipboardIosWifiBody')
                      : tr('clipboardIosRequirementHint'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurface,
                    height: 1.4,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildServiceStatus(ThemeData theme, AppSemanticColors semantic) {
    if (_checkingInstalled) {
      return Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          const SizedBox(
            width: 12,
            height: 12,
            child: CircularProgressIndicator(strokeWidth: 2),
          ),
          const SizedBox(width: 6),
          Text(tr('checking'),
              style: TextStyle(
                  fontSize: 11, color: theme.colorScheme.onSurfaceVariant)),
        ],
      );
    }
    if (_helperInstalled) {
      return StatusPill(
        label: tr('installed'),
        color: semantic.success,
        icon: Icons.check_circle,
      );
    }
    return StatusPill(
      label: tr('notInstalledHint'),
      color: semantic.warning,
      icon: Icons.warning_amber,
    );
  }

  Widget _buildInputCard(ThemeData theme, AppSemanticColors semantic,
      {required bool isOnline}) {
    final busy = _sending || _installing;
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(tr('clipboardInputHint'),
                    style: TextStyle(
                        fontSize: 11,
                        color: theme.colorScheme.onSurfaceVariant)),
                const Spacer(),
                ValueListenableBuilder(
                  valueListenable: _textCtrl,
                  builder: (context, TextEditingValue value, _) {
                    if (value.text.isEmpty) return const SizedBox.shrink();
                    return InkWell(
                      borderRadius: BorderRadius.circular(4),
                      onTap: (busy || !isOnline) ? null : _clearInput,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                            horizontal: 6, vertical: 2),
                        child: Text(tr('clearInput'),
                            style: TextStyle(
                                fontSize: 11,
                                color: theme.colorScheme.primary)),
                      ),
                    );
                  },
                ),
              ],
            ),
            const SizedBox(height: 8),
            ConstrainedBox(
              constraints: const BoxConstraints(maxHeight: 180),
              child: TextField(
                controller: _textCtrl,
                focusNode: _focusNode,
                maxLines: null,
                readOnly: busy || !isOnline,
                textAlignVertical: TextAlignVertical.top,
                decoration: InputDecoration(
                  hintText: tr('clipboardInputHint'),
                  isDense: true,
                  contentPadding: const EdgeInsets.all(12),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide(color: semantic.borderSubtle),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide(color: semantic.borderSubtle),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(AppRadius.md),
                    borderSide: BorderSide(
                        color: theme.colorScheme.primary, width: 1.5),
                  ),
                ),
                style: const TextStyle(fontSize: 13),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildButtonsAndStatus(ThemeData theme, AppSemanticColors semantic,
      {required bool isOnline, bool isIosWifi = false}) {
    final statusColor = _success ? semantic.success : semantic.danger;
    return Padding(
      padding: const EdgeInsets.only(top: 12),
      child: Row(
        children: [
          Tooltip(
            message: isIosWifi ? tr('clipboardIosWifiTitle') : '',
            child: FilledButton.icon(
              onPressed: (_sending || _installing || !isOnline || isIosWifi)
                  ? null
                  : _sendToClipboard,
              icon: (_sending || _installing)
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                          strokeWidth: 2, color: Colors.white),
                    )
                  : const Icon(Icons.send, size: 16),
              label: Text(_installing
                  ? tr('installingText')
                  : (_sending ? tr('sending') : tr('sendToClipboard'))),
              style: FilledButton.styleFrom(
                padding:
                    const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                textStyle: const TextStyle(fontSize: 12),
              ),
            ),
          ),
          const SizedBox(width: 8),
          if (_helperInstalled &&
              !(_selectedSerial != null &&
                  Device.isIosIdentity(_selectedSerial!)))
            OutlinedButton.icon(
              onPressed: (_uninstalling || !isOnline) ? null : _uninstallHelper,
              icon: _uninstalling
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                      ),
                    )
                  : const Icon(Icons.delete_outline, size: 16),
              label: Text(
                  _uninstalling ? tr('uninstalling') : tr('uninstallService')),
              style: OutlinedButton.styleFrom(
                foregroundColor: semantic.danger,
                side: BorderSide(
                    color: semantic.danger.withValues(alpha: 0.6)),
                padding:
                    const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
                textStyle: const TextStyle(fontSize: 12),
              ),
            ),
          if (_status != null) ...[
            const SizedBox(width: 12),
            Flexible(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(
                    _success ? Icons.check_circle : Icons.error,
                    size: 16,
                    color: statusColor,
                  ),
                  const SizedBox(width: 4),
                  Flexible(
                    child: Text(
                      _status!,
                      style: TextStyle(
                        fontSize: 12,
                        color: statusColor,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildSentHistory(
      ThemeData theme, AppSemanticColors semantic,
      List<SentClipboardEntryData> entries) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.history, size: 16),
                const SizedBox(width: 6),
                Text(tr('history'),
                    style: theme.textTheme.titleSmall
                        ?.copyWith(fontWeight: FontWeight.w600)),
                const Spacer(),
                Flexible(
                  child: Text(tr('historyTapHint'),
                      textAlign: TextAlign.right,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                          fontSize: 10,
                          color: theme.colorScheme.onSurfaceVariant)),
                ),
              ],
            ),
            const SizedBox(height: 8),
            ...entries
                .take(10)
                .map((item) => _buildHistoryItem(theme, semantic, item)),
          ],
        ),
      ),
    );
  }

  Widget _buildHistoryItem(ThemeData theme, AppSemanticColors semantic,
      SentClipboardEntryData item) {
    final time = item.sentAt;
    final timeStr =
        '${time.hour.toString().padLeft(2, '0')}:${time.minute.toString().padLeft(2, '0')}:${time.second.toString().padLeft(2, '0')}';
    return InkWell(
      borderRadius: BorderRadius.circular(6),
      onTap: () => _useHistory(item.content),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6, horizontal: 4),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SizedBox(
              width: 56,
              child: Text(
                timeStr,
                style: TextStyle(
                  fontSize: 10.5,
                  color: theme.colorScheme.onSurfaceVariant,
                  fontFamily: AppFontFamily.mono,
                  fontFamilyFallback: AppFontFamily.monoFallback,
                ),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                item.content,
                style: const TextStyle(fontSize: 12),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 6),
            Tooltip(
              message: item.favorite
                  ? tr('clipboardUnfavorite')
                  : tr('clipboardFavorite'),
              child: InkWell(
                borderRadius: BorderRadius.circular(16),
                onTap: () => _toggleFavorite(item),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Icon(
                    item.favorite ? Icons.star : Icons.star_border,
                    size: 18,
                    color: item.favorite
                        ? semantic.warning
                        : theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
