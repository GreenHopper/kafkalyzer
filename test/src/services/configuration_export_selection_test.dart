import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:kafkalyzer/src/services/configuration_export_selection.dart';
import 'package:kafkalyzer/src/services/stored_list.dart';

void main() {
  group('classifyPersonalSettingKey', () {
    test('classifies appearance keys', () {
      for (final key in [
        'appearance_theme_mode',
        'appearance_locale',
        'appearance_text_scale',
        'theme_mode',
      ]) {
        expect(
          classifyPersonalSettingKey(key),
          PersonalSettingCategory.appearance,
          reason: 'Expected $key to be appearance',
        );
      }
    });

    test('classifies general settings keys', () {
      for (final key in [
        'general_default_output_dir',
        'default_result_limit',
        'topic_partition_skew_threshold_percent',
        'scripting_max_run_history',
        'analysis_history_per_topic',
        'analysis_confirm_threshold',
        'consumer_max_concurrent_queries',
        'consumer_lag_warn_threshold',
        'message_buffer_limit',
        'restore_open_tabs_on_startup',
        'general_restore_tabs',
      ]) {
        expect(
          classifyPersonalSettingKey(key),
          PersonalSettingCategory.general,
          reason: 'Expected $key to be general',
        );
      }
    });

    test('classifies topic and search customization prefixes', () {
      for (final key in [
        'search_presets_prod_orders',
        'topic_columns_preset_orders',
        'diff_ignore_paths_orders',
        'topic_list_prefs_prod',
        'local_schema_assignments_prod_orders',
      ]) {
        expect(
          classifyPersonalSettingKey(key),
          PersonalSettingCategory.topicAndSearch,
          reason: 'Expected $key to be topicAndSearch',
        );
      }
    });

    test('classifies window, layout, and session keys and prefixes', () {
      for (final key in [
        'window_state_v1',
        'explorer_sidebar_collapsed',
        'explorer_sidebar_width',
        'script_manager_sidebar_collapsed',
        'script_run_sidebar_collapsed',
        'script_result_view_mode',
        'script_result_active_view',
        'topic_detail_view_mode',
        'message_inspector_dock_position',
        'recent_topics_history',
        'message_sort_order_table',
        'message_sort_field_timeline',
        'json_view_mode_payload',
        'json_hide_null_payload',
        'cluster_session_tabs_prod',
      ]) {
        expect(
          classifyPersonalSettingKey(key),
          PersonalSettingCategory.windowAndLayout,
          reason: 'Expected $key to be windowAndLayout',
        );
      }
    });

    test(
      'returns null for clusters, scripts, machine-local, and unknown keys',
      () {
        for (final key in [
          'cluster_profiles',
          'saved_scripts_v1',
          'credentials_migrated_to_keyring_v1',
          'tls_verification_transition_v1',
          'unknown_legacy_key',
        ]) {
          expect(
            classifyPersonalSettingKey(key),
            isNull,
            reason: 'Expected $key to be excluded',
          );
        }
      },
    );
  });

  group('ConfigurationExportSelection', () {
    test('reports empty and non-empty state accurately', () {
      const empty = ConfigurationExportSelection();
      expect(empty.isEmpty, isTrue);
      expect(empty.hasClusters, isFalse);
      expect(empty.hasScripts, isFalse);
      expect(empty.hasPersonalSettings, isFalse);

      const clustersOnly = ConfigurationExportSelection(clusterNames: {'Prod'});
      expect(clustersOnly.isEmpty, isFalse);
      expect(clustersOnly.hasClusters, isTrue);

      const scriptsOnly = ConfigurationExportSelection(scriptIds: {'s1'});
      expect(scriptsOnly.isEmpty, isFalse);
      expect(scriptsOnly.hasScripts, isTrue);

      const personalOnly = ConfigurationExportSelection(
        personalSettings: {PersonalSettingCategory.appearance},
      );
      expect(personalOnly.isEmpty, isFalse);
      expect(personalOnly.hasPersonalSettings, isTrue);
    });
  });

  group('mergeImportedScriptsJson', () {
    test('appends new scripts and preserves existing scripts', () async {
      final existing = jsonEncode([
        {'id': 'a', 'name': 'Script A', 'outputDirectory': '/local/a'},
        {'id': 'b', 'name': 'Script B', 'outputDirectory': '/local/b'},
      ]);
      final imported = jsonEncode([
        {'id': 'c', 'name': 'Script C', 'outputDirectory': '/foreign/c'},
      ]);

      final mergedJson = await mergeImportedScriptsJson(
        existingJson: existing,
        importedJson: imported,
      );
      expect(mergedJson, isNotNull);
      final merged = jsonDecode(mergedJson!) as List<dynamic>;
      expect(merged.length, 3);
      expect(merged[0]['name'], 'Script A');
      expect(merged[0]['outputDirectory'], '/local/a');
      expect(merged[1]['name'], 'Script B');
      expect(merged[2]['name'], 'Script C');
      expect(merged[2]['outputDirectory'], isNull);
    });

    test(
      'replaces matching script ID in place and clears outputDirectory',
      () async {
        final existing = jsonEncode([
          {'id': 'a', 'name': 'Old A', 'outputDirectory': '/local/a'},
          {'id': 'b', 'name': 'Script B'},
        ]);
        final imported = jsonEncode([
          {'id': 'a', 'name': 'Updated A', 'outputDirectory': '/foreign/a'},
        ]);

        final mergedJson = await mergeImportedScriptsJson(
          existingJson: existing,
          importedJson: imported,
        );
        final merged = jsonDecode(mergedJson!) as List<dynamic>;
        expect(merged.length, 2);
        expect(merged[0]['id'], 'a');
        expect(merged[0]['name'], 'Updated A');
        expect(merged[0]['outputDirectory'], isNull);
        expect(merged[1]['id'], 'b');
      },
    );

    test('preserves raw unreadable entries verbatim', () async {
      final existing = jsonEncode([
        {'id': 'a', 'name': 'Script A'},
        'corrupt-entry',
      ]);
      final imported = jsonEncode([
        {'id': 'b', 'name': 'Script B'},
      ]);

      final mergedJson = await mergeImportedScriptsJson(
        existingJson: existing,
        importedJson: imported,
      );
      final merged = jsonDecode(mergedJson!) as List<dynamic>;
      expect(merged.length, 3);
      expect(merged[0]['id'], 'a');
      expect(merged[1]['id'], 'b');
      expect(merged[2], 'corrupt-entry');
    });

    test(
      'throws StoredDataUnreadableException when existing store is corrupt',
      () async {
        String? backedUpKey;
        String? backedUpRaw;

        await expectLater(
          () => mergeImportedScriptsJson(
            existingJson: '{not a list',
            importedJson: jsonEncode([
              {'id': 'a', 'name': 'Script A'},
            ]),
            backupWriter: (key, raw) async {
              backedUpKey = key;
              backedUpRaw = raw;
              return '/tmp/backup.json';
            },
          ),
          throwsA(
            isA<StoredDataUnreadableException>()
                .having((e) => e.store, 'store', 'saved_scripts_v1')
                .having((e) => e.backupPath, 'backupPath', '/tmp/backup.json'),
          ),
        );
        expect(backedUpKey, 'saved_scripts_v1');
        expect(backedUpRaw, '{not a list');
      },
    );

    test('returns null when imported JSON is invalid or not a list', () async {
      expect(
        await mergeImportedScriptsJson(
          existingJson: null,
          importedJson: 'not-a-list',
        ),
        isNull,
      );
      expect(
        await mergeImportedScriptsJson(
          existingJson: null,
          importedJson: '{"not": "a list"}',
        ),
        isNull,
      );
    });
  });
}
