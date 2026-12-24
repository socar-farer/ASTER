// Preset management, prompt-order editing, lossless import/export and sampling.
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
// ignore: deprecated_member_use
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import '../../app/providers.dart';
import '../../core/context/macros.dart';
import '../../core/domain/preset.dart';
import '../../core/domain/story.dart';
import '../../core/logger.dart' show redact;
import '../../core/services/app_runtime.dart';
import '../../core/services/preset_bridge.dart';
import '../../core/tavern/preset.dart' as tavern;
import '../../l10n/strings.dart';

export '../../core/services/preset_bridge.dart'
    show
        appendBlockToPromptOrder,
        addBlockToPromptOrder,
        isPresetBlockIdentifierAvailable,
        movePresetBlock,
        removeBlockFromPromptOrder,
        removeFromPromptOrder,
        renamePresetBlockIdentifier,
        reorderPresetBlocks;

const Size _touchMinSize = Size(44, 44);
const ButtonStyle _touchStyle =
    ButtonStyle(minimumSize: WidgetStatePropertyAll<Size>(_touchMinSize));

/// Opens the preset list scoped to [storyId] when supplied.
Future<void> openPresetEditor(BuildContext context, {String? storyId}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => PresetEditorPage(storyId: storyId),
    ),
  );
}

/// Imports [jsonText] into [storyId]'s scope (or global when null).
///
/// The imported preset becomes an explicit active preset for [storyId] so a
/// global default never shadows an in-story import. It becomes the scope
/// default only when that scope has no default yet.
Preset importTavernPresetIntoRuntime(
  AppRuntime runtime,
  String jsonText, {
  String? storyId,
  String? fileName,
}) {
  final tavern.TavernPreset? parsed = tavern.parsePresetJson(jsonText);
  if (parsed == null) throw const FormatException('Invalid preset JSON');
  final List<Preset> scopePresets = runtime.presets
      .all(storyId: storyId)
      .where((Preset item) => item.storyId == storyId)
      .toList(growable: false);
  final bool hasScopeDefault = scopePresets.any((Preset item) => item.isDefault);
  final String baseName =
      fileName == null || fileName.trim().isEmpty ? 'Preset' : p.basenameWithoutExtension(fileName);
  final DateTime now = runtime.clock.nowUtc();
  final Preset preset = presetFromTavern(
    parsed,
    id: runtime.newId(),
    storyId: storyId,
    fallbackName: baseName,
    now: now,
    isDefault: !hasScopeDefault,
  );
  runtime.presets.upsert(preset);
  if (!hasScopeDefault) {
    runtime.presets.setDefault(preset.id, at: now);
  }
  if (storyId != null) {
    final Story? story = runtime.stories.byId(storyId);
    if (story != null) {
      runtime.stories.updateSettings(
        storyId,
        story.settings.copyWith(activePresetId: preset.id),
      );
    }
  }
  return runtime.presets.byId(preset.id) ?? preset;
}

class PresetEditorPage extends ConsumerStatefulWidget {
  const PresetEditorPage({super.key, this.storyId});

  final String? storyId;

  @override
  ConsumerState<PresetEditorPage> createState() => _PresetEditorPageState();
}

class _PresetEditorPageState extends ConsumerState<PresetEditorPage> {
  bool _busy = false;
  String? _error;

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final AppRuntime runtime = ref.watch(runtimeProvider);
    final List<Preset> presets = runtime.presets.all(storyId: widget.storyId);
    final StorySettings? storySettings =
        widget.storyId == null ? null : runtime.stories.byId(widget.storyId!)?.settings;
    final Preset? fallbackDefault =
        widget.storyId != null && storySettings != null && storySettings.activePresetId == null
            ? runtime.presets.defaultFor(widget.storyId!)
            : null;

