import 'dart:convert';

import '../domain/common.dart';
import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../domain/workshop.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../persistence/schema.dart' show kLibraryScope;
import '../persistence/workshop_dao.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'outline_service.dart';

/// The AI creation workshop: an interviewer that turns a conversation into a
/// character card and/or a world (with worldbook entries).
///
/// Contract with the model: conversational text first, then an optional
/// fenced ```draft block holding a partial JSON update. The block never
/// reaches the chat UI; it is merged into the draft, and fields the user
/// edited by hand (locked) are never overwritten by the model.
class CreationStudio {
  CreationStudio(this.runtime) : dao = WorkshopDao(runtime.db);

  final AppRuntime runtime;
  final WorkshopDao dao;

  // ------------------------------------------------------------ session life

  WorkshopSession startSession({
    required WorkshopMode mode,
    String? worldId,
    String? providerId,
    CharacterSeed? seed,
    String? storyId,
  }) {
    final DateTime now = runtime.clock.nowUtc();
    final bool characterPhase =
        mode == WorkshopMode.character || seed != null;
    return WorkshopSession(
      mode: mode,
      phase: mode == WorkshopMode.outline
          ? WorkshopPhase.outline
          : (characterPhase ? WorkshopPhase.character : WorkshopPhase.world),
      worldId: worldId,
      storyId: storyId,
      character: mode == WorkshopMode.world || mode == WorkshopMode.outline
          ? null
          : CharacterDraft(
              name: seed?.name ?? '',
              role: seed?.role ?? '',
              persona: seed?.hook ?? '',
            ),
      world: mode == WorkshopMode.character || mode == WorkshopMode.outline
          ? null
          : const WorldDraft(),
      outline: mode == WorkshopMode.outline && storyId != null
          ? (runtime.outlineService.outline(storyId)?.text ?? '')
          : '',
      providerId: providerId,
      createdAt: now,
      updatedAt: now,
    );
  }

  /// The first user message that kicks the interview off.
  String kickoffText(WorkshopSession s) {
    switch (s.mode) {
      case WorkshopMode.character:
        final World? w = s.worldId == null ? null : runtime.worlds.byId(s.worldId!);
        final String base = '我想创作一个新角色，请开始访谈。';
        return w == null ? base : '$base（挂靠在「${w.title}」世界下）';
      case WorkshopMode.world:
        return '我想创作一个新世界，请开始访谈。';
      case WorkshopMode.combined:
        return s.phase == WorkshopPhase.character
            ? '世界已经成形，现在开始创作角色，请开始访谈。'
            : '我想先创作一个世界，再为它创作角色。请从世界开始访谈。';
      case WorkshopMode.outline:
        final Story? story = s.storyId == null ? null : runtime.stories.byId(s.storyId!);
        final String title = story?.title ?? '';
        return title.isEmpty
            ? '我想为故事创作一份剧情大纲，请开始访谈。'
            : '我想为故事「$title」创作一份剧情大纲，请开始访谈。';
    }
  }

  // -------------------------------------------------------------- providers

  ProviderProfile resolveProvider(WorkshopSession s) {
    ProviderProfile? chosen;
    if (s.providerId != null) chosen = runtime.providers.byId(s.providerId!);
    if (chosen == null) {
      for (final ProviderProfile p in runtime.providers.all(enabledOnly: true)) {
        if (p.kind.isTextKind && p.capabilities.text) {
          chosen = p;
          break;
        }
      }
    }
    if (chosen == null) {
      throw AppException(FailureKind.notConfigured, '还没有配置可用的文字接口，请先在设置里添加');
    }
    return chosen;
  }

  String resolveModel(WorkshopSession s, ProviderProfile provider) =>
      (s.modelId != null && s.modelId!.trim().isNotEmpty)
          ? s.modelId!.trim()
          : provider.defaultModel;

  // ----------------------------------------------------------- prompt build

