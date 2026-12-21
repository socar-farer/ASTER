// Optional in-chat status bar.
//
// The bar is a view over StoryState: every field points at a canonical state
// path, so model patches and user edits both show up here immediately. Fields
// are chosen and renamed by the reader, and the whole bar can be switched off
// per story from the play menu or story settings.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/state_view.dart' show formatStateValue;
import '../../core/domain/story.dart';
import '../../core/domain/story_state.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';

/// Compact, horizontally scrollable status bar shown above the transcript.
class StatusBarView extends ConsumerWidget {
  const StatusBarView({
    super.key,
    required this.storyId,
    required this.state,
    required this.strings,
    required this.onEditValue,
    required this.onManage,
    this.speakerId,
  });

  final String storyId;
  final StoryState state;
  final AppStrings strings;
  final void Function(String path, Object? value) onEditValue;
  final VoidCallback onManage;

  /// Active speaker for character-bound fields. Null during narration/solo
  /// turns, which hides character-bound chips instead of showing another
  /// character's values.
  final String? speakerId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final StorySettings settings =
        runtime.stories.byId(storyId)?.settings ?? StorySettings.defaults;
    final List<StatusBarItem> allItems = settings.effectiveStatusBarItems;
    final List<StatusBarItem> items = allItems.where((StatusBarItem item) {
      if (!item.isCharacterBound) return true;
      return speakerId != null && item.characterId == speakerId;
    }).toList(growable: false);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Row(
        children: <Widget>[
          const SizedBox(width: 12),
          Icon(Icons.dashboard_customize_outlined, size: 16, color: scheme.primary),
          const SizedBox(width: 6),
          Expanded(
            child: SizedBox(
              height: 40,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(vertical: 6),
                itemCount: items.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (BuildContext context, int index) {
                  final StatusBarItem item = items[index];
                  final String path = item.resolvePath(speakerId);
                  final String value = _displayValue(state.read(path));
                  return _StatusChip(
                    label: item.label,
                    value: value,
                    onTap: () => _editValue(context, item, path),
                  );
                },
              ),
            ),
          ),
          IconButton(
            tooltip: strings['statusBar.manage'],
            icon: const Icon(Icons.tune, size: 18),
            visualDensity: VisualDensity.compact,
            onPressed: onManage,
          ),
        ],
      ),
    );
  }

  Future<void> _editValue(BuildContext context, StatusBarItem item, String path) async {
    final Object? existing = state.read(path);
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => _StatusValueDialog(
        item: item,
        path: path,
        existing: existing,
        strings: strings,
      ),
    );
    if (next == null || !context.mounted) return;
    try {
      onEditValue(path, parseStatusBarValue(next, existing: existing));
    } on AppException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message)),
      );
    }
  }

  static String _displayValue(Object? value) {
    if (value == null) return '—';
    if (value is String) return value.trim().isEmpty ? '—' : value.trim();
    if (value is bool) return value ? '是' : '否';
    if (value is num) return formatStateValue(value);
    if (value is List || value is Map) return formatStateValue(value);
    return value.toString();
  }

  static String _editableText(Object? value) {
    if (value == null) return '';
    if (value is String) return value;
    if (value is bool) return value ? 'true' : 'false';
    if (value is num) return formatStateValue(value);
    if (value is List || value is Map) {
      try {
        return const JsonEncoder.withIndent('  ').convert(value);
      } on Object {
        return formatStateValue(value);
      }
    }
    return value.toString();
  }
}

class _StatusValueDialog extends StatefulWidget {
  const _StatusValueDialog({
    required this.item,
    required this.path,
    required this.existing,
    required this.strings,
  });

  final StatusBarItem item;
  final String path;
  final Object? existing;
  final AppStrings strings;

  @override
  State<_StatusValueDialog> createState() => _StatusValueDialogState();
}

