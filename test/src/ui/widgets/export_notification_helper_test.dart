import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/services/file_opener_service.dart';
import 'package:kafkalyzer/src/ui/widgets/export_notification_helper.dart';
import 'package:logger/logger.dart';
import 'package:material_ui/material_ui.dart';

class _FakeFileOpenerService extends FileOpenerService {
  _FakeFileOpenerService() : super(logger: Logger());

  @override
  Future<bool> openFile(String filePath) async => true;
}

void main() {
  setUp(() {
    if (!getIt.isRegistered<FileOpenerService>()) {
      getIt.registerSingleton<FileOpenerService>(_FakeFileOpenerService());
    }
  });

  testWidgets('export notification times out despite its Open action', (
    tester,
  ) async {
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () => showExportSuccessSnackBar(
                context,
                message: 'Exported',
                filePath: '/tmp/x.json',
              ),
              child: const Text('export'),
            ),
          ),
        ),
      ),
    );

    await tester.tap(find.text('export'));
    await tester.pumpAndSettle();
    expect(find.text('Exported'), findsOneWidget);
    expect(find.byType(SnackBarAction), findsOneWidget);

    await tester.pump(const Duration(seconds: 9));
    await tester.pumpAndSettle();
    expect(find.text('Exported'), findsNothing);
  });
}
