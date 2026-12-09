import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'package:kafkalyzer/src/features/scripting/domain/script.dart';
import 'package:kafkalyzer/src/features/settings/presentation/widgets/export_credentials_section.dart';
import 'package:kafkalyzer/src/rust/api/kafka_types.dart';
import 'package:kafkalyzer/src/services/configuration_export_selection.dart';
import 'package:kafkalyzer/src/ui/widgets/environment_tag.dart';
import 'package:material_ui/material_ui.dart';

/// User choices confirmed in [ExportConfigurationDialog].
class ConfigurationExportChoice {
  final ConfigurationExportSelection selection;
  final String? passphrase;

  const ConfigurationExportChoice({required this.selection, this.passphrase});
}

/// Interactive dialog allowing the user to pick which groups (clusters,
/// scripts, personal settings) and which items within each group to include in
/// a configuration export archive.
class ExportConfigurationDialog extends StatefulWidget {
  final String title;
  final AppLocalizations l10n;
  final List<ClusterProfile> clusters;
  final List<Script> scripts;
  final bool clusterStoreUnreadable;
  final bool scriptStoreUnreadable;

  const ExportConfigurationDialog({
    super.key,
    required this.title,
    required this.l10n,
    required this.clusters,
    required this.scripts,
    this.clusterStoreUnreadable = false,
    this.scriptStoreUnreadable = false,
  });

  @override
  State<ExportConfigurationDialog> createState() =>
      _ExportConfigurationDialogState();
}

class _ExportConfigurationDialogState extends State<ExportConfigurationDialog> {
  late final Set<String> _selectedClusterNames;
  late final Set<String> _selectedScriptIds;
  late final Set<PersonalSettingCategory> _selectedPersonalCategories;

  bool _clustersExpanded = false;
  bool _scriptsExpanded = false;
  bool _personalExpanded = false;

  bool _includeCredentials = false;
  final _passphraseController = TextEditingController();
  final _confirmController = TextEditingController();

  List<ClusterProfile> get _selectableClusters =>
      widget.clusterStoreUnreadable ? const [] : widget.clusters;

  List<Script> get _selectableScripts =>
      widget.scriptStoreUnreadable ? const [] : widget.scripts;

  @override
  void initState() {
    super.initState();
    _selectedClusterNames = _selectableClusters.map((c) => c.name).toSet();
    _selectedScriptIds = _selectableScripts.map((s) => s.id).toSet();
    _selectedPersonalCategories = PersonalSettingCategory.values.toSet();
  }

  @override
  void dispose() {
    _passphraseController.dispose();
    _confirmController.dispose();
    super.dispose();
  }

  ConfigurationExportSelection get _selection => ConfigurationExportSelection(
    clusterNames: Set.unmodifiable(_selectedClusterNames),
    scriptIds: Set.unmodifiable(_selectedScriptIds),
    personalSettings: Set.unmodifiable(_selectedPersonalCategories),
  );

  void _syncCredentialsEnabled() {
    if (_selectedClusterNames.isEmpty && _includeCredentials) {
      _includeCredentials = false;
    }
  }

  void _selectAll() {
    setState(() {
      _selectedClusterNames
        ..clear()
        ..addAll(_selectableClusters.map((c) => c.name));
      _selectedScriptIds
        ..clear()
        ..addAll(_selectableScripts.map((s) => s.id));
      _selectedPersonalCategories
        ..clear()
        ..addAll(PersonalSettingCategory.values);
    });
  }

  void _deselectAll() {
    setState(() {
      _selectedClusterNames.clear();
      _selectedScriptIds.clear();
      _selectedPersonalCategories.clear();
      _syncCredentialsEnabled();
    });
  }

  void _toggleClustersGroup() {
    setState(() {
      if (_selectedClusterNames.length == _selectableClusters.length) {
        _selectedClusterNames.clear();
      } else {
        _selectedClusterNames
          ..clear()
          ..addAll(_selectableClusters.map((c) => c.name));
      }
      _syncCredentialsEnabled();
    });
  }

  void _toggleScriptsGroup() {
    setState(() {
      if (_selectedScriptIds.length == _selectableScripts.length) {
        _selectedScriptIds.clear();
      } else {
        _selectedScriptIds
          ..clear()
          ..addAll(_selectableScripts.map((s) => s.id));
      }
    });
  }

