// AI 创作工坊：访谈式创作角色卡与世界设定。
//
// 左（标签页一）是和 AI 的对话，右（标签页二）是实时成形的草稿。草稿字段
// 可以直接手动编辑，编辑过的字段会加锁，AI 后续更新不会覆盖。会话存库，
// 中途退出再进来自动恢复；保存完成或手动放弃后清除。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/provider.dart';
import '../../core/domain/story.dart';
import '../../core/domain/workshop.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/creation_studio.dart';
import '../../data/adapters/text_generation.dart';
import '../../l10n/strings.dart';

class WorkshopPage extends ConsumerStatefulWidget {
  const WorkshopPage({super.key});

  @override
  ConsumerState<WorkshopPage> createState() => _WorkshopPageState();
}

class _WorkshopPageState extends ConsumerState<WorkshopPage> {
  late final AppRuntime _runtime;
  late final CreationStudio _studio;

  WorkshopSession? _session;
  bool _busy = false;
  AppException? _error;

  final StringBuffer _raw = StringBuffer();
  String _streamVisible = '';
  Timer? _flushTimer;
  StreamSubscription<GenerationChunk>? _sub;

  final TextEditingController _input = TextEditingController();
  final ScrollController _scroll = ScrollController();

  @override
  void initState() {
    super.initState();
    _runtime = ref.read(runtimeProvider);
    _studio = CreationStudio(_runtime);
    final WorkshopSession? restored = _studio.dao.load();
    if (restored != null) {
      _session = restored;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        final AppStrings s = ref.read(stringsProvider);
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(s['workshop.resume']), duration: const Duration(seconds: 2)),
        );
      });
    }
  }

  @override
  void dispose() {
    _flushTimer?.cancel();
    unawaited(_sub?.cancel());
    final WorkshopSession? s = _session;
    if (s != null) {
      // Saved-and-done sessions do not linger; unfinished work resumes later.
      if (s.savedAnything && !s.dirty) {
        _studio.dao.clear();
      } else {
        _studio.dao.save(s);
      }
    }
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  // ------------------------------------------------------------- state flow

  void _update(WorkshopSession s) {
    setState(() => _session = s);
    _studio.dao.save(s);
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.jumpTo(_scroll.position.maxScrollExtent);
      }
    });
  }

  Future<void> _start(WorkshopMode mode, {String? worldId, String? storyId}) async {
    final WorkshopSession s =
        _studio.startSession(mode: mode, worldId: worldId, storyId: storyId);
    _update(s);
    await _send(_studio.kickoffText(s));
  }

  Future<void> _send(String text) async {
    final WorkshopSession? current = _session;
    final String trimmed = text.trim();
    if (current == null || _busy || trimmed.isEmpty) return;
    _input.clear();
    final WorkshopSession s = current.copyWith(
      messages: <WorkshopMessage>[
        ...current.messages,
        WorkshopMessage(role: 'user', content: trimmed, at: _runtime.clock.nowUtc()),
      ],
      updatedAt: _runtime.clock.nowUtc(),
    );
    _error = null;
    _busy = true;
    _raw.clear();
    _streamVisible = '';
    _update(s);
    _scrollToBottom();
    try {
      _sub = _studio.streamReply(s).listen(
        _onChunk,
        onError: (Object e) => _onError(e),
        onDone: _onDone,
        cancelOnError: true,
      );
    } on AppException catch (e) {
      _onError(e);
    }
  }

  void _onChunk(GenerationChunk chunk) {
    _raw.write(chunk.delta);
    _flushTimer ??= Timer(const Duration(milliseconds: 33), () {
      _flushTimer = null;
      if (!mounted) return;
      setState(() => _streamVisible = CreationStudio.visibleDuringStream(_raw.toString()));
      _scrollToBottom();
    });
  }

  void _onDone() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _sub = null;
    final WorkshopSession? current = _session;
    if (current == null || !mounted) return;
    final ({String visible, Map<String, Object?>? update}) parsed =
        _studio.parseReply(_raw.toString());
    final AppStrings s = ref.read(stringsProvider);
    WorkshopSession next = current;
    if (parsed.update != null) {
      next = _studio.mergeDraft(next, parsed.update!);
    }
    final String text = parsed.visible.isNotEmpty
        ? parsed.visible
        : (parsed.update != null ? s['workshop.draftUpdated'] : s['workshop.emptyReply']);
    next = next.copyWith(
      messages: <WorkshopMessage>[
        ...next.messages,
        WorkshopMessage(role: 'assistant', content: text, at: _runtime.clock.nowUtc()),
      ],
      updatedAt: _runtime.clock.nowUtc(),
    );
    _raw.clear();
    _streamVisible = '';
    _busy = false;
    _update(next);
    _scrollToBottom();
  }

  void _onError(Object e) {
    _flushTimer?.cancel();
    _flushTimer = null;
    _sub = null;
    final WorkshopSession? current = _session;
    final AppException err = e is AppException
        ? e
        : AppException(FailureKind.network, '$e', cause: e);
    if (!mounted) return;
    if (err.kind == FailureKind.cancelled) {
      // Keep whatever prose already arrived; the draft is untouched.
      final String partial = CreationStudio.visibleDuringStream(_raw.toString());
      WorkshopSession? next = current;
      if (current != null && partial.isNotEmpty) {
        next = current.copyWith(
          messages: <WorkshopMessage>[
            ...current.messages,
            WorkshopMessage(role: 'assistant', content: partial, at: _runtime.clock.nowUtc()),
          ],
        );
      }
      _raw.clear();
      _streamVisible = '';
      setState(() {
        _busy = false;
        _session = next;
      });
      if (next != null) _studio.dao.save(next);
      return;
    }
    _raw.clear();
    _streamVisible = '';
    setState(() {
      _busy = false;
      _error = err;
    });
  }

  void _stop() {
    _studio.cancel(_session!);
    unawaited(_sub?.cancel());
    _sub = null;
    final WorkshopSession? current = _session;
    final String partial = CreationStudio.visibleDuringStream(_raw.toString());
    WorkshopSession? next = current;
    if (current != null && partial.isNotEmpty) {
      next = current.copyWith(
        messages: <WorkshopMessage>[
          ...current.messages,
          WorkshopMessage(role: 'assistant', content: partial, at: _runtime.clock.nowUtc()),
        ],
      );
    }
    _flushTimer?.cancel();
    _flushTimer = null;
    _raw.clear();
    _streamVisible = '';
    setState(() {
      _busy = false;
      _session = next;
    });
    if (next != null) _studio.dao.save(next);
  }

  /// Re-runs the last user message after a transport failure (no duplicate).
  Future<void> _retry() async {
    final WorkshopSession? current = _session;
    if (current == null || _busy) return;
    if (current.messages.isEmpty || !current.messages.last.isUser) return;
    _error = null;
    _busy = true;
    _raw.clear();
    _streamVisible = '';
    setState(() {});
    try {
      _sub = _studio.streamReply(current).listen(
        _onChunk,
        onError: (Object e) => _onError(e),
        onDone: _onDone,
        cancelOnError: true,
      );
    } on AppException catch (e) {
      _onError(e);
    }
  }

  // ------------------------------------------------------------ draft edits

  void _editCharacter(String field, String value) {
    final WorkshopSession? s = _session;
    if (s == null || s.character == null) return;
    CharacterDraft c = s.character!;
    c = switch (field) {
      'name' => c.copyWith(name: value),
      'role' => c.copyWith(role: value),
      'persona' => c.copyWith(persona: value),
      'speechStyle' => c.copyWith(speechStyle: value),
      'appearance' => c.copyWith(appearance: value),
      'background' => c.copyWith(background: value),
      'goals' => c.copyWith(goals: _lines(value)),
      'forbidden' => c.copyWith(forbidden: _lines(value)),
      _ => c.copyWith(speechExamples: _lines(value)),
    };
    _update(s.copyWith(
      character: c,
      locked: <String>{...s.locked, 'c.$field'},
      dirty: true,
      updatedAt: _runtime.clock.nowUtc(),
    ));
  }

  void _editWorld(String field, String value) {
    final WorkshopSession? s = _session;
    if (s == null || s.world == null) return;
    WorldDraft w = s.world!;
    w = switch (field) {
      'title' => w.copyWith(title: value),
      'premise' => w.copyWith(premise: value),
      'setting' => w.copyWith(setting: value),
      'rules' => w.copyWith(rules: value),
      'outline' => w.copyWith(outline: value),
      _ => w.copyWith(tone: value),
    };
    _update(s.copyWith(
      world: w,
      locked: <String>{...s.locked, 'w.$field'},
      dirty: true,
      updatedAt: _runtime.clock.nowUtc(),
    ));
  }

  void _editOutline(String value) {
    final WorkshopSession? s = _session;
    if (s == null) return;
    _update(s.copyWith(
      outline: value,
      locked: <String>{...s.locked, 'o.text'},
      dirty: true,
      updatedAt: _runtime.clock.nowUtc(),
    ));
  }

  void _editLore(String id, {String? title, String? content, List<String>? keys}) {
    final WorkshopSession? s = _session;
    if (s == null || s.world == null) return;
    final List<LoreDraft> lore = <LoreDraft>[
      for (final LoreDraft e in s.world!.lore)
        if (e.id == id) e.copyWith(title: title, content: content, keys: keys) else e,
    ];
    _update(s.copyWith(
      world: s.world!.copyWith(lore: lore),
      locked: <String>{...s.locked, 'lore.$id'},
      dirty: true,
      updatedAt: _runtime.clock.nowUtc(),
    ));
  }

  void _addLore() {
    final WorkshopSession? s = _session;
    if (s == null || s.world == null) return;
    _update(s.copyWith(
      world: s.world!.copyWith(lore: <LoreDraft>[
        ...s.world!.lore,
        LoreDraft(id: _runtime.newId()),
      ]),
      dirty: true,
      draftRevision: s.draftRevision + 1,
      updatedAt: _runtime.clock.nowUtc(),
    ));
  }

  void _deleteLore(String id) {
    final WorkshopSession? s = _session;
    if (s == null || s.world == null) return;
    _update(s.copyWith(
      world: s.world!.copyWith(
        lore: s.world!.lore.where((LoreDraft e) => e.id != id).toList(growable: false),
      ),
      locked: <String>{...s.locked}..remove('lore.$id'),
      dirty: true,
      draftRevision: s.draftRevision + 1,
      updatedAt: _runtime.clock.nowUtc(),
    ));
  }

  void _toggleLock(String key) {
    final WorkshopSession? s = _session;
    if (s == null) return;
    final Set<String> locked = <String>{...s.locked};
    if (!locked.remove(key)) locked.add(key);
    _update(s.copyWith(locked: locked, updatedAt: _runtime.clock.nowUtc()));
  }

  // ----------------------------------------------------------------- saving

  Future<void> _saveWorld() async {
    final WorkshopSession? s = _session;
    if (s == null) return;
    final AppStrings strings = ref.read(stringsProvider);
    try {
      final WorkshopSession next = _studio.saveWorld(s);
      _update(next);
      invalidateData(ref);
      _toast(strings.t('workshop.savedName', <String, Object?>{'name': next.world!.title}));
    } on AppException catch (e) {
      _toast(e.message);
    }
  }

  Future<void> _saveCharacter() async {
    final WorkshopSession? s = _session;
    if (s == null) return;
    final AppStrings strings = ref.read(stringsProvider);
    String? target = s.worldId ?? s.savedWorldId;
    target ??= await _pickWorld(allowNone: false);
    if (target == null || !mounted) return;
    if (target == '__new__') {
      target = await _createBareWorld();
      if (target == null || !mounted) return;
    }
    try {
      final WorkshopSession next = _studio.saveCharacter(s, worldId: target);
      _update(next);
      invalidateData(ref);
      _toast(strings.t('workshop.savedName', <String, Object?>{'name': next.character!.name}));
    } on AppException catch (e) {
      _toast(e.message);
    }
  }

  Future<void> _saveOutline() async {
    final WorkshopSession? s = _session;
    if (s == null) return;
    final AppStrings strings = ref.read(stringsProvider);
    try {
      final WorkshopSession next = _studio.saveOutline(s);
      _update(next);
      invalidateData(ref);
      _toast(strings['workshop.outlineSaved']);
    } on AppException catch (e) {
      _toast(e.message);
    }
  }

  Future<void> _startCharacterPhase({CharacterSeed? seed}) async {
    WorkshopSession? s = _session;
    if (s == null) return;
    // The character needs a real world row to hang from: save the world first.
    if (s.savedWorldId == null && s.world != null && s.world!.title.trim().isNotEmpty) {
      try {
        s = _studio.saveWorld(s);
        invalidateData(ref);
      } on AppException catch (e) {
        _toast(e.message);
        return;
      }
    }
    if (s.worldId == null && s.savedWorldId == null) {
      _toast(ref.read(stringsProvider)['workshop.saveWorldFirst']);
      return;
    }
    final WorkshopSession next = _studio.startCharacterPhase(
      s.copyWith(mode: WorkshopMode.combined),
      seed: seed,
    );
    _update(next);
    await _send(_studio.kickoffText(next));
  }

  Future<void> _discard() async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['workshop.discard']),
        content: Text(s['workshop.discardConfirm']),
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
    if (_busy) {
      _studio.cancel(_session!);
      unawaited(_sub?.cancel());
      _sub = null;
    }
    _flushTimer?.cancel();
    _flushTimer = null;
    _studio.dao.clear();
    _raw.clear();
    setState(() {
      _session = null;
      _busy = false;
      _error = null;
      _streamVisible = '';
    });
  }

  // ---------------------------------------------------------------- helpers

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  List<String> _lines(String text) => text
      .split('\n')
      .map((String line) => line.trim())
      .where((String line) => line.isNotEmpty)
      .toList(growable: false);

  /// Returns a world id, '__none__', '__new__', or null (cancelled).
  Future<String?> _pickWorld({required bool allowNone}) {
    final AppStrings s = ref.read(stringsProvider);
    final List<World> worlds = _runtime.worlds.list(limit: 200);
    return showDialog<String>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['workshop.pickWorld']),
        children: <Widget>[
          if (allowNone)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop('__none__'),
              child: Text(s['workshop.pickWorldNone']),
            ),
          for (final World w in worlds)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(w.id),
              child: Text(
                w.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('__new__'),
            child: Text(s['workshop.newWorld']),
          ),
        ],
      ),
    );
  }

  Future<String?> _createBareWorld() async {
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController title = TextEditingController();
    final String? name = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['workshop.newWorld']),
        content: TextField(
          controller: title,
          autofocus: true,
          decoration: InputDecoration(labelText: s['workshop.newWorldTitle']),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(title.text.trim()),
            child: Text(s['common.save']),
          ),
        ],
      ),
    );
    if (name == null || name.isEmpty) return null;
    final DateTime now = _runtime.clock.nowUtc();
    final String id = _runtime.newId();
    _runtime.worlds.upsert(World(
      id: id,
      title: name,
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: now,
      updatedAt: now,
    ));
    invalidateData(ref);
    return id;
  }

  Future<void> _pickProvider() async {
    final WorkshopSession? s = _session;
    if (s == null) return;
    final AppStrings strings = ref.read(stringsProvider);
    final List<ProviderProfile> providers = <ProviderProfile>[
      for (final ProviderProfile p in _runtime.providers.all(enabledOnly: true))
        if (p.kind.isTextKind && p.capabilities.text) p,
    ];
    final String? picked = await showModalBottomSheet<String>(
      context: context,
      builder: (BuildContext context) => SafeArea(
        child: ListView(
          shrinkWrap: true,
          children: <Widget>[
            for (final ProviderProfile p in providers)
              ListTile(
                leading: Icon(
                  p.id == s.providerId ? Icons.radio_button_checked : Icons.radio_button_off,
                  size: 20,
                ),
                title: Text(p.name),
                subtitle: Text(p.defaultModel, maxLines: 1, overflow: TextOverflow.ellipsis),
                onTap: () => Navigator.of(context).pop(p.id),
              ),
            ListTile(
              leading: const Icon(Icons.edit_outlined, size: 20),
              title: Text(strings['workshop.model']),
              subtitle: Text(s.modelId ?? strings['workshop.modelHint']),
              onTap: () => Navigator.of(context).pop('__model__'),
            ),
          ],
        ),
      ),
    );
    if (picked == null || !mounted) return;
    if (picked == '__model__') {
      final TextEditingController model = TextEditingController(text: s.modelId ?? '');
      final String? value = await showDialog<String>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: Text(strings['workshop.model']),
          content: TextField(
            controller: model,
            autofocus: true,
            decoration: InputDecoration(hintText: strings['workshop.modelHint']),
          ),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: Text(strings['common.cancel']),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(model.text.trim()),
              child: Text(strings['common.save']),
            ),
          ],
        ),
      );
      if (value == null || !mounted) return;
      _update(_session!.copyWith(
        modelId: value.isEmpty ? null : value,
        clearModelId: value.isEmpty,
        updatedAt: _runtime.clock.nowUtc(),
      ));
      return;
    }
    _update(_session!.copyWith(providerId: picked, updatedAt: _runtime.clock.nowUtc()));
  }

  // ------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final WorkshopSession? session = _session;
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: Text(s['workshop.title']),
          actions: <Widget>[
            if (session != null) ...<Widget>[
              IconButton(
                tooltip: s['workshop.provider'],
                icon: const Icon(Icons.swap_horiz),
                onPressed: _busy ? null : () => unawaited(_pickProvider()),
              ),
              IconButton(
                tooltip: s['workshop.discard'],
                icon: const Icon(Icons.delete_outline),
                onPressed: () => unawaited(_discard()),
              ),
            ],
          ],
          bottom: session == null
              ? null
              : TabBar(
                  tabs: <Widget>[
                    Tab(text: s['workshop.tab.chat']),
                    Tab(text: s['workshop.tab.draft']),
                  ],
                ),
        ),
        body: session == null
            ? _ModeChooser(
                strings: s,
                onPick: (WorkshopMode mode) => unawaited(_onModePicked(mode)),
              )
            : TabBarView(
                children: <Widget>[
                  _buildChat(session, s),
                  _buildDraft(session, s),
                ],
              ),
      ),
    );
  }

  Future<void> _onModePicked(WorkshopMode mode) async {
    if (mode == WorkshopMode.character) {
      final String? picked = await _pickWorld(allowNone: true);
      if (picked == null || !mounted) return;
      String? worldId = picked == '__none__' ? null : picked;
      if (picked == '__new__') {
        worldId = await _createBareWorld();
        if (worldId == null || !mounted) return;
      }
      await _start(mode, worldId: worldId);
      return;
    }
    if (mode == WorkshopMode.outline) {
      final String? storyId = await _pickStory();
      if (storyId == null || !mounted) return;
      await _start(mode, storyId: storyId);
      return;
    }
    await _start(mode);
  }

  /// Returns a story id, or null (cancelled / no stories).
  Future<String?> _pickStory() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<Story> stories = _runtime.stories.recent(limit: 200);
    if (stories.isEmpty) {
      _toast(s['workshop.pickStoryEmpty']);
      return null;
    }
    return showDialog<String>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['workshop.pickStory']),
        children: <Widget>[
          for (final Story story in stories)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(story.id),
              child: Text(
                story.title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
        ],
      ),
    );
  }

  // -------------------------------------------------------------------- chat

  Widget _buildChat(WorkshopSession session, AppStrings s) {
    final ThemeData theme = Theme.of(context);
    return Column(
      children: <Widget>[
        Expanded(
          child: ListView.builder(
            controller: _scroll,
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
            itemCount: session.messages.length + (_busy || _error != null ? 1 : 0),
            itemBuilder: (BuildContext context, int index) {
              if (index < session.messages.length) {
                final WorkshopMessage m = session.messages[index];
                return _ChatBubble(message: m);
              }
              if (_error != null) {
                return Container(
                  margin: const EdgeInsets.symmetric(vertical: 6),
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.errorContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          _error!.message,
                          style: TextStyle(color: theme.colorScheme.onErrorContainer),
                        ),
                      ),
                      TextButton(
                        onPressed: () => unawaited(_retry()),
                        child: Text(s['workshop.retry']),
                      ),
                    ],
                  ),
                );
              }
              return _ChatBubble(
                message: WorkshopMessage(
                  role: 'assistant',
                  content: _streamVisible.isEmpty ? '…' : _streamVisible,
                  at: _runtime.clock.nowUtc(),
                ),
              );
            },
          ),
        ),
        if (!_busy)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            child: Row(
              children: <Widget>[
                ActionChip(
                  label: Text(s['workshop.helpThink']),
                  onPressed: () => unawaited(_send(s['workshop.helpThink'])),
                ),
                const SizedBox(width: 8),
                ActionChip(
                  label: Text(s['workshop.skip']),
                  onPressed: () => unawaited(_send(s['workshop.skip'])),
                ),
              ],
            ),
          ),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 8, 8),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: TextField(
                    controller: _input,
                    minLines: 1,
                    maxLines: 4,
                    decoration: InputDecoration(hintText: s['workshop.inputHint']),
                    onSubmitted: (String v) => unawaited(_send(v)),
                  ),
                ),
                IconButton(
                  tooltip: _busy ? s['workshop.stop'] : s['workshop.send'],
                  icon: Icon(_busy ? Icons.stop_circle_outlined : Icons.send),
                  onPressed: _busy ? _stop : () => unawaited(_send(_input.text)),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }

  // ------------------------------------------------------------------- draft

  Widget _buildDraft(WorkshopSession session, AppStrings s) {
    final ThemeData theme = Theme.of(context);
    final bool worldPhase = session.phase == WorkshopPhase.world;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
      children: <Widget>[
        if (session.mode == WorkshopMode.outline) ...<Widget>[
          Text(s['workshop.outlineSection'], style: theme.textTheme.titleMedium),
          if (session.storyId != null)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                _runtime.stories.byId(session.storyId!)?.title ?? '',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          const SizedBox(height: 8),
          _DraftField(
            key: ValueKey<String>('o.text#${session.draftRevision}'),
            label: s['workshop.outlineSection'],
            value: session.outline,
            locked: session.locked.contains('o.text'),
            multiline: true,
            lockHint: s['workshop.locked'],
            unlockHint: s['workshop.unlock'],
            onChanged: _editOutline,
            onToggleLock: () => _toggleLock('o.text'),
          ),
          const SizedBox(height: 16),
        ],
        if (session.world != null && (worldPhase || session.mode == WorkshopMode.combined)) ...<Widget>[
          Text(s['workshop.worldSection'], style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          for (final String f in WorldDraft.scalarFields)
            _DraftField(
              key: ValueKey<String>('w.$f#${session.draftRevision}'),
              label: f == 'outline' ? s['workshop.outlineTemplate'] : s['world.$f'],
              value: _worldValue(session.world!, f),
              locked: session.locked.contains('w.$f'),
              multiline: f != 'title' && f != 'tone',
              lockHint: s['workshop.locked'],
              unlockHint: s['workshop.unlock'],
              onChanged: (String v) => _editWorld(f, v),
              onToggleLock: () => _toggleLock('w.$f'),
            ),
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              Expanded(child: Text(s['workshop.loreTitle'], style: theme.textTheme.titleMedium)),
              TextButton.icon(
                onPressed: _addLore,
                icon: const Icon(Icons.add, size: 18),
                label: Text(s['workshop.loreAdd']),
              ),
            ],
          ),
          for (final LoreDraft e in session.world!.lore)
            _LoreCard(
              key: ValueKey<String>('lore.${e.id}#${session.draftRevision}'),
              entry: e,
              strings: s,
              locked: session.locked.contains('lore.${e.id}'),
              onChanged: ({String? title, String? content, List<String>? keys}) =>
                  _editLore(e.id, title: title, content: content, keys: keys),
              onDelete: () => _deleteLore(e.id),
              onToggleLock: () => _toggleLock('lore.${e.id}'),
            ),
          if (worldPhase && session.seeds.isNotEmpty) ...<Widget>[
            const SizedBox(height: 16),
            Text(s['workshop.seedsTitle'], style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            for (final CharacterSeed seed in session.seeds)
              Card(
                margin: const EdgeInsets.only(bottom: 8),
                child: ListTile(
                  title: Text('${seed.name} · ${seed.role}'),
                  subtitle: seed.hook.isEmpty ? null : Text(seed.hook),
                  trailing: FilledButton.tonal(
                    onPressed: _busy ? null : () => unawaited(_startCharacterPhase(seed: seed)),
                    child: Text(s['workshop.seedAction']),
                  ),
                ),
              ),
          ],
          const SizedBox(height: 16),
        ],
        if (session.character != null && !worldPhase) ...<Widget>[
          Text(s['workshop.characterSection'], style: theme.textTheme.titleMedium),
          const SizedBox(height: 8),
          for (final String f in CharacterDraft.scalarFields)
            _DraftField(
              key: ValueKey<String>('c.$f#${session.draftRevision}'),
              label: s['workshop.field.$f'],
              value: _charValue(session.character!, f),
              locked: session.locked.contains('c.$f'),
              multiline: f == 'persona' || f == 'background',
              lockHint: s['workshop.locked'],
              unlockHint: s['workshop.unlock'],
              onChanged: (String v) => _editCharacter(f, v),
              onToggleLock: () => _toggleLock('c.$f'),
            ),
          for (final String f in CharacterDraft.listFields)
            _DraftField(
              key: ValueKey<String>('c.$f#${session.draftRevision}'),
              label: s['workshop.field.$f'],
              value: _charListValue(session.character!, f).join('\n'),
              locked: session.locked.contains('c.$f'),
              multiline: true,
              lockHint: s['workshop.locked'],
              unlockHint: s['workshop.unlock'],
              onChanged: (String v) => _editCharacter(f, v),
              onToggleLock: () => _toggleLock('c.$f'),
            ),
          const SizedBox(height: 16),
        ],
        _SaveBar(
          session: session,
          strings: s,
          busy: _busy,
          onSaveWorld: () => unawaited(_saveWorld()),
          onSaveCharacter: () => unawaited(_saveCharacter()),
          onSaveOutline: () => unawaited(_saveOutline()),
          onStartCharacter: () => unawaited(_startCharacterPhase()),
          onAnotherCharacter: () => unawaited(_startCharacterPhase()),
        ),
      ],
    );
  }

  String _worldValue(WorldDraft w, String f) => switch (f) {
        'title' => w.title,
        'premise' => w.premise,
        'setting' => w.setting,
        'rules' => w.rules,
        'outline' => w.outline,
        _ => w.tone,
      };

  String _charValue(CharacterDraft c, String f) => switch (f) {
        'name' => c.name,
        'role' => c.role,
        'persona' => c.persona,
        'speechStyle' => c.speechStyle,
        'appearance' => c.appearance,
        _ => c.background,
      };

  List<String> _charListValue(CharacterDraft c, String f) => switch (f) {
        'goals' => c.goals,
        'forbidden' => c.forbidden,
        _ => c.speechExamples,
      };
}