class _StatusValueDialogState extends State<_StatusValueDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: StatusBarView._editableText(widget.existing));

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    return AlertDialog(
      title: Text(s.t('statusBar.valueTitle', <String, Object?>{'label': widget.item.label})),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            widget.path,
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _controller,
            autofocus: true,
            decoration: InputDecoration(hintText: s['statusBar.valueHint']),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_controller.text),
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.label,
    required this.value,
    required this.onTap,
  });

  final String label;
  final String value;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Material(
      color: scheme.surface,
      shape: StadiumBorder(side: BorderSide(color: scheme.outlineVariant)),
      child: InkWell(
        customBorder: const StadiumBorder(),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(width: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 180),
                child: Text(
                  value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: scheme.onSurface,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Converts the text typed in the status bar dialog back to the type already
/// stored at that path, so editing `scene.weather` never turns a number into a
/// string or a boolean into `"true"`.
Object? parseStatusBarValue(String raw, {Object? existing}) {
  final String text = raw.trim();
  if (text.isEmpty) return null;
  if (existing is bool) {
    final String lower = text.toLowerCase();
    if (lower == 'true' || lower == '是' || lower == '1') return true;
    if (lower == 'false' || lower == '否' || lower == '0') return false;
    return text;
  }
  if (existing is num) {
    final num? parsed = num.tryParse(text);
    return parsed ?? text;
  }
  if (existing is List || existing is Map) {
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is List || decoded is Map) return decoded;
    } on FormatException {
      // Not JSON: fall through and keep the typed text.
    }
    return text;
  }
  if (existing == null) {
    final String lower = text.toLowerCase();
    if (lower == 'true') return true;
    if (lower == 'false') return false;
    final int? asInt = int.tryParse(text);
    if (asInt != null) return asInt;
    final double? asDouble = double.tryParse(text);
    if (asDouble != null) return asDouble;
  }
  return text;
}

/// Opens the field manager for the status bar.
Future<void> showStatusBarSheet(BuildContext context, {required String storyId}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => StatusBarSheet(storyId: storyId),
  );
}

class _StatusFieldDialog extends StatefulWidget {
  const _StatusFieldDialog({
    required this.existing,
    required this.paths,
    required this.strings,
    this.cast = const <dynamic>[],
  });

  final StatusBarItem? existing;
  final List<String> paths;
  final AppStrings strings;
  final List<dynamic> cast;

  @override
  State<_StatusFieldDialog> createState() => _StatusFieldDialogState();
}

class _StatusFieldDialogState extends State<_StatusFieldDialog> {
  late final TextEditingController _label =
      TextEditingController(text: widget.existing?.label ?? '');
  late final TextEditingController _path =
      TextEditingController(text: widget.existing?.path ?? '');
  String? _characterId;

  @override
  void initState() {
    super.initState();
    _characterId = widget.existing?.characterId;
  }

