// Memory editor: the four layers the model is allowed to recall, made visible.
//
// Everything the compiler injects comes from `memory_records`, so a writer who
// cannot see or fix those rows is debugging blind. The page groups by layer,
// shows the seq window each record covers (the only way to tell "this summary
// describes text I already edited"), and exposes the two repair actions:
// roll a summary now, or clear the stale flags after a deliberate rewrite.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/memory.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/logger.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/story_session.dart';
import '../../l10n/strings.dart';

/// Opens the memory editor for [storyId].
Future<void> openMemoryEditor(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(MaterialPageRoute<void>(
    builder: (BuildContext context) => MemoryEditorPage(storyId: storyId),
  ));
}

class MemoryEditorPage extends ConsumerStatefulWidget {
  const MemoryEditorPage({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<MemoryEditorPage> createState() => _MemoryEditorPageState();
}

class _MemoryEditorPageState extends ConsumerState<MemoryEditorPage> {
  Story? _story;
  StorySession? _session;
  List<MemoryRecord> _records = const <MemoryRecord>[];

  /// Null means "every character", which is not the same as "no character":
  /// objective records have no character at all.
  String? _characterFilter;

  /// Null means "every scope".
  MemoryScope? _scopeFilter;
  MemoryLayer? _layerFilter;
  MemoryStatus? _statusFilter;
  String? _sourceFilter;
  Set<String> _excludedIds = const <String>{};
  bool _inheritsShared = true;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _load(notify: false);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final StorySession? session =
        story == null ? null : (StorySession(runtime, story: story)..load());
    final List<MemoryRecord> records = <MemoryRecord>[];
    if (story != null) {
      if (_scopeFilter != MemoryScope.character) {
        records.addAll(runtime.memory.all(story.id, characterId: _characterFilter));
      }
      if (_scopeFilter != MemoryScope.story) {
        final Set<String> seen = <String>{};
        for (final dynamic c in session?.cast ?? const <dynamic>[]) {
          // Shared facts are owned by the character identity (memoryKey), not
          // by a per-story characterId. When the reader filters to one
          // character, only that character's shared facts may appear.
          if (_characterFilter != null && (c.id as String) != _characterFilter) {
            continue;
          }
          final String key = c.memoryKey as String;
          for (final MemoryRecord shared in runtime.memory.shared(
            ownerCharacterId: key,
            includeStale: true,
          )) {
            if (seen.add(shared.id)) records.add(shared);
          }
        }
        records.sort((MemoryRecord a, MemoryRecord b) {
          if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
          final int byImportance = b.importance.compareTo(a.importance);
          if (byImportance != 0) return byImportance;
          return b.createdAt.compareTo(a.createdAt);
        });
      }
    }
    if (!mounted) return;
    final Set<String> excluded = story == null ? const <String>{} : runtime.memory.excludedIds(story.id);
    final bool inherits = story == null ? true : runtime.memory.storyInheritsShared(story.id);
    if (notify) {
      setState(() {
        _story = story;
        _session = session;
        _records = records;
        _excludedIds = excluded;
        _inheritsShared = inherits;
      });
    } else {
      _story = story;
      _session = session;
      _records = records;
      _excludedIds = excluded;
      _inheritsShared = inherits;
    }
  }

  List<MemoryRecord> get _filtered => _records.where((MemoryRecord r) {
        if (_layerFilter != null && r.layer != _layerFilter) return false;
        if (_statusFilter != null && r.status != _statusFilter) return false;
        if (_characterFilter != null && r.characterId != _characterFilter) return false;
        if (_sourceFilter != null && r.originStoryId != _sourceFilter) return false;
        if (r.isShared && !_inheritsShared) return false;
        return true;
      }).toList(growable: false);

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(milliseconds: 1800),
    ));
  }

  String _errorText(Object error) =>
      error is AppException ? redact(error.message) : redact('$error');

  static String _two(int value) => value.toString().padLeft(2, '0');

  static String _fmtTime(DateTime at) {
    final DateTime local = at.toLocal();
    return '${local.year}-${_two(local.month)}-${_two(local.day)} '
        '${_two(local.hour)}:${_two(local.minute)}';
  }

  String _layerLabel(AppStrings s, MemoryLayer layer) => switch (layer) {
        MemoryLayer.immediate => s['experts.memory.layer.immediate'],
        MemoryLayer.scene => s['experts.memory.layer.scene'],
        MemoryLayer.arc => s['experts.memory.layer.arc'],
        MemoryLayer.canon => s['experts.memory.layer.canon'],
      };

  String _cognitionLabel(AppStrings s, CognitionLayer cognition) => switch (cognition) {
        CognitionLayer.objective => s['experts.memory.cognition.objective'],
        CognitionLayer.character => s['experts.memory.cognition.character'],
        CognitionLayer.player => s['experts.memory.cognition.player'],
      };

  // ------------------------------------------------------------------ actions

  Future<void> _summarizeNow() async {
    final StorySession? session = _session;
    if (session == null || _busy) return;
    final AppStrings s = ref.read(stringsProvider);
    setState(() => _busy = true);
    try {
      await ref.read(memoryServiceProvider).maybeRoll(
            session: session,
            uptoSeq: session.nextSeq,
            forceEveryTurns: 1,
          );
      if (!mounted) return;
      _load();
      _snack(s['experts.memory.summarizeDone']);
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _recomputeAll() async {
    final AppStrings s = ref.read(stringsProvider);
    final StorySession? session = _session;
    if (session == null || _busy) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s['experts.memory.recomputeConfirm']),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.confirm']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    setState(() => _busy = true);
    try {
      // A real rebuild: stale summaries are deleted, missing immediate rows
      // are recreated from the visible transcript, then rolled again. Clearing
      // only the stale flag would keep summaries of deleted/edited text.
      final int n = await ref.read(memoryServiceProvider).rebuildStale(session);
      if (!mounted) return;
      _load();
      _snack(s.t('experts.memory.recomputeDone', <String, Object?>{'n': n}));
    } on Object catch (error) {
      if (!mounted) return;
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _copyTurnId(MemoryRecord record) async {
    final String turnId = record.sourceTurnId ?? '';
    if (turnId.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: turnId));
    if (!mounted) return;
    _snack(ref.read(stringsProvider)['experts.memory.copied']);
  }

  Future<void> _toggleStale(MemoryRecord record) async {
    ref.read(runtimeProvider).memory.setStale(record.id, !record.stale);
    _load();
  }

  Future<void> _edit(MemoryRecord record) async {
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController content = TextEditingController(text: record.content);
    int importance = record.importance;
    bool pinned = record.pinned;
    MemoryLayer layer = record.layer;
    CognitionLayer cognition = record.cognition;
    String? characterId = record.characterId;
    final List<dynamic> cast = _session?.cast ?? const <dynamic>[];

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(s['experts.memory.edit']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: content,
                  minLines: 4,
                  maxLines: 10,
                  decoration: InputDecoration(labelText: s['experts.memory.content']),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<MemoryLayer>(
                  initialValue: layer,
                  isDense: true,
                  decoration: InputDecoration(labelText: s['experts.memory.layer']),
                  items: <DropdownMenuItem<MemoryLayer>>[
                    for (final MemoryLayer value in MemoryLayer.values)
                      DropdownMenuItem<MemoryLayer>(
                        value: value,
                        child: Text(_layerLabel(s, value)),
                      ),
                  ],
                  onChanged: (MemoryLayer? value) =>
                      setLocal(() => layer = value ?? layer),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<CognitionLayer>(
                  initialValue: cognition,
                  isDense: true,
                  decoration: InputDecoration(labelText: s['experts.memory.cognition']),
                  items: <DropdownMenuItem<CognitionLayer>>[
                    for (final CognitionLayer value in CognitionLayer.values)
                      DropdownMenuItem<CognitionLayer>(
                        value: value,
                        child: Text(_cognitionLabel(s, value)),
                      ),
                  ],
                  onChanged: (CognitionLayer? value) =>
                      setLocal(() => cognition = value ?? cognition),
                ),
                if (cognition == CognitionLayer.character) ...<Widget>[
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String?>(
                    initialValue: cast.any((dynamic c) => c.id == characterId)
                        ? characterId
                        : null,
                    isDense: true,
                    decoration: InputDecoration(labelText: s['experts.memory.character']),
                    items: <DropdownMenuItem<String?>>[
                      DropdownMenuItem<String?>(
                        value: null,
                        child: Text(s['experts.memory.allCharacters']),
                      ),
                      for (final dynamic c in cast)
                        DropdownMenuItem<String?>(
                          value: c.id as String,
                          child: Text(c.name as String),
                        ),
                    ],
                    onChanged: (String? value) => setLocal(() => characterId = value),
                  ),
                ],
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Text(s.t('experts.memory.importance', <String, Object?>{'n': importance})),
                    Expanded(
                      child: Slider(
                        min: 1,
                        max: 5,
                        divisions: 4,
                        value: importance.toDouble(),
                        label: '$importance',
                        onChanged: (double value) =>
                            setLocal(() => importance = value.round()),
                      ),
                    ),
                  ],
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['experts.memory.pinned']),
                  value: pinned,
                  onChanged: (bool value) => setLocal(() => pinned = value),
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
    if (saved != true || !mounted) return;

    // Preserve scope/owner/source/status: an edit changes the text and the
    // editable classification, not where the fact came from or whether it is
    // shared.
    final MemoryRecord updated = record.copyWith(
      content: content.text.trim(),
      importance: importance,
      pinned: pinned,
      layer: layer,
      cognition: cognition,
      characterId: cognition == CognitionLayer.character ? characterId : null,
      clearCharacter: cognition != CognitionLayer.character,
      updatedAt: ref.read(runtimeProvider).clock.nowUtc(),
    );
    ref.read(runtimeProvider).memory.update(updated);
    _load();
    _snack(s['experts.saved']);
  }

  Future<void> _add() async {
    final Story? story = _story;
    final StorySession? session = _session;
    if (story == null || session == null) return;
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController content = TextEditingController();
    MemoryLayer layer = MemoryLayer.scene;
    CognitionLayer cognition = CognitionLayer.objective;
    String? characterId;
    int importance = 3;
    bool pinned = false;

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(s['experts.memory.add']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                DropdownButtonFormField<MemoryLayer>(
                  initialValue: layer,
                  decoration: InputDecoration(labelText: s['experts.memory.layer']),
                  items: <DropdownMenuItem<MemoryLayer>>[
                    for (final MemoryLayer value in MemoryLayer.values)
                      DropdownMenuItem<MemoryLayer>(
                        value: value,
                        child: Text(_layerLabel(s, value)),
                      ),
                  ],
                  onChanged: (MemoryLayer? value) =>
                      setLocal(() => layer = value ?? layer),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<CognitionLayer>(
                  initialValue: cognition,
                  decoration: InputDecoration(labelText: s['experts.memory.cognition']),
                  items: <DropdownMenuItem<CognitionLayer>>[
                    for (final CognitionLayer value in CognitionLayer.values)
                      DropdownMenuItem<CognitionLayer>(
                        value: value,
                        child: Text(_cognitionLabel(s, value)),
                      ),
                  ],
                  onChanged: (CognitionLayer? value) =>
                      setLocal(() => cognition = value ?? cognition),
                ),
                if (cognition == CognitionLayer.character) ...<Widget>[
                  const SizedBox(height: 10),
                  DropdownButtonFormField<String>(
                    initialValue: characterId,
                    decoration: InputDecoration(labelText: s['experts.memory.character']),
                    items: <DropdownMenuItem<String>>[
                      for (final dynamic c in session.cast)
                        DropdownMenuItem<String>(
                          value: c.id as String,
                          child: Text(c.name as String),
                        ),
                    ],
                    onChanged: (String? value) => setLocal(() => characterId = value),
                  ),
                ],
                const SizedBox(height: 10),
                TextField(
                  controller: content,
                  minLines: 3,
                  maxLines: 8,
                  decoration: InputDecoration(labelText: s['experts.memory.content']),
                ),
                const SizedBox(height: 12),
                Row(
                  children: <Widget>[
                    Text(s.t('experts.memory.importance', <String, Object?>{'n': importance})),
                    Expanded(
                      child: Slider(
                        min: 1,
                        max: 5,
                        divisions: 4,
                        value: importance.toDouble(),
                        label: '$importance',
                        onChanged: (double value) =>
                            setLocal(() => importance = value.round()),
                      ),
                    ),
                  ],
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['experts.memory.pinned']),
                  value: pinned,
                  onChanged: (bool value) => setLocal(() => pinned = value),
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
    if (saved != true || !mounted) return;
    if (content.text.trim().isEmpty) {
      _snack(s['experts.memory.contentEmpty']);
      return;
    }
    final AppRuntime runtime = ref.read(runtimeProvider);
    final int seq = session.nextSeq;
    runtime.memory.insert(MemoryRecord(
      id: runtime.newId(),
      storyId: story.id,
      branchId: session.branch.id,
      layer: layer,
      cognition: cognition,
      characterId: cognition == CognitionLayer.character ? characterId : null,
      content: content.text.trim(),
      importance: importance,
      pinned: pinned,
      fromSeq: seq,
      toSeq: seq,
      createdAt: runtime.clock.nowUtc(),
    ));
    _load();
    _snack(s['experts.added']);
  }

  Future<void> _delete(MemoryRecord record) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s['experts.memory.deleteConfirm']),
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
    if (ok != true || !mounted) return;
    ref.read(runtimeProvider).memory.delete(record.id);
    _load();
    _snack(s['experts.deleted']);
  }

  /// Promotes a story-private fact into a character-scoped one. The user picks
  /// which character owns it; nothing is shared without that explicit choice.
  Future<void> _promote(MemoryRecord record) async {
    final AppStrings s = ref.read(stringsProvider);
    final List<dynamic> cast = _session?.cast ?? const <dynamic>[];
    if (cast.isEmpty) {
      _snack(s['experts.memory.noCast']);
      return;
    }
    dynamic chosen;
    for (final dynamic c in cast) {
      if ((c.id as String) == record.characterId) {
        chosen = c;
        break;
      }
    }
    chosen ??= await showDialog<dynamic>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['experts.memory.promotePick']),
        children: <Widget>[
          for (final dynamic c in cast)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(c),
              child: Text(c.name as String),
            ),
        ],
      ),
    );
    if (chosen == null) return;
    final MemoryRecord shared = ref.read(memoryServiceProvider).promoteToShared(
          record,
          ownerCharacterId: chosen.memoryKey as String,
          pinned: record.importance >= 4,
        );
    final int stories = ref.read(runtimeProvider).memory.storiesUsingShared(shared).length;
    _load();
    _snack(s.t('experts.memory.promoted', <String, Object?>{'n': stories}));
  }

  /// Pins/unpins a story memory as canon. Pinning marks it objective + pinned
  /// so it is injected in the static prefix; unpinning drops the canon claim
  /// and demotes it to a normal scene memory so it stops being mandatory.
  void _toggleCanon(MemoryRecord record) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final bool isCanon = record.layer == MemoryLayer.canon && record.pinned;
    runtime.memory.update(record.copyWith(
      layer: isCanon ? MemoryLayer.scene : MemoryLayer.canon,
      cognition: isCanon ? record.cognition : CognitionLayer.objective,
      pinned: !isCanon,
      status: MemoryStatus.active,
      updatedAt: runtime.clock.nowUtc(),
    ));
    _load();
  }

  void _exclude(MemoryRecord record) {
    ref.read(memoryServiceProvider).excludeShared(widget.storyId, record.id);
    _load();
    _snack(ref.read(stringsProvider)['experts.memory.excludedDone']);
  }

  void _include(MemoryRecord record) {
    ref.read(memoryServiceProvider).includeShared(widget.storyId, record.id);
    _load();
    _snack(ref.read(stringsProvider)['experts.memory.includedDone']);
  }

  Future<void> _resolveConflicts(MemoryRecord record) async {
    final AppStrings s = ref.read(stringsProvider);
    final List<MemoryRecord> conflicts = ref
        .read(runtimeProvider)
        .memory
        .conflicts(record.ownerCharacterId ?? '')
        .where((MemoryRecord m) => m.id != record.id)
        .toList(growable: false);
    if (conflicts.isEmpty) return;
    final MemoryRecord? keep = await showDialog<MemoryRecord>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['experts.memory.resolve']),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 6),
            child: Text(s['experts.memory.resolveHint'],
                style: Theme.of(context).textTheme.bodySmall),
          ),
          for (final MemoryRecord m in <MemoryRecord>[record, ...conflicts])
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(m),
              child: Text(m.content),
            ),
        ],
      ),
    );
    if (keep == null) return;
    ref.read(memoryServiceProvider).resolveConflict(
          keep: keep,
          discard: <MemoryRecord>[record, ...conflicts].where((MemoryRecord m) => m.id != keep.id),
        );
    _load();
  }

  String _statusLabel(AppStrings s, MemoryStatus status) => switch (status) {
        MemoryStatus.active => s['card.status.active'],
        MemoryStatus.pending => s['card.status.pending'],
        MemoryStatus.conflict => s['card.status.conflict'],
        MemoryStatus.superseded => '已取代',
      };

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<dynamic> cast = _session?.cast ?? const <dynamic>[];

    return Scaffold(
      appBar: AppBar(
        title: Text(s['experts.memory.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['experts.memory.summarizeNow'],
            icon: _busy
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.auto_awesome_outlined),
            onPressed: _busy ? null : _summarizeNow,
          ),
          IconButton(
            tooltip: s['experts.memory.recompute'],
            icon: const Icon(Icons.cleaning_services_outlined),
            onPressed: _records.isEmpty ? null : _recomputeAll,
          ),
          IconButton(
            tooltip: s['experts.memory.add'],
            icon: const Icon(Icons.add),
            onPressed: _story == null ? null : _add,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _story == null ? null : _add,
        icon: const Icon(Icons.add),
        label: Text(s['experts.memory.add']),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 96),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              s['experts.memory.hint'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          if (cast.isNotEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
              child: DropdownButtonFormField<String?>(
                initialValue: _characterFilter,
                decoration: InputDecoration(
                  labelText: s['experts.memory.filter'],
                  isDense: true,
                ),
                items: <DropdownMenuItem<String?>>[
                  DropdownMenuItem<String?>(
                    value: null,
                    child: Text(s['experts.memory.allCharacters']),
                  ),
                  for (final dynamic c in cast)
                    DropdownMenuItem<String?>(
                      value: c.id as String,
                      child: Text(c.name as String),
                    ),
                ],
                onChanged: (String? value) {
                  _characterFilter = value;
                  _load();
                },
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: SegmentedButton<MemoryScope?>(
              segments: <ButtonSegment<MemoryScope?>>[
                ButtonSegment<MemoryScope?>(
                  value: null,
                  label: Text(s['experts.memory.scopeAll']),
                ),
                ButtonSegment<MemoryScope?>(
                  value: MemoryScope.story,
                  label: Text(s['experts.memory.scopeStory']),
                ),
                ButtonSegment<MemoryScope?>(
                  value: MemoryScope.character,
                  label: Text(s['experts.memory.scopeCharacter']),
                ),
              ],
              selected: <MemoryScope?>{_scopeFilter},
              onSelectionChanged: (Set<MemoryScope?> value) {
                setState(() => _scopeFilter = value.first);
                _load();
              },
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: DropdownButtonFormField<MemoryLayer?>(
                    initialValue: _layerFilter,
                    isDense: true,
                    decoration: InputDecoration(labelText: s['experts.memory.layer']),
                    items: <DropdownMenuItem<MemoryLayer?>>[
                      DropdownMenuItem<MemoryLayer?>(
                        value: null,
                        child: Text(s['experts.memory.layerAll']),
                      ),
                      for (final MemoryLayer layer in MemoryLayer.values)
                        DropdownMenuItem<MemoryLayer?>(
                          value: layer,
                          child: Text(_layerLabel(s, layer)),
                        ),
                    ],
                    onChanged: (MemoryLayer? value) => setState(() => _layerFilter = value),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: DropdownButtonFormField<MemoryStatus?>(
                    initialValue: _statusFilter,
                    isDense: true,
                    decoration: InputDecoration(labelText: s['experts.memory.status']),
                    items: <DropdownMenuItem<MemoryStatus?>>[
                      DropdownMenuItem<MemoryStatus?>(
                        value: null,
                        child: Text(s['experts.memory.statusAll']),
                      ),
                      DropdownMenuItem<MemoryStatus?>(
                        value: MemoryStatus.active,
                        child: Text(s['card.status.active']),
                      ),
                      DropdownMenuItem<MemoryStatus?>(
                        value: MemoryStatus.pending,
                        child: Text(s['card.status.pending']),
                      ),
                      DropdownMenuItem<MemoryStatus?>(
                        value: MemoryStatus.conflict,
                        child: Text(s['card.status.conflict']),
                      ),
                      DropdownMenuItem<MemoryStatus?>(
                        value: MemoryStatus.superseded,
                        child: Text('已取代'),
                      ),
                    ],
                    onChanged: (MemoryStatus? value) => setState(() => _statusFilter = value),
                  ),
                ),
              ],
            ),
          ),
          SwitchListTile(
            dense: true,
            title: Text(s['experts.memory.inheritShared']),
            subtitle: Text(s['experts.memory.inheritHint']),
            value: _inheritsShared,
            onChanged: (bool value) {
              ref.read(memoryServiceProvider).setInheritsShared(widget.storyId, value);
              _load();
            },
          ),
          if (_records.any((MemoryRecord r) => r.isShared))
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: DropdownButtonFormField<String?>(
                initialValue: _sourceFilter,
                isDense: true,
                decoration: InputDecoration(labelText: s['experts.memory.sourceStory']),
                items: <DropdownMenuItem<String?>>[
                  DropdownMenuItem<String?>(
                    value: null,
                    child: Text(s['experts.memory.sourceAll']),
                  ),
                  for (final String storyId in _records
                      .where((MemoryRecord r) => r.isShared && r.originStoryId != null)
                      .map((MemoryRecord r) => r.originStoryId!)
                      .toSet())
                    DropdownMenuItem<String?>(
                      value: storyId,
                      child: Text(
                        ref.read(runtimeProvider).stories.byId(storyId)?.title ??
                            s['experts.memory.sourceGone'],
                      ),
                    ),
                ],
                onChanged: (String? value) => setState(() => _sourceFilter = value),
              ),
            ),
          if (_filtered.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
              child: Text(s['experts.memory.empty'], style: theme.textTheme.bodyMedium),
            ),
          for (final MemoryLayer layer in MemoryLayer.values)
            ..._buildLayerGroup(s, theme, scheme, layer),
        ],
      ),
    );
  }

  List<Widget> _buildLayerGroup(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    MemoryLayer layer,
  ) {
    final List<MemoryRecord> inLayer =
        _filtered.where((MemoryRecord r) => r.layer == layer).toList(growable: false);
    if (inLayer.isEmpty) return const <Widget>[];
    DateTime latest = inLayer.first.createdAt;
    for (final MemoryRecord r in inLayer) {
      if (r.createdAt.isAfter(latest)) latest = r.createdAt;
    }
    return <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 2),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _layerLabel(s, layer),
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            Text(
              s.t('experts.memory.count', <String, Object?>{'n': inLayer.length}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
            ),
            const SizedBox(width: 8),
            Text(
              s.t('experts.memory.updated', <String, Object?>{'time': _fmtTime(latest)}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        ),
      ),
      for (final MemoryRecord record in inLayer) _buildRecordCard(s, theme, scheme, record),
    ];
  }

  Widget _buildRecordCard(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    MemoryRecord record,
  ) {
    final String range = record.fromSeq == null && record.toSeq == null
        ? '—'
        : s.t('experts.memory.range', <String, Object?>{
            'from': record.fromSeq ?? '?',
            'to': record.toSeq ?? '?',
          });
    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(14, 10, 6, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                if (record.stale)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Icon(Icons.warning_amber_rounded, size: 16, color: scheme.error),
                  ),
                if (record.pinned)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: Icon(Icons.push_pin_outlined, size: 15, color: scheme.secondary),
                  ),
                Expanded(
                  child: Text(
                    s.t('experts.memory.importance', <String, Object?>{'n': record.importance}),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                ),
                if (record.stale)
                  _MemoryBadge(
                    label: s['experts.memory.stale'],
                    color: scheme.error,
                  ),
                _MemoryBadge(
                  label: _cognitionLabel(s, record.cognition),
                  color: scheme.tertiary,
                ),
                if (record.isShared)
                  _MemoryBadge(
                    label: record.status == MemoryStatus.active
                        ? s['experts.memory.sharedBadge']
                        : _statusLabel(s, record.status),
                    color: record.needsConfirmation ? scheme.tertiary : scheme.secondary,
                  ),
                if (!record.isShared && _excludedIds.contains(record.id))
                  _MemoryBadge(label: s['experts.memory.excluded'], color: scheme.outline),
                PopupMenuButton<String>(
                  onSelected: (String value) {
                    switch (value) {
                      case 'edit':
                        _edit(record);
                      case 'stale':
                        _toggleStale(record);
                      case 'delete':
                        _delete(record);
                      case 'promote':
                        _promote(record);
                      case 'canon':
                        _toggleCanon(record);
                      case 'exclude':
                        _exclude(record);
                      case 'include':
                        _include(record);
                      case 'conflicts':
                        _resolveConflicts(record);
                    }
                  },
                  itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                    PopupMenuItem<String>(
                      value: 'edit',
                      child: Text(s['experts.memory.edit']),
                    ),
                    if (!record.isShared)
                      PopupMenuItem<String>(
                        value: 'canon',
                        child: Text(
                          record.layer == MemoryLayer.canon && record.pinned
                              ? s['experts.memory.unpinCanon']
                              : s['experts.memory.pinCanon'],
                        ),
                      ),
                    if (!record.isShared)
                      PopupMenuItem<String>(
                        value: 'promote',
                        child: Text(s['experts.memory.promote']),
                      ),
                    if (record.isShared)
                      PopupMenuItem<String>(
                        value: _excludedIds.contains(record.id) ? 'include' : 'exclude',
                        child: Text(
                          _excludedIds.contains(record.id)
                              ? s['experts.memory.include']
                              : s['experts.memory.exclude'],
                        ),
                      ),
                    if (record.status == MemoryStatus.conflict)
                      PopupMenuItem<String>(
                        value: 'conflicts',
                        child: Text(s['experts.memory.resolve']),
                      ),
                    PopupMenuItem<String>(
                      value: 'stale',
                      child: Text(
                        record.stale
                            ? s['experts.memory.unmarkStale']
                            : s['experts.memory.markStale'],
                      ),
                    ),
                    PopupMenuItem<String>(
                      value: 'delete',
                      child: Text(s['common.delete']),
                    ),
                  ],
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                record.content.isEmpty ? '—' : record.content,
                maxLines: 4,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: record.stale ? scheme.onSurfaceVariant : scheme.onSurface,
                ),
              ),
            ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: <Widget>[
                  Text(
                    range,
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.outline),
                  ),
                  if (record.characterId != null)
                    _MemoryBadge(label: record.characterId!, color: scheme.primary),
                  if (record.isShared)
                    Text(
                      record.sourceStoryId == null
                          ? s['experts.memory.sourceGone']
                          : s.t('experts.memory.sharedFrom', <String, Object?>{
                              'name': ref
                                      .read(runtimeProvider)
                                      .stories
                                      .byId(record.sourceStoryId!)
                                      ?.title ??
                                  record.sourceStoryId!,
                            }),
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.secondary),
                    ),
                  if (record.isShared)
                    Text(
                      s.t('experts.memory.usedBy', <String, Object?>{
                        'n': ref.read(runtimeProvider).memory.storiesUsingShared(record).length,
                      }),
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                    ),
                  InkWell(
                    onTap: record.sourceTurnId == null
                        ? null
                        : () => _copyTurnId(record),
                    child: Text(
                      record.sourceTurnId == null
                          ? s['experts.noSourceTurn']
                          : 'ID ${record.sourceTurnId}',
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: record.sourceTurnId == null
                            ? scheme.outline
                            : scheme.primary,
                        decoration: record.sourceTurnId == null
                            ? TextDecoration.none
                            : TextDecoration.underline,
                      ),
                    ),
                  ),
                  for (final String tag in record.tags)
                    Text(
                      '#$tag',
                      style: theme.textTheme.labelSmall?.copyWith(color: scheme.secondary),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _MemoryBadge extends StatelessWidget {
  const _MemoryBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(right: 6),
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