  GenerationRequest buildRequest(WorkshopSession s) {
    final ProviderProfile provider = resolveProvider(s);
    final List<ChatMessage> messages = <ChatMessage>[
      ChatMessage('system', buildSystemPrompt(s)),
      for (final WorkshopMessage m in s.messages)
        ChatMessage(m.isUser ? 'user' : 'assistant', m.content),
    ];
    return GenerationRequest(
      model: resolveModel(s, provider),
      messages: messages,
      temperature: 0.8,
      maxTokens: 2000,
    );
  }

  String buildSystemPrompt(WorkshopSession s) {
    final StringBuffer buf = StringBuffer();
    final String subject = switch (s.mode) {
      WorkshopMode.character => '角色卡',
      WorkshopMode.world => '世界设定',
      WorkshopMode.combined =>
        s.phase == WorkshopPhase.world ? '世界设定（之后还要创作角色）' : '角色卡（世界已成形）',
      WorkshopMode.outline => '故事大纲（用于引导 AI 按预想推进剧情）',
    };
    buf.writeln('你是「Aster 创作工坊」的资深设计师，通过一对一访谈帮用户创作$subject。');
    buf.writeln();
    buf.writeln('访谈风格：');
    buf.writeln('- 默认引导式：每轮只问 1~2 个具体、好回答的问题，从最重要的信息问起。');
    buf.writeln('- 用户说「帮我想 / 你来定 / 随便」时，立刻主动给出具体提案（名字、背景、口癖等都想好），让用户确认或调整。');
    buf.writeln('- 用户想讨论就认真讨论，不催进度；已经确定的内容不要反复追问。');
    buf.writeln('- 回复简短、口语化，一般不超过 120 字；不要在正文里罗列字段值，草稿面板会展示它们。');
    buf.writeln('- 用用户的语言回复。');
    buf.writeln();
    if (s.mode != WorkshopMode.world && s.phase == WorkshopPhase.character) {
      buf.writeln('角色访谈路线：名字与定位 → 人设与背景 → 说话风格 → 外貌 → 目标与禁忌 → '
          '台词示例（3~5 句最能体现口吻的原话）。核心信息齐了就主动说「可以保存了」，剩下的字段可以留空。');
    }
    if (s.mode != WorkshopMode.character && s.phase == WorkshopPhase.world) {
      buf.writeln('世界访谈路线：标题与一句话前提 → 时代地点 → 硬规则 → 叙事基调；'
          '随后把重要设定沉淀成 2~6 条世界书条目（title / keys 触发词 / content）。'
          '世界成形后，主动提出 2~3 个适合这个世界的角色雏形（seeds：name / role / hook），供用户挑选。');
      buf.writeln('world.outline 是可选的故事大纲模板：只有用户想要时才写，'
          '写成 6~12 个按顺序编号的剧情节点（每节点一段，"1. 标题：描述"）。');
    }
    if (s.mode == WorkshopMode.outline) {
      buf.writeln('大纲访谈路线：题材与核心冲突 → 主角目标与阻碍 → 关键转折 → 结局方向。'
          '信息足够后，把大纲整理成 6~12 个按时间顺序排列的剧情节点，'
          '每节点一段（"1. 标题：剧情描述"），节点之间要有因果推进。'
          '大纲要与世界设定、角色和已发生的剧情自洽。');
    }
    buf.writeln();
    buf.writeln('每当本轮获得新信息，在回复末尾追加一个机器可读块（界面不会展示它）：');
    buf.writeln('```draft');
    buf.writeln('{ …只包含本轮新增或修改的字段… }');
    buf.writeln('```');
    buf.writeln('JSON 结构（全部可选，只写有变化的部分）：');
    buf.writeln(_schemaFor(s));
    buf.writeln('- character 的 goals / forbidden / speechExamples 一旦输出就是完整列表（整体替换）。');
    buf.writeln('- lore 按 title 匹配更新或新增；不要重复输出没有变化的条目。');
    if (s.mode == WorkshopMode.outline) {
      buf.writeln('- outline 一旦输出就是完整大纲文本（整体替换），修改时也要输出全文。');
    }
    if (s.locked.isNotEmpty) {
      buf.writeln('- 这些字段已被用户手动锁定，禁止修改：${s.locked.join(', ')}');
    }
    final String context = _worldContext(s);
    if (context.isNotEmpty) {
      buf.writeln();
      buf.writeln(context);
    }
    buf.writeln();
    buf.writeln('当前草稿：');
    buf.writeln(jsonEncode(<String, Object?>{
      if (s.world != null) 'world': s.world!.toJson(),
      if (s.character != null) 'character': s.character!.toJson(),
      if (s.mode == WorkshopMode.outline) 'outline': s.outline,
    }));
    return buf.toString();
  }

