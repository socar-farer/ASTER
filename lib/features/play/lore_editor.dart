// Lorebook editor: world-level entries plus per-story overrides.
//
// The lorebook is what makes a world feel remembered (places, factions, rules),
// but until now it could only be authored in code. This sheet lists both scopes,
// marks which entry wins, and lets the writer add, edit or delete entries.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/memory.dart';
import '../../core/domain/story.dart';
import '../../core/persistence/worlds_dao.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';

/// Opens the lore editor for [storyId] and/or [worldId].
Future<void> showLoreEditor(
  BuildContext context, {
  String? storyId,
  String? worldId,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) =>
        LoreEditorSheet(storyId: storyId, worldId: worldId),
  );
}

/// Editable list of every lore entry visible to one story or world.
///
/// The world's overall-setting entry is pinned at the top as a real lore row,
/// so it is edited, injected, exported and backed up with everything else.
class LoreEditorSheet extends ConsumerStatefulWidget {
  const LoreEditorSheet({super.key, this.storyId, this.worldId});

  final String? storyId;
  final String? worldId;

  @override
  ConsumerState<LoreEditorSheet> createState() => _LoreEditorSheetState();
}

class _LoreEditorSheetState extends ConsumerState<LoreEditorSheet> {
  Story? _story;
  String? _worldId;
  LoreEntry? _worldview;
  List<LoreEntry> _entries = const <LoreEntry>[];

  @override
  void initState() {
    super.initState();
    _load(notify: false);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = widget.storyId == null
        ? null
        : runtime.stories.byId(widget.storyId!);
    final String? worldId = widget.worldId ?? story?.worldId;
    final LoreEntry? worldview =
        worldId == null ? null : runtime.worlds.worldview(worldId);
    final String? worldviewId = worldId == null ? null : WorldDao.worldviewId(worldId);
    final List<LoreEntry> entries = worldId == null
        ? const <LoreEntry>[]
        : runtime.worlds
            .lore(worldId, storyId: story?.id, onlyEnabled: false)
            .where((LoreEntry e) => e.id != worldviewId)
            .toList(growable: false);
    if (!mounted) return;
    if (notify) {
      setState(() {
        _story = story;
        _worldId = worldId;
        _worldview = worldview;
        _entries = entries;
      });
    } else {
      _story = story;
      _worldId = worldId;
      _worldview = worldview;
      _entries = entries;
    }
  }

