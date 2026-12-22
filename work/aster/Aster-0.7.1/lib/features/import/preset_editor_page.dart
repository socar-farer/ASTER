// Preset (prompt-order) management: read-only listing plus import, enable,
// set-default and delete. Editing individual blocks is out of scope for 0.2.0.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../app/providers.dart';
import '../../core/domain/preset.dart';
import '../../core/failures.dart';
import '../../core/logger.dart' show redact;
import '../../core/services/app_runtime.dart';
import '../../core/tavern/preset.dart' as tavern;
import '../../l10n/strings.dart';

/// Opens the preset list. [storyId] scopes the view to one story when given;
/// without it every preset (global and per-story) is shown.
Future<void> openPresetEditor(BuildContext context, {String? storyId}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => PresetEditorPage(storyId: storyId),
    ),
  );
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

    return Scaffold(
      appBar: AppBar(
        title: Text(s['preset.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['preset.import'],
            onPressed: _busy ? null : _importJson,
            icon: const Icon(Icons.file_download_outlined),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
        children: <Widget>[
          Text(
            s['preset.readOnly'],
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          if (_error != null) ...<Widget>[
            const SizedBox(height: 10),
            Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
          ],
          if (_busy) ...<Widget>[
            const SizedBox(height: 14),
            const LinearProgressIndicator(minHeight: 2),
          ],
          if (presets.isEmpty) ...<Widget>[
            const SizedBox(height: 40),
            Center(
              child: Text(
                s['preset.empty'],
                textAlign: TextAlign.center,
                style: theme.textTheme.bodyMedium?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ),
          ] else ...<Widget>[
            const SizedBox(height: 12),
            for (final Preset preset in presets)
              _PresetTile(
                preset: preset,
                strings: s,
                onToggle: (bool value) => _toggle(preset, value),
                onDefault: () => _makeDefault(preset),
                onDelete: () => _delete(preset),
              ),
          ],
        ],
      ),
    );
  }

  Future<void> _toggle(Preset preset, bool enabled) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    if (enabled && preset.blocks.isEmpty) {
      setState(() => _error = ref.read(stringsProvider)['preset.noBlocks']);
      return;
    }
    runtime.presets.upsert(preset.copyWith(enabled: enabled));
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  Future<void> _makeDefault(Preset preset) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.presets.setDefault(preset.id, at: runtime.clock.nowUtc());
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  Future<void> _delete(Preset preset) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['preset.deleteConfirm']),
        content: Text(preset.name),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    ref.read(runtimeProvider).presets.delete(preset.id);
    invalidateData(ref);
    if (mounted) setState(() {});
  }

  Future<void> _importJson() async {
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
        setState(() => _error = s.t('preset.parseFailed', <String, Object?>{'message': file.name}));
        return;
      }
      final tavern.TavernPreset? parsed = tavern.parsePresetJson(
        utf8.decode(bytes, allowMalformed: true),
      );
      if (parsed == null || parsed.prompts.isEmpty) {
        setState(() => _error = s.t('preset.parseFailed', <String, Object?>{'message': file.name}));
        return;
      }
      _store(parsed, file.name, s);
    } on FileSystemException catch (e) {
      if (mounted) {
        setState(
            () => _error = s.t('import.error', <String, Object?>{'message': redact(e.message)}));
      }
    } on AppException catch (e) {
      if (mounted) {
        setState(
            () => _error = s.t('import.error', <String, Object?>{'message': redact(e.message)}));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _store(tavern.TavernPreset parsed, String fileName, AppStrings s) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final DateTime now = runtime.clock.nowUtc();
    final String name =
        parsed.name.trim().isEmpty ? p.basenameWithoutExtension(fileName) : parsed.name.trim();
    final List<Preset> existing = runtime.presets.all(storyId: widget.storyId);
    runtime.presets.upsert(
      Preset(
        id: runtime.newId(),
        name: name,
        storyId: widget.storyId,
        description: parsed.description.trim(),
        blocks: <PresetBlock>[
          for (final tavern.TavernPromptBlock block in parsed.prompts)
            PresetBlock(
              identifier: block.identifier,
              name: block.name,
              content: block.content,
              role: block.role,
              enabled: block.enabled,
              depth: block.depth,
              systemPrompt: block.systemPrompt,
              marker: block.marker ? block.identifier : '',
            ),
        ],
        prefill: parsed.prefill,
        authorsNote: parsed.authorsNote,
        authorsNoteDepth: parsed.authorsNoteDepth,
        isDefault: existing.isEmpty,
        createdAt: now,
        updatedAt: now,
      ),
    );
    invalidateData(ref);
    setState(() {
      _error = null;
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(s.t('preset.imported', <String, Object?>{'name': name}))),
    );
  }
}

class _PresetTile extends StatelessWidget {
  const _PresetTile({
    required this.preset,
    required this.strings,
    required this.onToggle,
    required this.onDefault,
    required this.onDelete,
  });

  final Preset preset;
  final AppStrings strings;
  final ValueChanged<bool> onToggle;
  final VoidCallback onDefault;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final int markers = preset.blocks.where((PresetBlock b) => b.isMarker).length;
    final String facts = <String>[
      strings.t('preset.blocks', <String, Object?>{'n': '${preset.blocks.length}'}),
      if (markers > 0) strings.t('preset.markerCount', <String, Object?>{'n': '$markers'}),
      if (preset.authorsNote.trim().isNotEmpty) strings['preset.authorsNote'],
      if (preset.prefill.trim().isNotEmpty) strings['preset.prefill'],
    ].join(' · ');

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Flexible(
                        child: Text(
                          preset.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleSmall,
                        ),
                      ),
                      if (preset.isDefault) ...<Widget>[
                        const SizedBox(width: 6),
                        _Badge(label: strings['preset.default'], color: scheme.primary),
                      ],
                      if (preset.storyId == null) ...<Widget>[
                        const SizedBox(width: 6),
                        _Badge(label: strings['preset.global'], color: scheme.outline),
                      ] else ...<Widget>[
                        const SizedBox(width: 6),
                        _Badge(label: strings['preset.storyScoped'], color: scheme.outline),
                      ],
                    ],
                  ),
                  const SizedBox(height: 4),
                  Text(
                    facts,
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
                ],
              ),
            ),
            Switch(
              value: preset.enabled,
              onChanged: onToggle,
            ),
            PopupMenuButton<String>(
              tooltip: strings['preset.title'],
              onSelected: (String value) {
                if (value == 'default') onDefault();
                if (value == 'delete') onDelete();
              },
              itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'default',
                  enabled: !preset.isDefault,
                  child: Text(strings['preset.makeDefault']),
                ),
                PopupMenuItem<String>(
                  value: 'delete',
                  child: Text(
                    strings['common.delete'],
                    style: TextStyle(color: scheme.error),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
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
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