  String _schemaFor(WorkshopSession s) {
    const String character =
        '{"character":{"name":"","role":"","persona":"","speechStyle":"","appearance":"",'
        '"background":"","goals":[],"forbidden":[],"speechExamples":[]}}';
    const String world =
        '{"world":{"title":"","premise":"","setting":"","rules":"","tone":"","outline":""},'
        '"lore":[{"title":"","keys":[],"content":""}],'
        '"seeds":[{"name":"","role":"","hook":""}]}';
    const String outline = '{"outline":"完整大纲文本"}';
    return switch (s.mode) {
      WorkshopMode.character => character,
      WorkshopMode.world => world,
      WorkshopMode.combined => '$world\n$character',
      WorkshopMode.outline => outline,
    };
  }

  String _worldContext(WorkshopSession s) {
    if (s.mode == WorkshopMode.outline) return _storyContext(s);
    // Character interview anchored to an existing world, or combined mode
    // after the world was saved: the model must stay consistent with it.
    final String? id = s.worldId ?? s.savedWorldId;
    if (s.mode == WorkshopMode.world || id == null) return '';
    final World? w = runtime.worlds.byId(id);
    if (w == null) return '';
    final StringBuffer buf = StringBuffer('目标世界（角色必须与它自洽）：');
    buf.write('「${w.title}」 前提：${w.premise} 场景：${w.setting} 规则：${w.rules} 基调：${w.tone}');
    final List<LoreEntry> lore = runtime.worlds.lore(id);
    if (lore.isNotEmpty) {
      buf.writeln();
      buf.writeln('世界书要点：');
      for (final LoreEntry e in lore.take(8)) {
        buf.writeln('- ${e.title}: ${e.content}');
      }
    }
    final List<Character> cast = runtime.worlds.characters(id);
    if (cast.isNotEmpty) {
      buf.writeln('已有角色（避免重名或重复定位）：${cast.map((Character c) => c.name).join('、')}');
    }
    return buf.toString();
  }

  /// Outline mode context: the target story's world, cast and recent plot.
  String _storyContext(WorkshopSession s) {
    final Story? story = s.storyId == null ? null : runtime.stories.byId(s.storyId!);
    if (story == null) return '';
    final StringBuffer buf = StringBuffer('目标故事：「${story.title}」');
    if (story.synopsis.trim().isNotEmpty) buf.write(' 简介：${story.synopsis}');
    final World? w = runtime.worlds.byId(story.worldId);
    if (w != null) {
      buf.writeln();
      buf.write('世界「${w.title}」 前提：${w.premise} 设定：${w.setting} 规则：${w.rules} 基调：${w.tone}');
      final List<Character> cast = runtime.worlds.characters(story.worldId);
      if (cast.isNotEmpty) {
        buf.writeln();
        buf.writeln('角色：');
        for (final Character c in cast.take(8)) {
          buf.writeln('- ${c.name}${c.role.isEmpty ? '' : '（${c.role}）'}'
              '${c.persona.isEmpty ? '' : '：${c.persona}'}');
        }
      }
    }
    final Branch? branch = (story.activeBranchId == null
            ? null
            : runtime.stories.branchById(story.activeBranchId!)) ??
        runtime.stories.mainBranch(story.id);
    if (branch != null) {
      final List<Message> recent = runtime.messages
          .visibleTail(branchId: branch.id, limit: 12)
          .reversed
          .toList(growable: false);
      if (recent.isNotEmpty) {
        buf.writeln('已发生的剧情（旧→新，大纲必须衔接它）：');
        for (final Message m in recent) {
          final String text =
              m.content.length > 160 ? '${m.content.substring(0, 160)}…' : m.content;
          buf.writeln('${m.role == MessageRole.user ? '玩家' : '叙述'}：$text');
        }
      }
    }
    return buf.toString();
  }