  Future<void> _editWorldview(LoreEntry? existing) async {
    final String? worldId = _worldId;
    if (worldId == null) return;
    final AppStrings s = ref.read(stringsProvider);
    final ({String title, String content, bool enabled})? saved =
        await showDialog<({String title, String content, bool enabled})>(
      context: context,
      builder: (BuildContext context) => _WorldviewDialog(
        existing: existing,
        strings: s,
      ),
    );
    if (saved == null) return;
    final String titleText = saved.title.trim();
    final String contentText = saved.content.trim();
    final bool enabled = saved.enabled;
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.worlds.upsertLore(LoreEntry(
      id: existing?.id ?? WorldDao.worldviewId(worldId),
      worldId: worldId,
      title: titleText.isEmpty ? s['lore.worldviewTitleDefault'] : titleText,
      content: contentText,
      priority: 9,
      enabled: enabled,
      constant: true,
      probability: 100,
      position: kLorePosBeforeChar,
      depth: 0,
      recursive: false,
      insertionOrder: 0,
      selective: false,
      selectiveLogic: 0,
      matchWholeWords: false,
    ));
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  Future<void> _deleteWorldview(LoreEntry entry) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s.t('lore.deleteConfirm', <String, Object?>{'title': entry.title})),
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
    if (ok != true) return;
    ref.read(runtimeProvider).worlds.deleteLore(entry.id);
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  Future<void> _edit(LoreEntry? existing) async {
    final Story? story = _story;
    final String? worldId = _worldId;
    if (worldId == null) return;
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController title = TextEditingController(text: existing?.title ?? '');
    final TextEditingController content =
        TextEditingController(text: existing?.content ?? '');
    final TextEditingController keys =
        TextEditingController(text: existing?.keys.join(', ') ?? '');
    final TextEditingController secondaryKeys =
        TextEditingController(text: existing?.secondaryKeys.join(', ') ?? '');
    final TextEditingController insertionOrder =
        TextEditingController(text: '${existing?.insertionOrder ?? 100}');
    int priority = existing?.priority ?? 3;
    bool enabled = existing?.enabled ?? true;
    bool constant = existing?.constant ?? false;
    bool storyScope = existing?.storyId != null && story != null;
    String position = existing?.position ?? kLorePosAfterChar;
    int depth = existing?.depth ?? 4;
    double probability = (existing?.probability ?? 100).clamp(0, 100).toDouble();
    bool recursive = existing?.recursive ?? true;
    bool selective = existing?.selective ?? true;
    int selectiveLogic = (existing?.selectiveLogic ?? 0).clamp(0, 3);
    bool caseSensitive = existing?.caseSensitive ?? false;
    bool matchWholeWords = existing?.matchWholeWords ?? false;

    final List<String> positions = <String>[
      kLorePosBeforeChar,
      kLorePosAfterChar,
      kLorePosBeforeAuthorsNote,
      kLorePosAfterAuthorsNote,
      kLorePosAtDepth,
    ];
    if (!positions.contains(position)) positions.add(position);

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(existing == null ? s['lore.add'] : s['lore.edit']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  controller: title,
                  decoration: InputDecoration(labelText: s['lore.fieldTitle']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: content,
                  minLines: 3,
                  maxLines: 6,
                  decoration: InputDecoration(labelText: s['lore.content']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: keys,
                  decoration: InputDecoration(
                    labelText: s['lore.keys'],
                    helperText: s['lore.keysHint'],
                  ),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: secondaryKeys,
                  decoration: InputDecoration(
                    labelText: s['lore.secondaryKeys'],
                    helperText: s['lore.secondaryKeysHint'],
                  ),
                ),
                const SizedBox(height: 8),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.selective']),
                  subtitle: Text(s['lore.selectiveHint']),
                  value: selective,
                  onChanged: (bool value) => setLocal(() => selective = value),
                ),
                DropdownButtonFormField<int>(
                  initialValue: selectiveLogic,
                  decoration: InputDecoration(labelText: s['lore.selectiveLogic']),
                  items: <DropdownMenuItem<int>>[
                    DropdownMenuItem<int>(value: 0, child: Text(s['lore.logic.any'])),
                    DropdownMenuItem<int>(value: 1, child: Text(s['lore.logic.notAll'])),
                    DropdownMenuItem<int>(value: 2, child: Text(s['lore.logic.notAny'])),
                    DropdownMenuItem<int>(value: 3, child: Text(s['lore.logic.all'])),
                  ],
                  onChanged: selective
                      ? (int? value) =>
                          setLocal(() => selectiveLogic = (value ?? 0).clamp(0, 3))
                      : null,
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String>(
                  initialValue: position,
                  decoration: InputDecoration(labelText: s['lore.position']),
                  items: <DropdownMenuItem<String>>[
                    for (final String p in positions)
                      DropdownMenuItem<String>(value: p, child: Text(s['lore.position.$p'])),
                  ],
                  onChanged: (String? value) {
                    if (value != null) setLocal(() => position = value);
                  },
                ),
                if (position == kLorePosAtDepth) ...<Widget>[
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Text('${s['lore.depth']} $depth'),
                      Expanded(
                        child: Slider(
                          min: 0,
                          max: 12,
                          divisions: 12,
                          value: depth.clamp(0, 12).toDouble(),
                          label: '$depth',
                          onChanged: (double value) =>
                              setLocal(() => depth = value.round()),
                        ),
                      ),
                    ],
                  ),
                ],
                Row(
                  children: <Widget>[
                    Text('${s['lore.priority']} $priority'),
                    Expanded(
                      child: Slider(
                        min: 0,
                        max: 20,
                        divisions: 20,
                        value: priority.clamp(0, 20).toDouble(),
                        label: '$priority',
                        onChanged: (double value) =>
                            setLocal(() => priority = value.round()),
                      ),
                    ),
                  ],
                ),
                Row(
                  children: <Widget>[
                    Text('${s['lore.probability']} ${probability.round()}%'),
                    Expanded(
                      child: Slider(
                        min: 0,
                        max: 100,
                        divisions: 20,
                        value: probability.clamp(0, 100).toDouble(),
                        label: '${probability.round()}%',
                        onChanged: (double value) => setLocal(() => probability = value),
                      ),
                    ),
                  ],
                ),
                TextField(
                  controller: insertionOrder,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: s['lore.insertionOrder']),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.enabled']),
                  value: enabled,
                  onChanged: (bool value) => setLocal(() => enabled = value),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.constant']),
                  subtitle: Text(s['lore.constantHint']),
                  value: constant,
                  onChanged: (bool value) => setLocal(() => constant = value),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.recursive']),
                  subtitle: Text(s['lore.recursiveHint']),
                  value: recursive,
                  onChanged: (bool value) => setLocal(() => recursive = value),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.caseSensitive']),
                  value: caseSensitive,
                  onChanged: (bool value) => setLocal(() => caseSensitive = value),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.matchWholeWords']),
                  value: matchWholeWords,
                  onChanged: (bool value) => setLocal(() => matchWholeWords = value),
                ),
                if (story != null)
                  SwitchListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    title: Text(s['lore.scope']),
                    subtitle: Text(
                      storyScope ? s['lore.storyScope'] : s['lore.worldScope'],
                    ),
                    value: storyScope,
                    onChanged: (bool value) => setLocal(() => storyScope = value),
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
              child: Text(s['common.save']),
            ),
          ],
        ),
      ),
    );
    if (saved != true) return;

    final AppRuntime runtime = ref.read(runtimeProvider);
    List<String> parseList(String raw) => raw
        .split(RegExp(r'[,，]'))
        .map((String e) => e.trim())
        .where((String e) => e.isNotEmpty)
        .toList(growable: false);
    final List<String> keyList = parseList(keys.text);
    final List<String> secondaryList = parseList(secondaryKeys.text);
    final LoreEntry base = existing ??
        LoreEntry(
          id: runtime.newId(),
          worldId: worldId,
          title: '',
          content: '',
        );
    runtime.worlds.upsertLore(base.copyWith(
      title: title.text.trim().isEmpty ? s['lore.untitled'] : title.text.trim(),
      content: content.text.trim(),
      keys: keyList,
      secondaryKeys: secondaryList,
      priority: priority,
      enabled: enabled,
      constant: constant,
      caseSensitive: caseSensitive,
      probability: probability.round().clamp(0, 100),
      position: position,
      depth: depth.clamp(0, 12),
      recursive: recursive,
      insertionOrder: int.tryParse(insertionOrder.text.trim()) ?? base.insertionOrder,
      selective: selective,
      selectiveLogic: selectiveLogic,
      matchWholeWords: matchWholeWords,
      storyId: storyScope && story != null ? story.id : null,
      clearStory: !(storyScope && story != null),
    ));
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  Future<void> _delete(LoreEntry entry) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s.t('lore.deleteConfirm', <String, Object?>{'title': entry.title})),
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
    if (ok != true) return;
    ref.read(runtimeProvider).worlds.deleteLore(entry.id);
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.9,
      maxChildSize: 0.97,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.only(bottom: 40),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['lore.title'], style: theme.textTheme.titleLarge),
                ),
                IconButton(
                  tooltip: s['lore.add'],
                  icon: const Icon(Icons.add),
                  onPressed: _worldId == null ? null : () => _edit(null),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              s['lore.hint'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 0, 12, 8),
            child: Card(
              margin: EdgeInsets.zero,
              color: scheme.secondaryContainer.withValues(alpha: 0.45),
              child: _worldview == null
                  ? ListTile(
                      leading: Icon(Icons.auto_stories_outlined, color: scheme.primary),
                      title: Text(s['lore.worldviewAdd']),
                      subtitle: Text(
                        s['lore.worldviewHint'],
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: const Icon(Icons.add),
                      onTap: _worldId == null ? null : () => _editWorldview(null),
                    )
                  : ListTile(
                      leading: Icon(Icons.auto_stories, color: scheme.primary),
                      title: Row(
                        children: <Widget>[
                          Expanded(
                            child: Text(
                              _worldview!.title.isEmpty
                                  ? s['lore.worldview']
                                  : _worldview!.title,
                              style: const TextStyle(fontWeight: FontWeight.w600),
                            ),
                          ),
                          _LoreBadge(
                            label: s['lore.worldviewBadge'],
                            color: scheme.primary,
                          ),
                        ],
                      ),
                      subtitle: Text(
                        _worldview!.content.trim().isEmpty
                            ? s['lore.worldviewPlaceholder']
                            : _worldview!.content,
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall,
                      ),
                      trailing: PopupMenuButton<String>(
                        onSelected: (String value) {
                          if (value == 'edit') _editWorldview(_worldview);
                          if (value == 'delete') _deleteWorldview(_worldview!);
                        },
                        itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(
                            value: 'edit',
                            child: Text(s['lore.worldviewEdit']),
                          ),
                          PopupMenuItem<String>(
                            value: 'delete',
                            child: Text(s['common.delete']),
                          ),
                        ],
                      ),
                      onTap: () => _editWorldview(_worldview),
                    ),
            ),
          ),
          if (_entries.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
              child: Text(s['lore.empty'], style: theme.textTheme.bodyMedium),
            ),
          for (final LoreEntry entry in _entries)
            ListTile(
              title: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      entry.title,
                      style: theme.textTheme.bodyMedium?.copyWith(
                        fontWeight: FontWeight.w600,
                        color: entry.enabled ? null : scheme.onSurfaceVariant,
                      ),
                    ),
                  ),
                  Text(
                    'P${entry.priority}',
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.secondary),
                  ),
                  if (!entry.enabled) ...<Widget>[
                    const SizedBox(width: 6),
                    Icon(Icons.visibility_off_outlined, size: 14, color: scheme.outline),
                  ],
                ],
              ),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (entry.content.isNotEmpty)
                    Text(
                      entry.content,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall,
                    ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: <Widget>[
                      _LoreBadge(
                        label: entry.storyId == null ? s['lore.sourceWorld'] : s['lore.sourceStory'],
                        color: entry.storyId == null ? scheme.outline : scheme.tertiary,
                      ),
                      if (entry.characterId != null)
                        _LoreBadge(label: s['lore.fromCard'], color: scheme.secondary),
                      if (entry.probability < 100)
                        _LoreBadge(label: '${entry.probability}%', color: scheme.tertiary),
                      if (entry.constant)
                        _LoreBadge(label: s['lore.constant'], color: scheme.secondary),
                      for (final String key in entry.keys.take(4))
                        _LoreBadge(label: key, color: scheme.primary),
                    ],
                  ),
                ],
              ),
              trailing: PopupMenuButton<String>(
                onSelected: (String value) {
                  if (value == 'edit') _edit(entry);
                  if (value == 'delete') _delete(entry);
                },
                itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                  PopupMenuItem<String>(value: 'edit', child: Text(s['lore.edit'])),
                  PopupMenuItem<String>(value: 'delete', child: Text(s['common.delete'])),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _WorldviewDialog extends StatefulWidget {
  const _WorldviewDialog({required this.existing, required this.strings});

  final LoreEntry? existing;
  final AppStrings strings;

  @override
  State<_WorldviewDialog> createState() => _WorldviewDialogState();
}

class _WorldviewDialogState extends State<_WorldviewDialog> {
  late final TextEditingController _title = TextEditingController(
    text: widget.existing?.title ?? widget.strings['lore.worldviewTitleDefault'],
  );
  late final TextEditingController _content =
      TextEditingController(text: widget.existing?.content ?? '');
  late bool _enabled = widget.existing?.enabled ?? true;

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    return AlertDialog(
      title: Text(
        widget.existing == null ? s['lore.worldviewAdd'] : s['lore.worldviewEdit'],
      ),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(
              s['lore.worldviewHint'],
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _title,
              decoration: InputDecoration(labelText: s['lore.fieldTitle']),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _content,
              minLines: 6,
              maxLines: 12,
              decoration: InputDecoration(
                labelText: s['lore.content'],
                hintText: s['lore.worldviewPlaceholder'],
                alignLabelWithHint: true,
              ),
            ),
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: Text(s['lore.enabled']),
              value: _enabled,
              onChanged: (bool value) => setState(() => _enabled = value),
            ),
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
            (title: _title.text, content: _content.text, enabled: _enabled),
          ),
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}

class _LoreBadge extends StatelessWidget {
  const _LoreBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