// -------------------------------------------------------------------- widgets

class _ModeChooser extends StatelessWidget {
  const _ModeChooser({required this.strings, required this.onPick});

  final AppStrings strings;
  final void Function(WorkshopMode) onPick;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return ListView(
      padding: const EdgeInsets.all(16),
      children: <Widget>[
        Text(strings['workshop.subtitle'], style: theme.textTheme.bodyMedium),
        const SizedBox(height: 16),
        _ModeCard(
          icon: Icons.person_add_alt_1,
          title: strings['workshop.mode.character'],
          description: strings['workshop.mode.characterDesc'],
          onTap: () => onPick(WorkshopMode.character),
        ),
        _ModeCard(
          icon: Icons.public,
          title: strings['workshop.mode.world'],
          description: strings['workshop.mode.worldDesc'],
          onTap: () => onPick(WorkshopMode.world),
        ),
        _ModeCard(
          icon: Icons.auto_awesome,
          title: strings['workshop.mode.combined'],
          description: strings['workshop.mode.combinedDesc'],
          onTap: () => onPick(WorkshopMode.combined),
        ),
        _ModeCard(
          icon: Icons.account_tree_outlined,
          title: strings['workshop.mode.outline'],
          description: strings['workshop.mode.outlineDesc'],
          onTap: () => onPick(WorkshopMode.outline),
        ),
      ],
    );
  }
}

