// Edit a world's premise and its cast.
//
// World cards on the shelf are the only entry point to this data, so without
// this page a typo in a premise or a missing supporting character could only
// be fixed by creating a whole new world. The page edits the world row and
// upserts/deletes characters through [WorldDao]; it owns no schema of its own.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
// Only EntityStatus is needed here; importing all of common.dart would shadow
// Flutter's Row/Column with the SQL row typedefs.
import '../../core/domain/common.dart' show EntityStatus;
import '../../core/domain/asset.dart' as lib;
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';
import '../art/library_art_sheet.dart';
import '../play/lore_editor.dart';
import 'speech_examples_sheet.dart';

class WorldEditorPage extends ConsumerStatefulWidget {
  const WorldEditorPage({super.key, required this.worldId});

  final String worldId;

  @override
  ConsumerState<WorldEditorPage> createState() => _WorldEditorPageState();
}

class _WorldEditorPageState extends ConsumerState<WorldEditorPage> {
  late final TextEditingController _title;
  late final TextEditingController _premise;
  late final TextEditingController _setting;
  late final TextEditingController _rules;
  late final TextEditingController _tone;
  late final TextEditingController _outline;

  World? _world;
  List<Character> _characters = const <Character>[];
  String? _coverPath;
  bool _coverTouched = false;

  @override
  void initState() {
    super.initState();
    _title = TextEditingController();
    _premise = TextEditingController();
    _setting = TextEditingController();
    _rules = TextEditingController();
    _tone = TextEditingController();
    _outline = TextEditingController();
    _load();
  }

  @override
  void dispose() {
    _title.dispose();
    _premise.dispose();
    _setting.dispose();
    _rules.dispose();
    _tone.dispose();
    _outline.dispose();
    super.dispose();
  }

