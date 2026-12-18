import 'package:kafkalyzer/src/ui/topic_progress_tile.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';

void main() {
  group('TopicProgressTile', () {
    testWidgets('renders pending status correctly', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-test',
              status: StepStatus.pending,
            ),
          ),
        ),
      );

      expect(find.text('topic-test'), findsOneWidget);
      expect(find.text('PENDING'), findsOneWidget);
      expect(find.byIcon(Icons.radio_button_unchecked), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsNothing);
    });

    testWidgets('renders running status with progress and estimated time', (
      tester,
    ) async {
      // scanned = 1000, total = 5000 -> remaining = 4000.
      // We want estimatedRemaining to be 2m 15s (135 seconds = 135000 ms).
      // elapsed = remainingMs * scanned / remaining = 135000 * 1000 / 4000 = 33750 ms.
      final progress = SearchProgress(
        1000,
        5000,
        startTime: DateTime.now().subtract(const Duration(milliseconds: 33750)),
      );

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-test',
              status: StepStatus.running,
              progress: progress,
            ),
          ),
        ),
      );

      expect(find.text('topic-test'), findsOneWidget);
      expect(find.text('RUNNING'), findsOneWidget);
      expect(find.byIcon(Icons.play_circle_outline), findsOneWidget);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);

      // Estimated remaining matches 4000 (5000 - 1000) remaining (~2m 15s)
      // 5000 - 1000 = 4000 -> formatted as 4.000.
      expect(find.text('4.000 remaining (~2m 15s)'), findsOneWidget);
    });

    testWidgets('renders completed status with match counts', (tester) async {
      final progress = SearchProgress(1234567, 1234567);

      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-test',
              status: StepStatus.completed,
              progress: progress,
              matchCount: 15,
            ),
          ),
        ),
      );

      expect(find.text('topic-test'), findsOneWidget);
      expect(find.text('COMPLETED'), findsOneWidget);
      expect(find.byIcon(Icons.check_circle), findsOneWidget);
      expect(find.text('15 matches found (1.234.567 scanned)'), findsOneWidget);
    });

    testWidgets('renders error status', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-test',
              status: StepStatus.error,
            ),
          ),
        ),
      );

      expect(find.text('FAILED'), findsOneWidget);
      expect(find.byIcon(Icons.error), findsOneWidget);
    });

    testWidgets('renders extraSubtitle and custom trailing', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-test',
              status: StepStatus.pending,
              extraSubtitle: Text('Extra Subtitle Text'),
              trailing: Text('Custom Trailing'),
            ),
          ),
        ),
      );

      expect(find.text('Extra Subtitle Text'), findsOneWidget);
      expect(find.text('Custom Trailing'), findsOneWidget);
    });

    testWidgets('formats estimated durations correctly across scales', (
      tester,
    ) async {
      final durations = [
        const Duration(days: 2, hours: 3),
        const Duration(hours: 4, minutes: 5),
        const Duration(minutes: 6, seconds: 7),
        const Duration(seconds: 8),
      ];

      final expectedTexts = ['2d 3h', '4h 5m', '6m 7s', '8s'];

      for (int i = 0; i < durations.length; i++) {
        // scanned = 10000, total = 10100 -> remaining = 100.
        // elapsed = duration * (scanned / remaining) = duration * 100.
        final progress = SearchProgress(
          10000,
          10100,
          startTime: DateTime.now().subtract(durations[i] * 100),
        );

        await tester.pumpWidget(
          MaterialApp(
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            home: Scaffold(
              body: TopicProgressTile(
                topic: 'topic-$i',
                status: StepStatus.running,
                progress: progress,
              ),
            ),
          ),
        );

        expect(
          find.text('100 remaining (~${expectedTexts[i]})'),
          findsOneWidget,
        );
      }
    });

    testWidgets('renders German localization for status and plural matches', (
      tester,
    ) async {
      await tester.pumpWidget(
        MaterialApp(
          locale: const Locale('de'),
          localizationsDelegates: [
            AppLocalizations.delegate,
            ...GlobalMaterialLocalizations.delegates,
          ],
          supportedLocales: const [Locale('en'), Locale('de')],
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-de',
              status: StepStatus.completed,
              progress: SearchProgress(500, 500),
              matchCount: 1,
            ),
          ),
        ),
      );

      expect(find.text('ABGESCHLOSSEN'), findsOneWidget);
      expect(find.text('1 Treffer gefunden (500 durchsucht)'), findsOneWidget);
    });

    Future<void> pumpRunning(
      WidgetTester tester, {
      int? matchCount,
      Locale locale = const Locale('en'),
    }) {
      return tester.pumpWidget(
        MaterialApp(
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: Scaffold(
            body: TopicProgressTile(
              topic: 'topic-live',
              status: StepStatus.running,
              progress: SearchProgress(1000, 5000),
              matchCount: matchCount,
            ),
          ),
        ),
      );
    }

    testWidgets('renders live match count while running', (tester) async {
      await pumpRunning(tester, matchCount: 1234);
      expect(find.textContaining('4.000 remaining'), findsOneWidget);
      expect(find.textContaining(' · 1.234 matches'), findsOneWidget);
    });

    testWidgets('renders zero live matches while running', (tester) async {
      await pumpRunning(tester, matchCount: 0);
      expect(find.textContaining(' · 0 matches'), findsOneWidget);
    });

    testWidgets('renders live match count in German', (tester) async {
      await pumpRunning(tester, matchCount: 1, locale: const Locale('de'));
      expect(find.textContaining('4.000 verbleibend'), findsOneWidget);
      expect(find.textContaining(' · 1 Treffer'), findsOneWidget);
    });

    testWidgets('omits live match count without matchCount', (tester) async {
      await pumpRunning(tester);
      expect(find.textContaining('4.000 remaining'), findsOneWidget);
      expect(find.textContaining('match'), findsNothing);
    });
  });
}
