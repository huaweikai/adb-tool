// Settings hub — global page for cross-cutting app preferences.
// Replaces the previous "录屏设置" sidebar entry (which was just
// the recording method picker); now houses three sections:
//
//   * 录屏 (Recording) — adb / scrcpy method picker. The scrcpy
//     sandbox directory is owned by the backend; no UI for it.
//   * 缓存 (Cache) — "清理所有 adb-tool 缓存" lifted from
//     EmulatorSettingsScreen (the only entry point on that page
//     that wasn't emulator-specific). Pops the existing
//     CleanupCacheDialog.
//   * 关于 (About) — app version and third-party open source
//     attributions (bundled tools, Go backend, Flutter packages,
//     plus Flutter's full license viewer).
//
// Layout: PageHeaderBar + SingleChildScrollView of sectioned Cards,
// matching EmulatorSettingsScreen's shape so the two settings pages
// feel like siblings.
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/link.dart';

import '../i18n.dart';
import '../providers/locale_provider.dart';
import '../design/cards.dart';
import '../design/design_tokens.dart';
import '../widgets/cleanup_cache_dialog.dart';
import '../widgets/page_header_bar.dart';
import '../widgets/recording_settings_section.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    context.watch<LocaleProvider>();
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        PageHeaderBar(
          title: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.settings_outlined,
                  size: 18, color: theme.colorScheme.primary),
              const SizedBox(width: AppSpacing.sm),
              Text(
                tr('settings.title'),
                style: theme.textTheme.titleSmall
                    ?.copyWith(fontWeight: FontWeight.w600),
              ),
            ],
          ),
          children: const [],
        ),
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _SectionHeader(
                  icon: Icons.fiber_manual_record,
                  label: tr('settings.sectionRecording'),
                ),
                const SizedBox(height: 12),
                const RecordingSettingsSection(),
                const SizedBox(height: 24),
                _SectionHeader(
                  icon: Icons.cleaning_services,
                  label: tr('settings.sectionCache'),
                ),
                const SizedBox(height: AppSpacing.sm),
                SettingCard(
                  icon: Icons.delete_sweep_outlined,
                  title: tr('settings.cache.cleanup'),
                  description: tr('settings.cache.cleanupDesc'),
                  actionLabel: tr('settings.cache.cleanupButton'),
                  onAction: () => showCleanupCacheDialog(context),
                ),
                const SizedBox(height: AppSpacing.xl),
                _SectionHeader(
                  icon: Icons.info_outline,
                  label: tr('settings.sectionAbout'),
                ),
                const SizedBox(height: 8),
                const _AboutSection(),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

class _SectionHeader extends StatelessWidget {
  final IconData icon;
  final String label;
  const _SectionHeader({required this.icon, required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Row(
      children: [
        Icon(icon, size: 18, color: theme.colorScheme.primary),
        const SizedBox(width: 8),
        Text(
          label,
          style: theme.textTheme.titleMedium
              ?.copyWith(fontWeight: FontWeight.w600),
        ),
      ],
    );
  }
}

class _ThirdPartyNotice {
  final String name;
  final String license;
  final Uri uri;
  final String? descKey;
  final bool copyleft;

