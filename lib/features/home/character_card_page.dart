// Character sheet: the SillyTavern fields the app models, plus the one thing
// that is not part of a card — long-term memory shared across stories.
//
// Import already keeps the raw card in `Character.extra['cardRaw']`, so this
// page can show fields the app has no column for (scenario, alternate
// greetings, author notes, extensions) and export a card that round-trips.
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/character_state.dart';
import '../../core/context/state_view.dart' show formatStateValue;
import '../../core/domain/memory.dart';
import '../../core/domain/story.dart';
import '../../core/domain/story_state.dart';
// Character card page also shows the embedded lorebook count from the export.
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../core/tavern/character_card_export.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';
import '../play/status_bar.dart' show showStatusBarSheet;

class CharacterCardPage extends ConsumerStatefulWidget {
  const CharacterCardPage({
    super.key,
    required this.worldId,
    required this.characterId,
    this.storyId,
  });

  final String worldId;
  final String characterId;
  final String? storyId;

  @override
  ConsumerState<CharacterCardPage> createState() => _CharacterCardPageState();
}

class _CharacterCardPageState extends ConsumerState<CharacterCardPage> {
  late final TextEditingController _name;
  late final TextEditingController _role;
  late final TextEditingController _persona;
  late final TextEditingController _speech;
  late final TextEditingController _appearance;
  late final TextEditingController _background;
  late final TextEditingController _scenario;
  late final TextEditingController _systemPrompt;
  late final TextEditingController _postHistory;
  late final TextEditingController _creatorNotes;
  late final TextEditingController _tags;
  late final TextEditingController _creator;
  late final TextEditingController _version;
  late final TextEditingController _firstMessage;
  late final TextEditingController _aliases;
  late final TextEditingController _newMemory;
  late int _importance;

  bool _memoryExpanded = false;
  bool _saving = false;

  AppRuntime get _runtime => ref.read(runtimeProvider);

  @override
  void initState() {
    super.initState();
    final Character? character = _runtime.worlds.characterById(widget.characterId);
    final Map<String, Object?> extra = character?.extra ?? const <String, Object?>{};
    _name = TextEditingController(text: character?.name ?? '');
    _role = TextEditingController(text: character?.role ?? '');
    _persona = TextEditingController(text: character?.persona ?? '');
    _speech = TextEditingController(text: character?.speechStyle ?? '');
    _appearance = TextEditingController(text: character?.appearance ?? '');
    _background = TextEditingController(text: character?.background ?? '');
    _scenario = TextEditingController(text: extra['scenario']?.toString() ?? '');
    _systemPrompt = TextEditingController(text: extra['systemPrompt']?.toString() ?? '');
    _postHistory = TextEditingController(text: extra['postHistoryInstructions']?.toString() ?? '');
    _creatorNotes = TextEditingController(text: extra['creatorNotes']?.toString() ?? '');
    _tags = TextEditingController(text: (extra['tags'] as List<Object?>? ?? const <Object?>[]).join(', '));
    _creator = TextEditingController(text: extra['creator']?.toString() ?? '');
    _version = TextEditingController(text: extra['characterVersion']?.toString() ?? '');
    _firstMessage = TextEditingController(text: extra['firstMessage']?.toString() ?? '');
    _aliases = TextEditingController(text: (character?.aliases ?? const <String>[]).join('、'));
    _importance = character?.importance ?? 3;
    _newMemory = TextEditingController();
  }