  @override
  void dispose() {
    _label.dispose();
    _path.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    return AlertDialog(
      title: Text(widget.existing == null ? s['statusBar.add'] : s['statusBar.editField']),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              controller: _label,
              decoration: InputDecoration(labelText: s['statusBar.label']),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _path,
              decoration: InputDecoration(
                labelText: s['statusBar.path'],
                helperText: s['statusBar.pathHint'],
              ),
            ),
            const SizedBox(height: 10),
            DropdownButtonFormField<String?>(
              initialValue: _characterId,
              isDense: true,
              decoration: InputDecoration(
                labelText: s['experts.memory.character'],
                helperText: s['statusBar.characterHint'],
              ),
              items: <DropdownMenuItem<String?>>[
                DropdownMenuItem<String?>(
                  value: null,
                  child: Text(s['statusBar.storyLevel']),
                ),
                for (final dynamic c in widget.cast)
                  DropdownMenuItem<String?>(
                    value: c.id as String,
                    child: Text(c.name as String),
                  ),
              ],
              onChanged: (String? value) => setState(() => _characterId = value),
            ),
            if (widget.paths.isNotEmpty) ...<Widget>[
              const SizedBox(height: 14),
              Text(
                s['statusBar.paths'],
                style: Theme.of(context).textTheme.labelMedium,
              ),
              const SizedBox(height: 6),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: <Widget>[
                  for (final String p in widget.paths.take(30))
                    ActionChip(
                      label: Text(p, style: const TextStyle(fontSize: 11)),
                      onPressed: () => setState(() => _path.text = p),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(
            (label: _label.text, path: _path.text, characterId: _characterId),
          ),
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}

class StatusBarSheet extends ConsumerStatefulWidget {
  const StatusBarSheet({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<StatusBarSheet> createState() => _StatusBarSheetState();
}

class _StatusBarSheetState extends ConsumerState<StatusBarSheet> {
  Story? _story;
  List<StatusBarItem> _items = const <StatusBarItem>[];
  List<String> _paths = const <String>[];
  bool _enabled = true;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    final StorySettings settings = story.settings;
    final List<String> paths = <String>[];
    final Branch? branch = story.activeBranchId == null
        ? runtime.stories.mainBranch(story.id)
        : runtime.stories.branchById(story.activeBranchId!);
    if (branch != null) {
      final StoryState? state = runtime.states.latest(branch.id);
      if (state != null) paths.addAll(state.leafPaths());
    }
    setState(() {
      _story = story;
      _enabled = settings.statusBarEnabled;
      _items = List<StatusBarItem>.of(settings.effectiveStatusBarItems);
      _paths = paths;
    });
  }

  void _save(List<StatusBarItem> items, {bool? enabled}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    runtime.stories.updateSettings(
      widget.storyId,
      story.settings.copyWith(
        statusBarEnabled: enabled ?? _enabled,
        statusBarItems: items.take(StorySettings.maxStatusBarItems).toList(growable: false),
        statusBarItemsCustomized: true,
      ),
    );
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  Future<void> _editItem(StatusBarItem? existing) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = _story;
    final List<dynamic> cast = story == null
        ? const <dynamic>[]
        : runtime.worlds.characters(story.worldId);
    final ({String label, String path, String? characterId})? saved =
        await showDialog<({String label, String path, String? characterId})>(
      context: context,
      builder: (BuildContext context) => _StatusFieldDialog(
        existing: existing,
        paths: _paths,
        strings: s,
        cast: cast,
      ),
    );
    if (saved == null) return;
    final String labelText = saved.label.trim();
    final String rawPath = saved.path.trim();
    final String normalized = normalizePath(rawPath);
    // A template path is validated with a placeholder character id; the
    // concrete id is substituted at render/edit time.
    final String probe = normalizePath(normalized.replaceAll('{characterId}', 'placeholder'));
    final String? error = validatePath(probe);
    if (error != null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('statusBar.invalidPath', <String, Object?>{'error': error}))),
      );
      return;
    }
    final String? characterId =
        saved.characterId == null || saved.characterId!.trim().isEmpty
            ? null
            : saved.characterId!.trim();
    final StatusBarItem next = StatusBarItem(
      label: labelText.isEmpty ? normalized : labelText,
      path: normalized,
      characterId: characterId,
    );
    final List<StatusBarItem> updated = List<StatusBarItem>.of(_items);
    bool sameBinding(StatusBarItem a, StatusBarItem b) =>
        a.path == b.path && a.characterId == b.characterId;
    if (existing == null) {
      final int index = updated.indexWhere((StatusBarItem e) => sameBinding(e, next));
      if (index >= 0) {
        updated[index] = next;
      } else {
        updated.add(next);
      }
    } else {
      final int index = updated.indexWhere((StatusBarItem e) => sameBinding(e, existing));
      if (index >= 0) {
        updated[index] = next;
      } else {
        updated.add(next);
      }
    }
    _save(updated);
  }

  void _remove(StatusBarItem item) {
    _save(_items.where((StatusBarItem e) => e != item).toList(growable: false));
  }

  void _reset() {
    _save(kDefaultStatusBarItems);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.only(bottom: 32),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['statusBar.title'], style: theme.textTheme.titleLarge),
                ),
                TextButton.icon(
                  onPressed: _reset,
                  icon: const Icon(Icons.restart_alt, size: 18),
                  label: Text(s['statusBar.reset']),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              s['statusBar.enabledHint'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          SwitchListTile(
            title: Text(s['statusBar.enabled']),
            value: _enabled,
            onChanged: (bool value) {
              setState(() => _enabled = value);
              _save(_items, enabled: value);
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['statusBar.manage'], style: theme.textTheme.titleSmall),
                ),
                IconButton(
                  tooltip: s['statusBar.add'],
                  icon: const Icon(Icons.add),
                  onPressed: _items.length >= StorySettings.maxStatusBarItems
                      ? null
                      : () => _editItem(null),
                ),
              ],
            ),
          ),
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Text(s['statusBar.empty'], style: theme.textTheme.bodySmall),
            ),
          for (final StatusBarItem item in _items)
            ListTile(
              dense: true,
              title: Text(item.label),
              subtitle: Text(
                item.isCharacterBound
                    ? '${item.path} · ${item.characterId}'
                    : item.path,
              ),
              onTap: () => _editItem(item),
              trailing: Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  IconButton(
                    tooltip: s['statusBar.editField'],
                    icon: const Icon(Icons.edit_outlined, size: 18),
                    onPressed: () => _editItem(item),
                  ),
                  IconButton(
                    tooltip: s['statusBar.remove'],
                    icon: const Icon(Icons.delete_outline, size: 18),
                    onPressed: () => _remove(item),
                  ),
                ],
              ),
            ),
          if (_story == null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(s['common.error'], style: theme.textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}
