import 'package:adb_tool/db/database.dart';
import 'package:adb_tool/i18n.dart';
import 'package:adb_tool/providers/locale_provider.dart';
import 'package:adb_tool/providers/recording_settings_provider.dart';
import 'package:adb_tool/screens/settings_screen.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:provider/provider.dart';
import 'package:url_launcher/link.dart';

void main() {
  testWidgets('Settings credits pymobiledevice3 and links to the project',
      (tester) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    final previousLanguage = currentLang;
    final locale = LocaleProvider();
    setLang('en');
    addTearDown(() async {
      locale.dispose();
      setLang(previousLanguage);
      await db.close();
    });

    await tester.pumpWidget(MultiProvider(
      providers: [
        ChangeNotifierProvider.value(value: locale),
        ChangeNotifierProvider(
            create: (_) => RecordingSettingsProvider(db: db)),
      ],
      child: const MaterialApp(home: Scaffold(body: SettingsScreen())),
    ));

    expect(find.text('Third-party open source'), findsOneWidget);
    expect(find.text('View Full Licenses'), findsOneWidget);
    expect(find.text('pymobiledevice3'), findsOneWidget);
    expect(find.text('scrcpy'), findsOneWidget);
    expect(find.text('go-mitmproxy'), findsOneWidget);
    expect(find.text('dio'), findsOneWidget);
    expect(find.textContaining('GPL-3.0-or-later'), findsWidgets);

    final linkUris = tester
        .widgetList<Link>(find.byType(Link))
        .map((link) => link.uri.toString())
        .toList();
    expect(linkUris, contains('https://github.com/doronz88/pymobiledevice3'));
    expect(linkUris, contains('https://github.com/Genymobile/scrcpy'));
    expect(linkUris, contains('https://github.com/lqqyt2423/go-mitmproxy'));
    expect(linkUris, contains('https://pub.dev/packages/dio'));
  });
}