  // ------------------------------------------------------------- streaming

  /// Streams one interview reply. Audited like every other outbound request.
  Stream<GenerationChunk> streamReply(WorkshopSession s) {
    final ProviderProfile provider = resolveProvider(s);
    runtime.auth.assertAllowed(
      storyId: kLibraryScope,
      providerId: provider.id,
      category: DataCategory.chat,
    );
    final GenerationRequest request = buildRequest(s);
    final String payload =
        request.messages.map((ChatMessage m) => m.content).join('\n');
    runtime.auth.record(
      id: runtime.newId(),
      storyId: kLibraryScope,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: sanitizeDestination(provider.baseUrl),
      model: request.model,
      estimatedTokens: const TokenEstimator().estimate(payload),
      at: runtime.clock.nowUtc(),
    );
    return runtime.textAdapter(provider).stream(request);
  }

  void cancel(WorkshopSession s) {
    try {
      runtime.textAdapter(resolveProvider(s)).cancelCurrent();
    } on AppException {
      // No provider configured means nothing is in flight.
    }
  }

  // ---------------------------------------------------------- reply parsing

  static final RegExp _blockRe =
      RegExp(r'```(?:draft|json)[ \t]*\r?\n([\s\S]*?)```');

  /// Splits a finished reply into the visible chat text and the draft update.
  /// Malformed blocks are dropped, never crash: the conversation must survive
  /// a model that cannot produce valid JSON.
  ({String visible, Map<String, Object?>? update}) parseReply(String raw) {
    final List<RegExpMatch> matches = _blockRe.allMatches(raw).toList();
    String visible = raw.replaceAll(_blockRe, '').trim();
    Map<String, Object?>? update;
    if (matches.isNotEmpty) {
      update = _decodeUpdate(matches.last.group(1)!);
    } else {
      // A reply cut off by maxTokens may hold an unterminated block.
      final Iterable<Match> opens =
          RegExp(r'```(?:draft|json)[ \t]*\r?\n').allMatches(raw);
      if (opens.isNotEmpty) {
        final Match m = opens.last;
        update = _decodeUpdate(raw.substring(m.end));
        visible = raw.substring(0, m.start).trim();
      }
    }
    return (visible: visible, update: update);
  }

  Map<String, Object?>? _decodeUpdate(String body) {
    try {
      final Object? j = jsonDecode(body.trim());
      if (j is Map) return j.cast<String, Object?>();
    } on FormatException {
      return null;
    }
    return null;
  }

  /// What the chat bubble may show while tokens are still arriving: everything
  /// before the draft block, holding back a partial opening fence.
  static String visibleDuringStream(String raw) {
    int cut = raw.length;
    for (final String marker in <String>['```draft', '```json']) {
      final int idx = raw.indexOf(marker);
      if (idx >= 0 && idx < cut) cut = idx;
    }
    String out = raw.substring(0, cut);
    if (cut == raw.length) {
      // Hold back a trailing partial fence so '```dra' never flashes on screen.
      for (final String marker in <String>['```draft', '```json']) {
        for (int keep = marker.length - 1; keep >= 1; keep--) {
          if (out.endsWith(marker.substring(0, keep))) {
            out = out.substring(0, out.length - keep);
            break;
          }
        }
      }
    }
    return out.trimRight();
  }

  // ----------------------------------------------------------- draft merge