  void _load() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final World? world = runtime.worlds.byId(widget.worldId);
    if (world == null) return;
    _world = world;
    _title.text = world.title;
    _premise.text = world.premise;
    _setting.text = world.setting;
    _rules.text = world.rules;
    _tone.text = world.tone;
    _outline.text = world.outline;
    if (!_coverTouched) _coverPath = world.coverPath;
    _characters = runtime.worlds.characters(widget.worldId);
  }

  void _reload() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final World? world = runtime.worlds.byId(widget.worldId);
    if (world != null) _world = world;
    _characters = runtime.worlds.characters(widget.worldId);
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final World? world = _world;
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(s['world.edit']),
        actions: <Widget>[
          TextButton.icon(
            onPressed: world == null ? null : _saveWorld,
            icon: const Icon(Icons.save_outlined, size: 18),
            label: Text(s['common.save']),
          ),
        ],
      ),
      body: world == null
          ? Center(child: Text(s['common.error']))
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
              children: <Widget>[
                _CoverEditor(
                  path: _coverPath,
                  seed: world.id,
                  label: _title.text,
                  strings: s,
                  onPick: () async {
                    final List<String> picked = await pickArtSource(
                      context,
                      runtime: ref.read(runtimeProvider),
                      title: s['art.worldCover'],
                    );
                    if (picked.isEmpty) return;
                    final String path = picked.first;
                    setState(() {
                      _coverPath = path;
                      _coverTouched = true;
                    });
                  },
                  onClear: () => setState(() {
                    _coverPath = null;
                    _coverTouched = true;
                  }),
                  onGenerate: () async {
                    final lib.ArtAsset? asset = await showLibraryArtSheet(
                      context,
                      worldId: world.id,
                      kind: LibraryArtKind.cover,
                      title: _title.text,
                      premise: _premise.text,
                      setting: _setting.text,
                    );
                    if (!mounted || asset == null) return;
                    setState(() {
                      _coverPath = asset.localPath;
                      _coverTouched = true;
                    });
                    ref.read(runtimeProvider).artService.setReference(
                          assetId: asset.id,
                          kind: lib.ArtRefKind.worldCover,
                          ownerId: world.id,
                        );
                  },
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _title,
                  decoration: InputDecoration(labelText: s['world.title']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _premise,
                  maxLines: 4,
                  minLines: 2,
                  decoration: InputDecoration(labelText: s['world.premise']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _setting,
                  maxLines: 4,
                  minLines: 2,
                  decoration: InputDecoration(labelText: s['world.setting']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _rules,
                  maxLines: 4,
                  minLines: 2,
                  decoration: InputDecoration(labelText: s['world.rules']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _tone,
                  decoration: InputDecoration(labelText: s['world.tone']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: _outline,
                  minLines: 4,
                  maxLines: 10,
                  decoration: InputDecoration(
                    labelText: s['world.outline'],
                    hintText: s['world.outlineHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                Padding(
                  padding: const EdgeInsets.only(top: 4),
                  child: Text(
                    s['play.outlineWorldHint'],
                    style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: Theme.of(context).colorScheme.onSurfaceVariant,
                        ),
                  ),
                ),
                const SizedBox(height: 12),
                Card(
                  margin: EdgeInsets.zero,
                  child: ListTile(
                    leading: const Icon(Icons.auto_stories_outlined),
                    title: Text(s['lore.open']),
                    subtitle: Text(s['lore.worldviewHint']),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: () => showLoreEditor(context, worldId: world.id),
                  ),
                ),
                const SizedBox(height: 24),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(
                        s['world.characters'],
                        style: theme.textTheme.titleMedium,
                      ),
                    ),
                    TextButton.icon(
                      onPressed: _addCharacter,
                      icon: const Icon(Icons.person_add_alt, size: 18),
                      label: Text(s['world.addCharacter']),
                    ),
                  ],
                ),
                if (_characters.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 12),
                    child: Text(
                      s['world.noCharacters'],
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  for (final Character c in _characters)
                    Builder(builder: (BuildContext context) {
                      final Map<String, Object?>? intake = c.extra['aiIntake'] is Map
                          ? (c.extra['aiIntake']! as Map)
                              .map((Object? k, Object? v) => MapEntry(k.toString(), v))
                          : null;
                      final String sourceId = (intake?['sourceStoryId'] ?? '').toString();
                      final String sourceTitle = sourceId.isEmpty
                          ? ''
                          : (ref.read(runtimeProvider).stories.byId(sourceId)?.title ?? '');
                      final String evidence = (intake?['evidence'] ?? '').toString().trim();
                      return Card(
                        margin: const EdgeInsets.only(bottom: 8),
                        child: ListTile(
                          leading: ClipOval(
                            child: SizedBox(
                              width: 32,
                              height: 32,
                              child: ArtBox(
                                path: c.avatarPath,
                                seed: c.id,
                                label: c.name,
                              ),
                            ),
                          ),
                          title: Text(c.name),
                          subtitle: Text(<String>[
                            if (c.role.isNotEmpty) c.role,
                            s.t('world.importanceShort', <String, Object?>{'n': c.importance}),
                            if (c.aliases.isNotEmpty) c.aliases.take(2).join(' / '),
                            if (intake != null)
                              <String>[
                                s['card.aiIntake'],
                                if (sourceTitle.isNotEmpty) sourceTitle,
                                if (evidence.isNotEmpty)
                                  '“${evidence.length > 24 ? '${evidence.substring(0, 24)}…' : evidence}”',
                              ].join(' · '),
                          ].join(' · ')),
                          onTap: () => _editCharacter(c),
                          trailing: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: <Widget>[
                              IconButton(
                                tooltip: s['char.speech.open'],
                                icon: const Icon(Icons.record_voice_over_outlined, size: 20),
                                onPressed: () => _editSpeechExamples(c),
                              ),
                              IconButton(
                                tooltip: s['world.deleteCharacter'],
                                icon: const Icon(Icons.delete_outline, size: 20),
                                onPressed: () => _deleteCharacter(c),
                              ),
                            ],
                          ),
                        ),
                      );
                    }),
              ],
            ),
    );
  }

  Future<void> _saveWorld() async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final World? world = _world;
    if (world == null) return;
    runtime.worlds.upsert(World(
      id: world.id,
      title: _title.text.trim().isEmpty ? world.title : _title.text.trim(),
      premise: _premise.text.trim(),
      setting: _setting.text.trim(),
      rules: _rules.text.trim(),
      tone: _tone.text.trim(),
      status: world.status,
      coverPath: _coverTouched ? _coverPath : world.coverPath,
      extra: <String, Object?>{
        ...world.extra,
        'outlineTemplate': _outline.text.trim(),
      },
      createdAt: world.createdAt,
      updatedAt: runtime.clock.nowUtc(),
    ));
    _reload();
    ref.invalidate(worldsProvider);
    ref.read(dataRevisionProvider.notifier).state++;
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(s['world.saved']), duration: const Duration(seconds: 1)),
    );
  }

  Future<void> _addCharacter() async {
    await _editCharacter(null);
  }

  Future<void> _editSpeechExamples(Character character) async {
    await showSpeechExamplesSheet(
      context,
      worldId: widget.worldId,
      character: character,
    );
    if (!mounted) return;
    _reload();
  }

  Future<void> _editCharacter(Character? existing) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final TextEditingController name = TextEditingController(text: existing?.name ?? '');
    final TextEditingController role = TextEditingController(text: existing?.role ?? '');
    final TextEditingController persona = TextEditingController(text: existing?.persona ?? '');
    final TextEditingController speech = TextEditingController(text: existing?.speechStyle ?? '');
    final TextEditingController appearance =
        TextEditingController(text: existing?.appearance ?? '');
    final TextEditingController background =
        TextEditingController(text: existing?.background ?? '');
    final TextEditingController goals =
        TextEditingController(text: (existing?.goals ?? const <String>[]).join('\n'));
    final TextEditingController forbidden =
        TextEditingController(text: (existing?.forbidden ?? const <String>[]).join('\n'));
    final TextEditingController aliases =
        TextEditingController(text: (existing?.aliases ?? const <String>[]).join('、'));
    int importance = existing?.importance ?? 3;

    String? avatarPath = existing?.avatarPath;
    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setState) => AlertDialog(
        title: Text(existing == null ? s['world.addCharacter'] : s['world.editCharacter']),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              _AvatarEditor(
                path: avatarPath,
                seed: existing?.id ?? widget.worldId,
                strings: s,
                onPick: () async {
                  final List<String> picked = await pickArtSource(
                    context,
                    runtime: ref.read(runtimeProvider),
                    title: s['avatar.title'],
                  );
                  if (picked.isEmpty) return;
                  setState(() => avatarPath = picked.first);
                },
                onClear: () => setState(() => avatarPath = null),
              ),
              TextField(
                controller: name,
                decoration: InputDecoration(labelText: s['world.characterName']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: role,
                decoration: InputDecoration(labelText: s['world.role']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: aliases,
                decoration: InputDecoration(
                  labelText: s['world.aliases'],
                  hintText: s['world.aliasesHint'],
                ),
              ),
              const SizedBox(height: 10),
              DropdownButtonFormField<int>(
                initialValue: importance.clamp(1, 5),
                decoration: InputDecoration(labelText: s['world.importance']),
                items: <DropdownMenuItem<int>>[
                  for (int i = 1; i <= 5; i += 1)
                    DropdownMenuItem<int>(
                      value: i,
                      child: Text('$i/5 · ${s['world.importance.$i']}'),
                    ),
                ],
                onChanged: (int? value) =>
                    setState(() => importance = (value ?? 3).clamp(1, 5)),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: persona,
                maxLines: 3,
                minLines: 2,
                decoration: InputDecoration(labelText: s['world.persona']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: speech,
                maxLines: 2,
                minLines: 1,
                decoration: InputDecoration(labelText: s['world.speechStyle']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: appearance,
                maxLines: 2,
                minLines: 1,
                decoration: InputDecoration(labelText: s['world.appearance']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: background,
                maxLines: 3,
                minLines: 2,
                decoration: InputDecoration(labelText: s['world.background']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: goals,
                maxLines: 3,
                minLines: 2,
                decoration: InputDecoration(labelText: s['world.goals']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: forbidden,
                maxLines: 3,
                minLines: 2,
                decoration: InputDecoration(labelText: s['world.forbidden']),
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

    if (saved == true) {
      final String characterName = name.text.trim();
      if (characterName.isEmpty) return;
      runtime.worlds.upsertCharacter(Character(
        id: existing?.id ?? runtime.newId(),
        worldId: widget.worldId,
        name: characterName,
        role: role.text.trim(),
        persona: persona.text.trim(),
        speechStyle: speech.text.trim(),
        appearance: appearance.text.trim(),
        background: background.text.trim(),
        goals: _lines(goals.text),
        forbidden: _lines(forbidden.text),
        sortOrder: existing?.sortOrder ?? _characters.length,
        isNarrator: existing?.isNarrator ?? false,
        status: existing?.status ?? EntityStatus.active,
        avatarPath: avatarPath,
        speechExamples: existing?.speechExamples ?? const <String>[],
        themeColor: existing?.themeColor,
        identityId: existing?.identityId,
        importance: importance,
        aliases: _lines(aliases.text.replaceAll(RegExp(r'[,，、;；]'), '\n')),
        extra: existing?.extra ?? const <String, Object?>{},
      ));
      _reload();
      ref.read(dataRevisionProvider.notifier).state++;
    }
  }

  Future<void> _deleteCharacter(Character character) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['world.deleteCharacter']),
        content: Text(
          s.t('world.deleteCharacterConfirm', <String, Object?>{'name': character.name}),
        ),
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
    runtime.worlds.deleteCharacter(character.id);
    _reload();
    ref.read(dataRevisionProvider.notifier).state++;
  }

  List<String> _lines(String text) => text
      .split('\n')
      .map((String line) => line.trim())
      .where((String line) => line.isNotEmpty)
      .toList(growable: false);
}

/// The world's 16:9 cover with pick/clear actions.
class _CoverEditor extends StatelessWidget {
  const _CoverEditor({
    required this.path,
    required this.seed,
    required this.label,
    required this.strings,
    required this.onPick,
    required this.onClear,
    this.onGenerate,
  });

  final String? path;
  final String? seed;
  final String label;
  final AppStrings strings;
  final Future<void> Function() onPick;
  final VoidCallback onClear;

  /// Optional: opens the AI cover generator. Omitted where no world id is
  /// available yet, so a brand-new world cannot generate before it is saved.
  final Future<void> Function()? onGenerate;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        ClipRRect(
          borderRadius: BorderRadius.circular(12),
          child: AspectRatio(
            aspectRatio: 16 / 9,
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                ArtBox(path: path, seed: seed, label: label),
                const ArtScrim(top: 0.4, opacity: 0.82),
                Positioned(
                  left: 12,
                  bottom: 10,
                  child: Text(
                    strings['art.worldCover'],
                    style: Theme.of(context).textTheme.labelMedium?.copyWith(
                          color: Colors.white,
                        ),
                  ),
                ),
              ],
            ),
          ),
        ),
        Row(
          children: <Widget>[
            TextButton.icon(
              onPressed: onPick,
              icon: const Icon(Icons.photo_library_outlined, size: 18),
              label: Text(strings['art.pick']),
            ),
            if (onGenerate != null)
              TextButton.icon(
                onPressed: onGenerate,
                icon: const Icon(Icons.auto_awesome_outlined, size: 18),
                label: Text(strings['image.generateCover']),
              ),
            if (path != null)
              TextButton.icon(
                onPressed: onClear,
                icon: const Icon(Icons.clear, size: 18),
                label: Text(strings['art.clear']),
              ),
          ],
        ),
      ],
    );
  }
}

/// A character portrait preview with pick/clear actions.
class _AvatarEditor extends StatelessWidget {
  const _AvatarEditor({
    required this.path,
    required this.seed,
    required this.strings,
    required this.onPick,
    required this.onClear,
  });

  final String? path;
  final String? seed;
  final AppStrings strings;
  final Future<void> Function() onPick;
  final VoidCallback onClear;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 12),
      child: Row(
        children: <Widget>[
          ClipOval(
            child: SizedBox(
              width: 56,
              height: 56,
              child: ArtBox(path: path, seed: seed, label: '?'),
            ),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Wrap(
              spacing: 4,
              children: <Widget>[
                TextButton.icon(
                  onPressed: onPick,
                  icon: const Icon(Icons.photo_library_outlined, size: 18),
                  label: Text(strings['art.pick']),
                ),
                if (path != null)
                  TextButton.icon(
                    onPressed: onClear,
                    icon: const Icon(Icons.clear, size: 18),
                    label: Text(strings['art.clear']),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
