// Shared session-preview widgets used by both the hub's history preview
// and the active session's right panel. Kept in their own file so both
// screens can render the same look without duplication.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../design/design_tokens.dart';
import '../../i18n.dart';
import '../../models/test_session.dart';
import '../../utils/time_formatters.dart';
import '../../widgets/page_header_bar.dart';

AppSemanticColors _semanticFromTheme(ThemeData theme) {
  return theme.extension<AppSemanticColors>() ??
      (theme.brightness == Brightness.dark
          ? AppSemanticColors.dark
          : AppSemanticColors.light);
}

Widget previewSectionTitle(ThemeData theme, String title) {
  return Padding(
    padding: const EdgeInsets.only(bottom: 8),
    child: Text(
      title,
      style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w600),
    ),
  );
}

Widget previewInfoCard(ThemeData theme, List<Widget> children) {
  final semantic = _semanticFromTheme(theme);
  return Container(
    padding: const EdgeInsets.all(12),
    decoration: BoxDecoration(
      color: semantic.surfaceElevated,
      borderRadius: BorderRadius.circular(AppRadius.lg),
      border: Border.all(color: semantic.borderSubtle),
    ),
    child: Column(children: children),
  );
}

Widget previewKv(BuildContext ctx, String label, String value,
    {bool mono = false}) {
  return Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SizedBox(
          width: 90,
          child: Text(
            label,
            style: TextStyle(
              fontSize: 12,
              color: Theme.of(ctx).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        Expanded(
          child: Text(
            value,
            style: TextStyle(
              fontSize: 12,
              fontFamily: mono ? AppFontFamily.mono : null,
            ),
          ),
        ),
      ],
    ),
  );
}

Widget previewPlanItem(
  ThemeData theme,
  TestSessionPlanItem item, {
  VoidCallback? onStatusChange,
}) {
  final semantic = _semanticFromTheme(theme);
  return Card(
    elevation: 0,
    margin: const EdgeInsets.only(bottom: 6),
    color: semantic.surfaceElevated,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.md),
      side: BorderSide(color: semantic.borderSubtle),
    ),
    child: InkWell(
      onTap: onStatusChange,
      borderRadius: BorderRadius.circular(AppRadius.md),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            planStatusIcon(item.status, theme: theme),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (item.flowName.isNotEmpty)
                    Text(
                      item.flowName,
                      style: TextStyle(
                        fontSize: 11,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  Text(
                    item.step,
                    style: const TextStyle(
                      fontWeight: FontWeight.w500,
                      fontSize: 13,
                    ),
                  ),
                  if (item.message.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        item.message,
                        style: TextStyle(
                          fontSize: 12,
                          color: semantic.danger,
                        ),
                      ),
                    ),
                ],
              ),
            ),
            if (onStatusChange != null)
              Icon(
                Icons.chevron_right,
                size: 16,
                color: theme.colorScheme.onSurfaceVariant,
              ),
          ],
        ),
      ),
    ),
  );
}

Widget planStatusIcon(TestSessionPlanStatus status, {ThemeData? theme}) {
  final semantic =
      theme != null ? _semanticFromTheme(theme) : AppSemanticColors.dark;
  return Icon(
    switch (status) {
      TestSessionPlanStatus.pending => Icons.radio_button_unchecked,
      TestSessionPlanStatus.passed => Icons.check_circle,
      TestSessionPlanStatus.failed => Icons.cancel,
    },
    size: 16,
    color: switch (status) {
      TestSessionPlanStatus.pending =>
        theme?.colorScheme.onSurfaceVariant ?? const Color(0xFF8B949E),
      TestSessionPlanStatus.passed => semantic.success,
      TestSessionPlanStatus.failed => semantic.danger,
    },
  );
}

Widget previewIssueItem(ThemeData theme, TestSessionIssue issue) {
  final semantic = _semanticFromTheme(theme);
  final sevColor = severityColor(issue.severity, theme: theme);
  return Card(
    elevation: 0,
    margin: const EdgeInsets.only(bottom: 6),
    color: semantic.surfaceElevated,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.md),
      side: BorderSide(color: semantic.borderSubtle),
    ),
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              StatusPill(
                label: severityLabel(issue.severity),
                color: sevColor,
              ),
              Text(
                issue.title,
                style: const TextStyle(
                  fontWeight: FontWeight.w600,
                  fontSize: 13,
                ),
              ),
            ],
          ),
          if (issue.actual.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(issue.actual, style: const TextStyle(fontSize: 12)),
          ],
          const SizedBox(height: 4),
          Text(
            fmtDateTime(issue.createdAt),
            style: TextStyle(
              fontSize: 11,
              fontFamily: AppFontFamily.mono,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    ),
  );
}