  /// Merges a model update into the session, skipping locked fields.
  WorkshopSession mergeDraft(WorkshopSession s, Map<String, Object?> update) {
    CharacterDraft? c = s.character;
    WorldDraft? w = s.world;
    List<CharacterSeed> seeds = s.seeds;
    String outlineText = s.outline;
    bool changed = false;

    if (s.mode == WorkshopMode.outline) {
      final Object? v = update['outline'];
      if (v is String && v.trim().isNotEmpty && !s.locked.contains('o.text')) {
        final String next = v.trim();
        if (next != outlineText) {
          outlineText = next;
          changed = true;
        }
      }
      if (!changed) return s;
      return s.copyWith(
        outline: outlineText,
        dirty: true,
        draftRevision: s.draftRevision + 1,
        updatedAt: runtime.clock.nowUtc(),
      );
    }

    if (s.mode != WorkshopMode.world && update['character'] is Map) {
      final Map<String, Object?> j =
          (update['character']! as Map).cast<String, Object?>();
      CharacterDraft cur = c ?? const CharacterDraft();
      for (final String f in CharacterDraft.scalarFields) {
        final Object? v = j[f];
        if (v is String && v.trim().isNotEmpty && !s.locked.contains('c.$f')) {
          final String next = v.trim();
          if (next != _charField(cur, f)) {
            cur = _withCharField(cur, f, next);
            changed = true;
          }
        }
      }
      for (final String f in CharacterDraft.listFields) {
        if (j[f] is List && !s.locked.contains('c.$f')) {
          final List<String> next = _stringList(j[f]);
          if (!_sameList(next, _charList(cur, f))) {
            cur = _withCharList(cur, f, next);
            changed = true;
          }
        }
      }
      c = cur;
    }

    if (s.mode != WorkshopMode.character) {
      if (update['world'] is Map) {
        final Map<String, Object?> j =
            (update['world']! as Map).cast<String, Object?>();
        WorldDraft cur = w ?? const WorldDraft();
        for (final String f in WorldDraft.scalarFields) {
          final Object? v = j[f];
          if (v is String && v.trim().isNotEmpty && !s.locked.contains('w.$f')) {
            final String next = v.trim();
            if (next != _worldField(cur, f)) {
              cur = _withWorldField(cur, f, next);
              changed = true;
            }
          }
        }
        w = cur;
      }
      if (update['lore'] is List) {
        w ??= const WorldDraft();
        final List<LoreDraft> merged = <LoreDraft>[...w.lore];
        for (final Object? e in update['lore']! as List) {
          if (e is! Map) continue;
          final Map<String, Object?> j = e.cast<String, Object?>();
          final String title = (j['title'] as String? ?? '').trim();
          if (title.isEmpty) continue;
          final int idx = merged.indexWhere((LoreDraft x) => x.title == title);
          final LoreDraft? existing = idx >= 0 ? merged[idx] : null;
          if (existing != null && s.locked.contains('lore.${existing.id}')) continue;
          final LoreDraft next = LoreDraft(
            id: existing?.id ?? runtime.newId(),
            title: title,
            content: (j['content'] as String? ?? existing?.content ?? '').trim(),
            keys: j['keys'] is List ? _stringList(j['keys']) : (existing?.keys ?? const <String>[]),
          );
          if (idx >= 0) {
            merged[idx] = next;
          } else {
            merged.add(next);
          }
          changed = true;
        }
        w = w.copyWith(lore: merged);
      }
      if (update['seeds'] is List) {
        final List<CharacterSeed> next = <CharacterSeed>[
          for (final Object? e in update['seeds']! as List)
            if (e is Map)
              CharacterSeed.fromJson(e.cast<String, Object?>()),
        ].where((CharacterSeed x) => x.name.isNotEmpty).toList(growable: false);
        if (next.isNotEmpty) {
          seeds = next;
          changed = true;
        }
      }
    }

    if (!changed) return s;
    return s.copyWith(
      character: c,
      world: w,
      seeds: seeds,
      dirty: true,
      draftRevision: s.draftRevision + 1,
      updatedAt: runtime.clock.nowUtc(),
    );
  }