  const _ThirdPartyNotice({
    required this.name,
    required this.license,
    required this.uri,
    this.descKey,
    this.copyleft = false,
  });
}

final List<_ThirdPartyNotice> _bundledNotices = [
  _ThirdPartyNotice(
    name: 'Android SDK Platform-Tools (adb)',
    license: 'Apache-2.0',
    uri: Uri.https('developer.android.com', '/tools/releases/platform-tools'),
    descKey: 'settings.about.adb',
  ),
  _ThirdPartyNotice(
    name: 'scrcpy',
    license: 'Apache-2.0 / LGPL-2.1+',
    uri: Uri.https('github.com', '/Genymobile/scrcpy'),
    descKey: 'settings.about.scrcpy',
    copyleft: true,
  ),
  _ThirdPartyNotice(
    name: 'pymobiledevice3',
    license: 'GPL-3.0-or-later',
    uri: Uri.https('github.com', '/doronz88/pymobiledevice3'),
    descKey: 'settings.about.pymobiledevice3',
    copyleft: true,
  ),
  _ThirdPartyNotice(
    name: 'CPython',
    license: 'PSF-2.0',
    uri: Uri.https('www.python.org', '/'),
    descKey: 'settings.about.cpython',
  ),
  _ThirdPartyNotice(
    name: 'SQLite',
    license: 'Public Domain',
    uri: Uri.https('www.sqlite.org', '/'),
    descKey: 'settings.about.sqlite',
  ),
];

final List<_ThirdPartyNotice> _goBackendNotices = [
  _ThirdPartyNotice(
    name: 'go-mitmproxy',
    license: 'MIT',
    uri: Uri.https('github.com', '/lqqyt2423/go-mitmproxy'),
    descKey: 'settings.about.goMitmproxy',
  ),
  _ThirdPartyNotice(
    name: 'gorilla/websocket',
    license: 'BSD-2-Clause',
    uri: Uri.https('github.com', '/gorilla/websocket'),
    descKey: 'settings.about.gorillaWebsocket',
  ),
  _ThirdPartyNotice(
    name: 'google/uuid',
    license: 'BSD-3-Clause',
    uri: Uri.https('github.com', '/google/uuid'),
    descKey: 'settings.about.googleUuid',
  ),
  _ThirdPartyNotice(
    name: 'sirupsen/logrus',
    license: 'MIT',
    uri: Uri.https('github.com', '/sirupsen/logrus'),
    descKey: 'settings.about.logrus',
  ),
];

final List<_ThirdPartyNotice> _flutterNotices = [
  _ThirdPartyNotice(
    name: 'Flutter SDK',
    license: 'BSD-3-Clause',
    uri: Uri.https('flutter.dev', '/'),
  ),
  _ThirdPartyNotice(
    name: 'dio',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/dio'),
  ),
  _ThirdPartyNotice(
    name: 'web_socket_channel',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/web_socket_channel'),
  ),
  _ThirdPartyNotice(
    name: 'provider',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/provider'),
  ),
  _ThirdPartyNotice(
    name: 'get_it',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/get_it'),
  ),
  _ThirdPartyNotice(
    name: 'drift',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/drift'),
  ),
  _ThirdPartyNotice(
    name: 'sqlite3_flutter_libs',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/sqlite3_flutter_libs'),
  ),
  _ThirdPartyNotice(
    name: 'pro_image_editor',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/pro_image_editor'),
  ),
  _ThirdPartyNotice(
    name: 'archive',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/archive'),
  ),
  _ThirdPartyNotice(
    name: 'flutter_staggered_grid_view',
    license: 'MIT',
    uri: Uri.https('pub.dev', '/packages/flutter_staggered_grid_view'),
  ),
  _ThirdPartyNotice(
    name: 'flutter_typeahead',
    license: 'BSD-2-Clause',
    uri: Uri.https('pub.dev', '/packages/flutter_typeahead'),
  ),
  _ThirdPartyNotice(
    name: 'file_selector',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/file_selector'),
  ),
  _ThirdPartyNotice(
    name: 'shared_preferences',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/shared_preferences'),
  ),
  _ThirdPartyNotice(
    name: 'path_provider',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/path_provider'),
  ),
  _ThirdPartyNotice(
    name: 'url_launcher',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/url_launcher'),
  ),
  _ThirdPartyNotice(
    name: 'cross_file',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/cross_file'),
  ),
  _ThirdPartyNotice(
    name: 'path',
    license: 'BSD-3-Clause',
    uri: Uri.https('pub.dev', '/packages/path'),
  ),
];

class _AboutSection extends StatelessWidget {
  const _AboutSection();

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final semantic = AppSemanticColors.of(context);
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(Icons.adb, color: theme.colorScheme.primary),
                const SizedBox(width: 8),
                Text(
                  tr('settings.about.appName'),
                  style: theme.textTheme.titleSmall
                      ?.copyWith(fontWeight: FontWeight.w600),
                ),
              ],
            ),
            const SizedBox(height: 8),
            _AboutRow(
              label: tr('settings.about.version'),
              value: kAppVersion,
            ),
            _AboutRow(
              label: tr('settings.about.build'),
              value: kAppBuild,
            ),
            const SizedBox(height: 4),
            Text(
              tr('settings.about.copyright'),
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
            const Divider(height: 28),
            SizedBox(
              width: double.infinity,
              child: Wrap(
                spacing: 12,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                alignment: WrapAlignment.spaceBetween,
                children: [
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        tr('settings.about.thirdParty'),
                        style: theme.textTheme.titleSmall
                            ?.copyWith(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        tr('settings.about.thirdPartySubtitle'),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                  OutlinedButton.icon(
                    icon: const Icon(Icons.description_outlined, size: 16),
                    label: Text(tr('settings.about.viewAllLicenses')),
                    onPressed: () => showLicensePage(
                      context: context,
                      applicationName: tr('settings.about.appName'),
                      applicationVersion: '$kAppVersion ($kAppBuild)',
                      applicationLegalese: tr('settings.about.copyright'),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: 16),
            _NoticeGroupLabel(label: tr('settings.about.groupBundled')),
            const SizedBox(height: 8),
            _DetailedNoticeList(notices: _bundledNotices, semantic: semantic),
            const SizedBox(height: 16),
            _NoticeGroupLabel(label: tr('settings.about.groupGo')),
            const SizedBox(height: 8),
            _DetailedNoticeList(notices: _goBackendNotices, semantic: semantic),
            const SizedBox(height: 16),
            _NoticeGroupLabel(label: tr('settings.about.groupFlutter')),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final notice in _flutterNotices)
                  _CompactNoticeChip(notice: notice, semantic: semantic),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _NoticeGroupLabel extends StatelessWidget {
  final String label;
  const _NoticeGroupLabel({required this.label});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      label,
      style: theme.textTheme.labelMedium?.copyWith(
        fontWeight: FontWeight.w600,
        color: theme.colorScheme.onSurfaceVariant,
      ),
    );
  }
}

class _DetailedNoticeList extends StatelessWidget {
  final List<_ThirdPartyNotice> notices;
  final AppSemanticColors semantic;

  const _DetailedNoticeList({
    required this.notices,
    required this.semantic,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      decoration: BoxDecoration(
        color: semantic.surfaceElevated,
        borderRadius: BorderRadius.circular(AppRadius.md),
        border: Border.all(color: semantic.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < notices.length; i++) ...[
            if (i > 0) Divider(height: 1, color: semantic.borderSubtle),
            _DetailedNoticeRow(notice: notices[i], semantic: semantic, theme: theme),
          ],
        ],
      ),
    );
  }
}

class _DetailedNoticeRow extends StatelessWidget {
  final _ThirdPartyNotice notice;
  final AppSemanticColors semantic;
  final ThemeData theme;

  const _DetailedNoticeRow({
    required this.notice,
    required this.semantic,
    required this.theme,
  });

  @override
  Widget build(BuildContext context) {
    final pillColor = notice.copyleft ? semantic.warning : semantic.info;
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 6,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Link(
                uri: notice.uri,
                target: LinkTarget.blank,
                builder: (context, followLink) => InkWell(
                  onTap: followLink,
                  borderRadius: BorderRadius.circular(AppRadius.sm),
                  child: Padding(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 2, vertical: 1),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Text(
                          notice.name,
                          style: theme.textTheme.bodyMedium?.copyWith(
                            fontWeight: FontWeight.w600,
                            color: theme.colorScheme.primary,
                          ),
                        ),
                        const SizedBox(width: 4),
                        Icon(
                          Icons.open_in_new,
                          size: 13,
                          color: theme.colorScheme.primary,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
              StatusPill(label: notice.license, color: pillColor),
            ],
          ),
          if (notice.descKey != null) ...[
            const SizedBox(height: 4),
            Text(
              tr(notice.descKey!),
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _CompactNoticeChip extends StatelessWidget {
  final _ThirdPartyNotice notice;
  final AppSemanticColors semantic;

  const _CompactNoticeChip({
    required this.notice,
    required this.semantic,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Link(
      uri: notice.uri,
      target: LinkTarget.blank,
      builder: (context, followLink) => InkWell(
        onTap: followLink,
        borderRadius: BorderRadius.circular(AppRadius.sm),
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: semantic.surfaceElevated,
            borderRadius: BorderRadius.circular(AppRadius.sm),
            border: Border.all(color: semantic.borderSubtle),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                notice.name,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: AppFontFamily.mono,
                  fontWeight: FontWeight.w600,
                  color: theme.colorScheme.onSurface,
                ),
              ),
              const SizedBox(width: 6),
              Text(
                notice.license,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 4),
              Icon(
                Icons.open_in_new,
                size: 11,
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _AboutRow extends StatelessWidget {
  final String label;
  final String value;
  const _AboutRow({required this.label, required this.value});

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 2),
      child: Row(
        children: [
          SizedBox(
            width: 80,
            child: Text(
              label,
              style: theme.textTheme.bodySmall
                  ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
          Expanded(
            child: Text(
              value,
              style: theme.textTheme.bodySmall?.copyWith(
                fontFamily: AppFontFamily.mono,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

const String kAppVersion =
    String.fromEnvironment('APP_VERSION', defaultValue: 'dev');
const String kAppBuild =
    String.fromEnvironment('APP_BUILD', defaultValue: '0');