class _ModeCard extends StatelessWidget {
  const _ModeCard({
    required this.icon,
    required this.title,
    required this.description,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String description;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 12),
      child: ListTile(
        leading: Icon(icon, size: 32),
        title: Text(title),
        subtitle: Text(description),
        onTap: onTap,
      ),
    );
  }
}

class _ChatBubble extends StatelessWidget {
  const _ChatBubble({required this.message});

  final WorkshopMessage message;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool user = message.isUser;
    return Align(
      alignment: user ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        margin: const EdgeInsets.symmetric(vertical: 4),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        constraints: BoxConstraints(maxWidth: MediaQuery.of(context).size.width * 0.82),
        decoration: BoxDecoration(
          color: user ? scheme.primaryContainer : scheme.surfaceContainerHigh,
          borderRadius: BorderRadius.circular(14),
        ),
        child: SelectableText(
          message.content,
          style: theme.textTheme.bodyMedium?.copyWith(
            color: user ? scheme.onPrimaryContainer : scheme.onSurface,
          ),
        ),
      ),
    );
  }
}

/// One editable draft field. The key carries the draft revision so model
/// updates re-initialize the text, while manual typing never loses focus.
class _DraftField extends StatelessWidget {
  const _DraftField({
    super.key,
    required this.label,
    required this.value,
    required this.locked,
    required this.multiline,
    required this.lockHint,
    required this.unlockHint,
    required this.onChanged,
    required this.onToggleLock,
  });

