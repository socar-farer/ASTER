// Lorebook editor: world-level entries plus per-story overrides.
//
// The lorebook is what makes a world feel remembered (places, factions, rules),
// but until now it could only be authored in code. This sheet lists both scopes,
// marks which entry wins, and lets the writer add, edit or delete entries.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/lorebook.dart' show loreRegexKeyError, loreRegexKeysIn;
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
    builder: (BuildContext context) => LoreEditorSheet(storyId: storyId, worldId: worldId),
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
    final Story? story = widget.storyId == null ? null : runtime.stories.byId(widget.storyId!);
    final String? worldId = widget.worldId ?? story?.worldId;
    final LoreEntry? worldview = worldId == null ? null : runtime.worlds.worldview(worldId);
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

    final _LoreDraft? draft = await showDialog<_LoreDraft>(
      context: context,
      builder: (BuildContext context) => _LoreEntryDialog(
        existing: existing,
        showScope: story != null,
        initialStoryScope: existing?.storyId != null && story != null,
      ),
    );
    if (draft == null) return;

    final AppRuntime runtime = ref.read(runtimeProvider);
    final LoreEntry base = existing ??
        LoreEntry(
          id: runtime.newId(),
          worldId: worldId,
          title: '',
          content: '',
        );
    // 统一一个「插入顺序 / 优先级」输入：同时写入 insertionOrder 与 priority，
    // 保证重开编辑框、列表排序与 DAO 读取看到的是同一个数值。
    final int order = draft.insertionOrder;
    runtime.worlds.upsertLore(base.copyWith(
      title: draft.title.trim().isEmpty ? s['lore.untitled'] : draft.title.trim(),
      content: draft.content.trim(),
      keys: draft.keys,
      secondaryKeys: draft.secondaryKeys,
      priority: order,
      insertionOrder: order,
      enabled: draft.enabled,
      constant: draft.constant,
      caseSensitive: draft.caseSensitive,
      matchWholeWords: draft.matchWholeWords,
      useRegex: draft.useRegex,
      budgetProtected: draft.budgetProtected,
      injectionRole: draft.injectionRole,
      probability: draft.probability.round().clamp(0, 100),
      position: draft.position,
      depth: draft.depth.clamp(0, 12),
      recursive: draft.recursive,
      selective: draft.selective,
      selectiveLogic: draft.selectiveLogic,
      storyId: draft.storyScope && story != null ? story.id : null,
      clearStory: !(draft.storyScope && story != null),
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
                  constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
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
                              _worldview!.title.isEmpty ? s['lore.worldview'] : _worldview!.title,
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
                  Tooltip(
                    message: s['loreM3.insertionOrderLabel'],
                    child: Text(
                      '#${entry.insertionOrder}',
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.secondary),
                    ),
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
                        label:
                            entry.storyId == null ? s['lore.sourceWorld'] : s['lore.sourceStory'],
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

class _LoreDraft {
  const _LoreDraft({
    required this.title,
    required this.content,
    required this.keys,
    required this.secondaryKeys,
    required this.insertionOrder,
    required this.enabled,
    required this.constant,
    required this.caseSensitive,
    required this.matchWholeWords,
    required this.useRegex,
    required this.budgetProtected,
    required this.injectionRole,
    required this.probability,
    required this.position,
    required this.depth,
    required this.recursive,
    required this.selective,
    required this.selectiveLogic,
    required this.storyScope,
  });

  final String title;
  final String content;
  final List<String> keys;
  final List<String> secondaryKeys;
  final int insertionOrder;
  final bool enabled;
  final bool constant;
  final bool caseSensitive;
  final bool matchWholeWords;
  final bool useRegex;
  final bool budgetProtected;
  final String injectionRole;
  final double probability;
  final String position;
  final int depth;
  final bool recursive;
  final bool selective;
  final int selectiveLogic;
  final bool storyScope;
}

class _LoreEntryDialog extends ConsumerStatefulWidget {
  const _LoreEntryDialog({
    required this.existing,
    required this.showScope,
    required this.initialStoryScope,
  });

  final LoreEntry? existing;
  final bool showScope;
  final bool initialStoryScope;

  @override
  ConsumerState<_LoreEntryDialog> createState() => _LoreEntryDialogState();
}

class _LoreEntryDialogState extends ConsumerState<_LoreEntryDialog> {
  late final TextEditingController _title =
      TextEditingController(text: widget.existing?.title ?? '');
  late final TextEditingController _content =
      TextEditingController(text: widget.existing?.content ?? '');
  late final TextEditingController _keys =
      TextEditingController(text: widget.existing?.keys.join(', ') ?? '');
  late final TextEditingController _secondaryKeys =
      TextEditingController(text: widget.existing?.secondaryKeys.join(', ') ?? '');
  late final TextEditingController _insertionOrder = TextEditingController(
    text: '${widget.existing?.insertionOrder ?? 100}',
  );

  late bool _enabled = widget.existing?.enabled ?? true;
  late bool _constant = widget.existing?.constant ?? false;
  late bool _storyScope = widget.initialStoryScope;
  late String _position = widget.existing?.position ?? kLorePosAfterChar;
  late int _depth = (widget.existing?.depth ?? 4).clamp(0, 12);
  late double _probability = (widget.existing?.probability ?? 100).clamp(0, 100).toDouble();
  late bool _recursive = widget.existing?.recursive ?? true;
  late bool _selective = widget.existing?.selective ?? true;
  late int _selectiveLogic = (widget.existing?.selectiveLogic ?? 0).clamp(0, 3);
  late bool _caseSensitive = widget.existing?.caseSensitive ?? false;
  late bool _matchWholeWords = widget.existing?.matchWholeWords ?? false;
  late bool _useRegex = widget.existing?.useRegex ?? false;
  late bool _budgetProtected = widget.existing?.budgetProtected ?? false;
  late String _injectionRole = _validRole(widget.existing?.injectionRole);

  static String _validRole(String? raw) {
    final String r = (raw ?? '').trim().toLowerCase();
    return r == 'user' || r == 'assistant' ? r : 'system';
  }

  static List<String> _splitKeys(String raw) => raw
      .split(RegExp(r'[,，\r\n]+'))
      .map((String e) => e.trim())
      .where((String e) => e.isNotEmpty)
      .toList(growable: false);

  @override
  void dispose() {
    _title.dispose();
    _content.dispose();
    _keys.dispose();
    _secondaryKeys.dispose();
    _insertionOrder.dispose();
    super.dispose();
  }

  String? _regexErrorText(AppStrings s, List<String> keys) {
    for (final String key in keys) {
      final String? code = loreRegexKeyError(key, useRegex: _useRegex);
      if (code == null) continue;
      final String msg = switch (code) {
        'too_long' => s['loreM3.regexErrorTooLong'],
        'dangerous' => s['loreM3.regexErrorDangerous'],
        _ => s['loreM3.regexErrorSyntax'],
      };
      final String shortKey = key.length > 32 ? '${key.substring(0, 32)}…' : key;
      return '$msg：$shortKey';
    }
    return null;
  }

  String _positionLabel(AppStrings s, String p) {
    final String key = 'lore.position.$p';
    final String label = s[key];
    return label == key ? p : label;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<String> keyList = _splitKeys(_keys.text);
    final List<String> secondaryList = _splitKeys(_secondaryKeys.text);
    final List<String> primaryRegexKeys = loreRegexKeysIn(keyList, useRegex: _useRegex);
    final List<String> secondaryRegexKeys = loreRegexKeysIn(secondaryList, useRegex: _useRegex);
    final String? keysError = _regexErrorText(s, keyList);
    final String? secondaryError = _regexErrorText(s, secondaryList);
    final bool hasInvalidRegex = keysError != null || secondaryError != null;

    final List<String> positions = <String>[
      kLorePosBeforeChar,
      kLorePosAfterChar,
      kLorePosBeforeAuthorsNote,
      kLorePosAfterAuthorsNote,
      kLorePosAtDepth,
    ];
    if (!positions.contains(_position)) positions.add(_position);

    return AlertDialog(
      title: Text(widget.existing == null ? s['lore.add'] : s['lore.edit']),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 540),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              TextField(
                controller: _title,
                decoration: InputDecoration(labelText: s['lore.fieldTitle']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _content,
                minLines: 3,
                maxLines: 6,
                decoration: InputDecoration(labelText: s['lore.content']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _keys,
                minLines: 1,
                maxLines: 3,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: s['lore.keys'],
                  helperText: s['lore.keysHint'],
                  helperMaxLines: 3,
                  errorText: keysError,
                  errorMaxLines: 3,
                ),
              ),
              if (primaryRegexKeys.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    s.t('loreM3.regexKeysLabel', <String, Object?>{
                      'keys': primaryRegexKeys.join(', '),
                    }),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.primary,
                        ),
                  ),
                ),
              const SizedBox(height: 10),
              TextField(
                controller: _secondaryKeys,
                minLines: 1,
                maxLines: 3,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  labelText: s['lore.secondaryKeys'],
                  helperText: s['lore.secondaryKeysHint'],
                  helperMaxLines: 3,
                  errorText: secondaryError,
                  errorMaxLines: 3,
                ),
              ),
              if (secondaryRegexKeys.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    s.t('loreM3.secondaryRegexLabel', <String, Object?>{
                      'keys': secondaryRegexKeys.join(', '),
                    }),
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                          color: scheme.primary,
                        ),
                  ),
                ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.useRegex']),
                subtitle: Text(s['loreM3.useRegexHint']),
                value: _useRegex,
                onChanged: (bool value) => setState(() => _useRegex = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.selective']),
                subtitle: Text(s['lore.selectiveHint']),
                value: _selective,
                onChanged: (bool value) => setState(() => _selective = value),
              ),
              DropdownButtonFormField<int>(
                key: ValueKey<int>(_selectiveLogic),
                initialValue: _selectiveLogic,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: s['lore.selectiveLogic'],
                  helperText: s['loreM3.selectiveLogicHint'],
                  helperMaxLines: 2,
                ),
                items: <DropdownMenuItem<int>>[
                  DropdownMenuItem<int>(value: 0, child: Text(s['loreM3.logic.any'])),
                  DropdownMenuItem<int>(value: 1, child: Text(s['loreM3.logic.notAll'])),
                  DropdownMenuItem<int>(value: 2, child: Text(s['loreM3.logic.notAny'])),
                  DropdownMenuItem<int>(value: 3, child: Text(s['loreM3.logic.all'])),
                ],
                onChanged: _selective
                    ? (int? value) => setState(() => _selectiveLogic = (value ?? 0).clamp(0, 3))
                    : null,
              ),
              const SizedBox(height: 8),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.caseSensitive']),
                subtitle: Text(s['loreM3.caseSensitiveHint']),
                value: _caseSensitive,
                onChanged: (bool value) => setState(() => _caseSensitive = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.matchWholeWords']),
                subtitle:
                    Text('${s['loreM3.matchWholeWordsHint']}\n${s['loreM3.regexWholeWordsNote']}'),
                value: _matchWholeWords,
                onChanged: (bool value) => setState(() => _matchWholeWords = value),
              ),
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                key: ValueKey<String>(_position),
                initialValue: _position,
                isExpanded: true,
                decoration: InputDecoration(labelText: s['lore.position']),
                items: <DropdownMenuItem<String>>[
                  for (final String p in positions)
                    DropdownMenuItem<String>(
                      value: p,
                      child: Text(
                        _positionLabel(s, p),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                ],
                onChanged: (String? value) {
                  if (value != null) setState(() => _position = value);
                },
              ),
              if (_position == kLorePosAtDepth) ...<Widget>[
                const SizedBox(height: 8),
                Text('${s['lore.depth']}: $_depth'),
                Slider(
                  min: 0,
                  max: 12,
                  divisions: 12,
                  value: _depth.toDouble(),
                  label: '$_depth',
                  onChanged: (double value) => setState(() => _depth = value.round()),
                ),
                Text(
                  s['loreM3.depthHint'],
                  style: Theme.of(context).textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                ),
              ],
              const SizedBox(height: 8),
              DropdownButtonFormField<String>(
                key: ValueKey<String>(_injectionRole),
                initialValue: _injectionRole,
                isExpanded: true,
                decoration: InputDecoration(
                  labelText: s['lore.injectionRole'],
                  helperText: s['loreM3.injectionRoleHint'],
                  helperMaxLines: 2,
                ),
                items: <DropdownMenuItem<String>>[
                  DropdownMenuItem<String>(
                    value: 'system',
                    child: Text(s['loreM3.role.system'], overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem<String>(
                    value: 'user',
                    child: Text(s['loreM3.role.user'], overflow: TextOverflow.ellipsis),
                  ),
                  DropdownMenuItem<String>(
                    value: 'assistant',
                    child: Text(s['loreM3.role.assistant'], overflow: TextOverflow.ellipsis),
                  ),
                ],
                onChanged: (String? value) {
                  if (value != null) setState(() => _injectionRole = value);
                },
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _insertionOrder,
                keyboardType: const TextInputType.numberWithOptions(signed: true),
                inputFormatters: <TextInputFormatter>[
                  FilteringTextInputFormatter.allow(RegExp(r'^-?\d*')),
                ],
                decoration: InputDecoration(
                  labelText: s['loreM3.insertionOrderLabel'],
                  helperText: s['loreM3.insertionOrderHint'],
                  helperMaxLines: 2,
                ),
              ),
              const SizedBox(height: 8),
              Text('${s['lore.probability']}: ${_probability.round()}%'),
              Slider(
                min: 0,
                max: 100,
                divisions: 20,
                value: _probability,
                label: '${_probability.round()}%',
                onChanged: (double value) => setState(() => _probability = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.enabled']),
                value: _enabled,
                onChanged: (bool value) => setState(() => _enabled = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.constant']),
                subtitle: Text(s['lore.constantHint']),
                value: _constant,
                onChanged: (bool value) => setState(() => _constant = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.budgetProtected']),
                subtitle: Text(s['loreM3.budgetProtectedHint']),
                value: _budgetProtected,
                onChanged: (bool value) => setState(() => _budgetProtected = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(s['lore.recursive']),
                subtitle: Text(s['lore.recursiveHint']),
                value: _recursive,
                onChanged: (bool value) => setState(() => _recursive = value),
              ),
              if (widget.showScope)
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['lore.scope']),
                  subtitle: Text(
                    _storyScope ? s['lore.storyScope'] : s['lore.worldScope'],
                  ),
                  value: _storyScope,
                  onChanged: (bool value) => setState(() => _storyScope = value),
                ),
              if (hasInvalidRegex)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(
                    s['loreM3.regexErrorSummary'],
                    style: TextStyle(color: scheme.error),
                  ),
                ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          style: TextButton.styleFrom(minimumSize: const Size(64, 44)),
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          style: FilledButton.styleFrom(minimumSize: const Size(64, 44)),
          onPressed: hasInvalidRegex ? null : () => Navigator.of(context).pop(_collectDraft()),
          child: Text(s['common.save']),
        ),
      ],
    );
  }

  _LoreDraft _collectDraft() => _LoreDraft(
        title: _title.text,
        content: _content.text,
        keys: _splitKeys(_keys.text),
        secondaryKeys: _splitKeys(_secondaryKeys.text),
        insertionOrder:
            int.tryParse(_insertionOrder.text.trim()) ?? (widget.existing?.insertionOrder ?? 100),
        enabled: _enabled,
        constant: _constant,
        caseSensitive: _caseSensitive,
        matchWholeWords: _matchWholeWords,
        useRegex: _useRegex,
        budgetProtected: _budgetProtected,
        injectionRole: _injectionRole,
        probability: _probability,
        position: _position,
        depth: _depth,
        recursive: _recursive,
        selective: _selective,
        selectiveLogic: _selectiveLogic,
        storyScope: _storyScope,
      );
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
