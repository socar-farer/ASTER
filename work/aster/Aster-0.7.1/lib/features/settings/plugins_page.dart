// Plugin manager UI: install, review permissions, enable per scope, and read
// the isolated error log. The package format is declarative on purpose — a
// plugin cannot execute Dart or native code, so every switch here has a real,
// bounded effect.
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/plugin.dart';
import '../../core/domain/provider.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/plugin_manager.dart';
import '../../l10n/strings.dart';

Future<void> openPluginsPage(BuildContext context) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(builder: (BuildContext context) => const PluginsPage()),
  );
}

class PluginsPage extends ConsumerStatefulWidget {
  const PluginsPage({super.key});

  @override
  ConsumerState<PluginsPage> createState() => _PluginsPageState();
}

class _PluginsPageState extends ConsumerState<PluginsPage> {
  bool _busy = false;

  AppRuntime get _runtime => ref.read(runtimeProvider);
  PluginManager get _manager => _runtime.pluginManager;

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final List<InstalledPlugin> plugins = _manager.installed();
    return Scaffold(
      appBar: AppBar(
        title: Text(s['plugin.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['plugin.example'],
            icon: const Icon(Icons.science_outlined),
            onPressed: _busy ? null : _installExample,
          ),
          IconButton(
            tooltip: s['plugin.install'],
            icon: const Icon(Icons.add_box_outlined),
            onPressed: _busy ? null : _installFromFile,
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: <Widget>[
          Text(
            s['plugin.intro'],
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 8),
          Card(
            margin: EdgeInsets.zero,
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(s['plugin.supportedHooks'], style: Theme.of(context).textTheme.labelLarge),
                  const SizedBox(height: 4),
                  Text(
                    PluginManager.supportedHookEvents.join(' · '),
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                  const SizedBox(height: 6),
                  Text(
                    s['plugin.unsupportedHint'],
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          if (plugins.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Center(child: Text(s['plugin.empty'])),
            ),
          for (final InstalledPlugin plugin in plugins) _pluginCard(context, s, plugin),
        ],
      ),
    );
  }

  Widget _pluginCard(BuildContext context, AppStrings s, InstalledPlugin plugin) {
    final String? incompatible = _manager.incompatibilityReason(plugin);
    final bool compatible = incompatible == null;
    final List<String> unsupported = plugin.manifest.supportedHooks
        .where((String hook) => !PluginManager.supportedHookEvents.contains(hook))
        .toList(growable: false);
    return Card(
      child: ExpansionTile(
        leading: Icon(
          plugin.enabled ? Icons.extension : Icons.extension_off_outlined,
          color: plugin.enabled ? Theme.of(context).colorScheme.primary : null,
        ),
        title: Text('${plugin.name} ${plugin.version}'),
        subtitle: Text(
          <String>[
            plugin.manifest.author.isEmpty ? s['plugin.unknownAuthor'] : plugin.manifest.author,
            _scopeLabel(s, plugin.scope),
            plugin.enabled ? s['plugin.enabled'] : s['plugin.disabled'],
            if (incompatible != null) s['plugin.incompatible'],
          ].join(' · '),
        ),
        trailing: Switch(
          value: plugin.enabled,
          onChanged: compatible
              ? (bool value) {
                  try {
                    _manager.setEnabled(plugin.id, value);
                    ref.read(dataRevisionProvider.notifier).state++;
                  } on Object catch (e) {
                    _snack('$e');
                  }
                }
              : null,
        ),
        childrenPadding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
        expandedCrossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          if (plugin.manifest.description.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Text(plugin.manifest.description),
            ),
          Wrap(
            spacing: 6,
            runSpacing: 4,
            children: <Widget>[
              for (final PluginPermission permission in plugin.manifest.permissions)
                Chip(
                  label: Text(_permissionLabel(s, permission)),
                  visualDensity: VisualDensity.compact,
                ),
            ],
          ),
          if (plugin.manifest.networkDomains.isNotEmpty)
            Text('${s['plugin.domains']}: ${plugin.manifest.networkDomains.join(', ')}'),
          if (unsupported.isNotEmpty)
            Text(
              s.t('plugin.unsupportedHooks', <String, Object?>{'list': unsupported.join(', ')}),
              style: TextStyle(color: Theme.of(context).colorScheme.tertiary),
            ),
          if (incompatible != null)
            Text(
              incompatible,
              style: TextStyle(color: Theme.of(context).colorScheme.error),
            ),
          if (plugin.lastError != null)
            Text(
              plugin.lastError!,
              style: TextStyle(color: Theme.of(context).colorScheme.tertiary),
            ),
          const SizedBox(height: 8),
          Row(
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: () => _editScope(plugin),
                icon: const Icon(Icons.account_tree_outlined, size: 18),
                label: Text(s['plugin.scope']),
              ),
              const SizedBox(width: 8),
              OutlinedButton.icon(
                onPressed: () => _showLogs(plugin),
                icon: const Icon(Icons.receipt_long_outlined, size: 18),
                label: Text(s['plugin.logs']),
              ),
              if (plugin.manifest.comfyWorkflowPath.isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                OutlinedButton.icon(
                  onPressed: () => _applyWorkflow(plugin),
                  icon: const Icon(Icons.account_tree_outlined, size: 18),
                  label: Text(s['plugin.applyWorkflow']),
                ),
              ],
              const Spacer(),
              TextButton.icon(
                onPressed: () => _uninstall(plugin),
                icon: Icon(Icons.delete_outline,
                    size: 18, color: Theme.of(context).colorScheme.error),
                label: Text(
                  s['plugin.uninstall'],
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  // ------------------------------------------------------------------ install

  Future<void> _installFromFile() async {
    final AppStrings s = ref.read(stringsProvider);
    try {
      final FilePickerResult? picked = await FilePicker.platform.pickFiles(
        dialogTitle: s['plugin.install'],
        type: FileType.custom,
        allowedExtensions: <String>['asterplugin', 'zip'],
      );
      final String? path = picked?.files.single.path;
      if (path == null) return;
      final Uint8List bytes = await File(path).readAsBytes();
      await _previewAndInstall(bytes, s['plugin.sourceFile']);
    } on AppException catch (e) {
      _snack(e.message);
    } on Object catch (e) {
      _snack(s.t('plugin.installFailed', <String, Object?>{'error': '$e'}));
    }
  }

  Future<void> _installExample() async {
    final AppStrings s = ref.read(stringsProvider);
    try {
      final ByteData data = await rootBundle.load('assets/plugins/example_rain_tone.asterplugin');
      await _previewAndInstall(data.buffer.asUint8List(), s['plugin.example']);
    } on Object catch (e) {
      _snack(s.t('plugin.installFailed', <String, Object?>{'error': '$e'}));
    }
  }

  Future<void> _previewAndInstall(Uint8List bytes, String source) async {
    final AppStrings s = ref.read(stringsProvider);
    setState(() => _busy = true);
    try {
      final PluginPackage package = _manager.parsePackage(bytes);
      final InstalledPlugin? previous = _runtime.plugins.byId(package.manifest.id);
      final List<PluginPermission> added = previous == null
          ? package.manifest.permissions
          : package.manifest.permissions
              .where((PluginPermission p) => !previous.manifest.has(p))
              .toList(growable: false);
      final bool? ok = await showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: Text(s.t('plugin.installTitle', <String, Object?>{'name': package.manifest.name})),
          content: SingleChildScrollView(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                Text('${s['plugin.version']}: ${package.manifest.version}'),
                Text('${s['plugin.api']}: ${package.manifest.apiVersion}'),
                Text('${s['plugin.minApp']}: ${package.manifest.minAppVersion}'),
                Text('${s['plugin.author']}: ${package.manifest.author}'),
                Text('${s['plugin.source']}: $source'),
                if (package.manifest.description.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 6),
                  Text(package.manifest.description),
                ],
                const SizedBox(height: 8),
                Text(s['plugin.permissions'], style: Theme.of(context).textTheme.labelLarge),
                for (final PluginPermission permission in package.manifest.permissions)
                  Text(
                    '· ${_permissionLabel(s, permission)}'
                    '${added.contains(permission) ? ' (${s['plugin.newPermission']})' : ''}',
                  ),
                const SizedBox(height: 8),
                Text('${s['plugin.files']}: ${package.files.length}'),
                for (final PluginPackageFile file in package.files.take(10))
                  Text(
                    '· ${file.path} (${(file.bytes.length / 1024).toStringAsFixed(1)} KB)',
                    style: Theme.of(context).textTheme.labelSmall,
                  ),
                if (package.files.length > 10)
                  Text('… ${package.files.length - 10} more',
                      style: Theme.of(context).textTheme.labelSmall),
                for (final String warning in package.warnings)
                  Text(
                    '! $warning',
                    style: TextStyle(color: Theme.of(context).colorScheme.tertiary),
                  ),
                const SizedBox(height: 8),
                Text(
                  s['plugin.permissionWarning'],
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ],
            ),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(s['common.cancel']),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(s['plugin.installConfirm']),
            ),
          ],
        ),
      );
      if (ok != true) return;
      final PluginInstallOutcome outcome = await _manager.installFromBytes(bytes, sourceName: source);
      ref.read(dataRevisionProvider.notifier).state++;
      _snack(
        outcome.usable
            ? s.t('plugin.installed', <String, Object?>{'name': outcome.plugin.name})
            : (outcome.incompatibleReason ?? s['plugin.incompatible']),
      );
    } on AppException catch (e) {
      _snack(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  // ------------------------------------------------------------------- actions

  Future<void> _editScope(InstalledPlugin plugin) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = _runtime;
    final List<World> worlds = runtime.worlds.list(limit: 200);
    final List<Story> stories = runtime.stories.recent(limit: 200);
    PluginScope scope = plugin.scope;
    String? scopeId = plugin.scopeId;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) => AlertDialog(
          title: Text(s['plugin.scope']),
          content: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              for (final PluginScope value in PluginScope.values)
                RadioListTile<PluginScope>(
                  value: value,
                  groupValue: scope,
                  title: Text(_scopeLabel(s, value)),
                  onChanged: (PluginScope? next) {
                    setState(() {
                      scope = next ?? scope;
                      scopeId = null;
                    });
                  },
                ),
              if (scope == PluginScope.world)
                DropdownButtonFormField<String>(
                  initialValue: scopeId,
                  decoration: InputDecoration(labelText: s['plugin.world']),
                  items: <DropdownMenuItem<String>>[
                    for (final World world in worlds)
                      DropdownMenuItem<String>(value: world.id, child: Text(world.title)),
                  ],
                  onChanged: (String? value) => setState(() => scopeId = value),
                ),
              if (scope == PluginScope.story)
                DropdownButtonFormField<String>(
                  initialValue: scopeId,
                  decoration: InputDecoration(labelText: s['plugin.story']),
                  items: <DropdownMenuItem<String>>[
                    for (final Story story in stories)
                      DropdownMenuItem<String>(value: story.id, child: Text(story.title)),
                  ],
                  onChanged: (String? value) => setState(() => scopeId = value),
                ),
            ],
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(s['common.cancel']),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(s['common.save']),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    try {
      _manager.setScope(plugin.id, scope, scopeId);
      ref.read(dataRevisionProvider.notifier).state++;
    } on AppException catch (e) {
      _snack(e.message);
    }
  }

  /// Applies a plugin-provided ComfyUI workflow to a user-chosen provider.
  /// The user stays in control of which endpoint receives it.
  Future<void> _applyWorkflow(InstalledPlugin plugin) async {
    final AppStrings s = ref.read(stringsProvider);
    final String? raw = _manager.readComfyWorkflow(plugin);
    if (raw == null) {
      _snack(s['plugin.workflowMissing']);
      return;
    }
    final List<ProviderProfile> providers = _runtime.providers
        .all()
        .where((ProviderProfile p) => p.kind == ProviderKind.comfyUi)
        .toList(growable: false);
    if (providers.isEmpty) {
      _snack(s['plugin.noComfy']);
      return;
    }
    final ProviderProfile? chosen = await showDialog<ProviderProfile>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['plugin.applyWorkflow']),
        children: <Widget>[
          for (final ProviderProfile provider in providers)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(provider),
              child: Text(provider.name),
            ),
        ],
      ),
    );
    if (chosen == null) return;
    final ComfyConfig comfy = chosen.comfy;
    _runtime.providers.upsert(
      chosen.copyWith(
        comfy: ComfyConfig(
          serverUrl: comfy.serverUrl,
          workflowJson: raw,
          positiveNode: comfy.positiveNode,
          negativeNode: comfy.negativeNode,
          steps: comfy.steps,
          cfg: comfy.cfg,
          width: comfy.width,
          height: comfy.height,
          samplerName: comfy.samplerName,
        ),
        updatedAt: _runtime.clock.nowUtc(),
      ),
      at: _runtime.clock.nowUtc(),
    );
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(s['plugin.workflowApplied']);
  }

  Future<void> _showLogs(InstalledPlugin plugin) async {    final AppStrings s = ref.read(stringsProvider);
    final List<Map<String, Object?>> logs = _runtime.plugins.logs(plugin.id);
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['plugin.logs']),
        content: SizedBox(
          width: double.maxFinite,
          child: logs.isEmpty
              ? Text(s['plugin.noLogs'])
              : ListView(
                  shrinkWrap: true,
                  children: <Widget>[
                    for (final Map<String, Object?> row in logs)
                      Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: Text(
                          '${row['level']} · ${row['message']}',
                          style: Theme.of(context).textTheme.labelSmall,
                        ),
                      ),
                  ],
                ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.close']),
          ),
        ],
      ),
    );
  }

  Future<void> _uninstall(InstalledPlugin plugin) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['plugin.uninstall']),
        content: Text(s.t('plugin.uninstallConfirm', <String, Object?>{'name': plugin.name})),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true) return;
    _manager.uninstall(plugin.id);
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(s.t('plugin.uninstalled', <String, Object?>{'name': plugin.name}));
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  String _scopeLabel(AppStrings s, PluginScope scope) => switch (scope) {
        PluginScope.global => s['plugin.scopeGlobal'],
        PluginScope.world => s['plugin.scopeWorld'],
        PluginScope.story => s['plugin.scopeStory'],
      };

  String _permissionLabel(AppStrings s, PluginPermission permission) => switch (permission) {
        PluginPermission.readStory => s['plugin.perm.readStory'],
        PluginPermission.readTranscript => s['plugin.perm.readTranscript'],
        PluginPermission.readSharedMemory => s['plugin.perm.readSharedMemory'],
        PluginPermission.modifyPrompt => s['plugin.perm.modifyPrompt'],
        PluginPermission.modifyDisplay => s['plugin.perm.modifyDisplay'],
        PluginPermission.pluginStorage => s['plugin.perm.storage'],
        PluginPermission.network => s['plugin.perm.network'],
        PluginPermission.pickFiles => s['plugin.perm.files'],
      };
}