  // ---------------------------------------------------------------- saving

  /// Writes the world draft (and its worldbook) to the real tables.
  /// Returns the updated session; re-saving updates the same rows.
  WorkshopSession saveWorld(WorkshopSession s) {
    final WorldDraft? draft = s.world;
    if (draft == null || draft.title.trim().isEmpty) {
      throw AppException(FailureKind.badRequest, '世界还没有标题，先和 AI 聊出一个标题再保存');
    }
    final DateTime now = runtime.clock.nowUtc();
    final String id = s.savedWorldId ?? runtime.newId();
    final World? existing = runtime.worlds.byId(id);
    runtime.worlds.upsert(World(
      id: id,
      title: draft.title.trim(),
      premise: draft.premise.trim(),
      setting: draft.setting.trim(),
      rules: draft.rules.trim(),
      tone: draft.tone.trim(),
      createdAt: existing?.createdAt ?? now,
      updatedAt: now,
      status: existing?.status ?? EntityStatus.active,
      coverPath: existing?.coverPath,
      extra: <String, Object?>{
        ...?existing?.extra,
        'outlineTemplate': draft.outline.trim(),
      },
    ));
    final List<String> loreIds = <String>[];
    for (final LoreDraft e in draft.lore) {
      if (e.title.trim().isEmpty || e.content.trim().isEmpty) continue;
      final String loreId = e.id.isEmpty ? runtime.newId() : e.id;
      runtime.worlds.upsertLore(LoreEntry(
        id: loreId,
        worldId: id,
        title: e.title.trim(),
        content: e.content.trim(),
        keys: e.keys,
      ));
      loreIds.add(loreId);
    }
    // Entries deleted from the draft since the last save disappear too —
    // but only rows this workshop itself wrote.
    for (final String old in s.savedLoreIds) {
      if (!loreIds.contains(old)) runtime.worlds.deleteLore(old);
    }
    return s.copyWith(
      savedWorldId: id,
      savedLoreIds: loreIds,
      dirty: _stillDirty(s.copyWith(savedWorldId: id)),
      updatedAt: now,
    );
  }

  /// Writes the character draft under [worldId].
  WorkshopSession saveCharacter(WorkshopSession s, {required String worldId}) {
    final CharacterDraft? draft = s.character;
    if (draft == null || draft.name.trim().isEmpty) {
      throw AppException(FailureKind.badRequest, '角色还没有名字，先和 AI 聊出一个名字再保存');
    }
    if (runtime.worlds.byId(worldId) == null) {
      throw AppException(FailureKind.badRequest, '目标世界不存在，请重新选择');
    }
    final DateTime now = runtime.clock.nowUtc();
    final String id = s.savedCharacterId ?? runtime.newId();
    final Character? existing = runtime.worlds.characterById(id);
    runtime.worlds.upsertCharacter(Character(
      id: id,
      worldId: worldId,
      name: draft.name.trim(),
      role: draft.role.trim(),
      persona: draft.persona.trim(),
      speechStyle: draft.speechStyle.trim(),
      appearance: draft.appearance.trim(),
      background: draft.background.trim(),
      goals: draft.goals,
      forbidden: draft.forbidden,
      speechExamples: draft.speechExamples,
      sortOrder: existing?.sortOrder ?? runtime.worlds.characters(worldId).length,
      isNarrator: existing?.isNarrator ?? false,
      status: existing?.status ?? EntityStatus.active,
      avatarPath: existing?.avatarPath,
      themeColor: existing?.themeColor,
      identityId: existing?.identityId,
      importance: existing?.importance ?? 3,
      aliases: existing?.aliases ?? const <String>[],
      extra: existing?.extra ?? const <String, Object?>{},
    ));
    return s.copyWith(
      savedCharacterId: id,
      worldId: worldId,
      dirty: _stillDirty(s.copyWith(savedCharacterId: id)),
      updatedAt: now,
    );
  }