  final String label;
  final String value;
  final bool locked;
  final bool multiline;
  final String lockHint;
  final String unlockHint;
  final ValueChanged<String> onChanged;
  final VoidCallback onToggleLock;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 10),
      child: TextFormField(
        initialValue: value,
        minLines: multiline ? 2 : 1,
        maxLines: multiline ? 6 : 1,
        decoration: InputDecoration(
          labelText: label,
          suffixIcon: locked
              ? IconButton(
                  tooltip: unlockHint,
                  icon: const Icon(Icons.lock, size: 18),
                  onPressed: onToggleLock,
                )
              : null,
          helperText: locked ? lockHint : null,
          helperMaxLines: 1,
        ),
        onChanged: onChanged,
      ),
    );
  }
}

class _LoreCard extends StatelessWidget {
  const _LoreCard({
    super.key,
    required this.entry,
    required this.strings,
    required this.locked,
    required this.onChanged,
    required this.onDelete,
    required this.onToggleLock,
  });

  final LoreDraft entry;
  final AppStrings strings;
  final bool locked;
  final void Function({String? title, String? content, List<String>? keys}) onChanged;
  final VoidCallback onDelete;
  final VoidCallback onToggleLock;

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 10),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: TextFormField(
                    initialValue: entry.title,
                    decoration: InputDecoration(labelText: strings['world.title']),
                    onChanged: (String v) => onChanged(title: v),
                  ),
                ),
                IconButton(
                  tooltip: locked ? strings['workshop.unlock'] : strings['workshop.locked'],
                  icon: Icon(locked ? Icons.lock : Icons.lock_open, size: 18),
                  onPressed: onToggleLock,
                ),
                IconButton(
                  tooltip: strings['common.delete'],
                  icon: const Icon(Icons.delete_outline, size: 18),
                  onPressed: onDelete,
                ),
              ],
            ),
            const SizedBox(height: 8),
            TextFormField(
              initialValue: entry.keys.join(', '),
              decoration: InputDecoration(labelText: strings['workshop.loreKeys']),
              onChanged: (String v) => onChanged(
                keys: v
                    .split(RegExp(r'[,，]'))
                    .map((String k) => k.trim())
                    .where((String k) => k.isNotEmpty)
                    .toList(growable: false),
              ),
            ),
            const SizedBox(height: 8),
            TextFormField(
              initialValue: entry.content,
              minLines: 2,
              maxLines: 6,
              decoration: InputDecoration(labelText: strings['workshop.loreContent']),
              onChanged: (String v) => onChanged(content: v),
            ),
          ],
        ),
      ),
    );
  }
}

