import 'package:flutter_test/flutter_test.dart';
import 'package:furtive/features/changelog/changelog_entries.dart';
import 'package:furtive/features/changelog/pages/changelog_page.dart';
import 'package:furtive/l10n/app_localizations.dart';
import 'package:material_ui/material_ui.dart';
import 'package:ui_kit/ui_kit.dart';

void main() {
  test(
    '1.5.0 groups live sharing and ends with reliability in every locale',
    () async {
      for (final locale in AppLocalizations.supportedLocales) {
        final l10n = await AppLocalizations.delegate.load(locale);
        final release = changelogReleases(l10n).first;
        expect(release.version, '1.5.0');
        expect(release.bullets, [
          l10n.changelogV150Maps,
          l10n.changelogV150TilesOptOut,
          l10n.changelogV150LockScreen,
          l10n.changelogV150LiveShare,
          l10n.changelogV150Directions,
          l10n.changelogV150Pause,
          l10n.changelogV150PrivacyStorage,
          l10n.changelogV150Reliability,
        ], reason: locale.toLanguageTag());
      }
    },
  );

  for (final locale in [
    const Locale('en'),
    const Locale('fr', 'CA'),
    const Locale('ar'),
  ]) {
    testWidgets('Got it stays reachable on a small screen in $locale', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      final l10n = await AppLocalizations.delegate.load(locale);
      await tester.pumpWidget(
        MaterialApp(
          theme: appTheme,
          locale: locale,
          supportedLocales: AppLocalizations.supportedLocales,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: const TextScaler.linear(1.4)),
            child: child!,
          ),
          home: Scaffold(
            body: Builder(
              builder: (context) => ElevatedButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => ChangelogPage(
                      releases: [changelogReleases(l10n).first],
                    ),
                  ),
                ),
                child: const Text('Open notes'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open notes'));
      await tester.pumpAndSettle();
      final dismiss = find.widgetWithText(ElevatedButton, l10n.changelogGotIt);
      expect(dismiss.hitTestable(), findsOneWidget);

      final last = find.text(l10n.changelogV150Reliability);
      expect(last.hitTestable(), findsNothing);
      await tester.ensureVisible(last);
      await tester.pumpAndSettle();
      expect(last.hitTestable(), findsOneWidget);
      expect(dismiss.hitTestable(), findsOneWidget);

      await tester.tap(dismiss);
      await tester.pumpAndSettle();
      expect(find.byType(ChangelogPage), findsNothing);
      expect(find.text('Open notes').hitTestable(), findsOneWidget);
    });
  }
}