  void _togglePersonalGroup() {
    setState(() {
      if (_selectedPersonalCategories.length ==
          PersonalSettingCategory.values.length) {
        _selectedPersonalCategories.clear();
      } else {
        _selectedPersonalCategories
          ..clear()
          ..addAll(PersonalSettingCategory.values);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l10n = widget.l10n;
    final selection = _selection;
    final hasClusters = selection.hasClusters;
    final credentialsValid = ExportCredentialsSection.isValid(
      includeCredentials: hasClusters && _includeCredentials,
      passphrase: _passphraseController.text,
      confirm: _confirmController.text,
    );
    final canExport = !selection.isEmpty && credentialsValid;

    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 540,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: 560),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.exportSelectContentHint,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 8),
                Row(
                  mainAxisAlignment: MainAxisAlignment.end,
                  children: [
                    TextButton(
                      key: const Key('export_select_all_button'),
                      onPressed: _selectAll,
                      child: Text(l10n.selectAll),
                    ),
                    const SizedBox(width: 8),
                    TextButton(
                      key: const Key('export_deselect_all_button'),
                      onPressed: _deselectAll,
                      child: Text(l10n.deselectAll),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                _ExportGroupCard(
                  checkboxKey: const Key('export_group_clusters_checkbox'),
                  expandButtonKey: const Key('export_group_clusters_expand'),
                  icon: Icons.dns_outlined,
                  title: l10n.exportGroupClusters,
                  selectedCount: _selectedClusterNames.length,
                  totalCount: _selectableClusters.length,
                  expanded: _clustersExpanded,
                  onToggleExpand: () =>
                      setState(() => _clustersExpanded = !_clustersExpanded),
                  onToggleGroup: _selectableClusters.isEmpty
                      ? null
                      : _toggleClustersGroup,
                  l10n: l10n,
                  unreadableNotice: widget.clusterStoreUnreadable
                      ? l10n.exportGroupUnreadableClusters
                      : null,
                  emptyNotice:
                      !widget.clusterStoreUnreadable &&
                          _selectableClusters.isEmpty
                      ? l10n.exportGroupEmptyClusters
                      : null,
                  children: [
                    for (final cluster in _selectableClusters)
                      CheckboxListTile(
                        key: Key('export_cluster_item_${cluster.name}'),
                        dense: true,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _selectedClusterNames.contains(cluster.name),
                        onChanged: (checked) {
                          setState(() {
                            if (checked == true) {
                              _selectedClusterNames.add(cluster.name);
                            } else {
                              _selectedClusterNames.remove(cluster.name);
                            }
                            _syncCredentialsEnabled();
                          });
                        },
                        title: Wrap(
                          crossAxisAlignment: WrapCrossAlignment.center,
                          spacing: 8,
                          runSpacing: 4,
                          children: [
                            Text(cluster.name),
                            EnvironmentTagChip(profile: cluster, compact: true),
                          ],
                        ),
                        subtitle: Text(
                          cluster.bootstrapServers,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                _ExportGroupCard(
                  checkboxKey: const Key('export_group_scripts_checkbox'),
                  expandButtonKey: const Key('export_group_scripts_expand'),
                  icon: Icons.code_outlined,
                  title: l10n.exportGroupScripts,
                  selectedCount: _selectedScriptIds.length,
                  totalCount: _selectableScripts.length,
                  expanded: _scriptsExpanded,
                  onToggleExpand: () =>
                      setState(() => _scriptsExpanded = !_scriptsExpanded),
                  onToggleGroup: _selectableScripts.isEmpty
                      ? null
                      : _toggleScriptsGroup,
                  l10n: l10n,
                  unreadableNotice: widget.scriptStoreUnreadable
                      ? l10n.exportGroupUnreadableScripts
                      : null,
                  emptyNotice:
                      !widget.scriptStoreUnreadable &&
                          _selectableScripts.isEmpty
                      ? l10n.exportGroupEmptyScripts
                      : null,
                  children: [
                    for (final script in _selectableScripts)
                      CheckboxListTile(
                        key: Key('export_script_item_${script.id}'),
                        dense: true,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _selectedScriptIds.contains(script.id),
                        onChanged: (checked) {
                          setState(() {
                            if (checked == true) {
                              _selectedScriptIds.add(script.id);
                            } else {
                              _selectedScriptIds.remove(script.id);
                            }
                          });
                        },
                        title: Text(script.name),
                        subtitle: Text(
                          l10n.exportScriptStepCount(script.steps.length),
                        ),
                      ),
                  ],
                ),
                const SizedBox(height: 8),
                _ExportGroupCard(
                  checkboxKey: const Key('export_group_personal_checkbox'),
                  expandButtonKey: const Key('export_group_personal_expand'),
                  icon: Icons.tune_outlined,
                  title: l10n.exportGroupPersonalSettings,
                  selectedCount: _selectedPersonalCategories.length,
                  totalCount: PersonalSettingCategory.values.length,
                  expanded: _personalExpanded,
                  onToggleExpand: () =>
                      setState(() => _personalExpanded = !_personalExpanded),
                  onToggleGroup: _togglePersonalGroup,
                  l10n: l10n,
                  children: [
                    for (final category in PersonalSettingCategory.values)
                      CheckboxListTile(
                        key: Key('export_personal_item_${category.name}'),
                        dense: true,
                        controlAffinity: ListTileControlAffinity.leading,
                        value: _selectedPersonalCategories.contains(category),
                        onChanged: (checked) {
                          setState(() {
                            if (checked == true) {
                              _selectedPersonalCategories.add(category);
                            } else {
                              _selectedPersonalCategories.remove(category);
                            }
                          });
                        },
                        title: Text(_personalCategoryTitle(l10n, category)),
                        subtitle: Text(_personalCategoryDesc(l10n, category)),
                      ),
                  ],
                ),
                const SizedBox(height: 12),
                const Divider(),
                const SizedBox(height: 4),
                ExportCredentialsSection(
                  l10n: l10n,
                  enabled: hasClusters,
                  disabledHint: l10n.exportCredentialsRequiresClusterHint,
                  includeCredentials: _includeCredentials,
                  onIncludeCredentialsChanged: (val) {
                    setState(() {
                      _includeCredentials = val;
                    });
                  },
                  passphraseController: _passphraseController,
                  confirmController: _confirmController,
                  onPassphraseChanged: () => setState(() {}),
                ),
                if (selection.isEmpty) ...[
                  const SizedBox(height: 8),
                  Text(
                    l10n.exportNothingSelectedHint,
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(null),
          child: Text(l10n.cancel),
        ),
        FilledButton(
          key: const Key('export_confirm_button'),
          onPressed: canExport
              ? () => Navigator.of(context).pop(
                  ConfigurationExportChoice(
                    selection: selection,
                    passphrase: hasClusters && _includeCredentials
                        ? _passphraseController.text
                        : null,
                  ),
                )
              : null,
          child: Text(l10n.export),
        ),
      ],
    );
  }

  String _personalCategoryTitle(
    AppLocalizations l10n,
    PersonalSettingCategory category,
  ) {
    return switch (category) {
      PersonalSettingCategory.appearance =>
        l10n.exportPersonalCategoryAppearance,
      PersonalSettingCategory.general => l10n.exportPersonalCategoryGeneral,
      PersonalSettingCategory.topicAndSearch =>
        l10n.exportPersonalCategoryTopicAndSearch,
      PersonalSettingCategory.windowAndLayout =>
        l10n.exportPersonalCategoryWindowAndLayout,
    };
  }

  String _personalCategoryDesc(
    AppLocalizations l10n,
    PersonalSettingCategory category,
  ) {
    return switch (category) {
      PersonalSettingCategory.appearance =>
        l10n.exportPersonalCategoryAppearanceDesc,
      PersonalSettingCategory.general => l10n.exportPersonalCategoryGeneralDesc,
      PersonalSettingCategory.topicAndSearch =>
        l10n.exportPersonalCategoryTopicAndSearchDesc,
      PersonalSettingCategory.windowAndLayout =>
        l10n.exportPersonalCategoryWindowAndLayoutDesc,
    };
  }
}

class _ExportGroupCard extends StatelessWidget {
  final Key checkboxKey;
  final Key expandButtonKey;
  final IconData icon;
  final String title;
  final int selectedCount;
  final int totalCount;
  final bool expanded;
  final VoidCallback onToggleExpand;
  final VoidCallback? onToggleGroup;
  final AppLocalizations l10n;
  final String? unreadableNotice;
  final String? emptyNotice;
  final List<Widget> children;

  const _ExportGroupCard({
    required this.checkboxKey,
    required this.expandButtonKey,
    required this.icon,
    required this.title,
    required this.selectedCount,
    required this.totalCount,
    required this.expanded,
    required this.onToggleExpand,
    required this.onToggleGroup,
    required this.l10n,
    required this.children,
    this.unreadableNotice,
    this.emptyNotice,
  });

  bool? get _checkboxValue {
    if (totalCount == 0 || selectedCount == 0) return false;
    if (selectedCount == totalCount) return true;
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    final hasItems = children.isNotEmpty;
    final expandTooltip = expanded
        ? l10n.exportCollapseGroupTooltip(title)
        : l10n.exportExpandGroupTooltip(title);

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border.all(color: colorScheme.outlineVariant),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: hasItems ? onToggleExpand : null,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 6),
              child: Row(
                children: [
                  Checkbox(
                    key: checkboxKey,
                    tristate: true,
                    value: _checkboxValue,
                    onChanged: onToggleGroup == null
                        ? null
                        : (_) => onToggleGroup!(),
                  ),
                  Icon(icon, size: 18, color: colorScheme.onSurfaceVariant),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      title,
                      style: Theme.of(context).textTheme.titleSmall,
                    ),
                  ),
                  if (unreadableNotice == null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: colorScheme.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(12),
                      ),
                      child: Text(
                        l10n.exportGroupSelectionCount(
                          selectedCount,
                          totalCount,
                        ),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: colorScheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  if (hasItems)
                    IconButton(
                      key: expandButtonKey,
                      icon: Icon(
                        expanded ? Icons.expand_less : Icons.expand_more,
                      ),
                      tooltip: expandTooltip,
                      onPressed: onToggleExpand,
                    ),
                ],
              ),
            ),
          ),
          if (unreadableNotice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Row(
                children: [
                  Icon(Icons.error_outline, size: 16, color: colorScheme.error),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      unreadableNotice!,
                      style: Theme.of(
                        context,
                      ).textTheme.bodySmall?.copyWith(color: colorScheme.error),
                    ),
                  ),
                ],
              ),
            )
          else if (emptyNotice != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  emptyNotice!,
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                    color: colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            )
          else if (expanded) ...[
            const Divider(height: 1),
            Padding(
              padding: const EdgeInsets.only(left: 16),
              child: Column(mainAxisSize: MainAxisSize.min, children: children),
            ),
          ],
        ],
      ),
    );
  }
}
