import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/features/scripting/domain/script.dart';
import 'package:kafkalyzer/src/features/settings/presentation/widgets/export_configuration_dialog.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/services/configuration_export_selection.dart';
import 'package:material_ui/material_ui.dart';

ClusterProfile _cluster(String name, {String? env}) => ClusterProfile(
  name: name,
  bootstrapServers: '$name.local:9092',
  tlsVerification: TlsVerification.enabled,
  environmentLabel: env,
);

Script _script(String id, String name, {int steps = 1}) => Script(
  id: id,
  name: name,
  steps: [
    for (var i = 0; i < steps; i++)
      ScriptStep(id: '$id-$i', name: 'Step $i', clusterName: 'Prod'),
  ],
);

void main() {
  Future<(ConfigurationExportChoice? Function(), AppLocalizations)> pumpDialog(
    WidgetTester tester, {
    List<ClusterProfile> clusters = const [],
    List<Script> scripts = const [],
    bool clusterStoreUnreadable = false,
    bool scriptStoreUnreadable = false,
    Locale locale = const Locale('en'),
  }) async {
    ConfigurationExportChoice? result;
    late AppLocalizations l10n;

    tester.view.physicalSize = const Size(1280, 900);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);

    await tester.pumpWidget(
      MaterialApp(
        locale: locale,
        localizationsDelegates: const [
          AppLocalizations.delegate,
          ...GlobalMaterialLocalizations.delegates,
        ],
        supportedLocales: AppLocalizations.supportedLocales,
        home: Scaffold(
          body: Builder(
            builder: (ctx) {
              l10n = AppLocalizations.of(ctx)!;
              return ElevatedButton(
                onPressed: () async {
                  result = await showDialog<ConfigurationExportChoice>(
                    context: ctx,
                    builder: (_) => ExportConfigurationDialog(
                      title: l10n.exportConfiguration,
                      l10n: l10n,
                      clusters: clusters,
                      scripts: scripts,
                      clusterStoreUnreadable: clusterStoreUnreadable,
                      scriptStoreUnreadable: scriptStoreUnreadable,
                    ),
                  );
                },
                child: const Text('open'),
              );
            },
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    return (() => result, l10n);
  }

  testWidgets('starts with all items selected and confirms full export', (
    tester,
  ) async {
    final (getResult, l10n) = await pumpDialog(
      tester,
      clusters: [
        _cluster('Prod', env: 'PROD'),
        _cluster('Dev'),
      ],
      scripts: [_script('s1', 'Trace'), _script('s2', 'Audit', steps: 2)],
    );

    await tester.tap(find.byKey(const Key('export_confirm_button')));
    await tester.pumpAndSettle();

    final choice = getResult();
    expect(choice, isNotNull);
    expect(choice!.passphrase, isNull);
    expect(choice.selection.clusterNames, {'Prod', 'Dev'});
    expect(choice.selection.scriptIds, {'s1', 's2'});
    expect(
      choice.selection.personalSettings,
      PersonalSettingCategory.values.toSet(),
    );
  });

  testWidgets('supports selecting 1 of 4 clusters only', (tester) async {
    final (getResult, _) = await pumpDialog(
      tester,
      clusters: [
        _cluster('C1'),
        _cluster('C2'),
        _cluster('C3'),
        _cluster('C4'),
      ],
      scripts: [_script('s1', 'Trace')],
    );

    await tester.tap(find.byKey(const Key('export_deselect_all_button')));
    await tester.pumpAndSettle();

    // Expand clusters and select only C2.
    await tester.tap(find.byKey(const Key('export_group_clusters_expand')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('export_cluster_item_C2')));
    await tester.pumpAndSettle();

    // Group checkbox is now indeterminate (null) and count shows 1 / 4.
    final groupCheckbox = tester.widget<Checkbox>(
      find.byKey(const Key('export_group_clusters_checkbox')),
    );
    expect(groupCheckbox.value, isNull);
    expect(find.text('1 / 4'), findsOneWidget);

    await tester.tap(find.byKey(const Key('export_confirm_button')));
    await tester.pumpAndSettle();

    final choice = getResult()!;
    expect(choice.selection.clusterNames, {'C2'});
    expect(choice.selection.scriptIds, isEmpty);
    expect(choice.selection.personalSettings, isEmpty);
  });

  testWidgets(
    'supports selecting a subset of scripts and personal categories',
    (tester) async {
      final (getResult, _) = await pumpDialog(
        tester,
        clusters: [_cluster('Prod')],
        scripts: [_script('s1', 'One'), _script('s2', 'Two')],
      );

      await tester.tap(find.byKey(const Key('export_deselect_all_button')));
      await tester.pumpAndSettle();

      // Select only script s2.
      await tester.tap(find.byKey(const Key('export_group_scripts_expand')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const Key('export_script_item_s2')));
      await tester.pumpAndSettle();

      // Select only Appearance personal setting category.
      final personalExpand = find.byKey(
        const Key('export_group_personal_expand'),
      );
      await tester.ensureVisible(personalExpand);
      await tester.tap(personalExpand);
      await tester.pumpAndSettle();
      final appearanceItem = find.byKey(
        const Key('export_personal_item_appearance'),
      );
      await tester.ensureVisible(appearanceItem);
      await tester.tap(appearanceItem);
      await tester.pumpAndSettle();

      await tester.tap(find.byKey(const Key('export_confirm_button')));
      await tester.pumpAndSettle();

      final choice = getResult()!;
      expect(choice.selection.clusterNames, isEmpty);
      expect(choice.selection.scriptIds, {'s2'});
      expect(choice.selection.personalSettings, {
        PersonalSettingCategory.appearance,
      });
    },
  );

  testWidgets('disables export when nothing is selected', (tester) async {
    final (_, l10n) = await pumpDialog(
      tester,
      clusters: [_cluster('Prod')],
      scripts: [_script('s1', 'One')],
    );

    await tester.tap(find.byKey(const Key('export_deselect_all_button')));
    await tester.pumpAndSettle();

    final exportButton = tester.widget<FilledButton>(
      find.byKey(const Key('export_confirm_button')),
    );
    expect(exportButton.onPressed, isNull);
    expect(find.text(l10n.exportNothingSelectedHint), findsOneWidget);

    // Selecting all re-enables export.
    await tester.tap(find.byKey(const Key('export_select_all_button')));
    await tester.pumpAndSettle();
    final enabledButton = tester.widget<FilledButton>(
      find.byKey(const Key('export_confirm_button')),
    );
    expect(enabledButton.onPressed, isNotNull);
  });

  testWidgets(
    'disables and clears credentials option when no clusters are selected',
    (tester) async {
      final (getResult, l10n) = await pumpDialog(
        tester,
        clusters: [_cluster('Prod')],
        scripts: [_script('s1', 'One')],
      );

      // Enable credentials while a cluster is selected.
      await tester.tap(
        find.byKey(const Key('export_include_credentials_checkbox')),
      );
      await tester.pumpAndSettle();
      expect(find.text(l10n.exportPassphraseLabel), findsOneWidget);

      // Deselect clusters group -> credentials checkbox becomes disabled & cleared.
      await tester.tap(find.byKey(const Key('export_group_clusters_checkbox')));
      await tester.pumpAndSettle();

      expect(find.text(l10n.exportPassphraseLabel), findsNothing);
      expect(
        find.text(l10n.exportCredentialsRequiresClusterHint),
        findsOneWidget,
      );

      // Exporting scripts + personal settings still succeeds unencrypted.
      await tester.tap(find.byKey(const Key('export_confirm_button')));
      await tester.pumpAndSettle();

      final choice = getResult()!;
      expect(choice.passphrase, isNull);
      expect(choice.selection.hasClusters, isFalse);
      expect(choice.selection.hasScripts, isTrue);
    },
  );

  testWidgets('validates passphrase when credentials are included', (
    tester,
  ) async {
    final (getResult, l10n) = await pumpDialog(
      tester,
      clusters: [_cluster('Prod')],
    );

    await tester.tap(
      find.byKey(const Key('export_include_credentials_checkbox')),
    );
    await tester.pumpAndSettle();

    // Short passphrase disables export.
    final fields = find.byType(TextField);
    await tester.enterText(fields.at(0), 'short');
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<FilledButton>(find.byKey(const Key('export_confirm_button')))
          .onPressed,
      isNull,
    );

    // Valid matching passphrase enables export and returns passphrase.
    await tester.ensureVisible(fields.at(0));
    await tester.enterText(fields.at(0), 'correct-horse-battery');
    await tester.ensureVisible(fields.at(1));
    await tester.enterText(fields.at(1), 'correct-horse-battery');
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('export_confirm_button')));
    await tester.pumpAndSettle();

    final choice = getResult()!;
    expect(choice.passphrase, 'correct-horse-battery');
    expect(choice.selection.clusterNames, {'Prod'});
    expect(l10n.exportPassphraseLabel, isNotEmpty);
  });

  testWidgets(
    'reports unreadable cluster/script stores while keeping personal settings exportable',
    (tester) async {
      final (getResult, l10n) = await pumpDialog(
        tester,
        clusterStoreUnreadable: true,
        scriptStoreUnreadable: true,
      );

      expect(find.text(l10n.exportGroupUnreadableClusters), findsOneWidget);
      expect(find.text(l10n.exportGroupUnreadableScripts), findsOneWidget);

      await tester.tap(find.byKey(const Key('export_confirm_button')));
      await tester.pumpAndSettle();

      final choice = getResult()!;
      expect(choice.selection.clusterNames, isEmpty);
      expect(choice.selection.scriptIds, isEmpty);
      expect(
        choice.selection.personalSettings,
        PersonalSettingCategory.values.toSet(),
      );
    },
  );

  testWidgets('renders localized German strings', (tester) async {
    final (_, l10n) = await pumpDialog(
      tester,
      clusters: [_cluster('Prod')],
      scripts: [_script('s1', 'Trace')],
      locale: const Locale('de'),
    );

    expect(find.text(l10n.exportGroupClusters), findsOneWidget);
    expect(find.text(l10n.exportGroupScripts), findsOneWidget);
    expect(find.text(l10n.exportGroupPersonalSettings), findsOneWidget);
    expect(find.text('Cluster-Konfigurationen'), findsOneWidget);
    expect(find.text('Persönliche Einstellungen'), findsOneWidget);
  });
}
