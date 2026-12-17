import 'package:material_ui/material_ui.dart';
import 'package:kafkalyzer/l10n/app_localizations.dart';
import 'dart:io';
import 'package:file_picker/file_picker.dart';
import 'package:kafkalyzer/src/features/scripting/domain/script.dart';
import 'package:kafkalyzer/src/features/scripting/presentation/controllers/script_controller.dart';
import 'package:kafkalyzer/src/features/scripting/presentation/controllers/script_runner.dart';
import 'package:kafkalyzer/src/features/scripting/presentation/widgets/script_editor.dart';
import 'package:kafkalyzer/src/dependency_injection.dart';
import 'package:kafkalyzer/src/features/navigation/main_navigation_controller.dart';
import 'package:kafkalyzer/src/ui/shortcuts/app_shortcuts.dart';
import 'package:kafkalyzer/src/features/scripting/presentation/widgets/script_run_view.dart';
import 'package:kafkalyzer/src/features/scripting/domain/script_run.dart';
import 'package:kafkalyzer/src/features/scripting/presentation/widgets/script_history_view.dart';
import 'package:kafkalyzer/src/ui/widgets/export_notification_helper.dart';
import 'package:shared_preferences/shared_preferences.dart';

class ScriptManagerView extends StatefulWidget {
  const ScriptManagerView({
    super.key,
    this.scriptController,
    this.navigation,
    this.runner,
  });

  /// Session-wide collaborators; null falls back to the application container.
  final ScriptController? scriptController;
  final MainNavigationController? navigation;
  final ScriptRunner? runner;

  static const String sidebarCollapsedPrefKey =
      'script_manager_sidebar_collapsed';

  @override
  State<ScriptManagerView> createState() => _ScriptManagerViewState();
}