Widget previewNoteItem(ThemeData theme, TestSessionNote note) {
  final semantic = _semanticFromTheme(theme);
  return Card(
    elevation: 0,
    margin: const EdgeInsets.only(bottom: 6),
    color: semantic.surfaceElevated,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.md),
      side: BorderSide(color: semantic.borderSubtle),
    ),
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            fmtDateTime(note.createdAt),
            style: TextStyle(
              fontSize: 11,
              fontFamily: AppFontFamily.mono,
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 4),
          Text(note.content),
        ],
      ),
    ),
  );
}

Widget previewArtifactItem(
  ThemeData theme,
  TestSessionArtifact a, {
  String? sessionId,
  void Function(String absolutePath)? onTap,
}) {
  final semantic = _semanticFromTheme(theme);
  return Card(
    elevation: 0,
    margin: const EdgeInsets.only(bottom: 6),
    color: semantic.surfaceElevated,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(AppRadius.md),
      side: BorderSide(color: semantic.borderSubtle),
    ),
    child: InkWell(
      borderRadius: BorderRadius.circular(AppRadius.md),
      onTap: () async {
        final relativePath = a.path;
        if (relativePath.isEmpty) return;

        try {
          String absolutePath;
          if (sessionId != null && p.isRelative(relativePath)) {
            final appSupport = await getApplicationSupportDirectory();
            absolutePath =
                p.join(appSupport.path, '.session_artifacts', relativePath);
          } else {
            absolutePath = relativePath;
          }

          if (onTap != null) {
            onTap(absolutePath);
          } else {
            await openFileWithSystemApp(absolutePath);
          }
        } catch (e) {
          debugPrint('Failed to open file: $e');
        }
      },
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Row(
          children: [
            Icon(
              artifactIcon(a.kind),
              size: 16,
              color: theme.colorScheme.primary,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    a.name,
                    style:
                        TextStyle(fontSize: 12, fontFamily: AppFontFamily.mono),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (a.size > 0) ...[
                    const SizedBox(height: 2),
                    Text(
                      fmtBytes(a.size),
                      style: TextStyle(
                        fontSize: 11,
                        fontFamily: AppFontFamily.mono,
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

IconData artifactIcon(TestSessionArtifactKind k) => switch (k) {
      TestSessionArtifactKind.screenshot => Icons.image,
      TestSessionArtifactKind.video => Icons.videocam,
      TestSessionArtifactKind.log => Icons.list_alt,
      TestSessionArtifactKind.report => Icons.description,
    };

Color severityColor(TestSessionIssueSeverity s, {ThemeData? theme}) {
  final semantic =
      theme != null ? _semanticFromTheme(theme) : AppSemanticColors.dark;
  return switch (s) {
    TestSessionIssueSeverity.blocker => semantic.danger,
    TestSessionIssueSeverity.major => semantic.warning,
    TestSessionIssueSeverity.normal => semantic.info,
    TestSessionIssueSeverity.minor =>
      theme?.colorScheme.onSurfaceVariant ?? const Color(0xFF8B949E),
  };
}

String severityLabel(TestSessionIssueSeverity s) => switch (s) {
      TestSessionIssueSeverity.blocker => tr('issueSeverityBlocker'),
      TestSessionIssueSeverity.major => tr('issueSeverityMajor'),
      TestSessionIssueSeverity.normal => tr('issueSeverityNormal'),
      TestSessionIssueSeverity.minor => tr('issueSeverityMinor'),
    };

String formatElapsedDuration(Duration d) {
  final h = d.inHours, m = d.inMinutes % 60, s = d.inSeconds % 60;
  if (h > 0) return '${h}h ${m}m ${s}s';
  return '${m}m ${s}s';
}

Future<void> openFileWithSystemApp(String filePath) async {
  String executable;
  List<String> arguments;

  if (Platform.isMacOS) {
    executable = 'open';
    arguments = [filePath];
  } else if (Platform.isLinux) {
    executable = 'xdg-open';
    arguments = [filePath];
  } else if (Platform.isWindows) {
    executable = 'cmd';
    arguments = ['/c', 'start', '', filePath];
  } else {
    throw UnsupportedError('Unsupported platform');
  }

  await Process.run(executable, arguments);
}