  @override
  void dispose() {
    for (final TextEditingController c in <TextEditingController>[
      _name,
      _role,
      _persona,
      _speech,
      _appearance,
      _background,
      _scenario,
      _systemPrompt,
      _postHistory,
      _creatorNotes,
      _tags,
      _creator,
      _version,
      _firstMessage,
      _aliases,
      _newMemory,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final Character? character = _runtime.worlds.characterById(widget.characterId);
    if (character == null) {
      return Scaffold(appBar: AppBar(), body: Center(child: Text(s['world.noCharacters'])));
    }
    final World? world = _runtime.worlds.byId(widget.worldId);
    final CharacterCardExport export = CharacterCardExport(
      character: character,
      world: world ??
          World(
            id: widget.worldId,
            title: '',
            premise: '',
            setting: '',
            rules: '',
            tone: '',
            createdAt: DateTime.now().toUtc(),
            updatedAt: DateTime.now().toUtc(),
          ),
    );
    final Map<String, String> fields = export.previewFields();
    final List<MemoryRecord> memories = _runtime.memory.shared(ownerCharacterId: character.memoryKey);
    final List<MemoryRecord> conflicts = memories
        .where((MemoryRecord m) => m.status == MemoryStatus.conflict)
        .toList(growable: false);
    final Story? statusStory = widget.storyId != null
        ? _runtime.stories.byId(widget.storyId!)
        : _runtime.stories.forWorld(widget.worldId).firstOrNull;
    final Branch? statusBranch = statusStory == null
        ? null
        : (statusStory.activeBranchId == null
            ? _runtime.stories.mainBranch(statusStory.id)
            : _runtime.stories.branchById(statusStory.activeBranchId!));
    final StoryState? statusState =
        statusBranch == null ? null : _runtime.states.latest(statusBranch.id);
    final List<StatusBarItem> boundItems = statusStory == null
        ? const <StatusBarItem>[]
        : statusStory.settings.effectiveStatusBarItems
            .where((StatusBarItem item) =>
                item.isCharacterBound &&
                (item.characterId == character.id ||
                    item.characterId == character.name ||
                    character.aliases.contains(item.characterId) ||
                    item.characterId == null))
            .toList(growable: false);
    final Object? aiIntakeRaw = character.extra['aiIntake'];
    final Map<String, Object?>? aiIntake = aiIntakeRaw is Map
        ? aiIntakeRaw.map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : null;

    return Scaffold(
      appBar: AppBar(
        title: Text(character.name),
        actions: <Widget>[
          IconButton(
            tooltip: s['card.exportJson'],
            icon: const Icon(Icons.data_object),
            onPressed: () => _export(context, character, world, asPng: false),
          ),
          IconButton(
            tooltip: s['card.exportPng'],
            icon: const Icon(Icons.image_outlined),
            onPressed: () => _export(context, character, world, asPng: true),
          ),
        ],
      ),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
        children: <Widget>[
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              ClipRRect(
                borderRadius: BorderRadius.circular(12),
                child: SizedBox(
                  width: 96,
                  height: 96,
                  child: ArtBox(path: character.avatarPath, seed: character.id, label: character.name),
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      '${s['card.spec']}: V${fields['spec_version'] ?? '—'}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    Text(
                      '${s['card.identity']}: ${character.identityId ?? s['card.identityLocal']}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    Text(
                      '${s['card.createdAt']}: ${fields['create_date']!.isEmpty ? s['card.notProvided'] : fields['create_date']}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    Text(
                      '${s['card.embeddedBook']}: ${fields['character_book']}',
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    if (character.identityId == null)
                      TextButton.icon(
                        onPressed: () => _linkIdentity(context, character, s),
                        icon: const Icon(Icons.link, size: 16),
                        label: Text(s['card.linkIdentity']),
                      )
                    else
                      TextButton.icon(
                        onPressed: () {
                          _runtime.worlds.unlinkIdentity(character.id);
                          ref.read(dataRevisionProvider.notifier).state++;
                        },
                        icon: const Icon(Icons.link_off, size: 16),
                        label: Text(s['card.unlinkIdentity']),
                      ),
                  ],
                ),
              ),
            ],
          ),
          if (aiIntake != null) ...<Widget>[
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(10),
              decoration: BoxDecoration(
                color: Theme.of(context).colorScheme.secondaryContainer.withValues(alpha: 0.5),
                borderRadius: BorderRadius.circular(10),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(Icons.auto_awesome, size: 16, color: Theme.of(context).colorScheme.primary),
                      const SizedBox(width: 6),
                      Text(
                        s['card.aiIntake'],
                        style: Theme.of(context).textTheme.labelMedium?.copyWith(
                              color: Theme.of(context).colorScheme.primary,
                            ),
                      ),
                    ],
                  ),
                  if ((aiIntake['evidence'] ?? '').toString().trim().isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        s.t('card.aiIntakeEvidence',
                            <String, Object?>{'evidence': aiIntake['evidence'].toString()}),
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  Builder(builder: (BuildContext context) {
                    final String sourceStoryId = (aiIntake['sourceStoryId'] ?? '').toString();
                    final Story? source = sourceStoryId.isEmpty
                        ? null
                        : _runtime.stories.byId(sourceStoryId);
                    if (source == null) return const SizedBox.shrink();
                    return Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        '${s['card.aiIntake']} · ${source.title}',
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: Theme.of(context).colorScheme.onSurfaceVariant,
                            ),
                      ),
                    );
                  }),
                ],
              ),
            ),
          ],
          const SizedBox(height: 16),
          _field(s['card.name'], _name),
          _field(s['card.role'], _role),
          _field(s['world.aliases'], _aliases),
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: DropdownButtonFormField<int>(
              initialValue: _importance.clamp(1, 5),
              decoration: InputDecoration(labelText: s['world.importance']),
              items: <DropdownMenuItem<int>>[
                for (int i = 1; i <= 5; i += 1)
                  DropdownMenuItem<int>(
                    value: i,
                    child: Text('$i/5 · ${s['world.importance.$i']}'),
                  ),
              ],
              onChanged: (int? value) =>
                  setState(() => _importance = (value ?? 3).clamp(1, 5)),
            ),
          ),
          _field(s['card.description'], _persona, maxLines: 5),
          _field(s['card.personality'], _speech, maxLines: 3),
          _field(s['card.scenario'], _scenario, maxLines: 3),
          _field(s['card.appearance'], _appearance, maxLines: 3),
          _field(s['card.background'], _background, maxLines: 3),
          _field(s['card.firstMessage'], _firstMessage, maxLines: 3),
          _field(s['card.systemPrompt'], _systemPrompt, maxLines: 3),
          _field(s['card.postHistory'], _postHistory, maxLines: 3),
          _field(s['card.creatorNotes'], _creatorNotes, maxLines: 3),
          _field(s['card.tags'], _tags),
          Row(
            children: <Widget>[
              Expanded(child: _field(s['card.creator'], _creator)),
              const SizedBox(width: 8),
              Expanded(child: _field(s['card.version'], _version)),
            ],
          ),
          if ((fields['alternate_greetings'] ?? '').isNotEmpty) ...<Widget>[
            const SizedBox(height: 8),
            Text(s['card.alternateGreetings'], style: Theme.of(context).textTheme.labelLarge),
            const SizedBox(height: 4),
            Text(
              fields['alternate_greetings']!,
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
          const SizedBox(height: 8),
          Text(
            s['card.mappingHint'],
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
          const SizedBox(height: 12),
          FilledButton.icon(
            onPressed: _saving ? null : () => _save(character),
            icon: const Icon(Icons.save_outlined),
            label: Text(s['card.saveFields']),
          ),
          const Divider(height: 32),
          // ------------------------------------------------------- status fields
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s['card.statusFields'],
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (statusStory != null)
                TextButton.icon(
                  onPressed: () => showStatusBarSheet(
                    context,
                    storyId: statusStory.id,
                    initialCharacterId: character.id,
                    openAdd: true,
                  ),
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(s['card.addStatusField']),
                ),
            ],
          ),
          if (statusStory == null)
            Text(s['card.noStoryForStatus'], style: Theme.of(context).textTheme.bodySmall)
          else ...<Widget>[
            if (boundItems.isEmpty)
              Text(s['statusBar.empty'], style: Theme.of(context).textTheme.bodySmall),
            for (final StatusBarItem item in boundItems)
              Builder(builder: (BuildContext context) {
                final String path =
                    CharacterStateResolver.resolveTemplatePath(statusState ?? StoryState.empty(), item.path, character);
                final Object? value = statusState?.read(path);
                return ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(item.label),
                  subtitle: Text(
                    <String>[character.name, formatStateValue(value)].join(' · '),
                  ),
                  trailing: const Icon(Icons.edit_outlined, size: 18),
                  onTap: () => showStatusBarSheet(
                    context,
                    storyId: statusStory.id,
                    initialCharacterId: character.id,
                  ),
                );
              }),
          ],
          const Divider(height: 32),
          // ------------------------------------------------------- shared memory
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s['card.sharedMemory'],
                  style: Theme.of(context).textTheme.titleSmall,
                ),
              ),
              if (conflicts.isNotEmpty)
                Chip(
                  label: Text(s.t('card.conflicts', <String, Object?>{'n': conflicts.length})),
                  visualDensity: VisualDensity.compact,
                ),
              IconButton(
                tooltip: s['card.memoryHint'],
                icon: Icon(_memoryExpanded ? Icons.expand_less : Icons.expand_more),
                onPressed: () => setState(() => _memoryExpanded = !_memoryExpanded),
              ),
            ],
          ),
          if (_memoryExpanded)
            Text(
              s['card.memoryHint'],
              style: Theme.of(context).textTheme.labelSmall,
            ),
          const SizedBox(height: 6),
          if (memories.isEmpty)
            Text(s['card.noSharedMemory'], style: Theme.of(context).textTheme.bodySmall),
          for (final MemoryRecord memory in memories)
            Card(
              margin: const EdgeInsets.symmetric(vertical: 4),
              child: ListTile(
                title: Text(memory.content),
                subtitle: Text(
                  <String>[
                    _layerLabel(s, memory.layer),
                    _statusLabel(s, memory.status),
                    memory.sourceStoryId == null
                        ? s['card.sourceGone']
                        : s['card.fromStory'],
                    s.t('card.usedBy', <String, Object?>{'n': _runtime.memory.storiesUsingShared(memory).length}),
                  ].join(' · '),
                  style: Theme.of(context).textTheme.labelSmall,
                ),
                trailing: PopupMenuButton<String>(
                  onSelected: (String value) {
                    switch (value) {
                      case 'edit':
                        _editMemory(context, memory);
                      case 'delete':
                        _deleteMemory(memory);
                      case 'conflicts':
                        _resolveConflicts(context, memory, s);
                    }
                  },
                  itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(value: 'edit', child: Text(s['common.edit'])),
                    if (memory.status == MemoryStatus.conflict)
                      PopupMenuItem<String>(value: 'conflicts', child: Text(s['card.resolve'])),
                    PopupMenuItem<String>(value: 'delete', child: Text(s['common.delete'])),
                  ],
                ),
              ),
            ),
          const SizedBox(height: 6),
          Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  controller: _newMemory,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: s['card.addMemory'],
                    helperText: s['card.addMemoryHint'],
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: () => _addMemory(character),
            icon: const Icon(Icons.add),
            label: Text(s['card.addMemoryButton']),
          ),
        ],
      ),
    );
  }

  Widget _field(String label, TextEditingController controller, {int maxLines = 1}) => Padding(
        padding: const EdgeInsets.only(bottom: 10),
        child: TextField(
          controller: controller,
          maxLines: maxLines,
          decoration: InputDecoration(labelText: label),
        ),
      );

  String _layerLabel(AppStrings s, MemoryLayer layer) => switch (layer) {
        MemoryLayer.immediate => s['experts.memory.layer.immediate'],
        MemoryLayer.scene => s['experts.memory.layer.scene'],
        MemoryLayer.arc => s['experts.memory.layer.arc'],
        MemoryLayer.canon => s['experts.memory.layer.canon'],
      };

  String _statusLabel(AppStrings s, MemoryStatus status) => switch (status) {
        MemoryStatus.active => s['card.status.active'],
        MemoryStatus.pending => s['card.status.pending'],
        MemoryStatus.conflict => s['card.status.conflict'],
        MemoryStatus.superseded => '已取代',
      };

  Future<void> _save(Character character) async {
    setState(() => _saving = true);
    final AppStrings s = ref.read(stringsProvider);
    try {
      final Map<String, Object?> extra = <String, Object?>{
        ...character.extra,
        'scenario': _scenario.text.trim(),
        'systemPrompt': _systemPrompt.text.trim(),
        'postHistoryInstructions': _postHistory.text.trim(),
        'creatorNotes': _creatorNotes.text.trim(),
        'firstMessage': _firstMessage.text.trim(),
        'tags': _tags.text
            .split(RegExp(r'[,，]'))
            .map((String e) => e.trim())
            .where((String e) => e.isNotEmpty)
            .toList(growable: false),
        'creator': _creator.text.trim(),
        'characterVersion': _version.text.trim(),
      };
      _runtime.worlds.upsertCharacter(character.copyWith(
        name: _name.text.trim().isEmpty ? character.name : _name.text.trim(),
        role: _role.text.trim(),
        persona: _persona.text,
        speechStyle: _speech.text,
        appearance: _appearance.text,
        background: _background.text,
        importance: _importance,
        aliases: _aliases.text
            .split(RegExp(r'[,，、;；]'))
            .map((String e) => e.trim())
            .where((String e) => e.isNotEmpty)
            .toSet()
            .toList(growable: false),
        extra: extra,
      ));
      ref.read(dataRevisionProvider.notifier).state++;
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s['card.saved'])));
      }
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _addMemory(Character character) async {
    final AppStrings s = ref.read(stringsProvider);
    final String text = _newMemory.text.trim();
    if (text.isEmpty) return;
    final MemoryRecord record = ref.read(memoryServiceProvider).rememberShared(
          ownerCharacterId: character.memoryKey,
          content: text,
          layer: MemoryLayer.canon,
          sourceStoryId: null,
          pinned: true,
        );
    _newMemory.clear();
    ref.read(dataRevisionProvider.notifier).state++;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(record.status == MemoryStatus.conflict ? s['card.conflictCreated'] : s['card.memorySaved'])),
      );
    }
  }

  Future<void> _editMemory(BuildContext context, MemoryRecord memory) async {
    final TextEditingController controller = TextEditingController(text: memory.content);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(ref.read(stringsProvider)['common.edit']),
        content: TextField(controller: controller, maxLines: 5),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(ref.read(stringsProvider)['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(ref.read(stringsProvider)['common.save']),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final MemoryRecord updated = memory.copyWith(
      content: controller.text.trim(),
      updatedAt: _runtime.clock.nowUtc(),
    );
    _runtime.memory.update(updated);
    ref.read(dataRevisionProvider.notifier).state++;
  }

  void _deleteMemory(MemoryRecord memory) {
    _runtime.memory.delete(memory.id);
    ref.read(dataRevisionProvider.notifier).state++;
  }

  Future<void> _resolveConflicts(BuildContext context, MemoryRecord memory, AppStrings s) async {
    final List<MemoryRecord> conflicts =
        _runtime.memory.conflicts(memory.ownerCharacterId ?? '');
    if (conflicts.length < 2) return;
    final MemoryRecord? keep = await showDialog<MemoryRecord>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['card.resolve']),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Text(s['card.resolveHint'], style: Theme.of(context).textTheme.bodySmall),
          ),
          for (final MemoryRecord m in conflicts)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(m),
              child: Text(
                m.content,
                style: TextStyle(
                  fontWeight: m.id == memory.id ? FontWeight.w600 : FontWeight.normal,
                ),
              ),
            ),
        ],
      ),
    );
    if (keep == null) return;
    ref.read(memoryServiceProvider).resolveConflict(
          keep: keep,
          discard: conflicts.where((MemoryRecord m) => m.id != keep.id),
        );
    ref.read(dataRevisionProvider.notifier).state++;
  }

  Future<void> _linkIdentity(BuildContext context, Character character, AppStrings s) async {
    final List<Character> others = _runtime.worlds
        .allCharacters()
        .where((Character c) => c.id != character.id && c.identityId == null)
        .toList(growable: false);
    if (others.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s['card.noLinkTargets'])));
      return;
    }
    final Character? target = await showDialog<Character>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['card.linkIdentity']),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Text(s['card.linkHint'], style: Theme.of(context).textTheme.bodySmall),
          ),
          for (final Character c in others)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(c),
              child: Text('${c.name} · ${_runtime.worlds.byId(c.worldId)?.title ?? c.worldId}'),
            ),
        ],
      ),
    );
    if (target == null) return;
    final String identity = character.identityId ?? character.id;
    _runtime.worlds.linkIdentity(<String>[character.id, target.id], identity, _runtime.clock.nowUtc());
    ref.read(dataRevisionProvider.notifier).state++;
  }

  Future<void> _export(
    BuildContext context,
    Character character,
    World? world,
    {required bool asPng}
  ) async {
    final AppStrings s = ref.read(stringsProvider);
    if (world == null) return;
    final List<LoreEntry> lore = _runtime.worlds
        .lore(world.id, onlyEnabled: false)
        .where((LoreEntry e) => e.characterId == null || e.characterId == character.id)
        .toList(growable: false);
    final CharacterCardExport export = CharacterCardExport(
      character: character,
      world: world,
      lore: lore,
    );
    try {
      final String base = character.name.replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-');
      if (!asPng) {
        final String json = export.toJson();
        final String? path = await FilePicker.platform.saveFile(
          dialogTitle: s['card.exportJson'],
          fileName: '$base.card.json',
          bytes: Uint8List.fromList(utf8.encode(json)),
        );
        if (path == null) return;
        if (!File(path).existsSync()) {
          await File(path).writeAsString(json, flush: true);
        }
        _snack(s.t('card.exported', <String, Object?>{'path': path}));
        return;
      }
      final String? avatar = character.avatarPath;
      if (avatar == null || !File(avatar).existsSync()) {
        _snack(s['card.noAvatarForPng']);
        return;
      }
      final Uint8List png = export.toPng(await File(avatar).readAsBytes());
      final String? path = await FilePicker.platform.saveFile(
        dialogTitle: s['card.exportPng'],
        fileName: '$base.png',
        bytes: png,
      );
      if (path == null) return;
      if (!File(path).existsSync()) {
        await File(path).writeAsBytes(png, flush: true);
      }
      _snack(s.t('card.exported', <String, Object?>{'path': path}));
    } on Object catch (e) {
      if (!mounted) return;
      _snack(s.t('card.exportFailed', <String, Object?>{'error': '$e'}));
    }
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }
}