  /// Writes the outline draft to the target story: free text plus a rule
  /// split into nodes, so the story can start steering immediately.
  WorkshopSession saveOutline(WorkshopSession s) {
    final String text = s.outline.trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.badRequest, '大纲还是空的，先和 AI 聊出剧情走向再保存');
    }
    final String? storyId = s.storyId;
    if (storyId == null || runtime.stories.byId(storyId) == null) {
      throw AppException(FailureKind.badRequest, '目标故事不存在，请重新选择');
    }
    runtime.outlineService.setText(storyId, text);
    runtime.outlineService.replaceNodes(storyId, OutlineService.splitText(text));
    return s.copyWith(
      savedOutline: true,
      dirty: false,
      updatedAt: runtime.clock.nowUtc(),
    );
  }

  /// After a save nothing is pending; in combined mode the world phase must
  /// still finish its character before the session counts as done.
  bool _stillDirty(WorkshopSession s) {
    if (s.mode == WorkshopMode.combined &&
        s.phase == WorkshopPhase.world &&
        s.savedCharacterId == null) {
      return true;
    }
    return false;
  }

  /// Combined mode: move from the (saved) world to a fresh character interview.
  WorkshopSession startCharacterPhase(WorkshopSession s, {CharacterSeed? seed}) {
    final DateTime now = runtime.clock.nowUtc();
    return s.copyWith(
      phase: WorkshopPhase.character,
      worldId: s.worldId ?? s.savedWorldId,
      character: CharacterDraft(
        name: seed?.name ?? '',
        role: seed?.role ?? '',
        persona: seed?.hook ?? '',
      ),
      savedCharacterId: null,
      clearSavedCharacterId: true,
      locked: <String>{
        for (final String k in s.locked)
          if (!k.startsWith('c.')) k,
      },
      dirty: true,
      draftRevision: s.draftRevision + 1,
      updatedAt: now,
    );
  }
}

// ------------------------------------------------------------- field plumbing

String _charField(CharacterDraft c, String f) => switch (f) {
      'name' => c.name,
      'role' => c.role,
      'persona' => c.persona,
      'speechStyle' => c.speechStyle,
      'appearance' => c.appearance,
      _ => c.background,
    };

CharacterDraft _withCharField(CharacterDraft c, String f, String v) => switch (f) {
      'name' => c.copyWith(name: v),
      'role' => c.copyWith(role: v),
      'persona' => c.copyWith(persona: v),
      'speechStyle' => c.copyWith(speechStyle: v),
      'appearance' => c.copyWith(appearance: v),
      _ => c.copyWith(background: v),
    };

List<String> _charList(CharacterDraft c, String f) => switch (f) {
      'goals' => c.goals,
      'forbidden' => c.forbidden,
      _ => c.speechExamples,
    };

CharacterDraft _withCharList(CharacterDraft c, String f, List<String> v) => switch (f) {
      'goals' => c.copyWith(goals: v),
      'forbidden' => c.copyWith(forbidden: v),
      _ => c.copyWith(speechExamples: v),
    };

String _worldField(WorldDraft w, String f) => switch (f) {
      'title' => w.title,
      'premise' => w.premise,
      'setting' => w.setting,
      'rules' => w.rules,
      'outline' => w.outline,
      _ => w.tone,
    };

WorldDraft _withWorldField(WorldDraft w, String f, String v) => switch (f) {
      'title' => w.copyWith(title: v),
      'premise' => w.copyWith(premise: v),
      'setting' => w.copyWith(setting: v),
      'rules' => w.copyWith(rules: v),
      'outline' => w.copyWith(outline: v),
      _ => w.copyWith(tone: v),
    };

List<String> _stringList(Object? v) => <String>[
      if (v is List)
        for (final Object? e in v)
          if (e is String && e.trim().isNotEmpty) e.trim(),
    ];

bool _sameList(List<String> a, List<String> b) {
  if (a.length != b.length) return false;
  for (int i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}