class _ScriptManagerViewState extends State<ScriptManagerView>
    with TickerProviderStateMixin {
  Script? _selectedScript;
  late TabController _tabController;
  Map<String, String>? _rerunParams;
  Key _runViewKey = UniqueKey();
  ScriptRun? _autoOpenRun;
  bool _isSidebarCollapsed = false;
  final TextEditingController _searchController = TextEditingController();
  String _searchQuery = "";

  String? _pendingScriptId;

  @override
  void initState() {
    super.initState();
    _tabController = TabController(length: 3, vsync: this);
    _loadSidebarPreference();

    final navigation = _navigation;
    if (navigation != null) {
      navigation.addListener(_consumeNavigationRequest);
      _consumeNavigationRequest();
    }

    // Attempt to restore state immediately after first frame
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _attemptRestoreState();
    });

    // Listen to controller updates (e.g. initial load completion)
    _scriptController.addListener(_attemptRestoreState);
  }

  ScriptController get _scriptController =>
      widget.scriptController ?? getIt<ScriptController>();

  ScriptRunner get _runner => widget.runner ?? getIt<ScriptRunner>();

  /// Optional: the screen works without the navigation controller.
  MainNavigationController? get _navigation =>
      widget.navigation ??
      (getIt.isRegistered<MainNavigationController>()
          ? getIt<MainNavigationController>()
          : null);

  Future<void> _loadSidebarPreference() async {
    final prefs = await SharedPreferences.getInstance();
    if (!mounted) return;
    setState(() {
      _isSidebarCollapsed =
          prefs.getBool(ScriptManagerView.sidebarCollapsedPrefKey) ?? false;
    });
  }

  Future<void> _toggleSidebar() async {
    setState(() => _isSidebarCollapsed = !_isSidebarCollapsed);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(
      ScriptManagerView.sidebarCollapsedPrefKey,
      _isSidebarCollapsed,
    );
  }

  @override
  void dispose() {
    _navigation?.removeListener(_consumeNavigationRequest);
    _searchController.dispose();
    _scriptController.removeListener(_attemptRestoreState);
    _tabController.dispose();
    super.dispose();
  }

  void _consumeNavigationRequest() {
    if (!mounted) return;
    final navigation = _navigation;
    if (navigation == null) return;
    final scriptId = navigation.takeScriptRequest();
    if (scriptId == null) return;
    _pendingScriptId = scriptId;
    _applyPendingScriptRequest();
  }

  bool _applyPendingScriptRequest() {
    final scriptId = _pendingScriptId;
    if (scriptId == null) return false;
    final controller = _scriptController;
    if (controller.isLoading && controller.scripts.isEmpty) {
      return true;
    }
    _pendingScriptId = null;
    final match = controller.scripts.where((s) => s.id == scriptId).firstOrNull;
    if (match != null) {
      setState(() {
        _selectedScript = match;
        _rerunParams = null;
        _runViewKey = UniqueKey();
      });
      if (_tabController.index != 0) {
        _tabController.animateTo(0);
      }
    } else if (mounted) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final l10n = AppLocalizations.of(context)!;
        ScaffoldMessenger.of(context)
          ..clearSnackBars()
          ..showSnackBar(SnackBar(content: Text(l10n.scriptNotFound)));
      });
    }
    return true;
  }

  void _attemptRestoreState() {
    if (_applyPendingScriptRequest()) return;
    // If user has already selected a script, don't override it automatically
    // unless you want to force show the running one?
    // Generally, if we just opened the view and _selectedScript is null, we restore.
    if (_selectedScript != null) return;

    final runner = _runner;
    if (runner.isRunning && runner.currentRun != null) {
      final controller = _scriptController;
      if (controller.isLoading) return;

      try {
        final runningId = runner.currentRun?.scriptSnapshot?.id;
        final script = controller.scripts.firstWhere((s) => s.id == runningId);

        setState(() {
          _selectedScript = script;
          // Ensure we are on Run tab (index 0)
          if (_tabController.index != 0) {
            _tabController.animateTo(0);
          }
        });
      } catch (_) {
        // Running script not found in loaded scripts (maybe deleted or different scope)
      }
    }
  }

  void _handleRerun(ScriptRun run) {
    setState(() {
      _rerunParams = run.parameters;
      _runViewKey = UniqueKey();
    });
    _tabController.animateTo(0);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final controller = _scriptController;

    return CallbackShortcuts(
      bindings: AppShortcuts.toggleScriptsSidebar.bind(_toggleSidebar),
      child: Focus(
        autofocus: true,
        child: Row(
          children: [
            _buildSidebarArea(context, l10n, controller),
            Expanded(
              child: _selectedScript != null
                  ? _buildSelectedScriptView(l10n)
                  : Center(child: Text(l10n.useSidebarToSelectScript)),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebarArea(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
  ) {
    return ClipRect(
      child: AnimatedSize(
        duration: const Duration(milliseconds: 200),
        curve: Curves.easeInOutCubic,
        alignment: Alignment.centerLeft,
        child: _isSidebarCollapsed
            ? _buildCollapsedSidebarRail(context, l10n)
            : _buildSidebar(context, l10n, controller),
      ),
    );
  }

  Widget _buildCollapsedSidebarRail(
    BuildContext context,
    AppLocalizations l10n,
  ) {
    return SizedBox(
      width: 40,
      child: Material(
        child: Column(
          children: [
            const SizedBox(height: 8),
            IconButton(
              key: const Key('script_expand_sidebar'),
              icon: const Icon(Icons.view_sidebar_outlined),
              tooltip: l10n.expandScriptCatalog,
              onPressed: _toggleSidebar,
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSidebar(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
  ) {
    return Container(
      width: 300,
      decoration: BoxDecoration(
        border: Border(
          right: BorderSide(color: Theme.of(context).dividerColor),
        ),
      ),
      child: Column(
        children: [
          _buildSidebarHeader(context, l10n, controller),
          Expanded(
            child: ListenableBuilder(
              listenable: controller,
              builder: (context, _) {
                if (controller.isLoading) {
                  return const Center(child: CircularProgressIndicator());
                }
                final query = _searchQuery.toLowerCase();
                final filteredScripts = query.isEmpty
                    ? controller.scripts
                    : controller.scripts
                          .where((s) => s.name.toLowerCase().contains(query))
                          .toList();

                return ListView.builder(
                  itemCount: filteredScripts.length,
                  itemBuilder: (context, index) {
                    final script = filteredScripts[index];
                    return Material(
                      type: MaterialType.transparency,
                      child: ListTile(
                        title: Text(script.name),
                        selected: _selectedScript == script,
                        onTap: () => setState(() => _selectedScript = script),
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              icon: const Icon(Icons.copy, size: 18),
                              tooltip: l10n.duplicateScript,
                              onPressed: () =>
                                  controller.duplicateScript(script),
                            ),
                            IconButton(
                              icon: const Icon(Icons.delete, size: 18),
                              tooltip: l10n.delete,
                              onPressed: () => _confirmDeleteScript(
                                context,
                                l10n,
                                controller,
                                script,
                              ),
                            ),
                          ],
                        ),
                      ),
                    );
                  },
                );
              },
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildSidebarHeader(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
  ) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 8, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  l10n.scripts,
                  style: Theme.of(context).textTheme.titleLarge,
                ),
              ),
              IconButton(
                key: const Key('script_collapse_sidebar'),
                icon: const Icon(Icons.view_sidebar_outlined),
                tooltip: l10n.collapseScriptCatalog,
                visualDensity: VisualDensity.compact,
                onPressed: _toggleSidebar,
              ),
              _buildHeaderActions(context, l10n, controller),
            ],
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _searchController,
            decoration: InputDecoration(
              hintText: l10n.searchScripts,
              isDense: true,
              prefixIcon: const Icon(Icons.search, size: 18),
              suffixIcon: _searchQuery.isNotEmpty
                  ? IconButton(
                      icon: const Icon(Icons.clear, size: 16),
                      tooltip: l10n.clear,
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _searchQuery = "");
                      },
                    )
                  : null,
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(8),
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 10,
                vertical: 8,
              ),
            ),
            onChanged: (val) => setState(() => _searchQuery = val.trim()),
          ),
        ],
      ),
    );
  }

  Future<void> _confirmDeleteScript(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
    Script script,
  ) async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(l10n.deleteScriptConfirmationTitle),
        content: Text(l10n.deleteScriptConfirmationMessage(script.name)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text(l10n.delete),
          ),
        ],
      ),
    );

    if (confirmed == true) {
      await controller.deleteScript(script.id);
      if (_selectedScript?.id == script.id) {
        setState(() => _selectedScript = null);
      }
    }
  }

  Widget _buildHeaderActions(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
  ) {
    return Row(
      children: [
        // Import Button
        IconButton(
          tooltip: l10n.importScripts,
          icon: const Icon(Icons.file_upload),
          onPressed: () => _importScripts(context, l10n, controller),
        ),
        // Export Button
        IconButton(
          tooltip: l10n.exportSelectedScript,
          icon: const Icon(Icons.file_download),
          onPressed: _selectedScript == null
              ? null
              : () => _exportScript(context, l10n, controller),
        ),
        const SizedBox(width: 8),
        IconButton(
          icon: const Icon(Icons.add),
          tooltip: l10n.createNewScript,
          onPressed: () async {
            // Create new script
            final newScript = await controller.createScript(l10n.newScript);
            setState(() => _selectedScript = newScript);
          },
        ),
      ],
    );
  }

  Future<void> _importScripts(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
  ) async {
    try {
      FilePickerResult? result = await FilePicker.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
      );

      if (result != null && result.files.single.path != null) {
        final file = File(result.files.single.path!);
        final jsonString = await file.readAsString();
        await controller.importScripts(jsonString);
        if (context.mounted) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(l10n.scriptsImportedSuccessfully)),
          );
        }
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.failedToImport(e.toString()))),
        );
      }
    }
  }

  Future<void> _exportScript(
    BuildContext context,
    AppLocalizations l10n,
    ScriptController controller,
  ) async {
    try {
      final jsonString = controller.exportScript(_selectedScript!);
      String? outputFile = await FilePicker.saveFile(
        dialogTitle: l10n.exportScript,
        fileName: '${_selectedScript!.name}.json',
        type: FileType.custom,
        allowedExtensions: ['json'],
      );

      if (outputFile != null) {
        final file = File(outputFile);
        await file.writeAsString(jsonString);
        if (context.mounted) {
          showExportSuccessSnackBar(
            context,
            message: l10n.scriptExportedSuccessfully,
            filePath: outputFile,
          );
        }
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(l10n.failedToExport(e.toString()))),
        );
      }
    }
  }

  Widget _buildSelectedScriptView(AppLocalizations l10n) {
    if (_selectedScript == null) return const SizedBox.shrink();

    return Column(
      children: [
        _buildScriptsTabBar(l10n),
        Expanded(child: _buildScriptsTabBarView()),
      ],
    );
  }

  Widget _buildScriptsTabBar(AppLocalizations l10n) {
    return Container(
      color: Theme.of(context).colorScheme.surface,
      child: TabBar(
        controller: _tabController,
        tabs: [
          Tab(text: l10n.run),
          Tab(text: l10n.history),
          Tab(text: l10n.editDefinition),
        ],
      ),
    );
  }

  void _openRunInHistory(ScriptRun run) {
    setState(() {
      _rerunParams = null;
      // A fresh instance: the history view reselects only when initialRun changes identity,
      // so a repeated "Show Results" for the same run must still reopen it.
      _autoOpenRun = run.copyWith();
    });
    _tabController.animateTo(1);
  }

  Widget _buildScriptsTabBarView() {
    // IndexedStack avoids TabBarView's horizontal PageView. Keyboard-driven
    // Scrollable.ensureVisible on message lists was nudging that PageView and
    // revealing a sliver of the adjacent tab on the right edge.
    return ListenableBuilder(
      listenable: _tabController,
      builder: (context, _) {
        return IndexedStack(
          index: _tabController.index,
          sizing: StackFit.expand,
          children: [
            ScriptRunView(
              key: _runViewKey,
              script: _selectedScript!,
              initialValues: _rerunParams,
              onRunFinished: (ScriptRun run) {
                if (run.status == ScriptRunStatus.completed) {
                  _openRunInHistory(run);
                }
              },
              onShowResults: _openRunInHistory,
            ),
            ScriptHistoryView(
              script: _selectedScript!,
              onRerun: _handleRerun,
              initialRun: _autoOpenRun,
            ),
            ScriptEditor(
              script: _selectedScript!,
              onSave: (updated) {
                _scriptController.saveScript(updated);
                setState(() => _selectedScript = updated);
              },
            ),
          ],
        );
      },
    );
  }
}