class _SaveBar extends StatelessWidget {
  const _SaveBar({
    required this.session,
    required this.strings,
    required this.busy,
    required this.onSaveWorld,
    required this.onSaveCharacter,
    required this.onSaveOutline,
    required this.onStartCharacter,
    required this.onAnotherCharacter,
  });

  final WorkshopSession session;
  final AppStrings strings;
  final bool busy;
  final VoidCallback onSaveWorld;
  final VoidCallback onSaveCharacter;
  final VoidCallback onSaveOutline;
  final VoidCallback onStartCharacter;
  final VoidCallback onAnotherCharacter;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final bool worldPhase = session.phase == WorkshopPhase.world;
    final bool outlinePhase = session.phase == WorkshopPhase.outline;
    final bool saved = outlinePhase
        ? session.savedOutline
        : (worldPhase ? session.savedWorldId != null : session.savedCharacterId != null);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        if (saved)
          Padding(
            padding: const EdgeInsets.only(bottom: 8),
            child: Text(
              session.dirty ? strings['workshop.unsavedChanges'] : strings['workshop.saved'],
              style: theme.textTheme.labelMedium?.copyWith(
                color: session.dirty
                    ? theme.colorScheme.tertiary
                    : theme.colorScheme.primary,
              ),
            ),
          ),
        if (outlinePhase)
          FilledButton.icon(
            onPressed: busy ? null : onSaveOutline,
            icon: const Icon(Icons.save_outlined, size: 18),
            label: Text(strings['workshop.saveOutline']),
          )
        else if (worldPhase) ...<Widget>[
          FilledButton.icon(
            onPressed: busy ? null : onSaveWorld,
            icon: const Icon(Icons.save_outlined, size: 18),
            label: Text(strings['workshop.saveWorld']),
          ),
          if (session.savedWorldId != null) ...<Widget>[
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              onPressed: busy ? null : onStartCharacter,
              icon: const Icon(Icons.person_add_alt, size: 18),
              label: Text(strings['workshop.nextCharacter']),
            ),
          ],
        ] else ...<Widget>[
          FilledButton.icon(
            onPressed: busy ? null : onSaveCharacter,
            icon: const Icon(Icons.save_outlined, size: 18),
            label: Text(strings['workshop.saveCharacter']),
          ),
          if (session.savedCharacterId != null) ...<Widget>[
            const SizedBox(height: 8),
            FilledButton.tonalIcon(
              onPressed: busy ? null : onAnotherCharacter,
              icon: const Icon(Icons.person_add_alt, size: 18),
              label: Text(strings['workshop.anotherCharacter']),
            ),
          ],
        ],
      ],
    );
  }
}