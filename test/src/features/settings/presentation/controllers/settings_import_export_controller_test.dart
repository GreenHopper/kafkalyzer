import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/features/scripting/domain/script.dart';
import 'package:kafkalyzer/src/features/settings/presentation/controllers/settings_import_export_controller.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/services/configuration_export_selection.dart';
import 'package:kafkalyzer/src/services/stored_list.dart';
import 'package:material_ui/material_ui.dart';
import 'package:mockito/mockito.dart';

import '../settings_view_test.mocks.dart';

void main() {
  late MockSettingsService settingsService;
  late MockClusterListController clusterListController;
  late MockScriptController scriptController;

  setUp(() {
    settingsService = MockSettingsService();
    clusterListController = MockClusterListController();
    scriptController = MockScriptController();

    when(clusterListController.clusters).thenReturn([
      const ClusterProfile(
        name: 'Prod',
        bootstrapServers: 'prod:9092',
        tlsVerification: TlsVerification.enabled,
      ),
      const ClusterProfile(
        name: 'Dev',
        bootstrapServers: 'dev:9092',
        tlsVerification: TlsVerification.enabled,
      ),
    ]);
    when(clusterListController.storeStatus).thenReturn(const StoreStatus.ok());
    when(scriptController.scripts).thenReturn([
      const Script(id: 's1', name: 'Trace'),
      const Script(id: 's2', name: 'Audit'),
    ]);
    when(scriptController.storeStatus).thenReturn(const StoreStatus.ok());
  });

  Future<(SettingsImportExportController, BuildContext, AppLocalizations)>
  pumpHost(WidgetTester tester) async {
    late BuildContext context;
    late AppLocalizations l10n;
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              context = ctx;
              l10n = AppLocalizations.of(ctx)!;
              return const SizedBox.shrink();
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    return (
      SettingsImportExportController(
        settingsService: settingsService,
        clusterListController: clusterListController,
        scriptController: scriptController,
      ),
      context,
      l10n,
    );
  }

  testWidgets('cancelling the export dialog runs no export', (tester) async {
    final (controller, context, l10n) = await pumpHost(tester);

    unawaited(controller.exportConfiguration(context, l10n));
    await tester.pump();
    await tester.tap(find.text(l10n.cancel));
    await tester.pumpAndSettle();

    verifyNever(
      settingsService.exportConfiguration(
        dialogTitle: anyNamed('dialogTitle'),
        encryptionPassphrase: anyNamed('encryptionPassphrase'),
        selection: anyNamed('selection'),
      ),
    );
    expect(find.byType(SnackBar), findsNothing);
  });

  testWidgets(
    'a failing export reports the error and shows no success message',
    (tester) async {
      final (controller, context, l10n) = await pumpHost(tester);
      when(
        settingsService.exportConfiguration(
          dialogTitle: anyNamed('dialogTitle'),
          encryptionPassphrase: anyNamed('encryptionPassphrase'),
          selection: anyNamed('selection'),
        ),
      ).thenThrow(StateError('disk full'));

      unawaited(controller.exportConfiguration(context, l10n));
      await tester.pump();
      await tester.tap(find.byKey(const Key('export_confirm_button')));
      await tester.pump();
      await tester.pumpAndSettle();

      expect(find.textContaining('disk full'), findsOneWidget);
      expect(
        find.text(l10n.configurationExportedSuccessfully),
        findsNothing,
      ); // the blocking progress dialog is gone as well
      expect(find.byType(CircularProgressIndicator), findsNothing);
    },
  );

  testWidgets('forwards granular selection to SettingsService', (tester) async {
    final (controller, context, l10n) = await pumpHost(tester);
    ConfigurationExportSelection? capturedSelection;
    when(
      settingsService.exportConfiguration(
        dialogTitle: anyNamed('dialogTitle'),
        encryptionPassphrase: anyNamed('encryptionPassphrase'),
        selection: anyNamed('selection'),
      ),
    ).thenAnswer((inv) async {
      capturedSelection =
          inv.namedArguments[#selection] as ConfigurationExportSelection?;
      return '/tmp/selective.zip';
    });

    unawaited(controller.exportConfiguration(context, l10n));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('export_deselect_all_button')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('export_group_clusters_expand')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('export_cluster_item_Prod')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('export_confirm_button')));
    await tester.pumpAndSettle();

    expect(capturedSelection, isNotNull);
    expect(capturedSelection!.clusterNames, {'Prod'});
    expect(capturedSelection!.scriptIds, isEmpty);
    expect(capturedSelection!.personalSettings, isEmpty);
  });
}
