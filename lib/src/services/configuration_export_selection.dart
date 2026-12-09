import 'dart:convert';

import 'package:kafkalyzer/src/services/stored_list.dart';

/// Categories of personal (non-cluster, non-script) settings that can be
/// selectively included in a configuration export archive.
enum PersonalSettingCategory {
  /// Theme mode, UI language, and text scale.
  appearance,

  /// Default output directory, numeric limits/thresholds, and tab-restore flag.
  general,

  /// Saved topic searches, table column presets, diff ignore lists, topic list
  /// filters/favourites, and local schema assignments.
  topicAndSearch,

  /// Window geometry, sidebar layout, view/sort/dock/JSON viewer preferences,
  /// open session tabs, and recent topic history.
  windowAndLayout,
}

/// Preference keys representing machine-local state that must never be included
/// in selective configuration exports.
const Set<String> excludedMachineLocalPreferenceKeys = {
  'credentials_migrated_to_keyring_v1',
  'tls_verification_transition_v1',
};

const Set<String> _appearanceKeys = {
  'appearance_theme_mode',
  'appearance_locale',
  'appearance_text_scale',
  'theme_mode',
};

const Set<String> _generalKeys = {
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
};

const List<String> _topicAndSearchPrefixes = [
  'search_presets_',
  'topic_columns_preset_',
  'diff_ignore_paths_',
  'topic_list_prefs_',
  'local_schema_assignments_',
];

const Set<String> _windowAndLayoutKeys = {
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
};

const List<String> _windowAndLayoutPrefixes = [
  'message_sort_order_',
  'message_sort_field_',
  'json_view_mode_',
  'json_hide_null_',
  'cluster_session_tabs_',
];

/// Maps a `SharedPreferences` [key] to its [PersonalSettingCategory], or
/// returns `null` for cluster profiles, saved scripts, machine-local flags,
/// and unrecognized keys.
PersonalSettingCategory? classifyPersonalSettingKey(String key) {
  if (key == 'cluster_profiles' ||
      key == 'saved_scripts_v1' ||
      excludedMachineLocalPreferenceKeys.contains(key)) {
    return null;
  }
  if (_appearanceKeys.contains(key)) {
    return PersonalSettingCategory.appearance;
  }
  if (_generalKeys.contains(key)) {
    return PersonalSettingCategory.general;
  }
  for (final prefix in _topicAndSearchPrefixes) {
    if (key.startsWith(prefix)) {
      return PersonalSettingCategory.topicAndSearch;
    }
  }
  if (_windowAndLayoutKeys.contains(key)) {
    return PersonalSettingCategory.windowAndLayout;
  }
  for (final prefix in _windowAndLayoutPrefixes) {
    if (key.startsWith(prefix)) {
      return PersonalSettingCategory.windowAndLayout;
    }
  }
  return null;
}

/// Specifies which cluster profiles, scripts, and personal setting categories
/// should be included in a selective configuration export.
class ConfigurationExportSelection {
  /// Exact profile names to include from `cluster_profiles`.
  final Set<String> clusterNames;

  /// Script IDs to include from `saved_scripts_v1`.
  final Set<String> scriptIds;

  /// Personal setting categories to include from `SharedPreferences`.
  final Set<PersonalSettingCategory> personalSettings;

  const ConfigurationExportSelection({
    this.clusterNames = const {},
    this.scriptIds = const {},
    this.personalSettings = const {},
  });

  bool get hasClusters => clusterNames.isNotEmpty;
  bool get hasScripts => scriptIds.isNotEmpty;
  bool get hasPersonalSettings => personalSettings.isNotEmpty;
  bool get isEmpty => !hasClusters && !hasScripts && !hasPersonalSettings;
}

/// Merges [importedJson] (a JSON-encoded list of script objects) into
/// [existingJson] without dropping local scripts absent from the import.
///
/// Clears `outputDirectory` on each imported script entry. Entries with a
/// non-empty `id` replace an existing local entry with the same `id` in place;
/// all other imported entries are appended. Unreadable individual entries in
/// [existingJson] are preserved verbatim.
///
/// Returns `null` if [importedJson] is not a valid JSON list. Throws
/// [StoredDataUnreadableException] if [existingJson] is corrupt and unreadable.
Future<String?> mergeImportedScriptsJson({
  required String? existingJson,
  required String importedJson,
  Future<String?> Function(String key, String rawContent)? backupWriter,
}) async {
  final dynamic decodedImported;
  try {
    decodedImported = jsonDecode(importedJson);
  } catch (_) {
    return null;
  }
  if (decodedImported is! List) {
    return null;
  }

  final existingParsed = await parseStoredList<Map<String, dynamic>>(
    existingJson,
    (entry) async {
      if (entry is! Map) {
        throw const FormatException('Expected script map');
      }
      return Map<String, dynamic>.from(entry);
    },
  );

  if (existingParsed.storeUnreadable) {
    final writer = backupWriter ?? writeStoreBackup;
    final backupPath = existingJson != null
        ? await writer('saved_scripts_v1', existingJson)
        : null;
    throw StoredDataUnreadableException(
      'saved_scripts_v1',
      backupPath: backupPath,
    );
  }

  final merged = existingParsed.items
      .map((item) => Map<String, dynamic>.from(item))
      .toList();

  for (final rawEntry in decodedImported) {
    if (rawEntry is! Map) continue;
    final entry = Map<String, dynamic>.from(rawEntry);
    if (entry.containsKey('outputDirectory')) {
      entry['outputDirectory'] = null;
    }

    final id = entry['id'];
    if (id is String && id.isNotEmpty) {
      final existingIndex = merged.indexWhere((e) => e['id'] == id);
      if (existingIndex >= 0) {
        merged[existingIndex] = entry;
      } else {
        merged.add(entry);
      }
    } else {
      merged.add(entry);
    }
  }

  final resultList = <dynamic>[...merged, ...existingParsed.rawUnreadable];
  return jsonEncode(resultList);
}