    return Scaffold(
      appBar: AppBar(
        title: Text(s['preset.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['preset.importPaste'],
            onPressed: _busy ? null : _showPasteImportDialog,
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            icon: const Icon(Icons.content_paste),
          ),
          IconButton(
            tooltip: s['preset.import'],
            onPressed: _busy ? null : _importFromFile,
            constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
            icon: const Icon(Icons.file_download_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: <Widget>[
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.icon(
                key: const ValueKey<String>('preset-new-button'),
                style: _touchStyle,
                onPressed: _busy ? null : () => _openEditor(isNew: true),
                icon: const Icon(Icons.add),
                label: Text(s['preset.newPreset']),
              ),
              OutlinedButton.icon(
                style: _touchStyle,
                onPressed: _busy ? null : _showImportChoiceDialog,
                icon: const Icon(Icons.file_open_outlined),
                label: Text(s['preset.import']),
              ),
            ],
          ),
          if (widget.storyId != null) ...<Widget>[
            const SizedBox(height: 8),
            Text(
              s['preset.defaultCandidateScopeNote'],
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
          if (_error != null) ...<Widget>[
            const SizedBox(height: 10),
            Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
          ],
          if (_busy) ...<Widget>[
            const SizedBox(height: 14),
            const LinearProgressIndicator(minHeight: 2),
          ],
          const SizedBox(height: 12),
          if (presets.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 32),
              child: Center(
                child: Text(
                  s['preset.empty'],
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
            )
          else
            for (final Preset preset in presets) ...<Widget>[
              _buildPresetCard(
                context,
                s: s,
                theme: theme,
                scheme: scheme,
                runtime: runtime,
                preset: preset,
                storySettings: storySettings,
                fallbackDefault: fallbackDefault,
              ),
              const SizedBox(height: 10),
            ],
        ],
      ),
    );
  }

  Widget _buildPresetCard(
    BuildContext context, {
    required AppStrings s,
    required ThemeData theme,
    required ColorScheme scheme,
    required AppRuntime runtime,
    required Preset preset,
    required StorySettings? storySettings,
    required Preset? fallbackDefault,
  }) {
    final bool explicitActive = widget.storyId != null &&
        storySettings != null &&
        storySettings.activePresetId == preset.id;
    final bool ruleActive = widget.storyId != null &&
        storySettings != null &&
        storySettings.activePresetId == null &&
        fallbackDefault?.id == preset.id;
    final bool activeForStory = explicitActive || ruleActive;
    final int markers = preset.blocks.where((PresetBlock b) => b.isMarker).length;

    return Card(
      key: ValueKey<String>('preset-card-${preset.id}'),
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 10, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Expanded(
                  child: Text(
                    preset.name,
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                const SizedBox(width: 4),
                SizedBox(
                  width: 48,
                  height: 48,
                  child: PopupMenuButton<String>(
                    tooltip: s['preset.moreActions'],
                    icon: const Icon(Icons.more_vert),
                    onSelected: (String value) => _onMenuAction(preset, value),
                    itemBuilder: (BuildContext menuContext) => _menuItems(s, preset, scheme),
                  ),
                ),
              ],
            ),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                if (activeForStory)
                  _Badge(label: s['preset.activeForStory'], color: scheme.primary),
                if (preset.storyId == null && preset.isDefault)
                  _Badge(label: s['preset.globalDefault'], color: scheme.tertiary)
                else if (preset.storyId != null && preset.isDefault)
                  _Badge(label: s['preset.storyDefault'], color: scheme.tertiary),
                if (preset.enabled && !activeForStory && !preset.isDefault)
                  _Badge(label: s['preset.enabledCandidate'], color: scheme.secondary),
                if (!preset.enabled) _Badge(label: s['preset.blockOff'], color: scheme.error),
                _Badge(
                  label: preset.storyId == null ? s['preset.global'] : s['preset.storyScoped'],
                  color: scheme.outline,
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              <String>[
                s.t('preset.blocks', <String, Object?>{'n': '${preset.blocks.length}'}),
                if (markers > 0) s.t('preset.markerCount', <String, Object?>{'n': '$markers'}),
              ].join(' · '),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (preset.description.trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                preset.description.trim(),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            if (preset.authorsNote.trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                s.t('preset.authorsNote', <String, Object?>{
                  'depth': '${preset.authorsNoteDepth}',
                }),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            if (preset.prefill.trim().isNotEmpty) ...<Widget>[
              const SizedBox(height: 4),
              Text(
                s.t('preset.prefill', <String, Object?>{'text': preset.prefill}),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
            if (widget.storyId != null) ...<Widget>[
              const SizedBox(height: 8),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  FilledButton.tonal(
                    key: ValueKey<String>('preset-use-${preset.id}'),
                    style: _touchStyle,
                    onPressed: () => _toggleStoryUse(preset, explicitActive),
                    child: Text(
                      explicitActive
                          ? s['preset.unuseForCurrentStory']
                          : s['preset.useForCurrentStory'],
                    ),
                  ),
                  OutlinedButton.icon(
                    style: _touchStyle,
                    onPressed: () => _openEditor(preset: preset),
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    label: Text(s['common.edit']),
                  ),
                ],
              ),
            ] else ...<Widget>[
              const SizedBox(height: 8),
              OutlinedButton.icon(
                style: _touchStyle,
                onPressed: () => _openEditor(preset: preset),
                icon: const Icon(Icons.edit_outlined, size: 18),
                label: Text(s['common.edit']),
              ),
            ],
            const SizedBox(height: 4),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s['preset.candidateEnabledSwitch'],
                    style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
                const SizedBox(width: 8),
                SizedBox(
                  height: 48,
                  child: Switch(
                    value: preset.enabled,
                    onChanged: (bool value) => _toggleCandidate(preset, value),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  List<PopupMenuEntry<String>> _menuItems(
    AppStrings s,
    Preset preset,
    ColorScheme scheme,
  ) {
    return <PopupMenuEntry<String>>[
      PopupMenuItem<String>(value: 'edit', child: Text(s['common.edit'])),
      if (widget.storyId != null)
        PopupMenuItem<String>(
          value: 'duplicateStory',
          child: Text(s['preset.duplicateStory']),
        ),
      PopupMenuItem<String>(
        value: 'duplicateGlobal',
        child: Text(widget.storyId == null ? s['common.copy'] : s['preset.duplicateGlobal']),
      ),
      PopupMenuItem<String>(
        value: 'default',
        enabled: !preset.isDefault,
        child: Text(s['preset.makeDefault']),
      ),
      PopupMenuItem<String>(
        value: 'scope',
        enabled: widget.storyId != null || preset.storyId != null,
        child: Text(s['preset.toggleScope']),
      ),
      PopupMenuItem<String>(value: 'export', child: Text(s['preset.exportJson'])),
      PopupMenuItem<String>(
        value: 'delete',
        child: Text(s['common.delete'], style: TextStyle(color: scheme.error)),
      ),
    ];
  }

  Future<void> _onMenuAction(Preset preset, String action) async {
    switch (action) {
      case 'edit':
        await _openEditor(preset: preset);
      case 'duplicateStory':
        _duplicate(preset, widget.storyId);
      case 'duplicateGlobal':
        _duplicate(preset, null);
      case 'default':
        _makeDefault(preset);
      case 'scope':
        await _changeScope(preset);
      case 'export':
        await _showExportDialog(preset);
      case 'delete':
        await _delete(preset);
    }
  }

  void _toggleCandidate(Preset preset, bool enabled) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.presets.upsert(preset.copyWith(enabled: enabled, updatedAt: runtime.clock.nowUtc()));
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  void _toggleStoryUse(Preset preset, bool explicitActive) {
    final String? storyId = widget.storyId;
    if (storyId == null) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(storyId);
    if (story == null) return;
    final StorySettings next = explicitActive
        ? story.settings.copyWith(clearActivePresetId: true)
        : story.settings.copyWith(activePresetId: preset.id);
    runtime.stories.updateSettings(storyId, next);
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  void _makeDefault(Preset preset) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.presets.setDefault(preset.id, at: runtime.clock.nowUtc());
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  void _duplicate(Preset source, String? targetStoryId) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final AppStrings s = ref.read(stringsProvider);
    final DateTime now = runtime.clock.nowUtc();
    final Preset copy = Preset(
      id: runtime.newId(),
      storyId: targetStoryId,
      name: s.t('preset.copyName', <String, Object?>{'name': source.name}),
      description: source.description,
      blocks: <PresetBlock>[
        for (final PresetBlock b in source.blocks) PresetBlock.fromJson(b.toJson()),
      ],
      prefill: source.prefill,
      authorsNote: source.authorsNote,
      authorsNoteDepth: source.authorsNoteDepth,
      enabled: source.enabled,
      isDefault: false,
      promptOrder: List<String>.of(source.promptOrder),
      promptOrderGroups: _copyMap(source.promptOrderGroups),
      samplingJson: _copyMap(source.samplingJson),
      rawExtensions: _copyMap(source.rawExtensions),
      source: source.source,
      revision: 1,
      createdAt: now,
      updatedAt: now,
    );
    runtime.presets.upsert(copy);
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  Future<void> _changeScope(Preset preset) async {
    final AppStrings s = ref.read(stringsProvider);
    final String? targetStoryId = preset.storyId == null ? widget.storyId : null;
    final String targetLabel =
        targetStoryId == null ? s['preset.scopeGlobal'] : s['preset.scopeStory'];
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(s['preset.scopeChangeTitle']),
        content: Text(
          s.t('preset.scopeChangeBody', <String, Object?>{
            'name': preset.name,
            'target': targetLabel,
          }),
        ),
        actions: <Widget>[
          TextButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s['common.confirm']),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.presets.upsert(
      preset.copyWith(
        storyId: targetStoryId,
        clearStory: targetStoryId == null,
        isDefault: false,
        updatedAt: runtime.clock.nowUtc(),
      ),
    );
    invalidateData(ref);
    setState(() {});
  }

  Future<void> _openEditor({Preset? preset, bool isNew = false}) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final DateTime now = runtime.clock.nowUtc();
    final AppStrings s = ref.read(stringsProvider);
    final Preset draft = preset ??
        Preset(
          id: runtime.newId(),
          storyId: widget.storyId,
          name: s['preset.untitled'],
          enabled: true,
          isDefault: false,
          createdAt: now,
          updatedAt: now,
        );
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (BuildContext context) => PresetDetailPage(
          preset: draft,
          storyId: widget.storyId,
          isNew: preset == null || isNew,
        ),
      ),
    );
    if (mounted) {
      invalidateData(ref);
      setState(() {});
    }
  }

  Future<void> _showExportDialog(Preset preset) async {
    final AppStrings s = ref.read(stringsProvider);
    final ScaffoldMessengerState messenger = ScaffoldMessenger.of(context);
    final String jsonText = exportPresetToTavernJson(preset);
    await showDialog<void>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(s['preset.exportTitle']),
        content: SizedBox(
          width: 560,
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 420),
            child: SingleChildScrollView(child: SelectableText(jsonText)),
          ),
        ),
        actions: <Widget>[
          TextButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(),
            child: Text(s['common.close']),
          ),
          TextButton.icon(
            style: _touchStyle,
            onPressed: () async {
              try {
                final Directory dir = await getApplicationDocumentsDirectory();
                final String safeName = _safeFileName(preset.name);
                final String path = p.join(
                  dir.path,
                  '$safeName-${DateTime.now().millisecondsSinceEpoch}.json',
                );
                await File(path).writeAsString(jsonText, flush: true);
                messenger.showSnackBar(
                  SnackBar(
                      content: Text(s.t('preset.savedToFile', <String, Object?>{'path': path}))),
                );
              } on Object catch (e) {
                messenger.showSnackBar(
                  SnackBar(
                    content: Text(
                      s.t('preset.fileWriteFailed', <String, Object?>{
                        'message': redact(e.toString()),
                      }),
                    ),
                  ),
                );
              }
            },
            icon: const Icon(Icons.save_outlined, size: 18),
            label: Text(s['preset.saveToFile']),
          ),
          FilledButton.icon(
            style: _touchStyle,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: jsonText));
              if (dialogContext.mounted) Navigator.of(dialogContext).pop();
              messenger.showSnackBar(SnackBar(content: Text(s['preset.copiedToClipboard'])));
            },
            icon: const Icon(Icons.copy, size: 18),
            label: Text(s['preset.copyToClipboard']),
          ),
        ],
      ),
    );
  }

  Future<void> _delete(Preset preset) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<Story> referencingStories = <Story>[
      for (final Story story in runtime.stories.recent(limit: 100000, includeArchived: true))
        if (story.settings.activePresetId == preset.id) story,
    ];
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        title: Text(
          s.t('preset.deleteConfirm', <String, Object?>{'name': preset.name}),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(preset.name),
            if (referencingStories.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Text(
                s['preset.deleteActiveWarning'],
                style: TextStyle(color: Theme.of(dialogContext).colorScheme.error),
              ),
            ],
          ],
        ),
        actions: <Widget>[
          TextButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    for (final Story story in referencingStories) {
      runtime.stories.updateSettings(story.id, story.settings.copyWith(clearActivePresetId: true));
    }
    runtime.presets.delete(preset.id);
    invalidateData(ref);
    setState(() {});
  }

  Future<void> _showImportChoiceDialog() async {
    final AppStrings s = ref.read(stringsProvider);
    final String? choice = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => SimpleDialog(
        title: Text(s['preset.import']),
        children: <Widget>[
          ListTile(
            leading: const Icon(Icons.file_open_outlined),
            title: Text(s['preset.importFromFile']),
            onTap: () => Navigator.of(dialogContext).pop('file'),
          ),
          ListTile(
            leading: const Icon(Icons.content_paste),
            title: Text(s['preset.importPaste']),
            onTap: () => Navigator.of(dialogContext).pop('paste'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == 'file') {
      await _importFromFile();
    } else {
      await _showPasteImportDialog();
    }
  }

  Future<void> _showPasteImportDialog() async {
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController controller = TextEditingController();
    String? localError;
    bool importedAny = false;
    try {
      await showDialog<void>(
        context: context,
        builder: (BuildContext dialogContext) => StatefulBuilder(
          builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
            title: Text(s['preset.import']),
            content: SizedBox(
              width: 560,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  TextField(
                    controller: controller,
                    minLines: 6,
                    maxLines: 12,
                    decoration: InputDecoration(
                      labelText: s['preset.jsonInputLabel'],
                      border: const OutlineInputBorder(),
                    ),
                  ),
                  if (localError != null) ...<Widget>[
                    const SizedBox(height: 8),
                    Text(
                      localError!,
                      style: TextStyle(color: Theme.of(context).colorScheme.error),
                    ),
                  ],
                ],
              ),
            ),
            actions: <Widget>[
              TextButton(
                style: _touchStyle,
                onPressed: () => Navigator.of(dialogContext).pop(),
                child: Text(s['common.cancel']),
              ),
              FilledButton(
                style: _touchStyle,
                onPressed: () {
                  try {
                    importTavernPresetIntoRuntime(
                      ref.read(runtimeProvider),
                      controller.text,
                      storyId: widget.storyId,
                    );
                    importedAny = true;
                    Navigator.of(dialogContext).pop();
                  } on Object catch (e) {
                    setLocal(() {
                      localError = s.t('preset.parseFailed', <String, Object?>{
                        'message': redact(e.toString()),
                      });
                    });
                  }
                },
                child: Text(s['preset.import']),
              ),
            ],
          ),
        ),
      );
    } finally {
      controller.dispose();
    }
    if (!mounted || !importedAny) return;
    final List<Preset> presets = ref.read(runtimeProvider).presets.all(storyId: widget.storyId);
    invalidateData(ref);
    setState(() => _error = null);
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          s.t('preset.imported', <String, Object?>{
            'name': presets.isEmpty ? '' : presets.first.name,
          }),
        ),
      ),
    );
  }

  Future<void> _importFromFile() async {
    final AppStrings s = ref.read(stringsProvider);
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['json'],
        withData: true,
      );
      if (result == null || result.files.isEmpty) return;
      final PlatformFile file = result.files.single;
      Uint8List? bytes = file.bytes;
      if (bytes == null && file.path != null) {
        bytes = await File(file.path!).readAsBytes();
      }
      if (bytes == null) {
        if (mounted) {
          setState(
            () => _error = s.t('preset.parseFailed', <String, Object?>{'message': file.name}),
          );
        }
        return;
      }
      importTavernPresetIntoRuntime(
        ref.read(runtimeProvider),
        utf8.decode(bytes, allowMalformed: true),
        storyId: widget.storyId,
        fileName: file.name,
      );
      if (!mounted) return;
      invalidateData(ref);
      setState(() => _error = null);
      final List<Preset> scoped = ref.read(runtimeProvider).presets.all(storyId: widget.storyId);
      final Story? story =
          widget.storyId == null ? null : ref.read(runtimeProvider).stories.byId(widget.storyId!);
      Preset? imported;
      if (story?.settings.activePresetId != null) {
        imported = ref.read(runtimeProvider).presets.byId(story!.settings.activePresetId!);
      }
      imported ??= scoped.isEmpty ? null : scoped.first;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            s.t('preset.imported', <String, Object?>{'name': imported?.name ?? file.name}),
          ),
        ),
      );
    } on Object catch (e) {
      if (mounted) {
        setState(
          () => _error = s.t('preset.parseFailed', <String, Object?>{
            'message': redact(e.toString()),
          }),
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  String _safeFileName(String name) {
    final String cleaned = name.replaceAll(RegExp(r'[\\/:*?"<>|]'), '_').trim();
    return cleaned.isEmpty ? 'preset' : cleaned;
  }
}

Map<String, Object?> _copyMap(Map<String, Object?> value) =>
    value.map((String k, Object? v) => MapEntry<String, Object?>(k, _copyJson(v)));

Object? _copyJson(Object? value) {
  if (value is Map) {
    return value.map(
      (Object? k, Object? v) => MapEntry<String, Object?>('$k', _copyJson(v)),
    );
  }
  if (value is List) return value.map<Object?>(_copyJson).toList(growable: false);
  return value;
}

class PresetDetailPage extends ConsumerStatefulWidget {
  const PresetDetailPage({
    super.key,
    required this.preset,
    this.storyId,
    this.isNew = false,
  });

  final Preset preset;
  final String? storyId;
  final bool isNew;

  @override
  ConsumerState<PresetDetailPage> createState() => _PresetDetailPageState();
}

class _PresetDetailPageState extends ConsumerState<PresetDetailPage> {
  late Preset _draft;
  late final TextEditingController _name;
  late final TextEditingController _description;
  late final TextEditingController _prefill;
  late final TextEditingController _authorsNote;
  late final TextEditingController _authorsNoteDepth;
  final Set<String> _ignoredPreviewMacros = <String>{};
  late bool _storyScoped;
  late final int _baseRevision;
  String? _detailError;

  @override
  void initState() {
    super.initState();
    _draft = widget.preset;
    _name = TextEditingController(text: _draft.name);
    _description = TextEditingController(text: _draft.description);
    _prefill = TextEditingController(text: _draft.prefill);
    _authorsNote = TextEditingController(text: _draft.authorsNote);
    _authorsNoteDepth = TextEditingController(text: '${_draft.authorsNoteDepth}');
    _storyScoped = _draft.storyId != null;
    _baseRevision = _draft.revision;
  }

  @override
  void dispose() {
    _name.dispose();
    _description.dispose();
    _prefill.dispose();
    _authorsNote.dispose();
    _authorsNoteDepth.dispose();
    super.dispose();
  }

  String? get _scopeStoryId => widget.storyId ?? _draft.storyId;

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<PresetBlock> listed = orderedListedBlocks(_draft);
    final List<PresetBlock> unlisted = unlistedBlocksOf(_draft);
    final List<String> groupKeys = <String>[
      for (final MapEntry<String, Object?> e in _draft.promptOrderGroups.entries)
        if (e.value is Map) e.key,
    ];
    final String? activeGroupKey = groupKeys.contains(_draft.activePromptOrderCharacterId)
        ? _draft.activePromptOrderCharacterId
        : (groupKeys.isEmpty ? null : groupKeys.first);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.isNew ? s['preset.newPreset'] : _draft.name),
        actions: <Widget>[
          TextButton(
            key: const ValueKey<String>('preset-save-action'),
            style: _touchStyle,
            onPressed: _save,
            child: Text(s['common.save']),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 40),
        children: <Widget>[
          TextField(
            key: const ValueKey<String>('preset-name-field'),
            controller: _name,
            decoration: InputDecoration(labelText: s['preset.nameLabel']),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey<String>('preset-description-field'),
            controller: _description,
            minLines: 1,
            maxLines: 3,
            decoration: InputDecoration(labelText: s['preset.descriptionLabel']),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            key: ValueKey<String>('preset-scope-${_storyScoped ? 'story' : 'global'}'),
            initialValue: _storyScoped && _scopeStoryId != null ? 'story' : 'global',
            decoration: InputDecoration(labelText: s['preset.scopeLabel']),
            items: <DropdownMenuItem<String>>[
              DropdownMenuItem<String>(
                value: 'global',
                child: Text(s['preset.scopeGlobal']),
              ),
              if (_scopeStoryId != null)
                DropdownMenuItem<String>(
                  value: 'story',
                  child: Text(s['preset.scopeStory']),
                ),
            ],
            onChanged: (String? value) {
              if (value == null) return;
              setState(() => _storyScoped = value == 'story');
            },
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey<String>('preset-prefill-field'),
            controller: _prefill,
            minLines: 1,
            maxLines: 3,
            decoration: InputDecoration(labelText: s['preset.prefillLabel']),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey<String>('preset-authors-note-field'),
            controller: _authorsNote,
            minLines: 2,
            maxLines: 5,
            decoration: InputDecoration(labelText: s['preset.authorsNoteLabel']),
          ),
          const SizedBox(height: 12),
          TextField(
            key: const ValueKey<String>('preset-authors-note-depth-field'),
            controller: _authorsNoteDepth,
            keyboardType: TextInputType.number,
            decoration: InputDecoration(labelText: s['preset.authorsNoteDepthLabel']),
          ),
          ExpansionTile(
            key: const Key('presetMacroPreviewExpansion'),
            tilePadding: EdgeInsets.zero,
            onExpansionChanged: (_) => setState(() {}),
            title: Text(s['preset.macroPreviewTitle']),
            subtitle: Text(s['preset.macroPreviewHint'], style: theme.textTheme.labelSmall),
            children: <Widget>[
              _buildMacroPreviewBody(context, s),
            ],
          ),
          if (groupKeys.isNotEmpty && activeGroupKey != null) ...<Widget>[
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              key: ValueKey<String>('preset-order-group-$activeGroupKey'),
              initialValue: activeGroupKey,
              decoration: InputDecoration(labelText: s['preset.orderGroupSelector']),
              items: <DropdownMenuItem<String>>[
                for (final String key in groupKeys)
                  DropdownMenuItem<String>(
                    value: key,
                    child: Text(
                      _groupItemLabel(s, key, _draft.promptOrderGroups[key]),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged: (String? value) {
                if (value == null) return;
                setState(() => _draft = switchPromptOrderGroup(_draft, value));
              },
            ),
          ],
          if (_detailError != null) ...<Widget>[
            const SizedBox(height: 12),
            Text(_detailError!, style: theme.textTheme.bodyMedium?.copyWith(color: scheme.error)),
          ],
          const SizedBox(height: 20),
          Text(s['preset.blocksSection'], style: theme.textTheme.titleSmall),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.tonalIcon(
                key: const ValueKey<String>('preset-new-block-button'),
                style: _touchStyle,
                onPressed: _createBlock,
                icon: const Icon(Icons.add),
                label: Text(s['preset.newBlock']),
              ),
              OutlinedButton.icon(
                style: _touchStyle,
                onPressed: _insertMarker,
                icon: const Icon(Icons.push_pin_outlined),
                label: Text(s['preset.insertMarker']),
              ),
            ],
          ),
          const SizedBox(height: 8),
          if (listed.isNotEmpty)
            ReorderableListView(
              shrinkWrap: true,
              physics: const NeverScrollableScrollPhysics(),
              buildDefaultDragHandles: true,
              onReorderItem: (int oldIndex, int newIndex) {
                // onReorderItem supplies the index after removal; convert back
                // to the ReorderableListView callback convention used by the bridge.
                final int callbackIndex = newIndex > oldIndex ? newIndex + 1 : newIndex;
                setState(() {
                  _draft = reorderPresetBlocks(_draft, oldIndex, callbackIndex);
                });
              },
              children: <Widget>[
                for (int i = 0; i < listed.length; i++)
                  _BlockCard(
                    key: ValueKey<String>('listed-block-${listed[i].identifier}'),
                    block: listed[i],
                    listed: true,
                    isFirst: i == 0,
                    isLast: i == listed.length - 1,
                    strings: s,
                    onEnabled: (bool value) => _setBlockEnabled(listed[i], value),
                    onEdit: () => _editBlock(listed[i]),
                    onDuplicate: () => _duplicateBlock(listed[i]),
                    onDelete: () => _deleteBlock(listed[i]),
                    onToggleOrder: () => _removeFromOrder(listed[i]),
                    onMoveUp: () => _moveBlock(listed[i], -1),
                    onMoveDown: () => _moveBlock(listed[i], 1),
                    onKeepStored: () => _keepStoredOnly(listed[i]),
                  ),
              ],
            ),
          const SizedBox(height: 12),
          Text(s['preset.unlistedSection'], style: theme.textTheme.titleSmall),
          const SizedBox(height: 6),
          for (final PresetBlock block in unlisted)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: _BlockCard(
                key: ValueKey<String>('unlisted-block-${block.identifier}'),
                block: block,
                listed: false,
                isFirst: false,
                isLast: true,
                strings: s,
                onEnabled: (bool value) => _setBlockEnabled(block, value),
                onEdit: () => _editBlock(block),
                onDuplicate: () => _duplicateBlock(block),
                onDelete: () => _deleteBlock(block),
                onToggleOrder: () => _appendToOrder(block),
                onMoveUp: null,
                onMoveDown: null,
                onKeepStored: () => _keepStoredOnly(block),
              ),
            ),
          const SizedBox(height: 16),
          _buildSamplingSection(context, s, theme, scheme),
          const SizedBox(height: 20),
          FilledButton.icon(
            key: const ValueKey<String>('preset-save-bottom'),
            style: _touchStyle,
            onPressed: _save,
            icon: const Icon(Icons.save_outlined),
            label: Text(s['common.save']),
          ),
        ],
      ),
    );
  }

  Widget _buildMacroPreviewBody(BuildContext context, AppStrings s) {
    final ThemeData theme = Theme.of(context);
    final MacroRuntimeState simState = MacroRuntimeState(
      seed: 42,
      now: DateTime(2026, 1, 5, 20, 0),
    );
    final MacroContext ctx = MacroContext(
      char: s['preset.previewSampleChar'],
      user: s['preset.previewSampleUser'],
      world: 'Demo',
      persona: s['preset.previewSampleUser'],
      time: '20:00',
      date: '2026-01-05',
      weekday: 'Monday',
      seed: 42,
      state: simState,
    );
    final List<String> expandedParts = <String>[];
    final Set<String> unknownTokens = <String>{};
    void expandOne(String raw, String label) {
      if (raw.trim().isEmpty) return;
      final MacroExpansionResult r = applyMacrosDetailed(raw, ctx, block: label);
      expandedParts.add(r.text);
      for (final UnknownMacroOccurrence u in r.unknownMacros) {
        if (!_ignoredPreviewMacros.contains(u.token)) unknownTokens.add(u.token);
      }
    }

    for (final PresetBlock b in orderedListedBlocks(_draft)) {
      if (!b.enabled || b.isMarker) continue;
      expandOne(b.content, b.name.isEmpty ? b.identifier : b.name);
    }
    expandOne(_prefill.text, 'prefill');

    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (unknownTokens.isNotEmpty) ...<Widget>[
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(8),
              color: theme.colorScheme.tertiaryContainer.withValues(alpha: 0.55),
              child: Text(
                s.t('preset.macroPreviewUnknownWarning',
                    <String, Object?>{'macros': unknownTokens.join('、')}),
                style: TextStyle(color: theme.colorScheme.onTertiaryContainer),
              ),
            ),
            const SizedBox(height: 6),
            Wrap(
              spacing: 6,
              runSpacing: 4,
              children: <Widget>[
                for (final String token in unknownTokens)
                  ActionChip(
                    label: Text(s.t('preset.macroIgnoreToken', <String, Object?>{'token': token})),
                    onPressed: () => setState(() => _ignoredPreviewMacros.add(token)),
                  ),
              ],
            ),
            const SizedBox(height: 8),
          ],
          SelectableText(
            expandedParts.isEmpty ? '—' : expandedParts.join('\n\n'),
            style: theme.textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Text(
            s.t('preset.macroPreviewSampleVars', <String, Object?>{
              'vars': jsonEncode(simState.variables),
            }),
            style: theme.textTheme.labelSmall,
          ),
        ],
      ),
    );
  }

  String _groupItemLabel(AppStrings s, String key, Object? rawGroup) {
    final Map<Object?, Object?> group = rawGroup is Map ? rawGroup : const <Object?, Object?>{};
    final Object? cid = group['character_id'];
    final Object? rawOrder = group['order'];
    final int count = rawOrder is List ? rawOrder.length : (rawOrder is Map ? rawOrder.length : 0);
    return s.t('preset.orderGroupLabel', <String, Object?>{
      'id': cid?.toString() ?? key,
      'n': '$count',
    });
  }

  Widget _buildSamplingSection(
    BuildContext context,
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final String? storyId = widget.storyId;
    final Story? story = storyId == null ? null : runtime.stories.byId(storyId);
    final StorySettings? current = story?.settings;
    final List<MapEntry<String, Object?>> samplingEntries = _draft.samplingJson.entries
        .where((MapEntry<String, Object?> e) => !e.key.startsWith('__aster_'))
        .toList()
      ..sort((MapEntry<String, Object?> a, MapEntry<String, Object?> b) => a.key.compareTo(b.key));

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s['presetSampling.section'], style: theme.textTheme.titleSmall),
            const SizedBox(height: 8),
            if (samplingEntries.isEmpty)
              Text(s['presetSampling.empty'], style: theme.textTheme.bodySmall)
            else
              for (final MapEntry<String, Object?> entry in samplingEntries)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Text(
                    s.t('presetSampling.entry', <String, Object?>{
                      'key': entry.key,
                      'value': '${entry.value}',
                    }),
                    style: theme.textTheme.bodySmall,
                  ),
                ),
            if (current != null) ...<Widget>[
              const SizedBox(height: 12),
              Text(s['presetSampling.diffTitle'], style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              if (_diffRows(s, current).isEmpty)
                Text(s['presetSampling.noDiff'], style: theme.textTheme.bodySmall)
              else
                for (final String line in _diffRows(s, current))
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 2),
                    child: Text(line,
                        style: theme.textTheme.bodySmall?.copyWith(color: scheme.primary)),
                  ),
              if (current.samplingSourceLabel.isNotEmpty) ...<Widget>[
                const SizedBox(height: 6),
                Text(
                  s.t('presetSampling.fromPreset', <String, Object?>{
                    'name': _sourceDisplayName(current),
                  }),
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.secondary),
                ),
              ],
            ],
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                style: _touchStyle,
                onPressed: storyId == null || story == null ? null : () => _applySampling(storyId),
                icon: const Icon(Icons.science_outlined),
                label: Text(s['presetSampling.apply']),
              ),
            ),
            if (storyId == null || story == null) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                s['presetSampling.needStory'],
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ],
        ),
      ),
    );
  }

  List<String> _diffRows(AppStrings s, StorySettings current) {
    final Map<String, ({Object? current, Object? recommended})> diff =
        comparePresetSampling(current, _draft);
    return <String>[
      for (final MapEntry<String, ({Object? current, Object? recommended})> e in diff.entries)
        if (e.value.current != e.value.recommended)
          s.t('presetSampling.compareRow', <String, Object?>{
            'key': e.key,
            'current': '${e.value.current}',
            'recommended': '${e.value.recommended}',
          }),
    ];
  }

  String _sourceDisplayName(StorySettings settings) {
    final Object? snapshotName = settings.samplingPresetSnapshot['presetName'];
    if (snapshotName is String && snapshotName.isNotEmpty) return snapshotName;
    return settings.samplingSourceLabel.replaceFirst(RegExp(r'^preset:[^:]*:'), '');
  }

  void _applySampling(String storyId) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(storyId);
    if (story == null) return;
    final StorySettings next = applyPresetSamplingToSettings(story.settings, _draft);
    runtime.stories.updateSettings(storyId, next);
    invalidateData(ref);
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ref.read(stringsProvider)['presetSampling.applied'])),
    );
  }

  void _setBlockEnabled(PresetBlock target, bool value) {
    setState(() {
      _draft = _draft.copyWith(
        blocks: <PresetBlock>[
          for (final PresetBlock b in _draft.blocks)
            b.identifier == target.identifier ? b.copyWith(enabled: value) : b,
        ],
      );
    });
  }

  void _moveBlock(PresetBlock block, int delta) {
    setState(() {
      _draft = movePresetBlock(_draft, block.identifier, delta);
    });
  }

  void _appendToOrder(PresetBlock block) {
    setState(() {
      _draft = appendBlockToPromptOrder(_draft, block.identifier);
    });
  }

  void _removeFromOrder(PresetBlock block) {
    setState(() {
      _draft = removeBlockFromPromptOrder(_draft, block.identifier);
    });
  }

  void _keepStoredOnly(PresetBlock block) {
    setState(() {
      _draft = removeBlockFromPromptOrder(_draft, block.identifier);
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(ref.read(stringsProvider)['preset.storedOnlyHint'])),
    );
  }

  String _uniqueBlockId(String base) {
    final String clean = base.trim().isEmpty ? 'prompt' : base.trim();
    String candidate = clean;
    int suffix = 2;
    while (_draft.blocks.any((PresetBlock b) => b.identifier == candidate)) {
      candidate = '${clean}_$suffix';
      suffix++;
    }
    return candidate;
  }

  Future<void> _createBlock() async {
    final AppStrings s = ref.read(stringsProvider);
    final PresetBlock draftBlock = PresetBlock(
      identifier: _uniqueBlockId('prompt_${_draft.blocks.length + 1}'),
      name: s['preset.newBlock'],
      depth: 4,
    );
    final PresetBlock? result = await showDialog<PresetBlock>(
      context: context,
      builder: (BuildContext context) => _PresetBlockDialog(
        preset: _draft,
        initial: draftBlock,
        isNew: true,
        strings: ref.read(stringsProvider),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      final List<PresetBlock> blocks = <PresetBlock>[..._draft.blocks, result];
      final List<String> order = _draft.promptOrder.isEmpty
          ? const <String>[]
          : <String>[..._draft.promptOrder, result.identifier];
      _draft = _draft.copyWith(blocks: blocks, promptOrder: order);
    });
  }

  Future<void> _insertMarker() async {
    final AppStrings s = ref.read(stringsProvider);
    final String? marker = await showDialog<String>(
      context: context,
      builder: (BuildContext dialogContext) => SimpleDialog(
        title: Text(s['preset.selectMarkerTitle']),
        children: <Widget>[
          SizedBox(
            width: 360,
            child: ListView(
              shrinkWrap: true,
              children: <Widget>[
                for (final String item in knownPresetMarkers)
                  ListTile(
                    leading: const Icon(Icons.push_pin_outlined),
                    title: Text(item),
                    onTap: () => Navigator.of(dialogContext).pop(item),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
    if (marker == null || !mounted) return;
    if (_draft.blocks.any((PresetBlock b) => b.identifier == marker)) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(s.t('preset.markerExists', <String, Object?>{'id': marker})),
        ),
      );
      return;
    }
    final PresetBlock block = PresetBlock(
      identifier: marker,
      name: marker,
      marker: marker,
      depth: 4,
    );
    setState(() {
      _draft = _draft.copyWith(
        blocks: <PresetBlock>[..._draft.blocks, block],
        promptOrder:
            _draft.promptOrder.isEmpty ? const <String>[] : <String>[..._draft.promptOrder, marker],
      );
    });
  }

  Future<void> _editBlock(PresetBlock block) async {
    final PresetBlock? result = await showDialog<PresetBlock>(
      context: context,
      builder: (BuildContext context) => _PresetBlockDialog(
        preset: _draft,
        initial: block,
        isNew: false,
        strings: ref.read(stringsProvider),
      ),
    );
    if (result == null || !mounted) return;
    setState(() {
      Preset next = _draft;
      if (result.identifier != block.identifier) {
        next = renamePresetBlockIdentifier(
          next,
          oldIdentifier: block.identifier,
          newIdentifier: result.identifier,
        );
      }
      final List<PresetBlock> blocks = List<PresetBlock>.of(next.blocks);
      final int index = blocks.indexWhere((PresetBlock b) => b.identifier == result.identifier);
      if (index >= 0) blocks[index] = result;
      _draft = next.copyWith(blocks: blocks);
    });
  }

  void _duplicateBlock(PresetBlock block) {
    final AppStrings s = ref.read(stringsProvider);
    final PresetBlock copy = block.copyWith(
      identifier: _uniqueBlockId('${block.identifier}_copy'),
      name: s.t('preset.copyName', <String, Object?>{'name': block.name}),
    );
    setState(() {
      final int index =
          _draft.blocks.indexWhere((PresetBlock b) => b.identifier == block.identifier);
      final List<PresetBlock> blocks = List<PresetBlock>.of(_draft.blocks);
      blocks.insert(index < 0 ? blocks.length : index + 1, copy);
      final List<String> order = List<String>.of(_draft.promptOrder);
      if (order.isNotEmpty) {
        final int orderIndex = order.indexOf(block.identifier);
        order.insert(orderIndex < 0 ? order.length : orderIndex + 1, copy.identifier);
      }
      _draft = _draft.copyWith(blocks: blocks, promptOrder: order);
    });
  }

  Future<void> _deleteBlock(PresetBlock block) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext dialogContext) => AlertDialog(
        content: Text(s.t('preset.deleteBlockConfirm', <String, Object?>{'name': block.name})),
        actions: <Widget>[
          TextButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: _touchStyle,
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() {
      _draft = _draft.copyWith(
        blocks: <PresetBlock>[
          for (final PresetBlock b in _draft.blocks)
            if (b.identifier != block.identifier) b,
        ],
        promptOrder: <String>[
          for (final String id in _draft.promptOrder)
            if (id != block.identifier) id,
        ],
      );
    });
  }

  void _save() {
    final AppStrings s = ref.read(stringsProvider);
    final String name = _name.text.trim();
    if (name.isEmpty) {
      setState(() => _detailError = s['preset.invalidName']);
      return;
    }
    final Set<String> identifiers = <String>{};
    for (final PresetBlock block in _draft.blocks) {
      final String id = block.identifier.trim();
      if (id.isEmpty) {
        setState(() => _detailError = s['preset.identifierRequired']);
        return;
      }
      if (!identifiers.add(id)) {
        setState(
          () => _detailError = s.t('preset.identifierConflict', <String, Object?>{'id': id}),
        );
        return;
      }
    }

    final String? targetStoryId = _storyScoped ? _scopeStoryId : null;
    final bool scopeChanged = targetStoryId != widget.preset.storyId;
    final DateTime now = ref.read(runtimeProvider).clock.nowUtc();
    final Preset updated = _draft.copyWith(
      name: name,
      description: _description.text,
      storyId: targetStoryId,
      clearStory: targetStoryId == null,
      prefill: _prefill.text,
      authorsNote: _authorsNote.text,
      authorsNoteDepth:
          (int.tryParse(_authorsNoteDepth.text.trim()) ?? _draft.authorsNoteDepth).clamp(0, 1000),
      isDefault: scopeChanged ? false : _draft.isDefault,
      updatedAt: now,
    );
    final AppRuntime runtime = ref.read(runtimeProvider);
    final bool ok = runtime.presets.upsertWithRevision(
      updated,
      expectedRevision: widget.isNew ? null : _baseRevision,
    );
    if (!ok) {
      setState(() => _detailError = s['preset.revisionConflict']);
      return;
    }
    invalidateData(ref);
    Navigator.of(context).pop(true);
  }
}

class _BlockCard extends StatelessWidget {
  const _BlockCard({
    super.key,
    required this.block,
    required this.listed,
    required this.isFirst,
    required this.isLast,
    required this.strings,
    required this.onEnabled,
    required this.onEdit,
    required this.onDuplicate,
    required this.onDelete,
    required this.onToggleOrder,
    required this.onMoveUp,
    required this.onMoveDown,
    required this.onKeepStored,
  });

  final PresetBlock block;
  final bool listed;
  final bool isFirst;
  final bool isLast;
  final AppStrings strings;
  final ValueChanged<bool> onEnabled;
  final VoidCallback onEdit;
  final VoidCallback onDuplicate;
  final VoidCallback onDelete;
  final VoidCallback onToggleOrder;
  final VoidCallback? onMoveUp;
  final VoidCallback? onMoveDown;
  final VoidCallback onKeepStored;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: InkWell(
        onTap: onEdit,
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 8, 6, 8),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(
                          block.name.isEmpty ? block.identifier : block.name,
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                        Text(
                          '${block.identifier} · ${block.role}',
                          style: Theme.of(context)
                              .textTheme
                              .bodySmall
                              ?.copyWith(color: scheme.outline),
                        ),
                        if (block.atDepth)
                          Text(
                            'inChat · depth ${block.depth} · order ${block.injectionOrder}',
                            style: Theme.of(context)
                                .textTheme
                                .labelSmall
                                ?.copyWith(color: scheme.outline),
                          ),
                        if (block.isMarker)
                          Text(
                            strings.t('preset.marker', <String, Object?>{'name': block.marker}),
                            style: Theme.of(context)
                                .textTheme
                                .labelSmall
                                ?.copyWith(color: scheme.primary),
                          ),
                      ],
                    ),
                  ),
                  Tooltip(
                    message: strings['preset.blockEnabled'],
                    child: SizedBox(
                      height: 48,
                      child: Switch(value: block.enabled, onChanged: onEnabled),
                    ),
                  ),
                  SizedBox(
                    width: 48,
                    height: 48,
                    child: PopupMenuButton<String>(
                      tooltip: strings['preset.moreActions'],
                      onSelected: (String value) {
                        switch (value) {
                          case 'edit':
                            onEdit();
                          case 'duplicate':
                            onDuplicate();
                          case 'order':
                            onToggleOrder();
                          case 'up':
                            onMoveUp?.call();
                          case 'down':
                            onMoveDown?.call();
                          case 'delete':
                            onDelete();
                        }
                      },
                      itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                        PopupMenuItem<String>(value: 'edit', child: Text(strings['common.edit'])),
                        PopupMenuItem<String>(
                            value: 'duplicate', child: Text(strings['common.copy'])),
                        PopupMenuItem<String>(
                          value: 'order',
                          child: Text(listed
                              ? strings['preset.removeFromOrder']
                              : strings['preset.appendToOrder']),
                        ),
                        if (listed) ...<PopupMenuEntry<String>>[
                          PopupMenuItem<String>(
                            value: 'up',
                            enabled: !isFirst,
                            child: Text(strings['preset.moveUp']),
                          ),
                          PopupMenuItem<String>(
                            value: 'down',
                            enabled: !isLast,
                            child: Text(strings['preset.moveDown']),
                          ),
                        ],
                        PopupMenuItem<String>(
                          value: 'delete',
                          child:
                              Text(strings['common.delete'], style: TextStyle(color: scheme.error)),
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              if (!listed) ...<Widget>[
                Text(
                  strings['preset.storedOnlyHint'],
                  style: Theme.of(context)
                      .textTheme
                      .bodySmall
                      ?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 6),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: <Widget>[
                    FilledButton.tonal(
                      style: _touchStyle,
                      onPressed: onToggleOrder,
                      child: Text(strings['preset.appendToOrder']),
                    ),
                    OutlinedButton(
                      style: _touchStyle,
                      onPressed: onKeepStored,
                      child: Text(strings['preset.keepStoredOnly']),
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

class _PresetBlockDialog extends StatefulWidget {
  const _PresetBlockDialog({
    required this.preset,
    required this.initial,
    required this.isNew,
    required this.strings,
  });

  final Preset preset;
  final PresetBlock initial;
  final bool isNew;
  final AppStrings strings;

  @override
  State<_PresetBlockDialog> createState() => _PresetBlockDialogState();
}

class _PresetBlockDialogState extends State<_PresetBlockDialog> {
  late final TextEditingController _name;
  late final TextEditingController _identifier;
  late final TextEditingController _content;
  late final TextEditingController _depth;
  late final TextEditingController _order;
  late final TextEditingController _prefill;
  late String _role;
  late bool _atDepth;
  late bool _systemPrompt;
  late bool _forked;
  late bool? _budgetProtected;
  String? _error;

  @override
  void initState() {
    super.initState();
    _name = TextEditingController(text: widget.initial.name);
    _identifier = TextEditingController(text: widget.initial.identifier);
    _content = TextEditingController(text: widget.initial.content);
    _depth = TextEditingController(text: '${widget.initial.depth}');
    _order = TextEditingController(text: '${widget.initial.injectionOrder}');
    _prefill = TextEditingController(text: widget.initial.prefill);
    _role = widget.initial.role;
    _atDepth = widget.initial.atDepth;
    _systemPrompt = widget.initial.systemPrompt;
    _forked = widget.initial.forked;
    _budgetProtected = widget.initial.budgetProtected;
  }

  @override
  void dispose() {
    _name.dispose();
    _identifier.dispose();
    _content.dispose();
    _depth.dispose();
    _order.dispose();
    _prefill.dispose();
    super.dispose();
  }

  bool get _effectiveBudgetProtected =>
      _budgetProtected ??
      (_identifier.text.trim() == 'main' || _identifier.text.trim() == 'jailbreak');

  void _insertMacro(String macro) {
    final TextEditingValue current = _content.value;
    final String text = current.text;
    final TextSelection selection = current.selection;
    final int start = selection.isValid ? selection.start.clamp(0, text.length) : text.length;
    final int end = selection.isValid ? selection.end.clamp(0, text.length) : text.length;
    final int safeStart = start <= end ? start : end;
    final int safeEnd = start <= end ? end : start;
    final String next = text.replaceRange(safeStart, safeEnd, macro);
    _content.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: safeStart + macro.length),
    );
  }

  void _submit(AppStrings s) {
    final String id = _identifier.text.trim();
    if (id.isEmpty) {
      setState(() => _error = s['preset.identifierRequired']);
      return;
    }
    if (!isPresetBlockIdentifierAvailable(
      widget.preset,
      id,
      currentIdentifier: widget.initial.identifier,
    )) {
      setState(() => _error = s.t('preset.identifierConflict', <String, Object?>{'id': id}));
      return;
    }
    final PresetBlock result = PresetBlock(
      identifier: id,
      name: _name.text.trim().isEmpty ? id : _name.text.trim(),
      content: _content.text,
      role: _role,
      enabled: widget.initial.enabled,
      depth: (int.tryParse(_depth.text.trim()) ?? widget.initial.depth).clamp(0, 100000),
      systemPrompt: _systemPrompt,
      marker: widget.initial.marker,
      injectionOrder: int.tryParse(_order.text.trim()) ?? widget.initial.injectionOrder,
      injectionPosition: _atDepth ? 1 : 0,
      prefill: _prefill.text,
      budgetProtected: _budgetProtected,
      forked: _forked,
      rawExtensions: widget.initial.rawExtensions,
    );
    Navigator.of(context).pop(result);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    return AlertDialog(
      title: Text(widget.isNew ? s['preset.newBlock'] : s['preset.blockEditorTitleEdit']),
      content: SizedBox(
        width: 620,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                controller: _name,
                decoration: InputDecoration(labelText: s['preset.nameLabel']),
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey<String>('block-identifier-field'),
                controller: _identifier,
                decoration: InputDecoration(labelText: s['preset.identifierLabel']),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<String>(
                key: ValueKey<String>('block-role-$_role'),
                initialValue: _role,
                decoration: InputDecoration(labelText: s['preset.roleLabel']),
                items: const <DropdownMenuItem<String>>[
                  DropdownMenuItem<String>(value: 'system', child: Text('system')),
                  DropdownMenuItem<String>(value: 'user', child: Text('user')),
                  DropdownMenuItem<String>(value: 'assistant', child: Text('assistant')),
                ],
                onChanged: (String? value) {
                  if (value != null) setState(() => _role = value);
                },
              ),
              const SizedBox(height: 10),
              TextField(
                key: const ValueKey<String>('block-content-field'),
                controller: _content,
                minLines: 4,
                maxLines: 10,
                decoration: InputDecoration(
                  labelText: s['preset.contentLabel'],
                  alignLabelWithHint: true,
                ),
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final String macro in const <String>[
                    '{{char}}',
                    '{{user}}',
                    '{{world}}',
                    '{{persona}}'
                  ])
                    OutlinedButton(
                      style: ButtonStyle(
                        minimumSize: const WidgetStatePropertyAll<Size>(Size(44, 44)),
                        padding: const WidgetStatePropertyAll<EdgeInsetsGeometry>(
                          EdgeInsets.symmetric(horizontal: 10),
                        ),
                      ),
                      onPressed: () => _insertMacro(macro),
                      child: Text(macro),
                    ),
                ],
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['preset.atDepthLabel']),
                value: _atDepth,
                onChanged: (bool value) => setState(() => _atDepth = value),
              ),
              TextField(
                controller: _depth,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: s['preset.injectionDepthLabel']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _order,
                keyboardType: TextInputType.number,
                decoration: InputDecoration(labelText: s['preset.injectionOrderLabel']),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['preset.systemPromptLabel']),
                value: _systemPrompt,
                onChanged: (bool value) => setState(() => _systemPrompt = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['preset.forkedLabel']),
                value: _forked,
                onChanged: (bool value) => setState(() => _forked = value),
              ),
              Row(
                children: <Widget>[
                  Expanded(child: Text(s['preset.budgetProtectedLabel'])),
                  SizedBox(
                    height: 48,
                    child: Switch(
                      value: _effectiveBudgetProtected,
                      onChanged: (bool value) => setState(() => _budgetProtected = value),
                    ),
                  ),
                ],
              ),
              Text(
                s['preset.budgetProtectedHint'],
                style: Theme.of(context).textTheme.bodySmall,
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton(
                  style: _touchStyle,
                  onPressed: () => setState(() => _budgetProtected = null),
                  child: Text(s['preset.restoreDefault']),
                ),
              ),
              TextField(
                controller: _prefill,
                minLines: 1,
                maxLines: 3,
                decoration: InputDecoration(labelText: s['preset.blockPrefillLabel']),
              ),
              if (_error != null) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  _error!,
                  key: const ValueKey<String>('block-identifier-error'),
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          style: _touchStyle,
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          key: const ValueKey<String>('block-save-button'),
          style: _touchStyle,
          onPressed: () => _submit(s),
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.65)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(label, style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color)),
    );
  }
}
