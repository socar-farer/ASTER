import 'dart:convert';
import 'dart:math' as math;

import 'package:collection/collection.dart';
import 'package:crypto/crypto.dart';

import '../context/cast_dossier.dart';
import '../context/character_state.dart';
import '../context/context_compiler.dart';
import '../domain/action.dart';
import '../domain/cast_proposal.dart';
import '../domain/memory.dart';
import '../domain/message.dart';
import '../domain/message_swipe.dart';
import '../domain/narrative_segments.dart';
import '../domain/outline.dart';
import '../domain/preset.dart';
import '../domain/preset_plan.dart';
import '../domain/provider.dart';
import '../domain/sampling.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/state_patch.dart';
import '../domain/style.dart';
import '../domain/turn.dart';
import '../domain/turn_beat.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../json_x.dart';
import '../logger.dart';
import '../persistence/memory_dao.dart' show RecallDiagnostic, RecallResult;
import '../persistence/messages_dao.dart';
import '../persistence/turns_dao.dart';
import '../text/regex_pipeline.dart';
import '../text/repetition_guard.dart';
import '../../data/adapters/request_body_preview.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'outline_service.dart';
import 'memory_service.dart';
import 'model_router.dart';
import 'narrative_critic.dart';
import 'plugin_manager.dart';
import 'scene_manager.dart';
import 'turn_run_guard.dart';

/// Events emitted while a turn runs, so the UI never has to poll.
sealed class TurnEvent {
  const TurnEvent();
}

class TurnStarted extends TurnEvent {
  const TurnStarted({required this.turn, required this.trace, this.userMessage});

  final Turn turn;
  final GenerationTrace trace;

  /// The player message this turn belongs to, when the turn stored a new one.
  /// Group-chat follow-up turns reuse the previous player message, so this is null.
  final Message? userMessage;
}

class TurnDelta extends TurnEvent {
  const TurnDelta(this.text);

  final String text;
}

/// Chain-of-thought text streamed by reasoning models, kept separate from the
/// prose so the UI can show it in its own collapsible panel.
class TurnReasoningDelta extends TurnEvent {
  const TurnReasoningDelta(this.text);

  final String text;
}

class TurnCommitted extends TurnEvent {
  const TurnCommitted({required this.turn, required this.outcome, required this.reply});

  final Turn turn;
  final CommitOutcome outcome;
  final Message reply;
}

class TurnAwaitingConfirmation extends TurnEvent {
  const TurnAwaitingConfirmation({required this.turn, required this.reply});

  final Turn turn;
  final Message reply;
}

class TurnFailed extends TurnEvent {
  const TurnFailed(this.error, {this.turn});

  final AppException error;
  final Turn? turn;
}

/// Coarse progress stages for UI feedback. Never carries chain-of-thought.
enum TurnStage { preparing, recalling, generating, validating, committing }

class TurnStageEvent extends TurnEvent {
  const TurnStageEvent(this.stage);

  final TurnStage stage;
}

/// One story being played.
///
/// Owns the sequencing the doc calls "回合事务": build context -> stream prose ->
/// parse the state block -> validate -> commit atomically. Everything that can be
/// wrong (stale head, locked fact, revoked grant) is surfaced as a stream event
/// rather than an exception thrown into the widget tree.
class StorySession {
  StorySession(this.runtime, {required Story story}) : _story = story;

  final AppRuntime runtime;
  Story _story;
  Branch? _branch;
  World? _world;
  List<Character> _cast = const <Character>[];
  Persona? _persona;
  StoryState _state = StoryState(<String, Object?>{});

  /// The adapter with a model call in flight, so the stop button can abort the
  /// HTTP request itself instead of only closing the Dart listener.
  TextAdapter? _activeAdapter;
  Turn? _activeTurn;
  int _activeEpoch = 0;

  static const RepetitionGuard _repetitionGuard = RepetitionGuard();

  /// Aborts the in-flight generation, if any. Safe to call when idle.
  ///
  /// Persisting `cancelled` immediately also covers fake/slow transports whose
  /// Dart stream does not close until long after its HTTP CancelToken fires.
  void cancelActiveGeneration() {
    _activeEpoch += 1;
    _activeAdapter?.cancelCurrent();
    final Turn? active = _activeTurn;
    if (active != null) _cancelTurn(active);
  }

  /// Cancels a group beat without touching speakers that already committed.
  void cancelActiveBeat(String beatId) {
    cancelActiveGeneration();
    final TurnBeat? beat = runtime.beats.byId(beatId);
    if (beat == null) return;
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      for (final TurnBeatItem item in runtime.beats.items(beatId)) {
        if (item.status == 'pending' || item.status == 'generating') {
          runtime.beats.updateItem(TurnBeatItem(
            id: item.id,
            beatId: item.beatId,
            position: item.position,
            speakerCharacterId: item.speakerCharacterId,
            speakerName: item.speakerName,
            status: 'cancelled',
            turnId: item.turnId,
            messageId: item.messageId,
            failureMessage: item.failureMessage,
            updatedAt: now,
          ));
        }
      }
      runtime.beats.updateBeat(TurnBeat(
        id: beat.id,
        storyId: beat.storyId,
        branchId: beat.branchId,
        userMessageId: beat.userMessageId,
        baseVersion: beat.baseVersion,
        status: 'cancelled',
        planJson: beat.planJson,
        lastErrorKind: beat.lastErrorKind,
        lastErrorMessage: beat.lastErrorMessage,
        createdAt: beat.createdAt,
        updatedAt: now,
      ));
    });
  }

  AppLog get log => runtime.log;

  Story get story => _story;

  Branch get branch {
    final Branch? b = _branch;
    if (b == null) throw AppException(FailureKind.storage, 'story has no active branch');
    return b;
  }

  World get world {
    final World? w = _world;
    if (w == null) throw AppException(FailureKind.storage, 'story has no world');
    return w;
  }

  List<Character> get cast => _cast;

  Persona? get persona => _persona;

  /// The voice this story is actually writing in, after fallbacks resolve.
  StyleProfile? get style => _resolveStyle();

  StoryState get state => _state;

  int get headVersion => branch.headVersion;

  int get nextSeq => runtime.messages.nextSeq(branch.id);

  /// Public resolver so the orchestrator/UI can show whether a utility model
  /// is active without duplicating provider checks.
  ProviderProfile? resolveUtilityProvider() => _resolveUtilityProvider(_story.settings);

  /// Builds the deterministic scene plan, optionally refined by the expert
  /// LLM director (default off, utility model only, always falls back).
  Future<ScenePlan> planScene({
    required String playerInput,
    List<String>? speakerIds,
    int? speakerCount,
  }) {
    final SceneSnapshot snapshot = sceneSnapshot();
    final ScenePlan deterministic = SceneManager.planScene(
      snapshot,
      playerInput: playerInput,
      speakerIds: speakerIds,
      speakerCount: speakerCount,
    );
    return runtime.director.plan(
      story: _story,
      snapshot: snapshot,
      deterministic: deterministic,
      playerInput: playerInput,
      worldOutline: world.outline,
      speakerIds: speakerIds,
      speakerCount: speakerCount,
    );
  }

  /// Deterministic snapshot of the current scene for planning and diagnostics.
  SceneSnapshot sceneSnapshot({Character? activeSpeaker}) {
    if (_branch == null) load();
    final List<Message> tail = runtime.messages.visibleTail(branchId: branch.id, limit: 8);
    final String? lastSpeaker = tail
        .where((Message m) => m.role == MessageRole.character && m.characterId != null)
        .map((Message m) => m.characterId)
        .firstOrNull;
    final List<OutlineNode> outlineNodes = runtime.outlineService.nodes(_story.id);
    return SceneManager.snapshot(
      story: _story,
      branchId: branch.id,
      state: _state,
      cast: _cast,
      activeSpeaker: activeSpeaker,
      lastSpeaker: lastSpeaker,
      outlineNodes: outlineNodes,
      hasWorldOutline: world.outline.isNotEmpty,
      replyCount: runtime.messages.replyCountInBranch(branch.id),
      threadsDigest: runtime.narrative.digest(_story.id, nextSeq),
    );
  }

  /// Unified recall path shared by [preview]/[send]/[regenerateSwipe]:
  /// deterministic relevance + branch/cognition/away filters produce both the
  /// selected records and the trace diagnostics explaining every skip.
  ({
    List<MemoryRecord> memories,
    List<MemoryRecord> shared,
    List<MemoryTraceCandidate> diagnostics,
  }) _gatherMemories({
    required Character? speaker,
    required int currentSeq,
    required List<Message> transcript,
    required String playerInput,
    required int limit,
  }) {
    final MemoryService service = MemoryService(runtime);
    final Set<String> away = _story.settings.awayCharacterIds.toSet();
    final StringBuffer query = StringBuffer(playerInput);
    for (final Message m in transcript.skip(math.max(0, transcript.length - 3))) {
      if (m.content.trim().isNotEmpty) query.write('\n${m.content}');
    }
    final Object? sceneNode = _state.read('scene');
    if (sceneNode is Map) {
      for (final Object? value in sceneNode.values) {
        if (value is String && value.trim().isNotEmpty) {
          query.write('\n${value.trim()}');
        }
      }
    } else if (sceneNode is String && sceneNode.trim().isNotEmpty) {
      query.write('\n${sceneNode.trim()}');
    }
    final List<String> entities = <String>[
      if (speaker != null) ...<String>[speaker.id, speaker.name, ...speaker.aliases],
      if (_persona != null && _persona!.name.trim().isNotEmpty) _persona!.name,
      for (final Character c in _cast)
        if (!c.isNarrator && !away.contains(c.id)) ...<String>[c.id, c.name, ...c.aliases],
    ];
    final RecallResult recall = runtime.memory.recallForTurn(
      storyId: _story.id,
      currentSeq: currentSeq,
      branchId: branch.id,
      cognition: speaker == null ? CognitionLayer.objective : CognitionLayer.character,
      characterId: speaker?.id,
      awayCharacterIds: away,
      queryText: query.toString(),
      entities: entities,
      limit: limit,
    );
    final List<MemoryRecord> shared = service.sharedRecall(
      story: _story,
      currentSeq: currentSeq,
      cast: _cast.where((Character c) => !away.contains(c.id)).toList(growable: false),
      speakerId: speaker?.id,
      queryText: query.toString(),
      entities: entities,
      limit: math.min(6, limit),
    );
    final List<MemoryTraceCandidate> diagnostics = <MemoryTraceCandidate>[
      for (final RecallDiagnostic d in recall.diagnostics)
        MemoryTraceCandidate(
          id: d.record.id,
          layer: d.record.layer,
          reason: d.reason,
          selected: d.selected,
          score: d.score,
          contentPreview: d.record.content.length > 60
              ? '${d.record.content.substring(0, 60)}…'
              : d.record.content,
        ),
    ];
    return (memories: recall.selected, shared: shared, diagnostics: diagnostics);
  }

  List<KnowledgeEntry> _speakerKnowledge(Character? speaker) {
    if (speaker == null) return const <KnowledgeEntry>[];
    return runtime.knowledge.forCharacter(_story.id, speaker.id);
  }

  /// Runs the compiler and, if the provider window is still overrun (usually a
  /// required block or a huge player input), retries with a smaller budget
  /// before giving up. Each retry drops optional context, never the player line.
  CompiledPrompt _compileWithDegrade({
    required StorySettings bounded,
    required ProviderProfile provider,
    required CompiledPrompt Function(StorySettings settings) build,
    required SamplingPlan sampling,
  }) {
    CompiledPrompt compiled = build(bounded);
    final int window = provider.contextWindow;
    if (window < 200) return compiled;
    int attempt = bounded.maxContextTokens;
    int guard = 0;
    while (compiled.trace.totalInputTokens + sampling.maxTokens > window &&
        attempt > 400 &&
        guard < 6) {
      guard += 1;
      final int next = math.max(400, (attempt * 0.8).floor());
      if (next >= attempt) break;
      attempt = next;
      final CompiledPrompt retry = build(bounded.copyWith(maxContextTokens: attempt));
      final CompiledPrompt noted = CompiledPrompt(
        messages: retry.messages,
        trace:
            retry.trace.withWarning('context degraded to $attempt tokens to fit provider window'),
        stateRevision: retry.stateRevision,
        items: retry.items,
        missingMarkers: retry.missingMarkers,
        prefillText: retry.prefillText,
        prefillMapped: retry.prefillMapped,
        macroSnapshot: retry.macroSnapshot,
      );
      if (retry.trace.totalInputTokens >= compiled.trace.totalInputTokens) {
        compiled = noted;
        break;
      }
      compiled = noted;
    }
    return compiled;
  }

  List<PromptNote> _pluginPromptNotes(String seed) {
    final List<PluginPromptNote> structured = <PluginPromptNote>[
      ...runtime.pluginManager.structuredBeforeCompile(
        text: seed,
        storyId: _story.id,
        worldId: _story.worldId,
      ),
      ...runtime.pluginManager.structuredPromptNotesFor(
        storyId: _story.id,
        worldId: _story.worldId,
      ),
    ];
    return <PromptNote>[
      for (int i = 0; i < structured.length; i += 1)
        PromptNote(
          text: structured[i].text,
          source: structured[i].source,
          pluginId: structured[i].pluginId,
          pluginName: structured[i].pluginName,
          candidateId: structured[i].candidateId,
          originalSource: structured[i].originalSource,
          order: i,
        ),
    ];
  }

  /// Loads (or reloads) everything a turn needs. Called on open and after any
  /// external change, so a stale in-memory state can never be committed.
  StorySession load() {
    _story = runtime.stories.byId(_story.id) ?? _story;
    final String? activeId = _story.activeBranchId;
    _branch = (activeId == null ? null : runtime.stories.branchById(activeId)) ??
        runtime.stories.mainBranch(_story.id);
    _world = runtime.worlds.byId(_story.worldId);
    _cast = runtime.worlds.characters(_story.worldId);
    _persona = runtime.worlds.personaById(_story.personaId);
    _state = runtime.states.latest(branch.id) ??
        StoryState(<String, Object?>{
          'meta': <String, Object?>{'revision0': 0},
        });
    return this;
  }

  /// Restores session state and returns the oldest persisted patch still waiting
  /// for confirmation on the active branch.
  Future<Turn?> init() async {
    load();
    return pendingConfirmation();
  }

  List<Turn> pendingConfirmations({String? branchId}) {
    final String id = branchId ?? branch.id;
    final List<Map<String, Object?>> rows = runtime.db.query(
      "SELECT * FROM turns WHERE branch_id = ? AND status = 'awaitingConfirmation' "
      'ORDER BY created_at ASC, rowid ASC',
      <Object?>[id],
    );
    return rows.map(Turn.fromRow).toList(growable: false);
  }

  Turn? pendingConfirmation({String? branchId}) =>
      pendingConfirmations(branchId: branchId).firstOrNull;

  String? _latestSnapshotIdForBranch() => runtime.db.queryOne(
        'SELECT id FROM state_snapshots WHERE branch_id = ? ORDER BY version DESC LIMIT 1',
        <Object?>[branch.id],
      )?['id'] as String?;

  void _cancelTurn(Turn turn) {
    final Turn? stored = runtime.turns.byId(turn.id);
    if (stored != null && stored.isTerminal) return;
    runtime.turns.upsert((stored ?? turn).copyWith(
      status: TurnStatus.cancelled,
      updatedAt: runtime.clock.nowUtc(),
    ));
  }

  // -------------------------------------------------------------- transcript

  /// Oldest-first page of visible messages, for the chat list.
  List<Message> recent({int limit = 60}) => runtime.messages
      .visibleTail(branchId: branch.id, limit: limit)
      .reversed
      .toList(growable: false);

  /// The page just above the oldest loaded message, oldest-first.
  List<Message> older({required int beforeSeq, int limit = 40}) {
    final MessagePage page = runtime.messages.pageBefore(
      branchId: branch.id,
      beforeSeq: beforeSeq,
      limit: limit,
    );
    return page.messages.reversed.toList(growable: false);
  }

  List<Message> around(int seq, {int radius = 8}) =>
      runtime.messages.around(branchId: branch.id, seq: seq, radius: radius);

  List<Map<String, Object?>> search(String text) => runtime.messages.search(_story.id, text);

  /// Appends an illustration as a real commit on the branch.
  ///
  /// Images used to be inserted straight into `messages` by the UI, which left
  /// them outside the version scheme: `head_version` did not move, `undo` could
  /// not see them, and a later undo punched through them by sequence number.
  /// Going through here keeps transcript, head and undo agreement.
  Message appendImage({
    required List<String> imagePaths,
    String caption = '',
    String? characterId,
  }) {
    if (imagePaths.isEmpty) {
      throw AppException(FailureKind.badRequest, '没有可插入的图片');
    }
    final DateTime now = runtime.clock.nowUtc();
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final Message message = Message(
      id: runtime.newId(),
      storyId: _story.id,
      branchId: current.id,
      seq: runtime.messages.nextSeq(current.id),
      role: characterId == null ? MessageRole.narrator : MessageRole.character,
      kind: MessageKind.image,
      content: caption,
      characterId: characterId,
      imagePaths: imagePaths,
      version: current.headVersion,
      createdAt: now,
    );

    runtime.db.write(() {
      runtime.messages.insert(message);
      runtime.db.db.execute(
        'UPDATE branches SET head_version = head_version + 1, head_message_id = ? '
        'WHERE id = ? AND head_version = ?',
        <Object?>[message.id, current.id, current.headVersion],
      );
      if (runtime.db.db.updatedRows != 1) {
        throw AppException(
          FailureKind.versionConflict,
          '故事在上一次操作期间发生了变化，图片未插入',
        );
      }
    });
    load();
    return message;
  }

  // ------------------------------------------------------------- generation

  /// Commits an opening beat as the branch's first message, with no model call.
  ///
  /// Tavern cards ship several `alternate_greetings`; the reader must be able to
  /// pick one *before* the first turn, otherwise the choice is decorative. This
  /// writes it as an ordinary narrator/character message so swipes, edits, undo
  /// and state snapshots all treat it like any other reply.
  Future<Message> appendOpening(String text, {String? characterId}) async {
    final String body = text.trim();
    if (body.isEmpty) {
      throw AppException(FailureKind.badRequest, '开场白不能为空');
    }
    load();
    final DateTime now = runtime.clock.nowUtc();
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final List<NarrativeSegment> segments = SegmentParser(
      defaultSpeaker: characterId,
    ).parse(body).segments;
    final String naturalBody = cleanNaturalProse(body);
    final Message message = Message(
      id: runtime.newId(),
      storyId: _story.id,
      branchId: current.id,
      seq: runtime.messages.nextSeq(current.id),
      role: characterId == null ? MessageRole.narrator : MessageRole.character,
      content: naturalBody.isEmpty ? body : naturalBody,
      characterId: characterId,
      segments: segments,
      meta: const <String, Object?>{'rawProseAvailable': true},
      version: current.headVersion,
      createdAt: now,
    );

    runtime.db.write(() {
      runtime.messages.insert(message);
      runtime.db.db.execute(
        'UPDATE branches SET head_version = head_version + 1, head_message_id = ? '
        'WHERE id = ? AND head_version = ?',
        <Object?>[message.id, current.id, current.headVersion],
      );
      if (runtime.db.db.updatedRows != 1) {
        throw AppException(
          FailureKind.versionConflict,
          '故事在上一次操作期间发生了变化，开场白未写入',
        );
      }
    });
    load();
    return message;
  }

  /// In-memory-only preset block disables for comparing prompts. Never written
  /// to the preset table and cleared when the session is recreated (app restart).
  final Set<String> _temporaryDisabledPresetIds = <String>{};

  Set<String> get temporaryDisabledPresetIds =>
      Set<String>.unmodifiable(_temporaryDisabledPresetIds);

  void setTemporaryDisabledPresetIds(Set<String> ids) {
    _temporaryDisabledPresetIds
      ..clear()
      ..addAll(ids);
  }

  /// In-memory-only lore probability bypass for the next compile preview/send.
  final Set<String> _temporaryIgnoreLoreProbabilityIds = <String>{};

  Set<String> get temporaryIgnoreLoreProbabilityIds =>
      Set<String>.unmodifiable(_temporaryIgnoreLoreProbabilityIds);

  void setTemporaryIgnoreLoreProbabilityIds(Set<String> ids) {
    _temporaryIgnoreLoreProbabilityIds
      ..clear()
      ..addAll(ids);
  }

  MacroSnapshot? _lastMacroSnapshot;

  /// Last compile's macro snapshot (resolved variables, seed and unknowns).
  MacroSnapshot? get lastMacroSnapshot => _lastMacroSnapshot;

  /// Advanced option: reroll random/roll macro seed for the next turn without
  /// touching stored history or branch variables.
  void rerollMacroSeed() {
    final Map<String, Object?> extra = Map<String, Object?>.of(_story.settings.extraSettings);
    final int current = _intVal(extra['macroSeedReroll'], 0);
    extra['macroSeedReroll'] = current + 1;
    runtime.stories.updateSettings(
      _story.id,
      _story.settings.copyWith(extraSettings: extra),
    );
    load();
  }

  String? _lastMacroTimeKey;
  DateTime? _lastMacroTime;

  DateTime _macroClockFor(String key, DateTime fallback) {
    if (_lastMacroTimeKey == key && _lastMacroTime != null) return _lastMacroTime!;
    _lastMacroTimeKey = key;
    _lastMacroTime = fallback;
    return fallback;
  }

  /// Picks one of the imported opening greetings before play starts.
  ///
  /// If no message exists yet, appends it as an ordinary opening. While the
  /// branch still has only opening messages and zero player turns, choosing a
  /// different greeting adds/switches a **Swipe candidate on the same message**
  /// instead of appending extra bubbles or touching later prose.
  Future<Message> selectOpeningGreeting(String text, {String? characterId}) async {
    final String trimmed = text.trim();
    if (trimmed.isEmpty) {
      throw AppException(FailureKind.badRequest, '开场白不能为空');
    }
    load();
    final List<Message> tail = runtime.messages.tail(branchId: branch.id, limit: 20);
    final int userCount = tail.where((Message m) => m.role == MessageRole.user).length;
    Message? first;
    if (userCount == 0) {
      for (final Message m in tail) {
        if (!m.deleted) {
          first = m;
          break;
        }
      }
      if (first != null) {
        final List<Message> allVisible = tail.where((Message m) => !m.deleted).toList();
        if (allVisible.length != 1 || allVisible.first.seq != 1) first = null;
      }
    }
    if (first == null || userCount > 0) {
      final Message m = await appendOpening(trimmed, characterId: characterId);
      _recordFirstSwipe(m, m.segments, null, runtime.clock.nowUtc());
      return m;
    }
    final Message opening = first;
    final String body = cleanNaturalProse(trimmed);
    final String content = body.isEmpty ? trimmed : body;
    final List<NarrativeSegment> segments =
        SegmentParser(defaultSpeaker: characterId).parse(trimmed).segments;
    final List<MessageSwipe> existing = runtime.swipes.forMessage(opening.id);
    int targetIndex = -1;
    for (int i = 0; i < existing.length; i += 1) {
      if (existing[i].content == content) {
        targetIndex = i;
        break;
      }
    }
    if (targetIndex < 0) {
      final int slot = existing.isEmpty
          ? 0
          : existing.map((MessageSwipe s) => s.swipeIndex).reduce(math.max) + 1;
      final int currentActive = opening.activeSwipeIndex;
      if (existing.isEmpty) {
        // Seed slot 0 with the original opening before adding the new candidate.
        _recordFirstSwipe(opening, opening.segments, null, runtime.clock.nowUtc());
      }
      final int insertAt = existing.isEmpty ? 1 : slot;
      runtime.swipes.insert(MessageSwipe(
        id: runtime.newId(),
        messageId: opening.id,
        branchId: opening.branchId,
        swipeIndex: insertAt,
        content: content,
        segments: segments,
        meta: const <String, Object?>{'rawProseAvailable': true},
        createdAt: runtime.clock.nowUtc(),
      ));
      targetIndex = existing.isEmpty ? 1 : existing.length;
      // Resolve actual ordered slot index (swipe_index may differ from position).
      final List<MessageSwipe> after = runtime.swipes.forMessage(opening.id);
      for (int i = 0; i < after.length; i += 1) {
        if (after[i].swipeIndex == insertAt) {
          targetIndex = i;
          break;
        }
      }
      if (currentActive != targetIndex) {
        await swipeTo(opening.id, targetIndex);
      }
    } else {
      await swipeTo(opening.id, targetIndex);
    }
    load();
    return runtime.messages.byId(opening.id)!;
  }

  /// Everything the next request would contain, without sending it.
  ///
  /// This backs the "preview what will be sent" affordance the doc asks for; it
  /// runs the exact same compile path as [send], so the preview cannot drift.
  /// [disabledPresetBlockIds] overrides the session's in-memory temporary set
  /// for this preview only (pass `const {}` to preview with nothing disabled).
  CompiledPrompt preview(
    String input, {
    Character? speaker,
    String? directorNote,
    Set<String>? disabledPresetBlockIds,
  }) =>
      _previewPrepared(
        input,
        speaker: speaker,
        directorNote: directorNote,
        disabledPresetBlockIds: disabledPresetBlockIds,
      ).prompt;

  /// One local compile producing both the trace/logical messages and the exact
  /// adapter-converted request body. Performs zero network and zero DB writes.
  PromptPreviewBundle previewBundle(
    String input, {
    Character? speaker,
    String? directorNote,
    Set<String>? disabledPresetBlockIds,
  }) {
    final _Prepared prepped = _previewPrepared(
      input,
      speaker: speaker,
      directorNote: directorNote,
      disabledPresetBlockIds: disabledPresetBlockIds,
    );
    return PromptPreviewBundle(
      prompt: prepped.prompt,
      generation: prepped.generation,
      provider: prepped.provider,
      wireBody: buildAdapterRequestBody(prepped.provider, prepped.generation),
      sampling: SamplingPlan.resolve(
        settings: _story.settings,
        caps: prepped.provider.capabilities,
      ),
    );
  }

  /// Exact request body JSON that [send] would hand to the HTTP adapter for the
  /// same input/settings (excluding audit/persistence side effects).
  Map<String, Object?> previewRequestBody(
    String input, {
    Character? speaker,
    String? directorNote,
    Set<String>? disabledPresetBlockIds,
  }) =>
      previewBundle(
        input,
        speaker: speaker,
        directorNote: directorNote,
        disabledPresetBlockIds: disabledPresetBlockIds,
      ).wireBody;

  _Prepared _previewPrepared(
    String input, {
    Character? speaker,
    String? directorNote,
    Set<String>? disabledPresetBlockIds,
  }) {
    // Reload settings from DB so preset editor saves and activePresetId changes
    // take effect on the very next preview without recreating the session.
    load();
    return _prepare(
      input,
      persistUser: false,
      audit: false,
      speaker: speaker,
      directorNote: directorNote,
      disabledPresetBlockIds: disabledPresetBlockIds,
    );
  }

  /// Runs a full turn.
  ///
  /// The user message is stored first (so it survives a failed generation and a
  /// retry reuses the same turn), then prose streams, then the state patch is
  /// validated and everything is committed in one transaction.
  ///
  /// [speaker] turns this into a character turn (group chat): the model writes in
  /// that character's voice and the stored message is attributed to them.
  Stream<TurnEvent> send(
    String input, {
    List<String> imagePaths = const <String>[],
    Character? speaker,
    bool persistInput = true,
    String? requestId,
    String? directorNote,
    String? excludeMessageId,
    bool inputAlreadyFiltered = false,
    ScenePlan? scenePlan,
    TurnRunGuard? runGuard,
    String? beatId,
    bool deferPostCommit = false,
  }) async* {
    final int operationEpoch = _activeEpoch;
    bool isCancelled() => operationEpoch != _activeEpoch || (runGuard?.isCancelled ?? false);
    final DateTime now = runtime.clock.nowUtc();
    final DateTime turnStartedAt = now;
    final Turn turn;
    final _Prepared prepped;
    try {
      prepped = _prepare(
        input,
        persistUser: persistInput,
        audit: true,
        imagePaths: imagePaths,
        speaker: speaker,
        requestId: requestId,
        directorNote: directorNote,
        excludeMessageId: excludeMessageId,
        inputAlreadyFiltered: inputAlreadyFiltered,
        disabledPresetBlockIds: null,
      );
      turn = Turn(
        id: runtime.newId(),
        storyId: _story.id,
        branchId: branch.id,
        baseVersion: prepped.baseVersion,
        playerMessageId: prepped.userMessage?.id ?? (persistInput ? null : excludeMessageId),
        requestId: prepped.requestId,
        beatId: beatId,
        stateBeforeSnapshotId: _latestSnapshotIdForBranch(),
        traceId: runtime.newId(),
        traceJson: jsonEncode(<String, Object?>{
          ...prepped.prompt.trace.toJson(),
          if (prepped.variableMutations.isNotEmpty)
            'variableMutations': prepped.variableMutations
                .map((MacroMutation m) => m.toJson())
                .toList(growable: false),
          'macroSeed': prepped.prompt.macroSnapshot?.seed ?? 0,
          if (scenePlan != null) 'scenePlan': scenePlan.toJson(),
        }),
        status: TurnStatus.drafting,
        createdAt: now,
        updatedAt: now,
      );
      runtime.turns.upsert(turn);
      _activeTurn = turn;
    } on AppException catch (e) {
      yield TurnFailed(e);
      return;
    }

    yield TurnStarted(
      turn: turn,
      trace: prepped.prompt.trace,
      userMessage: prepped.userMessage,
    );
    yield const TurnStageEvent(TurnStage.generating);

    final ProviderProfile provider = prepped.provider;
    TextAdapter adapter = runtime.textAdapter(provider);
    _activeAdapter = adapter;
    final StringBuffer prose = StringBuffer();
    final StringBuffer reasoning = StringBuffer();
    // The reader must never see the ```state patch or a <think> block scroll by,
    // so display text goes through the sanitizer while the raw buffer keeps the
    // machine-readable part for parsing below.
    final StreamSanitizer display = StreamSanitizer();
    TokenUsage? usage;
    String finish = '';
    DateTime? firstVisibleAt;
    // Optional explicit fallback route: only when configured AND authorized.
    // It is tried only if the primary fails before producing any output, and
    // the switch is recorded in the turn trace and audit (never silent).
    final List<ModelRoute> routeCandidates =
        runtime.modelRouter.candidates(_story.settings, ModelTask.prose);
    final ModelRoute? fallbackRoute = routeCandidates.length > 1 &&
            routeCandidates.last.provider.id != provider.id &&
            runtime.auth.isAllowed(_story.id, routeCandidates.last.provider.id, DataCategory.chat)
        ? routeCandidates.last
        : null;
    Map<String, Object?>? traceExtra;
    AppException? lastStreamError;
    final int maxAttempts = fallbackRoute == null ? 1 : 2;
    // True once the model stream was fully consumed (or errored). If the
    // listener cancels before that — the stop button — the finally block aborts
    // the HTTP call so a stopped turn stops billing tokens, and records the
    // turn as cancelled instead of leaving it stuck in `drafting`.
    bool streamSettled = false;

    for (int attempt = 0; attempt < maxAttempts; attempt += 1) {
      final bool isFallback = attempt > 0;
      GenerationRequest attemptRequest = prepped.generation;
      if (isFallback) {
        final ModelRoute route = fallbackRoute!;
        final ProviderProfile fb = route.provider;
        try {
          runtime.auth.assertAllowed(
            storyId: _story.id,
            providerId: fb.id,
            category: DataCategory.chat,
          );
        } on Object catch (e) {
          log.warn('session', 'fallback provider not allowed: $e');
          break;
        }
        runtime.auth.record(
          id: runtime.newId(),
          storyId: _story.id,
          providerId: fb.id,
          category: DataCategory.chat,
          destination: sanitizeDestination(fb.baseUrl),
          model: route.model,
          estimatedTokens: prepped.prompt.trace.totalInputTokens,
          at: runtime.clock.nowUtc(),
        );
        attemptRequest = runtime.modelRouter.buildRequest(
          route: route,
          messages: prepped.generation.messages,
          maxTokens: prepped.generation.maxTokens,
          stream: _story.settings.streamingEnabled && fb.capabilities.streaming,
          temperature: prepped.generation.temperature,
          topP: prepped.generation.topP,
          stop: prepped.generation.stop,
          frequencyPenalty: prepped.generation.frequencyPenalty ?? 0,
          presencePenalty: prepped.generation.presencePenalty ?? 0,
          minP: prepped.generation.minP ?? 0,
        );
        adapter = runtime.textAdapter(fb);
        _activeAdapter = adapter;
        usage = null;
        finish = '';
        firstVisibleAt = null;
        traceExtra = <String, Object?>{
          'fallback': <String, Object?>{
            'providerId': fb.id,
            'providerName': fb.name,
            'model': route.model,
            'reason': lastStreamError?.kind.name ?? 'primary_failed',
          },
        };
        log.info(
            'session', 'fallback to ${fb.name}/${route.model} after ${lastStreamError?.kind.name}');
        yield const TurnStageEvent(TurnStage.generating);
      }
      streamSettled = false;
      try {
        await for (final GenerationChunk chunk in adapter.stream(attemptRequest)) {
          if (isCancelled()) {
            throw AppException(FailureKind.cancelled, 'cancelled by user');
          }
          if (chunk.delta.isNotEmpty) {
            prose.write(chunk.delta);
            final String visible = display.push(chunk.delta);
            if (visible.isNotEmpty) {
              firstVisibleAt ??= runtime.clock.nowUtc();
              yield TurnDelta(visible);
            }
          }
          if (chunk.reasoningDelta.isNotEmpty) {
            reasoning.write(chunk.reasoningDelta);
            yield TurnReasoningDelta(chunk.reasoningDelta);
          }
          if (chunk.usage != null) usage = chunk.usage;
          if (chunk.finishReason != null) finish = chunk.finishReason!;
        }
        streamSettled = true;
        break;
      } on AppException catch (e) {
        streamSettled = true;
        if (isCancelled() || e.kind == FailureKind.cancelled) {
          _cancelTurn(turn);
          yield TurnFailed(
            e.kind == FailureKind.cancelled
                ? e
                : AppException(FailureKind.cancelled, 'cancelled by user'),
            turn: turn.copyWith(status: TurnStatus.cancelled),
          );
          return;
        }
        final bool canRetry = !isFallback &&
            e.kind != FailureKind.cancelled &&
            prose.isEmpty &&
            reasoning.isEmpty &&
            attempt + 1 < maxAttempts;
        if (canRetry) {
          lastStreamError = e;
          continue;
        }
        _fail(turn, e);
        yield TurnFailed(e, turn: turn);
        return;
      } on Object catch (e, st) {
        streamSettled = true;
        if (isCancelled()) {
          _cancelTurn(turn);
          yield TurnFailed(
            AppException(FailureKind.cancelled, 'cancelled by user'),
            turn: turn.copyWith(status: TurnStatus.cancelled),
          );
          return;
        }
        // Anything that is not an AppException would otherwise escape as a raw
        // stream error and leave the turn stuck in `drafting` forever.
        final AppException wrapped = AppException(
          FailureKind.server,
          '生成失败：$e',
          cause: st,
        );
        final bool canRetry =
            !isFallback && prose.isEmpty && reasoning.isEmpty && attempt + 1 < maxAttempts;
        if (canRetry) {
          lastStreamError = wrapped;
          continue;
        }
        _fail(turn, wrapped);
        yield TurnFailed(wrapped, turn: turn);
        return;
      } finally {
        if (!streamSettled) {
          adapter.cancelCurrent();
          _cancelTurn(turn);
        }
      }
    }
    if (isCancelled()) {
      _cancelTurn(turn);
      yield TurnFailed(
        AppException(FailureKind.cancelled, 'cancelled by user'),
        turn: turn.copyWith(status: TurnStatus.cancelled),
      );
      return;
    }
    if (lastStreamError != null && prose.isEmpty && reasoning.isEmpty) {
      // Fallback was configured but refused/never attempted; fail with the
      // original primary error rather than hanging.
      _fail(turn, lastStreamError);
      yield TurnFailed(lastStreamError, turn: turn);
      return;
    }

    final String raw = prose.toString();
    if (raw.trim().isEmpty) {
      final AppException empty = AppException(
        FailureKind.invalidOutput,
        finish == 'length' ? '模型输出被截断且为空，请调高最大输出或降低上下文' : '模型返回了空内容',
      );
      _fail(turn, empty);
      yield TurnFailed(empty, turn: turn);
      return;
    }

    // Split prose from the machine-readable blocks.
    final String? stateBlock = extractFencedBlock(raw, tag: 'state');
    final String? outlineBlock = extractFencedBlock(raw, tag: 'outline');
    final String? castBlock = extractFencedBlock(raw, tag: 'cast');
    final String cleanProse = cleanNaturalProse(raw);
    final int ttftMs = firstVisibleAt == null
        ? 0
        : math.max(0, firstVisibleAt.difference(turnStartedAt).inMilliseconds);
    final int totalMs =
        math.max(0, runtime.clock.nowUtc().difference(turnStartedAt).inMilliseconds);
    final Map<String, Object?> actionTrace = <String, Object?>{};
    // Parsing lives inside the try below: a malformed block must fail the turn
    // instead of escaping as a raw error.
    try {
      yield const TurnStageEvent(TurnStage.validating);
      final ActionContext actionCtx = ActionContext(
        state: _state,
        prose: cleanProse,
        baseRevision: _state.revision,
        turnId: turn.id,
        cast: _cast,
        personaName: _persona?.name ?? '',
        narratorName: runtime.worlds.narrator(_story.worldId)?.name ?? '',
      );
      // Expert mode hands state/cast extraction to the utility model: the main
      // model only writes prose, so its output never has to carry JSON blocks.
      final StatePatch patch;
      final String? castForProposals;
      if (prepped.utilityProvider == null) {
        final ActionProposal? stateAction = runtime.actionRegistry.parseBlock(
          tag: 'state',
          block: stateBlock,
          ctx: actionCtx,
          turnId: turn.id,
        );
        if (stateBlock != null && stateBlock.trim().isNotEmpty) {
          actionTrace['state'] = _actionSummary(stateAction, fallbackName: 'state.patch');
          if (!_story.settings.allowModelStateWrites ||
              _story.settings.stateWriteMode == StateWriteMode.off) {
            log.info(
              'session',
              'diagnostic: stripped model state block while state writes are off',
            );
          }
        }
        patch = StatePatch.parseModelBlock(
          stateBlock,
          baseRevision: _state.revision,
          turnId: turn.id,
        );
        castForProposals = castBlock;
      } else {
        final ({StatePatch patch, String? castBlock}) extracted =
            await _utilityExtract(cleanProse, turn);
        patch = extracted.patch;
        castForProposals = extracted.castBlock;
        actionTrace['state'] = <String, Object?>{
          'name': 'state.patch',
          'source': 'utility',
          'ok': patch.ops.isNotEmpty,
          'reason': patch.ops.isEmpty ? 'no_ops' : 'accepted',
          'ops': patch.ops.length,
        };
      }
      final ({List<CastProposalDraft> accepted, List<Map<String, Object?>> rejected}) castParsed =
          _parseCastDrafts(castForProposals, cleanProse, turnId: turn.id);
      if (castForProposals != null && castForProposals.trim().isNotEmpty) {
        actionTrace['cast'] = <String, Object?>{
          'name': 'cast.propose',
          'ok': castParsed.accepted.isNotEmpty,
          'accepted':
              castParsed.accepted.map((CastProposalDraft d) => d.name).toList(growable: false),
          'rejected': castParsed.rejected,
          'reason': castParsed.accepted.isNotEmpty
              ? 'accepted'
              : (castParsed.rejected.isNotEmpty
                  ? (castParsed.rejected.first['code'] ?? 'rejected')
                  : 'empty'),
        };
      }
      final Map<String, Object?> traceExtraForCommit = <String, Object?>{
        ...?traceExtra,
        if (actionTrace.isNotEmpty) 'actions': actionTrace,
      };
      if (isCancelled()) {
        _cancelTurn(turn);
        yield TurnFailed(
          AppException(FailureKind.cancelled, 'cancelled by user'),
          turn: turn.copyWith(status: TurnStatus.cancelled),
        );
        return;
      }
      yield const TurnStageEvent(TurnStage.committing);
      final _CommitResult result = _commitReply(
        turn: turn,
        prose: raw,
        patch: patch,
        userConfirmed: false,
        usage: usage,
        estimated: usage == null,
        speaker: speaker,
        reasoning: reasoning.toString(),
        castDrafts: castParsed.accepted,
        ttftMs: ttftMs,
        totalMs: totalMs,
        traceExtra: traceExtraForCommit,
        deferPostCommit: deferPostCommit,
      );
      final Map<String, Object?>? outlineAction =
          _applyOutlineReport(outlineBlock, result.reply.seq);
      Map<String, Object?> fullActions = actionTrace;
      if (outlineAction != null) {
        fullActions = <String, Object?>{...actionTrace, 'outline': outlineAction};
      }
      // Deterministic post-commit critic (zero model calls): stored in the
      // turn trace so diagnostics show what was flagged at commit time.
      final Map<String, Object?> criticTrace = _deterministicCriticTrace(
        prose: result.reply.content,
        speaker: speaker,
        messageId: result.reply.id,
      );
      _patchStoredTurnTrace(turn.id, <String, Object?>{
        if (fullActions.isNotEmpty) 'actions': fullActions,
        'critic': criticTrace,
      });
      final Map<String, Object?> finalTraceExtra = <String, Object?>{
        ...?traceExtra,
        if (fullActions.isNotEmpty) 'actions': fullActions,
        'critic': criticTrace,
      };
      yield TurnCommitted(
        turn: turn.copyWith(
          status: TurnStatus.committed,
          messageIds: <String>[result.reply.id],
          patch: result.patch,
          appliedPatch: result.outcome.appliedPatch,
          promptTokens: usage?.promptTokens ?? 0,
          completionTokens: usage?.completionTokens ?? 0,
          estimated: usage == null,
          ttftMs: ttftMs,
          totalMs: totalMs,
          traceJson: _mergeTraceJson(turn.traceJson, finalTraceExtra),
        ),
        outcome: result.outcome,
        reply: result.reply,
      );
    } on _NeedsConfirmation catch (c) {
      // The prose already landed, so the outline report lands with it.
      final Map<String, Object?>? outlineAction = _applyOutlineReport(outlineBlock, c.reply.seq);
      Map<String, Object?> fullActions = actionTrace;
      if (outlineAction != null) {
        fullActions = <String, Object?>{...actionTrace, 'outline': outlineAction};
      }
      final Map<String, Object?> criticTrace = _deterministicCriticTrace(
        prose: c.reply.content,
        speaker: speaker,
        messageId: c.reply.id,
      );
      _patchStoredTurnTrace(c.turn.id, <String, Object?>{
        if (fullActions.isNotEmpty) 'actions': fullActions,
        'critic': criticTrace,
      });
      final Map<String, Object?> finalTraceExtra = <String, Object?>{
        ...?traceExtra,
        if (fullActions.isNotEmpty) 'actions': fullActions,
        'critic': criticTrace,
      };
      yield TurnAwaitingConfirmation(
        turn: c.turn.copyWith(traceJson: _mergeTraceJson(c.turn.traceJson, finalTraceExtra)),
        reply: c.reply,
      );
    } on AppException catch (e) {
      _fail(turn, e);
      yield TurnFailed(e, turn: turn);
    } on Object catch (e, st) {
      final AppException wrapped = AppException(
        FailureKind.invalidOutput,
        '状态更新无法应用：$e',
        cause: st,
      );
      _fail(turn, wrapped);
      yield TurnFailed(wrapped, turn: turn);
    }
  }

  /// Re-runs generation for the last player line after a failed turn.
  ///
  /// The stored player message is reused instead of inserted again, so a retry
  /// never leaves two identical player bubbles. The line is excluded from the
  /// transcript because the compiler receives it as fresh `playerInput`.
  Stream<TurnEvent> retryLastTurn({String? directorNote}) {
    load();
    final List<Message> tail = runtime.messages.visibleTail(branchId: branch.id, limit: 8);
    final Message? last = tail.firstOrNull;
    if (last == null || last.role != MessageRole.user) {
      return Stream<TurnEvent>.value(
        TurnFailed(AppException(FailureKind.badRequest, '没有可重试的发言：最后一句不是你的输入')),
      );
    }
    return send(
      last.content,
      imagePaths: last.imagePaths,
      persistInput: false,
      excludeMessageId: last.id,
      inputAlreadyFiltered: true,
      directorNote: directorNote,
    );
  }

  /// Commits prose without applying the proposed state patch, then persists
  /// `awaitingConfirmation` for restart-safe review.
  CommitOutcome commitBody({
    required Turn turn,
    String? cleanProse,
    String? prose,
    StatePatch? patch,
    TokenUsage? usage,
    bool estimated = true,
    Character? speaker,
    String reasoning = '',
    List<CastProposalDraft> castDrafts = const <CastProposalDraft>[],
    int ttftMs = 0,
    int totalMs = 0,
  }) =>
      _commitBodyOnlyAndHold(
        turn: turn,
        prose: cleanProse ?? prose ?? '',
        patch: patch ?? turn.patch,
        usage: usage,
        estimated: estimated,
        speaker: speaker,
        reasoning: reasoning,
        castDrafts: castDrafts,
        ttftMs: ttftMs,
        totalMs: totalMs,
      );

  /// Applies all or a subset of a held patch, without touching message prose or
  /// inserting another assistant message.
  Future<CommitOutcome> confirmPatch(
    Turn turn, {
    List<int>? selectedIndices,
    List<Object>? selectedOps,
  }) =>
      resolvePatch(
        turn,
        selectedIndices: selectedIndices,
        selectedOps: selectedOps,
      );

  Future<CommitOutcome> resolvePatch(
    Object? turnOrId, {
    Turn? turn,
    String? turnId,
    List<int>? selectedIndices,
    List<Object>? selectedOps,
  }) async {
    final String id = turn?.id ?? turnId ?? (turnOrId is Turn ? turnOrId.id : turnOrId.toString());
    final Turn? found = runtime.turns.byId(id);
    if (found == null) {
      throw AppException(FailureKind.storage, '待确认回合不存在');
    }
    load();
    if (found.status == TurnStatus.committed) {
      return _outcomeForStored(found);
    }
    if (found.status != TurnStatus.awaitingConfirmation) {
      throw AppException(FailureKind.badRequest, '该回合补丁已处理，不能重复应用');
    }
    final Message? reply =
        found.messageIds.isEmpty ? null : runtime.messages.byId(found.messageIds.last);
    if (reply == null) {
      throw AppException(FailureKind.storage, '这条回合的正文已不存在，无法应用状态变更');
    }

    final List<PatchOp> chosen = <PatchOp>[];
    final Set<int> seen = <int>{};
    void addIndex(int i) {
      if (i >= 0 && i < found.patch.ops.length && seen.add(i)) {
        chosen.add(found.patch.ops[i]);
      }
    }

    if (selectedOps != null) {
      for (final Object item in selectedOps) {
        if (item is int) addIndex(item);
        if (item is PatchOp) chosen.add(item);
      }
    } else if (selectedIndices != null) {
      for (final int i in selectedIndices) {
        addIndex(i);
      }
    } else {
      for (int i = 0; i < found.patch.ops.length; i += 1) {
        addIndex(i);
      }
    }

    if (chosen.isEmpty) {
      final DateTime now = runtime.clock.nowUtc();
      runtime.db.write(() {
        runtime.turns.upsert(found.copyWith(
          status: TurnStatus.committed,
          appliedPatch: false,
          updatedAt: now,
        ));
      });
      return _outcomeForStored(runtime.turns.byId(id)!, state: _state);
    }

    final StatePatch subset = StatePatch(
      ops: chosen,
      baseRevision: _state.revision,
      turnId: found.id,
      source: found.patch.source,
    );
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final DateTime now = runtime.clock.nowUtc();
    final String patchRecordId = runtime.newId();
    final CommitRequest request = CommitRequest(
      turnId: found.id,
      storyId: _story.id,
      branchId: branch.id,
      expectedVersion: current.headVersion,
      requestId: '${found.requestId ?? found.id}:resolve',
      messages: const <Message>[],
      state: _state,
      patch: subset,
      locked: runtime.states.lockedFacts(_story.id),
      prose: reply.content,
      allowModelStateWrites: true,
      stateWriteMode: StateWriteMode.autoCommit,
      userConfirmed: true,
      payloadHash: _hash(<Object?>[
        found.id,
        reply.id,
        current.headVersion,
        for (final PatchOp op in chosen) op.toJson(),
      ]),
    );
    final PrecheckResult checked = precheckCommit(
      request,
      PrecheckInputs(
        branch: current,
        story: runtime.stories.byId(_story.id),
        existingRequestHash: runtime.turns.requestHash(request.requestId),
      ),
      engine: runtime.patchEngine,
    );
    switch (checked) {
      case final PrecheckPass pass:
        final StoryState next =
            pass.applyPatch ? runtime.patchEngine.apply(_state, subset) : _state;
        late final CommitOutcome outcome;
        try {
          outcome = runtime.turns.commit(
            request: request,
            pass: pass,
            nextState: next,
            snapshotId: runtime.newId(),
            patchRecordId: patchRecordId,
            now: now,
            newSnapshotId: runtime.newId,
          );
        } on AppException catch (e) {
          if (e.kind != FailureKind.versionConflict) rethrow;
          final Turn? after = runtime.turns.byId(id);
          if (after?.status == TurnStatus.committed) return _outcomeForStored(after!);
          rethrow;
        }
        runtime.db.write(() {
          runtime.db.db.execute(
            'UPDATE state_snapshots SET seq = ? WHERE branch_id = ? AND version = ?',
            <Object?>[reply.seq, branch.id, outcome.version],
          );
          runtime.db.db.execute(
            'UPDATE message_swipes SET state_snapshot_id = ?, state_patch_id = ?, '
            'patch_id = ?, state_snapshot_seq = ? WHERE message_id = ? AND swipe_index = 0',
            <Object?>[
              runtime.states.snapshotIdAt(branch.id, outcome.version),
              patchRecordId,
              patchRecordId,
              reply.seq,
              reply.id,
            ],
          );
          runtime.turns.upsert(found.copyWith(
            status: TurnStatus.committed,
            messageIds: found.messageIds,
            patch: found.patch,
            appliedPatch: outcome.appliedPatch,
            updatedAt: now,
          ));
        });
        _state = runtime.states.latest(branch.id) ?? next;
        _branch = runtime.stories.branchById(branch.id) ?? current;
        return outcome;
      case PrecheckReplay():
        return _outcomeForStored(runtime.turns.byId(id) ?? found);
      case final PrecheckBlock block:
        throw AppException(
          block.code == PrecheckCode.versionMismatch
              ? FailureKind.versionConflict
              : FailureKind.requestConflict,
          block.message,
        );
    }
  }

  /// Persists a terminal `rejected` status so restart cannot resurrect the card.
  Future<Turn> rejectPatch(Object? turnOrId, {Turn? turn, String? turnId}) async {
    final String id = turn?.id ?? turnId ?? (turnOrId is Turn ? turnOrId.id : turnOrId.toString());
    final Turn? stored = runtime.turns.byId(id);
    if (stored == null) throw AppException(FailureKind.storage, '待确认回合不存在');
    if (stored.status == TurnStatus.rejected) return stored;
    if (stored.status != TurnStatus.awaitingConfirmation) {
      throw AppException(FailureKind.badRequest, '该回合不在待确认状态');
    }
    final Turn rejected = stored.copyWith(
      status: TurnStatus.rejected,
      appliedPatch: false,
      updatedAt: runtime.clock.nowUtc(),
    );
    runtime.turns.upsert(rejected);
    _state = runtime.states.latest(branch.id) ?? _state;
    return rejected;
  }

  CommitOutcome _outcomeForStored(Turn turn, {StoryState? state}) {
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    return CommitOutcome(
      version: current.headVersion,
      appliedPatch: turn.appliedPatch,
      state: state ?? runtime.states.latest(branch.id) ?? _state,
      messageIds: turn.messageIds,
    );
  }

  // ----------------------------------------------------------- cast intake

  ({List<CastProposalDraft> accepted, List<Map<String, Object?>> rejected}) _parseCastDrafts(
    String? block,
    String prose, {
    String? turnId,
  }) {
    if (block == null || block.trim().isEmpty) {
      return (accepted: const <CastProposalDraft>[], rejected: const <Map<String, Object?>>[]);
    }
    if (_story.settings.characterIntakeMode == CharacterIntakeMode.off) {
      return (
        accepted: const <CastProposalDraft>[],
        rejected: <Map<String, Object?>>[
          <String, Object?>{'code': 'intake_off', 'message': 'character intake is off'},
        ],
      );
    }
    final ActionProposal? proposal = runtime.actionRegistry.parseBlock(
      tag: 'cast',
      block: block,
      ctx: ActionContext(
        state: _state,
        prose: prose,
        baseRevision: _state.revision,
        turnId: turnId,
        cast: _cast,
        personaName: _persona?.name ?? '',
        narratorName: runtime.worlds.narrator(_story.worldId)?.name ?? '',
      ),
      turnId: turnId,
    );
    if (proposal == null) {
      return (accepted: const <CastProposalDraft>[], rejected: const <Map<String, Object?>>[]);
    }
    final List<Map<String, Object?>> rejected = <Map<String, Object?>>[];
    for (final ActionIssue issue in proposal.validation.issues) {
      if (!issue.isError) continue;
      rejected.add(<String, Object?>{'code': issue.code, 'message': issue.message});
      log.info('cast', 'proposal rejected (${issue.code}): ${issue.message}');
    }
    final Object? payload = proposal.validation.payload;
    final List<CastProposalDraft> accepted =
        payload is List<CastProposalDraft> ? payload : const <CastProposalDraft>[];
    return (accepted: accepted, rejected: rejected);
  }

  static Map<String, Object?> _actionSummary(
    ActionProposal? proposal, {
    required String fallbackName,
  }) {
    if (proposal == null) {
      return <String, Object?>{'name': fallbackName, 'ok': false, 'reason': 'unregistered'};
    }
    return <String, Object?>{
      'name': proposal.spec.name,
      'ok': proposal.accepted,
      'reason': proposal.traceReason,
      if (proposal.validation.issues.isNotEmpty)
        'issues': <Map<String, Object?>>[
          for (final ActionIssue i in proposal.validation.issues)
            <String, Object?>{
              'severity': i.severity,
              'code': i.code,
              'message': i.message,
            },
        ],
    };
  }

  void _patchStoredTurnTrace(String turnId, Map<String, Object?> extra) {
    final Turn? stored = runtime.turns.byId(turnId);
    if (stored == null) return;
    runtime.turns.upsert(stored.copyWith(traceJson: _mergeTraceJson(stored.traceJson, extra)));
  }

  Map<String, Object?> _deterministicCriticTrace({
    required String prose,
    Character? speaker,
    String? messageId,
  }) {
    try {
      final List<CriticIssue> issues = runtime.critic.deterministicIssues(
        session: this,
        prose: prose,
        speaker: speaker,
        messageId: messageId,
      );
      return <String, Object?>{
        'issues': issues.map((CriticIssue i) => i.toJson()).toList(growable: false),
      };
    } on Object catch (e) {
      log.warn('critic', 'post-commit deterministic critic skipped: $e');
      return const <String, Object?>{'issues': <Object?>[]};
    }
  }

  /// Runs the optional LLM continuity critic for a committed turn and appends
  /// its findings to the stored trace. Called asynchronously after commit by
  /// the play controller; never blocks the turn and never runs by default.
  Future<List<CriticIssue>> reviewOptionalCritic({
    required Turn turn,
    required Message reply,
    Character? speaker,
  }) async {
    if (!_story.settings.enableCritic) return const <CriticIssue>[];
    Map<String, Object?> decoded = const <String, Object?>{};
    final Turn? stored = runtime.turns.byId(turn.id);
    if (stored != null && stored.traceJson.trim().isNotEmpty) {
      try {
        final Object? raw = jsonDecode(stored.traceJson);
        if (raw is Map) {
          decoded = raw.map((Object? k, Object? v) => MapEntry(k.toString(), v));
        }
      } on FormatException {
        decoded = const <String, Object?>{};
      }
    }
    final Map<String, Object?> existingCritic = decoded['critic'] is Map
        ? (decoded['critic']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : <String, Object?>{};
    if (existingCritic['llmChecked'] == true) return const <CriticIssue>[];
    final List<CriticIssue> extra = await runtime.critic.review(
      session: this,
      prose: reply.content,
      speaker: speaker,
      messageId: reply.id,
      includeDeterministic: false,
    );
    final Turn? latest = runtime.turns.byId(turn.id);
    if (latest == null) return extra;
    Map<String, Object?> latestDecoded = decoded;
    if (latest.traceJson != stored?.traceJson && latest.traceJson.trim().isNotEmpty) {
      try {
        final Object? raw = jsonDecode(latest.traceJson);
        if (raw is Map) {
          latestDecoded = raw.map((Object? k, Object? v) => MapEntry(k.toString(), v));
        }
      } on FormatException {
        latestDecoded = decoded;
      }
    }
    final Map<String, Object?> criticMap = latestDecoded['critic'] is Map
        ? (latestDecoded['critic']! as Map).map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : <String, Object?>{};
    final List<Object?> issues =
        criticMap['issues'] is List ? List<Object?>.of(criticMap['issues']! as List) : <Object?>[];
    for (final CriticIssue issue in extra) {
      final bool exists = issues.any((Object? e) =>
          e is Map &&
          e['source'] == issue.source &&
          e['code'] == issue.code &&
          e['message'] == issue.message);
      if (!exists) issues.add(issue.toJson());
    }
    criticMap['issues'] = issues;
    criticMap['llmChecked'] = true;
    runtime.turns.upsert(latest.copyWith(
      traceJson: jsonEncode(<String, Object?>{...latestDecoded, 'critic': criticMap}),
    ));
    return extra;
  }

  /// Pending cast proposals for the active branch, oldest first.
  List<CastProposal> pendingCastProposals() {
    if (_branch == null) load();
    return runtime.castProposals
        .pendingForStory(_story.id)
        .where((CastProposal p) => p.branchId == null || p.branchId == branch.id)
        .toList(growable: false);
  }

  /// Turns a pending proposal into a real [Character]. Re-validates against the
  /// current cast so two pending cards cannot create duplicates.
  Character acceptCastProposal(
    String proposalId, {
    CastProposalDraft? edits,
    bool auto = false,
  }) {
    load();
    final CastProposal? proposal = runtime.castProposals.byId(proposalId);
    if (proposal == null || proposal.storyId != _story.id) {
      throw AppException(FailureKind.storage, '角色提案不存在');
    }
    if (!proposal.isPending) {
      throw AppException(FailureKind.badRequest, '角色提案已经处理过了');
    }
    CastProposalDraft draft = edits ?? proposal.draft;
    final bool hadEvidence = draft.evidence.trim().isNotEmpty;
    if (!hadEvidence) {
      draft = draft.copyWith(evidence: draft.name);
    }
    // Evidence must still appear in the reply the proposal came from; when the
    // message is gone (legacy/restored rows) fall back to the stored evidence.
    final String sourceProse = !hadEvidence || proposal.messageId == null
        ? draft.evidence
        : (runtime.messages.byId(proposal.messageId!)?.content ?? draft.evidence);
    final CastValidationResult check = CastProposalValidator.validate(
      <CastProposalDraft>[draft],
      cast: _cast,
      prose: sourceProse,
      personaName: _persona?.name ?? '',
      narratorName: runtime.worlds.narrator(_story.worldId)?.name ?? '',
    );
    if (check.accepted.isEmpty) {
      final CastProposalRejection? r = check.rejected.firstOrNull;
      throw AppException(
        FailureKind.badRequest,
        r == null ? '角色提案校验失败' : '角色提案被拒绝：${r.message}',
      );
    }
    final CastProposalDraft cleaned = check.accepted.first;
    final DateTime now = runtime.clock.nowUtc();
    final int sortOrder =
        _cast.isEmpty ? 0 : _cast.map((Character c) => c.sortOrder).reduce(math.max) + 1;
    final Character created = Character(
      id: runtime.newId(),
      worldId: _story.worldId,
      name: cleaned.name,
      role: cleaned.role,
      persona: cleaned.persona,
      appearance: cleaned.appearance,
      speechStyle: cleaned.speechStyle,
      background: cleaned.background,
      goals: cleaned.goals,
      aliases: cleaned.aliases,
      importance: cleaned.importance.clamp(1, 5),
      sortOrder: sortOrder,
      extra: <String, Object?>{
        'aiIntake': <String, Object?>{
          'sourceStoryId': _story.id,
          'sourceBranchId': proposal.branchId ?? branch.id,
          'sourceTurnId': proposal.turnId,
          'sourceMessageId': proposal.messageId,
          'evidence': cleaned.evidence,
          'reason': cleaned.reason,
          'auto': auto,
          'acceptedAt': now.toIso8601String(),
        },
      },
    );
    runtime.db.write(() {
      // Re-check inside the write transaction against the latest cast so two
      // pending cards accepted in sequence can never create duplicates.
      final List<Character> freshCast = runtime.worlds.characters(_story.worldId);
      final CastValidationResult recheck = CastProposalValidator.validate(
        <CastProposalDraft>[cleaned],
        cast: freshCast,
        prose: sourceProse,
        personaName: _persona?.name ?? '',
        narratorName: runtime.worlds.narrator(_story.worldId)?.name ?? '',
      );
      if (recheck.accepted.isEmpty) {
        final CastProposalRejection? r = recheck.rejected.firstOrNull;
        throw AppException(
          FailureKind.badRequest,
          r == null ? '角色提案校验失败' : '角色提案被拒绝：${r.message}',
        );
      }
      runtime.worlds.upsertCharacter(created);
      runtime.castProposals.resolve(
        proposal.id,
        CastProposalStatus.accepted,
        characterId: created.id,
        at: now,
      );
    });
    load();
    log.info('cast', 'accepted proposal "${created.name}" as ${created.id}');
    return created;
  }

  void dismissCastProposal(String proposalId) {
    final CastProposal? proposal = runtime.castProposals.byId(proposalId);
    if (proposal == null || !proposal.isPending) return;
    runtime.castProposals.resolve(
      proposalId,
      CastProposalStatus.dismissed,
      at: runtime.clock.nowUtc(),
    );
  }

  void _afterProposalsCommitted(List<CastProposal> proposals) {
    if (_story.settings.characterIntakeMode != CharacterIntakeMode.auto) return;
    for (final CastProposal p in proposals) {
      try {
        acceptCastProposal(p.id, auto: true);
      } on Object catch (e) {
        log.warn('cast', 'auto-accept failed for ${p.draft.name}: $e');
      }
    }
  }

  /// Undo/cleanup: pending proposals from removed turns are dismissed; a
  /// character auto-created by such a turn is deleted only when nothing still
  /// references it (no message, memory or knowledge row).
  void _cleanupCastForTurns(Iterable<String> turnIds, DateTime now) {
    for (final String turnId in turnIds) {
      if (turnId.isEmpty) continue;
      for (final CastProposal p in runtime.castProposals.forTurn(turnId)) {
        if (p.isPending) {
          runtime.castProposals.resolve(p.id, CastProposalStatus.dismissed, at: now);
          continue;
        }
        if (p.status != CastProposalStatus.accepted || p.characterId == null) continue;
        final Character? c = runtime.worlds.characterById(p.characterId!);
        if (c == null) continue;
        final Object? intake = c.extra['aiIntake'];
        final bool autoCreated =
            intake is Map && intake['auto'] == true && intake['sourceTurnId'] == turnId;
        if (!autoCreated) continue;
        final int messages = runtime.db.scalarInt(
          'SELECT count(*) FROM messages WHERE character_id = ? AND deleted = 0',
          <Object?>[c.id],
        );
        final int mem = runtime.db.scalarInt(
          'SELECT count(*) FROM memory_records WHERE character_id = ?',
          <Object?>[c.id],
        );
        final int know = runtime.db.scalarInt(
          'SELECT count(*) FROM knowledge_entries WHERE character_id = ?',
          <Object?>[c.id],
        );
        final int owner = runtime.db.scalarInt(
          "SELECT count(*) FROM memory_records WHERE scope = 'character' AND owner_character_id = ?",
          <Object?>[c.memoryKey],
        );
        if (messages == 0 && mem == 0 && know == 0 && owner == 0) {
          runtime.worlds.deleteCharacter(c.id);
          runtime.castProposals.clearCharacterReference(c.id);
        }
      }
    }
  }

  void _fail(Turn turn, AppException e) {
    final Turn? existing = runtime.turns.byId(turn.id);
    if (existing?.status == TurnStatus.cancelled || e.kind == FailureKind.cancelled) {
      _cancelTurn(turn);
      return;
    }
    runtime.turns.upsert(turn.copyWith(
      status: TurnStatus.failed,
      failureKind: e.kind.name,
      failureMessage: e.message,
      updatedAt: runtime.clock.nowUtc(),
    ));
  }

  /// Outline progress is soft: a malformed report must never fail a turn whose
  /// prose already committed.
  Map<String, Object?>? _applyOutlineReport(String? block, int seq) {
    if (block == null || block.trim().isEmpty) return null;
    try {
      final OutlineReportResult result = runtime.outlineService.applyReport(
        _story.id,
        block,
        seq: seq,
        branchId: branch.id,
      );
      if (result.deferred.isNotEmpty) {
        log.info('outline', 'completion deferred by min-turns gate: ${result.deferred}');
      }
      final String reason = result.appliedAny
          ? 'applied'
          : (result.deferred.isNotEmpty
              ? 'deferred'
              : (result.ignored.isNotEmpty ? 'ignored' : 'empty'));
      return <String, Object?>{
        'name': 'outline.report',
        'ok': result.appliedAny,
        'applied': result.applied,
        'deferred': result.deferred,
        'ignored': result.ignored,
        'reason': reason,
      };
    } on Object catch (e) {
      log.warn('session', 'outline report ignored: $e');
      return <String, Object?>{
        'name': 'outline.report',
        'ok': false,
        'reason': 'invalid_output',
      };
    }
  }

  // ----------------------------------------------------------------- commits

  CommitOutcome _commitBodyOnlyAndHold({
    required Turn turn,
    required String prose,
    required StatePatch patch,
    TokenUsage? usage,
    bool estimated = true,
    Character? speaker,
    String reasoning = '',
    List<CastProposalDraft> castDrafts = const <CastProposalDraft>[],
    int ttftMs = 0,
    int totalMs = 0,
    Map<String, Object?>? traceExtra,
    bool deferPostCommit = false,
  }) {
    final String? beforeSnapshotId = turn.stateBeforeSnapshotId ?? _latestSnapshotIdForBranch();
    final _CommitResult proseOnly = _commitReply(
      turn: turn,
      prose: prose,
      patch: patch,
      userConfirmed: false,
      usage: usage,
      estimated: estimated,
      messagesOnly: true,
      speaker: speaker,
      reasoning: reasoning,
      castDrafts: castDrafts,
      ttftMs: ttftMs,
      totalMs: totalMs,
      traceExtra: traceExtra,
      deferPostCommit: deferPostCommit,
    );
    final Turn waiting = turn.copyWith(
      status: TurnStatus.awaitingConfirmation,
      messageIds: <String>[proseOnly.reply.id],
      patch: patch,
      promptTokens: usage?.promptTokens ?? 0,
      completionTokens: usage?.completionTokens ?? 0,
      estimated: estimated,
      ttftMs: ttftMs,
      totalMs: totalMs,
      traceJson: _mergeTraceJson(turn.traceJson, traceExtra),
      stateBeforeSnapshotId: beforeSnapshotId,
      updatedAt: runtime.clock.nowUtc(),
    );
    runtime.turns.upsert(waiting);
    return CommitOutcome(
      version: proseOnly.outcome.version,
      appliedPatch: false,
      state: proseOnly.outcome.state,
      messageIds: <String>[proseOnly.reply.id],
    );
  }

  _CommitResult _commitReply({
    required Turn turn,
    required String prose,
    required StatePatch patch,
    required bool userConfirmed,
    required TokenUsage? usage,
    required bool estimated,
    bool messagesOnly = false,
    Message? reuseReply,
    Character? speaker,
    int? baseVersionOverride,
    String? requestIdOverride,
    String reasoning = '',
    List<CastProposalDraft> castDrafts = const <CastProposalDraft>[],
    int ttftMs = 0,
    int totalMs = 0,
    Map<String, Object?>? traceExtra,
    bool deferPostCommit = false,
  }) {
    final DateTime now = runtime.clock.nowUtc();
    // History stores natural prose, never a UI segment rendering. Segments are
    // display metadata only and are recomputed from that exact text on edit.
    final String cleaned = cleanNaturalProse(prose);
    // P-04: output/prompt/display regex never mutates stored DB content.
    final String rendered = cleaned;
    final int seq = runtime.messages.nextSeq(branch.id);
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final int expectedVersion = baseVersionOverride ?? turn.baseVersion;

    final List<NarrativeSegment> segments = _segmentReply(sanitizeProse(prose), speaker);
    final String content = rendered;

    final Message reply = reuseReply ??
        Message(
          id: runtime.newId(),
          storyId: _story.id,
          branchId: branch.id,
          seq: seq,
          role: speaker == null ? MessageRole.narrator : MessageRole.character,
          kind: MessageKind.text,
          content: content,
          characterId: speaker?.id,
          version: current.headVersion,
          turnId: turn.id,
          createdAt: now,
          segments: segments,
          reasoning: reasoning,
          meta: const <String, Object?>{'rawProseAvailable': true},
        );

    final StorySettings s = _story.settings;
    final List<CastProposal> proposals = reuseReply == null &&
            castDrafts.isNotEmpty &&
            s.characterIntakeMode != CharacterIntakeMode.off
        ? <CastProposal>[
            for (final CastProposalDraft draft in castDrafts)
              CastProposal(
                id: runtime.newId(),
                storyId: _story.id,
                branchId: branch.id,
                turnId: turn.id,
                messageId: reply.id,
                draft: draft,
                createdAt: now,
              ),
          ]
        : const <CastProposal>[];
    final StatePatch effective = messagesOnly ? StatePatch.none : patch;
    final String payloadHash = _hash(<Object?>[
      turn.id,
      rendered,
      effective.ops.map((PatchOp op) => op.toJson()).toList(),
      expectedVersion,
    ]);

    final CommitRequest request = CommitRequest(
      turnId: turn.id,
      storyId: _story.id,
      branchId: branch.id,
      expectedVersion: expectedVersion,
      requestId: requestIdOverride ?? turn.requestId ?? turn.id,
      messages: reuseReply == null ? <Message>[reply] : const <Message>[],
      state: _state,
      patch: effective,
      locked: runtime.states.lockedFacts(_story.id),
      prose: rendered,
      allowModelStateWrites: s.allowModelStateWrites && s.stateWriteMode != StateWriteMode.off,
      stateWriteMode: s.stateWriteMode,
      userConfirmed: userConfirmed || s.stateWriteMode == StateWriteMode.autoCommit,
      payloadHash: payloadHash,
      proposals: proposals,
    );

    final PrecheckResult check = precheckCommit(
      request,
      PrecheckInputs(
        branch: runtime.stories.branchById(branch.id),
        story: runtime.stories.byId(_story.id),
        existingRequestHash: runtime.turns.requestHash(request.requestId),
      ),
      engine: runtime.patchEngine,
    );

    switch (check) {
      case final PrecheckBlock block:
        if (block.code == PrecheckCode.patchNeedsConfirmation) {
          // Prose lands now; the state change waits for the user's tap.
          final Map<String, Object?> confirmExtra = <String, Object?>{
            ...?traceExtra,
            if (block.issues.isNotEmpty)
              'patchValidation': <String, Object?>{
                'issues': <Map<String, Object?>>[
                  for (final PatchIssue issue in block.issues)
                    <String, Object?>{
                      'severity': issue.severity.name,
                      'code': issue.code,
                      'message': issue.message,
                      if (issue.path != null) 'path': issue.path,
                      if (issue.opIndex != null) 'opIndex': issue.opIndex,
                    },
                ],
              },
          };
          final CommitOutcome outcome = _commitBodyOnlyAndHold(
            turn: turn,
            prose: prose,
            patch: patch,
            usage: usage,
            estimated: estimated,
            speaker: speaker,
            reasoning: reasoning,
            castDrafts: castDrafts,
            ttftMs: ttftMs,
            totalMs: totalMs,
            traceExtra: confirmExtra,
            deferPostCommit: deferPostCommit,
          );
          throw _NeedsConfirmation(
            turn.copyWith(
              status: TurnStatus.awaitingConfirmation,
              messageIds: outcome.messageIds,
              patch: patch,
              traceJson: _mergeTraceJson(turn.traceJson, confirmExtra),
              updatedAt: runtime.clock.nowUtc(),
            ),
            runtime.messages.byId(outcome.messageIds.single)!,
          );
        }
        if (block.code == PrecheckCode.nothingToCommit) {
          return _CommitResult(
            outcome: CommitOutcome(
              version: current.headVersion,
              appliedPatch: false,
              state: _state,
              messageIds: const <String>[],
            ),
            reply: reply,
          );
        }
        throw AppException(
          block.code == PrecheckCode.versionMismatch
              ? FailureKind.versionConflict
              : FailureKind.requestConflict,
          block.message,
        );
      case final PrecheckReplay replay:
        throw AppException(
          FailureKind.requestConflict,
          '该请求已提交（版本 ${replay.actualVersion}）',
        );
      case final PrecheckPass pass:
        final StoryState next =
            pass.applyPatch ? runtime.patchEngine.apply(_state, effective) : _state;
        // Outer transaction (savepoint nesting inside TurnDao) binds persistent
        // macro setvar mutations, progress_events inverse log and snapshots to
        // the exact commit that persists this assistant message. Cancelled or
        // failed turns never enter here and leave branch_variables untouched.
        final CommitOutcome outcome = runtime.db.write(() {
          final CommitOutcome committed = runtime.turns.commit(
            request: request,
            pass: pass,
            nextState: next,
            snapshotId: runtime.newId(),
            patchRecordId: runtime.newId(),
            now: now,
            newSnapshotId: runtime.newId,
          );
          _applyTurnVariableMutations(
            turn: turn,
            branchId: branch.id,
            replySeq: reply.seq,
            version: committed.version,
            now: now,
          );
          return committed;
        });
        runtime.turns.upsert(turn.copyWith(
          status: TurnStatus.committed,
          messageIds: reuseReply == null ? <String>[reply.id] : <String>[reply.id],
          promptTokens: usage?.promptTokens ?? 0,
          completionTokens: usage?.completionTokens ?? 0,
          ttftMs: ttftMs,
          totalMs: totalMs,
          estimated: estimated,
          traceJson: _mergeTraceJson(turn.traceJson, traceExtra),
          patch: effective,
          appliedPatch: pass.applyPatch,
          updatedAt: now,
        ));
        _state = next;
        _branch = runtime.stories.branchById(branch.id);
        _recordFirstSwipe(reply, segments, pass.applyPatch ? outcome.version : null, now,
            variableMutations: _turnPersistentMutations(turn));
        if (proposals.isNotEmpty) {
          _afterProposalsCommitted(proposals);
        }
        // Standalone sessions keep the historical immediate exchange behavior.
        // Group speakers pass deferPostCommit so the whole-beat coordinator
        // writes one combined exchange instead of one per speaker.
        if (!deferPostCommit) {
          try {
            final List<Message> exchange = <Message>[];
            final String? playerId = turn.playerMessageId;
            if (playerId != null) {
              final Message? player = runtime.messages.byId(playerId);
              if (player != null) exchange.add(player);
            }
            if (reply.content.trim().isNotEmpty) exchange.add(reply);
            if (exchange.isNotEmpty) {
              MemoryService(runtime).noteExchange(
                session: this,
                messages: exchange,
                turnId: turn.id,
              );
            }
          } on Object catch (e) {
            log.warn('memory', 'noteExchange failed after commit: $e');
          }
        }
        return _CommitResult(outcome: outcome, reply: reply, patch: effective);
    }
  }

  /// Pins a message's text as story canon (optionally also a shared character
  /// memory). Exposed for the message action sheet.
  MemoryRecord pinMessageAsCanon(
    String messageId, {
    String? content,
    String? conflictKey,
    String? sharedOwnerKey,
    String? sharedOwnerName,
  }) {
    final Message? message = runtime.messages.byId(messageId);
    if (message == null) throw AppException(FailureKind.storage, '消息不存在');
    final MemoryRecord record = MemoryService(runtime).pinCanonFromMessage(
      message,
      content: content,
      conflictKey: conflictKey,
      sharedOwnerKey: sharedOwnerKey,
      sharedOwnerName: sharedOwnerName,
    );
    log.info('memory', 'pinned canon from seq ${message.seq} (#${record.id})');
    return record;
  }

  void unpinMemory(String memoryId) => MemoryService(runtime).unpinCanon(memoryId);

  /// Slot 0 of the swipe list always mirrors what the turn committed, so the
  /// reader can offer `1 / N` on every assistant message. Kept outside the
  /// commit transaction on purpose: a crash in between costs a re-write of the
  /// mirror, never a half-committed turn.
  void _recordFirstSwipe(Message reply, List<NarrativeSegment> segments, int? version, DateTime now,
      {List<MacroMutation> variableMutations = const <MacroMutation>[]}) {
    if (reply.isPlayer) return;
    runtime.db.write(() {
      if (runtime.swipes.count(reply.id) > 0) return;
      final String? snapshotId =
          version == null ? null : runtime.states.snapshotIdAt(reply.branchId, version);
      runtime.swipes.insert(
        MessageSwipe(
          id: runtime.newId(),
          messageId: reply.id,
          branchId: reply.branchId,
          swipeIndex: 0,
          content: reply.content,
          segments: segments,
          reasoning: reply.reasoning,
          stateSnapshotId: snapshotId,
          stateSnapshotSeq: version == null ? null : reply.seq,
          meta: <String, Object?>{
            'rawProseAvailable': true,
            ...reply.meta,
            if (variableMutations.isNotEmpty)
              'variableMutations':
                  variableMutations.map((MacroMutation m) => m.toJson()).toList(growable: false),
          },
          turnId: reply.turnId,
          createdAt: now,
        ),
      );
    });
  }

  /// Splits freshly generated prose into narration and dialogue runs.
  List<NarrativeSegment> _segmentReply(String rendered, Character? speaker) {
    final SegmentParser parser = SegmentParser(
      knownSpeakers: <String>[for (final Character c in _cast) c.name],
      defaultSpeaker: speaker?.name,
    );
    final SegmentParseResult result = parser.parse(
      rendered,
      speakerIds: <String, String>{for (final Character c in _cast) c.name: c.id},
    );
    return result.segments;
  }

  // ----------------------------------------------------------------- swipes

  /// Candidate versions of one assistant message, oldest slot first.
  List<MessageSwipe> swipesOf(String messageId) => runtime.swipes.forMessage(messageId);

  /// Switches which candidate is on screen *and* moves the branch's world state
  /// to the snapshot that candidate implies.
  ///
  /// This is the invariant the 0.2.0 spec calls out: what the reader sees must
  /// equal what the world is. The switch therefore bumps the branch head under
  /// CAS, writes a fresh snapshot for the new head (same seq, reason `swipe`),
  /// and marks every derived artifact after that seq stale.
  Future<void> activateSwipe(String messageId, int index) => swipeTo(messageId, index);

  Future<void> swipeTo(String messageId, int index) async {
    load();
    final Message? message = runtime.messages.byId(messageId);
    if (message == null) throw AppException(FailureKind.storage, '消息不存在');
    if (message.branchId != branch.id) {
      throw AppException(FailureKind.badRequest, '只能切换当前分支的候选版本');
    }
    if (message.activeSwipeIndex == index) return;
    final List<MessageSwipe> options = runtime.swipes.forMessage(messageId);
    if (index < 0 || index >= options.length) {
      throw AppException(FailureKind.badRequest, '候选版本不存在：$index');
    }
    final MessageSwipe target = options[index];
    final StoryState? targetState =
        target.stateSnapshotId == null ? null : runtime.states.byId(target.stateSnapshotId!);
    final int expected = branch.headVersion;
    final String branchId = branch.id;
    final DateTime now = runtime.clock.nowUtc();

    runtime.db.write(() {
      int head = expected;
      if (targetState != null) {
        runtime.db.db.execute(
          'UPDATE branches SET head_version = head_version + 1 WHERE id = ? AND head_version = ?',
          <Object?>[branchId, expected],
        );
        if (runtime.db.db.updatedRows != 1) {
          throw AppException(FailureKind.versionConflict, '分支已在别处前进，请重新加载后再切换');
        }
        head = expected + 1;
        runtime.states.insertSnapshot(
          id: runtime.newId(),
          storyId: _story.id,
          branchId: branchId,
          version: head,
          seq: message.seq,
          state: targetState.withRevision(head),
          createdAt: now,
          reason: 'swipe',
          turnId: target.turnId,
        );
      }
      runtime.messages.setActiveSwipe(
        messageId: messageId,
        index: index,
        content: target.content,
        segments: target.segments,
        reasoning: target.reasoning,
        edited: message.edited,
      );
      runtime.db.db.execute(
        'UPDATE messages SET meta = ? WHERE id = ?',
        <Object?>[
          jsonEncode(<String, Object?>{
            ...target.meta,
            'rawProseAvailable': target.rawProseAvailable,
          }),
          messageId,
        ],
      );
      final Map<String, Object?> baseVars =
          runtime.progress.variableSnapshotAt(branchId, message.seq - 1) ??
              Map<String, Object?>.of(runtime.progress.variables(branchId));
      // Apply the selected swipe candidate's own setvar mutations on top of the
      // pre-turn anchor so two candidates with different presets never leak vars.
      final Map<String, Object?> candidateVars = Map<String, Object?>.of(baseVars);
      for (final Map<String, Object?> m in _macroMutationMaps(target.meta['variableMutations'])) {
        if (m['persistent'] == false) continue;
        candidateVars['${m['name']}'] = '${m['value'] ?? ''}';
      }
      runtime.progress.writeVariables(branchId, candidateVars, now);
      runtime.castProposals.dismissInvalidEvidence(
        _story.id,
        branchId,
        target.content,
        now,
        messageId: messageId,
      );
      runtime.memory.invalidateRangeInBranch(_story.id, branchId, message.seq);
      // The reply at this seq is being replaced: any outline node it completed
      // may no longer hold in the new variant.
      runtime.outlines.resetCompletedFrom(_story.id, message.seq);
      // Old re-stamps for this seq are now unreachable; drop them so the
      // snapshot table does not grow without bound on swipe-heavy stories.
      runtime.states.pruneSuperseded(branchId);
    });
    load();
    log.info('session', 'swipe ${message.seq} -> $index (head $expected -> ${branch.headVersion})');
  }

  /// Re-points one message's candidate slot at new prose without regenerating.
  ///
  /// Used by the per-block editor after a human rewrites a segment: the text of
  /// the active slot is patched in place so the swipe strip keeps working.
  void updateActiveSwipe({
    required String messageId,
    required String content,
    required List<NarrativeSegment> segments,
  }) {
    final Message? message = runtime.messages.byId(messageId);
    if (message == null) throw AppException(FailureKind.storage, '消息不存在');
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      // A block edit is an edit: without the revision row the history is a dead
      // end and `edited` would be a flag with nothing behind it.
      if (content != message.content) {
        runtime.messages.insertRevision(
          MessageRevision(
            id: runtime.newId(),
            messageId: messageId,
            content: message.content,
            reason: 'segment edit',
            editedBy: RevisionAuthor.user,
            createdAt: now,
          ),
        );
      }
      runtime.messages.setActiveSwipe(
        messageId: messageId,
        index: message.activeSwipeIndex,
        content: content,
        segments: segments,
        reasoning: message.reasoning,
        edited: true,
      );
      runtime.castProposals.dismissInvalidEvidence(
        _story.id,
        message.branchId,
        content,
        now,
        messageId: messageId,
      );
      runtime.memory.invalidateRangeInBranch(_story.id, message.branchId, message.seq);
    });
  }

  /// Generates one more candidate for [messageId] and stores it as a new swipe.
  ///
  /// The variant is generated from the transcript *before* that message, so it
  /// is a genuine alternative to what the model wrote back then, not a
  /// continuation of it. It is deliberately not activated: the reader picks it
  /// with [swipeTo], which is also what moves the world state.
  ///
  /// The candidate's state snapshot is written with version 0 so it can never be
  /// mistaken for the branch head by `states.latest()`; [swipeTo] re-stamps the
  /// revision when it actually promotes the variant.
  Future<MessageSwipe> regenerateSwipe(
    String messageId, {
    String? directorNote,
    String? regenerateNote,
    bool? stream,
    TurnRunGuard? runGuard,
    void Function(String delta)? onDelta,
    bool? autoSwitch,
  }) async {
    load();
    final Message? target = runtime.messages.byId(messageId);
    if (target == null) throw AppException(FailureKind.storage, '消息不存在');
    if (target.branchId != branch.id) {
      throw AppException(FailureKind.badRequest, '只能对当前分支的回复再生成');
    }
    if (target.isPlayer) {
      throw AppException(FailureKind.badRequest, '只能对角色或旁白的回复再生成');
    }
    final DateTime now = runtime.clock.nowUtc();
    final int swipeEpoch = _activeEpoch;
    bool isCancelled() => swipeEpoch != _activeEpoch || (runGuard?.isCancelled ?? false);
    final String effectiveDirectorNote = <String>[
      if (directorNote != null && directorNote.trim().isNotEmpty) directorNote.trim(),
      if (regenerateNote != null && regenerateNote.trim().isNotEmpty) regenerateNote.trim(),
    ].join('\n');
    final ProviderProfile provider = runtime.requireTextProvider(_story.settings);
    runtime.auth.assertAllowed(
      storyId: _story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );

    final int effectiveBudget = SamplingPlan.resolveContextBudget(
      _story.settings,
      providerContextWindow: provider.contextWindow,
    );
    // Context is the branch as it stood right before this reply.
    final int baseSeq = target.seq - 1;
    final StoryState baseState =
        (baseSeq >= 1 ? runtime.states.atSeq(branch.id, baseSeq) : null) ?? _state;
    final List<Message> transcript = baseSeq < 1
        ? const <Message>[]
        : runtime.messages.between(
            branchId: branch.id,
            fromSeq: math.max(1, baseSeq - (_transcriptWindow(effectiveBudget) - 1)),
            toSeq: baseSeq,
          );
    final String playerInput =
        transcript.lastWhereOrNull((Message m) => m.role == MessageRole.user)?.content ??
            transcript.lastOrNull?.content ??
            '';
    final Character? speaker = target.characterId == null
        ? null
        : _cast.where((Character c) => c.id == target.characterId).firstOrNull;
    final ProviderProfile? utilityProvider = _resolveUtilityProvider(_story.settings);
    // Compile against what the provider can actually hold: honour its context
    // window and reserve at least the reply limit so a large max_tokens cannot
    // squeeze the prompt out or overrun the model window.
    final StorySettings bounded = _story.settings.copyWith(
      maxContextTokens: effectiveBudget,
      reservedOutputTokens: SamplingPlan.effectiveReservedOutputTokens(_story.settings),
      allowModelStateWrites: utilityProvider == null &&
          _story.settings.allowModelStateWrites &&
          _story.settings.stateWriteMode != StateWriteMode.off,
      characterIntakeMode:
          utilityProvider == null ? _story.settings.characterIntakeMode : CharacterIntakeMode.off,
    );
    final SamplingPlan sampling = SamplingPlan.resolve(
      settings: _story.settings,
      caps: provider.capabilities,
    );
    final Character? narrator = _story.settings.narratorCharacterId == null
        ? runtime.worlds.narrator(_story.worldId)
        : runtime.worlds.characterById(_story.settings.narratorCharacterId!);
    final ({
      List<MemoryRecord> memories,
      List<MemoryRecord> shared,
      List<MemoryTraceCandidate> diagnostics
    }) gathered = _gatherMemories(
      speaker: speaker,
      // Context is the branch *before* this reply, so memories that cover the
      // reply being replaced must not leak into its alternative.
      currentSeq: baseSeq,
      transcript: transcript,
      playerInput: playerInput,
      limit: _story.settings.memoryRecallLimit,
    );
    final List<LoreEntry> lore = runtime.worlds.lore(
      _story.worldId,
      storyId: _story.id,
      onlyEnabled: true,
    );
    final String threadsDigest = runtime.narrative.digest(_story.id, target.seq);
    final String outlineDigest = runtime.outlineService.digest(_story.id, branchId: branch.id);
    final int replyCount = runtime.messages.replyCountInBranch(branch.id);
    final StyleProfile? style = _resolveStyle();
    final List<PromptNote> pluginNotes = _pluginPromptNotes(playerInput);
    final String? repetitionNote = _repetitionNote(transcript);
    final List<KnowledgeEntry> knowledge = _speakerKnowledge(speaker);
    final Preset? activePreset = _resolveActivePreset(_story.settings);
    final CharacterPromptFields? cardFields =
        _primaryCardPromptFields(speaker: speaker, settings: _story.settings);

    CompiledPrompt build(StorySettings settings) => runtime.compiler.compile(CompileRequest(
          story: _story.copyWith(settings: settings),
          world: world,
          characters: _cast,
          persona: _persona,
          state: baseState,
          transcript: transcript,
          playerInput: playerInput,
          lore: lore,
          memories: gathered.memories,
          sharedMemories: gathered.shared,
          threadsDigest: threadsDigest,
          outlineDigest: outlineDigest,
          storyReplyCount: replyCount,
          style: style,
          narrator: narrator,
          nextSeq: target.seq,
          activeSpeaker: speaker,
          presetPlan: activePreset == null
              ? null
              : PresetPromptPlan.fromPreset(
                  activePreset,
                  authorNoteRole: settings.authorNoteRole,
                ),
          primaryCard: cardFields,
          disabledPresetBlockIds: _temporaryDisabledPresetIds,
          branchVariables: runtime.progress.variables(branch.id),
          macroSeed: macroSeedFor(
            _story.id,
            branch.id,
            target.seq,
            reroll: _intVal(_story.settings.extraSettings['macroSeedReroll'], 0),
          ),
          promptRegexRules: _story.settings.regexEnabled
              ? runtime.regexes.forStory(_story.id)
              : const <RegexRule>[],
          loreRegexRules: _story.settings.regexEnabled
              ? runtime.regexes.forStory(_story.id)
              : const <RegexRule>[],
          loreIgnoreProbabilityIds: _temporaryIgnoreLoreProbabilityIds,
          providerNativePrefill:
              provider.capabilities.prefixCompletion || provider.kind == ProviderKind.anthropic,
          extraSystemNotes: <String>[
            if (activePreset == null && settings.promptMode == PromptMode.asterEnhanced)
              ..._legacyCardDirectiveNotes(speaker: speaker),
            if (repetitionNote != null) repetitionNote,
          ],
          promptNotes: pluginNotes,
          knowledge: knowledge,
          awayCharacterIds: _story.settings.awayCharacterIds.toSet(),
          memoryDiagnostics: gathered.diagnostics,
          directorNote: effectiveDirectorNote.isEmpty ? null : effectiveDirectorNote,
          now: now,
        ));

    final CompiledPrompt compiled = _compileWithDegrade(
      bounded: bounded,
      provider: provider,
      build: build,
      sampling: sampling,
    );

    final int estimate = compiled.trace.totalInputTokens;
    _assertFitsWindow(provider, estimate, sampling);
    runtime.auth.record(
      id: runtime.newId(),
      storyId: _story.id,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: sanitizeDestination(provider.baseUrl),
      model: _story.settings.modelId ?? provider.defaultModel,
      estimatedTokens: estimate,
      at: now,
    );

    final bool useStream =
        (stream ?? _story.settings.streamingEnabled) && provider.capabilities.streaming;
    final GenerationRequest request = GenerationRequest(
      model: _story.settings.modelId ?? provider.defaultModel,
      messages: compiled.messages
          .map((PromptMessage m) => ChatMessage(m.role, m.content, name: m.name))
          .toList(growable: false),
      temperature: sampling.temperature,
      topP: sampling.topP,
      maxTokens: sampling.maxTokens,
      stream: useStream,
      stop: sampling.stopSequences,
      frequencyPenalty: sampling.frequencyPenalty,
      presencePenalty: sampling.presencePenalty,
      minP: sampling.minP,
      extraBody: _story.settings.extraBody,
      reasoningEffort: _story.settings.reasoningEffort,
    );
    final Turn swipeTurn = Turn(
      id: runtime.newId(),
      storyId: _story.id,
      branchId: branch.id,
      baseVersion: branch.headVersion,
      requestId: 'swipe:${runtime.newId()}',
      status: TurnStatus.drafting,
      stateBeforeSnapshotId: _latestSnapshotIdForBranch(),
      traceJson: jsonEncode(<String, Object?>{
        'generationKind': 'swipe',
        'targetMessageId': target.id,
      }),
      createdAt: now,
      updatedAt: now,
    );
    runtime.turns.upsert(swipeTurn);
    _activeTurn = swipeTurn;

    final String rawText;
    final String reasoningText;
    try {
      final TextAdapter adapter = runtime.textAdapter(provider);
      _activeAdapter = adapter;
      final StringBuffer rawBuffer = StringBuffer();
      final StringBuffer reasoningBuffer = StringBuffer();
      if (useStream) {
        final StreamSanitizer display = StreamSanitizer();
        await for (final GenerationChunk chunk in adapter.stream(request)) {
          if (isCancelled()) {
            throw AppException(FailureKind.cancelled, 'swipe cancelled');
          }
          rawBuffer.write(chunk.delta);
          reasoningBuffer.write(chunk.reasoningDelta);
          final String visible = display.push(chunk.delta);
          if (visible.isNotEmpty) onDelta?.call(visible);
        }
        final String tail = display.flush();
        if (tail.isNotEmpty) onDelta?.call(tail);
      } else {
        final GenerationResult result = await adapter.complete(request);
        rawBuffer.write(result.text);
        onDelta?.call(result.text);
      }
      if (isCancelled()) throw AppException(FailureKind.cancelled, 'swipe cancelled');
      rawText = rawBuffer.toString();
      reasoningText = reasoningBuffer.toString();
    } on Object catch (e) {
      if (isCancelled() || (e is AppException && e.kind == FailureKind.cancelled)) {
        _cancelTurn(swipeTurn);
        throw AppException(FailureKind.cancelled, '重刷已取消', cause: e);
      }
      final AppException error =
          e is AppException ? e : AppException(FailureKind.server, '重刷失败：$e', cause: e);
      _fail(swipeTurn, error);
      rethrow;
    }

    final String cleaned = cleanNaturalProse(rawText);
    if (cleaned.trim().isEmpty) {
      final AppException error = AppException(FailureKind.invalidOutput, '模型这次没有返回正文，换个说法或重试');
      _fail(swipeTurn, error);
      throw error;
    }
    // Swipe candidates also store verbatim natural prose.
    final String rendered = cleaned;
    final List<NarrativeSegment> segments = _segmentReply(sanitizeProse(rawText), speaker);
    final String content = rendered;

    StatePatch patch = StatePatch.none;
    StoryState? candidateState;
    try {
      final String? block = extractFencedBlock(rawText, tag: 'state');
      patch = StatePatch.parseModelBlock(
        block,
        baseRevision: baseState.revision,
        turnId: target.turnId,
      );
      if (patch.ops.isNotEmpty) {
        final PatchValidation check =
            runtime.patchEngine.validate(baseState, patch, prose: rendered);
        if (check.ok) {
          candidateState = runtime.patchEngine.apply(baseState, patch);
        } else {
          log.warn('session',
              'swipe patch rejected: ${check.errors.map((PatchIssue i) => i.code).join(',')}');
        }
      }
    } on Object catch (e) {
      log.warn('session', 'swipe patch unparsable: $e');
    }

    if (isCancelled()) {
      _cancelTurn(swipeTurn);
      throw AppException(FailureKind.cancelled, '重刷已取消');
    }
    final String swipeId = runtime.newId();
    String? snapshotId;
    late final MessageSwipe inserted;
    runtime.db.write(() {
      final StoryState? next = candidateState;
      if (next != null) {
        snapshotId = runtime.newId();
        runtime.states.insertSnapshot(
          id: snapshotId!,
          storyId: _story.id,
          branchId: branch.id,
          version: 0,
          seq: target.seq,
          state: next,
          reason: 'swipe-candidate',
          createdAt: now,
          turnId: swipeTurn.id,
        );
      }
      inserted = MessageSwipe(
        id: swipeId,
        messageId: target.id,
        branchId: branch.id,
        swipeIndex: runtime.swipes.nextIndex(target.id),
        content: content,
        segments: segments,
        reasoning: reasoningText,
        stateSnapshotId: snapshotId,
        stateSnapshotSeq: target.seq,
        turnId: swipeTurn.id,
        meta: <String, Object?>{
          'rawProseAvailable': true,
          if (compiled.macroSnapshot != null &&
              compiled.macroSnapshot!.persistentMutations.isNotEmpty)
            'variableMutations': compiled.macroSnapshot!.persistentMutations
                .map((MacroMutation m) => m.toJson())
                .toList(growable: false),
        },
        createdAt: now,
      );
      runtime.swipes.insert(inserted);
      runtime.turns.upsert(swipeTurn.copyWith(
        status: TurnStatus.committed,
        messageIds: <String>[target.id],
        updatedAt: now,
      ));
    });
    if (_activeTurn?.id == swipeTurn.id) _activeTurn = null;
    if (autoSwitch ?? _story.settings.autoSwitchNewSwipe) {
      await swipeTo(messageId, inserted.swipeIndex);
    }
    log.info('session', 'regenerated swipe for seq ${target.seq}');
    return runtime.swipes.at(target.id, inserted.swipeIndex) ?? inserted;
  }

  // ---------------------------------------------------------------- editing

  /// Revision rows written for [messageId], newest first.
  List<MessageRevision> revisions(String messageId) => runtime.messages.revisions(messageId);

  /// Applies a user-authored edit to one state path (the in-chat status bar).
  ///
  /// User edits are deliberate: they bypass model-only locked facts, bump the
  /// branch head so the new snapshot wins over older versions, and record a
  /// patch row with source `user` for the audit trail. An empty/null value
  /// removes the leaf.
  StoryState setUserStateValue(String path, Object? value) {
    load();
    final String normalized = normalizePath(path);
    final String? pathError = validatePath(normalized);
    if (pathError != null) {
      throw AppException(FailureKind.badRequest, '状态路径无效：$pathError');
    }
    // Character paths resolve through the stable id: an existing legacy
    // name/alias path is preserved, a new one is written canonically.
    final String targetPath = CharacterStateResolver.canonicalizePath(_state, normalized, _cast);
    final bool remove = value == null || (value is String && value.trim().isEmpty);
    final StatePatch patch = StatePatch(
      ops: <PatchOp>[
        PatchOp(
          kind: remove ? PatchKind.remove : PatchKind.set,
          path: targetPath,
          value: remove ? null : canonicalize(value),
          reason: 'user edit via status bar',
          source: PatchSource.user,
        ),
      ],
      baseRevision: _state.revision,
      source: PatchSource.user,
    );
    final PatchValidation check = runtime.patchEngine.validate(
      _state,
      patch,
      source: PatchSource.user,
    );
    if (!check.ok) {
      throw AppException(FailureKind.badRequest, check.errors.first.message);
    }
    final StoryState next = runtime.patchEngine.apply(_state, patch);
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final int expected = current.headVersion;
    final int headSeq = math.max(0, runtime.messages.nextSeq(current.id) - 1);
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      runtime.db.db.execute(
        'UPDATE branches SET head_version = head_version + 1 WHERE id = ? AND head_version = ?',
        <Object?>[current.id, expected],
      );
      if (runtime.db.db.updatedRows != 1) {
        throw AppException(FailureKind.versionConflict, '分支已在别处前进，请重新加载后再编辑状态');
      }
      runtime.states.insertSnapshot(
        id: runtime.newId(),
        storyId: _story.id,
        branchId: current.id,
        version: expected + 1,
        seq: headSeq,
        state: next,
        createdAt: now,
        reason: 'manual',
      );
      runtime.states.recordPatch(
        id: runtime.newId(),
        storyId: _story.id,
        branchId: current.id,
        patch: patch,
        baseRevision: _state.revision,
        resultRevision: next.revision,
        applied: true,
        createdAt: now,
      );
    });
    load();
    return _state;
  }

  /// Includes or excludes one message from future prompts without deleting it.
  ///
  /// The row stays visible in the transcript; only the context compiler skips
  /// it. Derived memory and outline progress after the edit point are marked
  /// stale because the model's next summary will see a different transcript.
  void setMessageIncluded(String messageId, {required bool include}) {
    final Message? original = runtime.messages.byId(messageId);
    if (original == null) throw AppException(FailureKind.storage, '消息不存在');
    runtime.db.write(() {
      runtime.messages.setIncludeInPrompt(messageId, include);
      runtime.memory.invalidateRangeInBranch(_story.id, original.branchId, original.seq);
      runtime.outlines.resetCompletedFrom(_story.id, original.seq);
    });
    load();
  }

  /// Hides one message from the transcript and from future prompts.
  ///
  /// Soft delete deliberately keeps the seq/version bookkeeping intact so the
  /// branch head, snapshots and later messages stay valid; [restoreMessage]
  /// puts it back exactly where it was.
  void deleteMessage(
    String messageId, {
    bool rollbackEffects = false,
    bool includeFollowing = false,
  }) {
    final Message? original = runtime.messages.byId(messageId);
    if (original == null) throw AppException(FailureKind.storage, '消息不存在');
    final DateTime now = runtime.clock.nowUtc();
    final List<Message> targets = includeFollowing
        ? runtime.db
            .query(
              'SELECT * FROM messages WHERE branch_id = ? AND seq >= ? AND deleted = 0 ORDER BY seq',
              <Object?>[original.branchId, original.seq],
            )
            .map(Message.fromRow)
            .toList(growable: false)
        : <Message>[original];
    final Map<String, Object?> undo = _buildEditUndoPayload(
      operation: 'delete',
      summary: 'delete seq ${original.seq}',
      messages: targets,
    );
    runtime.db.write(() {
      runtime.progress.saveEditUndo(
        id: runtime.newId(),
        branchId: original.branchId,
        summary: 'delete seq ${original.seq}',
        payload: undo,
        createdAt: now,
      );
      for (final Message m in targets) {
        runtime.messages.softDelete(m.id);
      }
      final Set<String> turnIds = targets.map((Message m) => m.turnId).whereType<String>().toSet();
      for (final String tid in turnIds) {
        final Turn? t = runtime.turns.byId(tid);
        if (t == null) continue;
        final List<String> surviving = t.messageIds
            .where((String id) => !targets.any((Message m) => m.id == id))
            .toList(growable: false);
        runtime.turns.upsert(t.copyWith(
          messageIds: surviving,
          status: surviving.isEmpty && rollbackEffects ? TurnStatus.cancelled : t.status,
          updatedAt: now,
        ));
      }
      if (rollbackEffects && original.turnId != null) {
        _rollbackTurnEffectsInTransaction(
          original.turnId!,
          replayLaterPatches: false,
          anchorSeq: original.seq - 1,
          now: now,
        );
      }
      runtime.memory.invalidateRangeInBranch(_story.id, original.branchId, original.seq);
      if (includeFollowing) {
        runtime.outlines.resetCompletedFrom(_story.id, original.seq);
      }
      runtime.castProposals.dismissInvalidEvidence(
        _story.id,
        original.branchId,
        '',
        now,
        messageId: messageId,
      );
    });
    load();
  }

  void restoreMessage(String messageId) {
    final Message? original = runtime.messages.byId(messageId);
    if (original == null) throw AppException(FailureKind.storage, '消息不存在');
    runtime.db.write(() {
      runtime.messages.restoreMessage(messageId);
      runtime.memory.invalidateRangeInBranch(_story.id, original.branchId, original.seq);
    });
    load();
  }

  /// Edits a message and invalidates every derived artifact that covered it.
  void editMessage(
    String messageId,
    String newText, {
    bool rollbackState = false,
    bool replayLaterPatches = false,
  }) {
    final Message? original = runtime.messages.byId(messageId);
    if (original == null) throw AppException(FailureKind.storage, '消息不存在');
    final DateTime now = runtime.clock.nowUtc();
    final Map<String, Object?> undo = _buildEditUndoPayload(
      operation: 'edit',
      summary: 'edit seq ${original.seq}',
      messages: <Message>[original],
    );
    runtime.db.write(() {
      runtime.progress.saveEditUndo(
        id: runtime.newId(),
        branchId: original.branchId,
        summary: 'edit seq ${original.seq}',
        payload: undo,
        createdAt: now,
      );
      if (rollbackState && original.turnId != null) {
        _rollbackTurnEffectsInTransaction(
          original.turnId!,
          replayLaterPatches: replayLaterPatches,
          anchorSeq: original.seq - 1,
          now: now,
        );
      }
      final List<NarrativeSegment> nextSegments = _segmentReply(newText, _speakerFor(original));
      final Map<String, Object?> nextMeta = <String, Object?>{
        ...original.meta,
        'rawProseAvailable': original.rawProseAvailable,
      };
      runtime.messages.editContent(
        original,
        newText,
        segments: nextSegments,
        meta: nextMeta,
        revision: MessageRevision(
          id: runtime.newId(),
          messageId: messageId,
          content: original.content,
          reason: 'user edit',
          editedBy: RevisionAuthor.user,
          createdAt: now,
        ),
      );
      runtime.db.db.execute(
        'UPDATE message_swipes SET content = ?, segments = ?, meta = ? '
        'WHERE message_id = ? AND swipe_index = ?',
        <Object?>[
          newText,
          segmentsToJson(nextSegments),
          jsonEncode(nextMeta),
          messageId,
          original.activeSwipeIndex,
        ],
      );
      runtime.memory.invalidateRangeInBranch(_story.id, original.branchId, original.seq);
      runtime.castProposals.dismissInvalidEvidence(
        _story.id,
        original.branchId,
        newText,
        now,
        messageId: messageId,
      );
    });
    load();
  }

  Character? _speakerFor(Message m) =>
      m.characterId == null ? null : runtime.worlds.characterById(m.characterId!);

  MessageEditImpact editImpact(String messageId) {
    final Message? m = runtime.messages.byId(messageId);
    if (m == null) throw AppException(FailureKind.storage, '消息不存在');
    final Turn? t = m.turnId == null ? null : runtime.turns.byId(m.turnId!);
    final int appliedPatches = t == null || !t.appliedPatch ? 0 : t.patch.ops.length;
    final int variableEvents = runtime.progress
        .eventsAfter(m.branchId, m.seq - 1, turnId: m.turnId)
        .where((Map<String, Object?> e) => e['kind'] == 'variable')
        .length;
    final int later = runtime.db.scalarInt(
      'SELECT count(*) FROM messages WHERE branch_id = ? AND seq > ? AND deleted = 0',
      <Object?>[m.branchId, m.seq],
    );
    return MessageEditImpact(
      seq: m.seq,
      appliedPatchOps: appliedPatches,
      variableEvents: variableEvents,
      laterMessages: later,
      hasSideEffects: appliedPatches > 0 || variableEvents > 0,
    );
  }

  /// M1 data-layer rollback API: restores the pre-turn state snapshot and
  /// branch variables, optionally replaying later committed turns via PatchEngine.
  Map<String, int> rollbackEffectsForTurn(
    String turnId, {
    bool replayLaterPatches = false,
    bool restoreVariables = true,
  }) {
    final Turn? turn = runtime.turns.byId(turnId);
    if (turn == null) throw AppException(FailureKind.storage, '回合不存在');
    final Message? last =
        turn.messageIds.isEmpty ? null : runtime.messages.byId(turn.messageIds.last);
    final DateTime now = runtime.clock.nowUtc();
    late int replayed;
    runtime.db.write(() {
      replayed = _rollbackTurnEffectsInTransaction(
        turnId,
        replayLaterPatches: replayLaterPatches,
        anchorSeq: last == null ? 0 : math.max(0, last.seq - 1),
        now: now,
        restoreVariables: restoreVariables,
      );
    });
    load();
    return <String, int>{'replayedTurns': replayed};
  }

  int _rollbackTurnEffectsInTransaction(
    String turnId, {
    required int anchorSeq,
    required DateTime now,
    bool replayLaterPatches = false,
    bool restoreVariables = true,
  }) {
    final Turn? target = runtime.turns.byId(turnId);
    if (target == null) return 0;
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final StoryState? before = target.stateBeforeSnapshotId == null
        ? null
        : runtime.states.byId(target.stateBeforeSnapshotId!);
    final StoryState restored = before ??
        runtime.states.atOrBefore(branch.id, target.baseVersion) ??
        runtime.states.atSeq(branch.id, anchorSeq) ??
        StoryState.empty();
    final int newHead = current.headVersion + 1;
    runtime.db.db.execute(
      'UPDATE branches SET head_version = head_version + 1 WHERE id = ? AND head_version = ?',
      <Object?>[branch.id, current.headVersion],
    );
    if (runtime.db.db.updatedRows != 1) {
      throw AppException(FailureKind.versionConflict, '回滚状态时分叉版本已变化');
    }
    runtime.states.insertSnapshot(
      id: runtime.newId(),
      storyId: _story.id,
      branchId: branch.id,
      version: newHead,
      seq: anchorSeq,
      state: restored,
      reason: 'rollback',
      turnId: target.id,
      createdAt: now,
    );
    int replayed = 0;
    StoryState working = restored;
    if (replayLaterPatches) {
      final List<Map<String, Object?>> laterRows = runtime.db.query(
        'SELECT DISTINCT t.* FROM turns t JOIN messages m ON m.turn_id = t.id '
        'WHERE t.branch_id = ? AND m.seq > ? AND m.deleted = 0 AND t.id <> ? '
        'AND t.applied_patch = 1 ORDER BY m.seq ASC',
        <Object?>[
          branch.id,
          target.messageIds.isEmpty
              ? anchorSeq
              : (runtime.messages.byId(target.messageIds.first)?.seq ?? anchorSeq),
          target.id,
        ],
      );
      for (final Map<String, Object?> row in laterRows) {
        final Turn laterTurn = Turn.fromRow(row);
        for (final Map<String, Object?> patchRow in runtime.states.patchesForTurn(laterTurn.id)) {
          if ((patchRow['applied'] as int? ?? 0) != 1) continue;
          final Object? decoded = jsonDecode(patchRow['ops_json'] as String? ?? '{}');
          final StatePatch p = StatePatch.fromJson(
            decoded is Map
                ? decoded.map((Object? k, Object? v) => MapEntry('$k', v))
                : <String, Object?>{},
            defaultSource: PatchSource.model,
          );
          if (p.ops.isEmpty) continue;
          // Re-validated through PatchEngine so historical model patches never
          // bypass current path/type/lock limits during replay.
          final StatePatch rebased = StatePatch(
            ops: p.ops,
            baseRevision: working.revision,
            turnId: laterTurn.id,
            source: p.source,
          );
          final PatchValidation v = runtime.patchEngine.validate(
            working,
            rebased,
            source: rebased.source,
          );
          if (v.ok) {
            working = runtime.patchEngine.apply(working, rebased);
          }
        }
        replayed += 1;
      }
      if (replayed > 0) {
        final int headAfterReplay = newHead + 1;
        runtime.db.db.execute(
          'UPDATE branches SET head_version = ? WHERE id = ?',
          <Object?>[headAfterReplay, branch.id],
        );
        runtime.states.insertSnapshot(
          id: runtime.newId(),
          storyId: _story.id,
          branchId: branch.id,
          version: headAfterReplay,
          seq: runtime.messages.nextSeq(branch.id) - 1,
          state: working,
          reason: 'rollback-replay',
          turnId: target.id,
          createdAt: now,
        );
      }
    }
    if (restoreVariables) {
      _restoreVariablesAt(branch.id, anchorSeq, now);
    }
    return replayed;
  }

  /// Generic M1 rollback for `progress_events` inverse payloads after an
  /// anchor. Variable events restore current branch values; outline events may
  /// supply `inverse.nodes` rows to upsert and `inverse.removeIds` to remove.
  Map<String, int> rollbackBranchProgress(
    int seqAnchor, {
    bool restoreVariables = true,
  }) {
    int appliedEvents = 0;
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      if (restoreVariables) _restoreVariablesAt(branch.id, seqAnchor, now);
      final List<Map<String, Object?>> events =
          runtime.progress.eventsAfter(branch.id, seqAnchor).reversed.toList(growable: false);
      for (final Map<String, Object?> event in events) {
        if (event['kind'] == 'variable') continue;
        final Object? raw = event['inverse'];
        if (raw is! Map) continue;
        final Map<String, Object?> inverse = raw.map((Object? k, Object? v) => MapEntry('$k', v));
        bool appliedOne = false;
        if (inverse['nodes'] is List) {
          for (final Object? node in inverse['nodes']! as List) {
            if (node is! Map) continue;
            _upsertRowMap('outline_nodes', node.map((Object? k, Object? v) => MapEntry('$k', v)));
          }
          appliedOne = true;
        }
        if (inverse['removeIds'] is List) {
          for (final Object? id in inverse['removeIds']! as List) {
            runtime.db.db.execute(
              'DELETE FROM outline_nodes WHERE id = ? AND story_id = ?',
              <Object?>['$id', _story.id],
            );
          }
          appliedOne = true;
        }
        if (appliedOne) appliedEvents += 1;
      }
    });
    load();
    return <String, int>{'appliedInverseEvents': appliedEvents};
  }

  void _restoreVariablesAt(String branchId, int seqAnchor, DateTime now) {
    final Map<String, Object?>? snap = runtime.progress.variableSnapshotAt(branchId, seqAnchor);
    if (snap != null) {
      runtime.progress.writeVariables(branchId, snap, now);
      return;
    }
    final Map<String, Object?> values =
        Map<String, Object?>.of(runtime.progress.variables(branchId));
    final List<Map<String, Object?>> events =
        runtime.progress.eventsAfter(branchId, seqAnchor, kind: 'variable').reversed.toList();
    for (final Map<String, Object?> e in events) {
      final Object? inverse = e['inverse'];
      if (inverse is! Map) continue;
      final Map<String, Object?> map =
          inverse.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v));
      if (map['set'] is Map || map['remove'] is List) {
        if (map['set'] is Map) {
          for (final MapEntry<Object?, Object?> entry in (map['set']! as Map).entries) {
            values['${entry.key}'] = entry.value;
          }
        }
        if (map['remove'] is List) {
          for (final Object? name in map['remove']! as List) {
            values.remove('$name');
          }
        }
      } else if (map['values'] is Map) {
        for (final MapEntry<Object?, Object?> entry in (map['values']! as Map).entries) {
          values['${entry.key}'] = entry.value;
        }
      } else if (map['name'] != null) {
        final String name = '${map['name']}';
        if (map.containsKey('value')) {
          values[name] = map['value'];
        } else {
          values.remove(name);
        }
      }
    }
    runtime.progress.writeVariables(branchId, values, now);
  }

  Map<String, Object?> _buildEditUndoPayload({
    required String operation,
    required String summary,
    required List<Message> messages,
  }) {
    final Map<String, MessageSwipe> swipes = <String, MessageSwipe>{};
    final Map<String, Turn> turns = <String, Turn>{};
    for (final Message m in messages) {
      for (final MessageSwipe s in runtime.swipes.forMessage(m.id)) {
        swipes[s.id] = s;
      }
      final String? tid = m.turnId;
      if (tid != null) {
        final Turn? t = runtime.turns.byId(tid);
        if (t != null) turns[t.id] = t;
      }
    }
    return <String, Object?>{
      'operation': operation,
      'branchId': branch.id,
      'baseHeadVersion': branch.headVersion,
      'postHeadVersion': branch.headVersion,
      'summary': summary,
      'stateBefore': _state.toJson(),
      'variablesBefore': runtime.progress.variables(branch.id),
      'progressMaxRowId': runtime.db.scalarInt(
        'SELECT COALESCE(MAX(rowid), 0) FROM progress_events WHERE branch_id = ?',
        <Object?>[branch.id],
      ),
      'outline': runtime.outlines.outline(_story.id)?.toRow(),
      'outlineNodes':
          runtime.outlines.nodes(_story.id).map((n) => n.toRow()).toList(growable: false),
      'messages': messages.map((Message m) => m.toRow()).toList(growable: false),
      'swipes': swipes.values.map((MessageSwipe s) => s.toRow()).toList(growable: false),
      'turns': turns.values.map((Turn t) => t.toRow()).toList(growable: false),
    };
  }

  void _upsertRowMap(String table, Map<String, Object?> row) {
    final List<String> columns = row.keys.toList(growable: false);
    final List<String> nonId = columns.where((String c) => c != 'id').toList(growable: false);
    if (row.containsKey('id')) {
      runtime.db.db.execute(
        'UPDATE $table SET ${nonId.map((String c) => '$c = ?').join(', ')} WHERE id = ?',
        <Object?>[for (final String c in nonId) row[c], row['id']],
      );
      if (runtime.db.db.updatedRows > 0) return;
    }
    runtime.db.db.execute(
      'INSERT INTO $table(${columns.join(', ')}) VALUES(${List<String>.filled(columns.length, '?').join(', ')})',
      <Object?>[for (final String c in columns) row[c]],
    );
  }

  /// Reverts the latest edit/delete/undo snapshot with a branch-head CAS guard.
  bool undoLastEdit() {
    load();
    final Map<String, Object?>? entry = runtime.progress.latestEditUndo(branch.id);
    if (entry == null) return false;
    final Map<String, Object?> payload = entry['payload'] is Map
        ? (entry['payload']! as Map).map((Object? k, Object? v) => MapEntry('$k', v))
        : <String, Object?>{};
    final int baseHead = (payload['baseHeadVersion'] as num?)?.toInt() ??
        (payload['postHeadVersion'] as num?)?.toInt() ??
        -1;
    final int postHead = (payload['postHeadVersion'] as num?)?.toInt() ?? baseHead;
    if (branch.headVersion != baseHead && branch.headVersion != postHead) {
      throw AppException(FailureKind.versionConflict, '分支在上次改稿后又有新提交，无法直接撤销改稿');
    }
    final DateTime now = runtime.clock.nowUtc();
    final int nextHead = branch.headVersion + 1;
    runtime.db.write(() {
      runtime.db.db.execute(
        'UPDATE branches SET head_version = head_version + 1 WHERE id = ? AND head_version = ?',
        <Object?>[branch.id, branch.headVersion],
      );
      if (runtime.db.db.updatedRows != 1) {
        throw AppException(FailureKind.versionConflict, '撤销改稿发生冲突');
      }
      for (final Object? raw in (payload['turns'] as List? ?? const <Object?>[])) {
        _upsertRowMap('turns', (raw as Map).map((Object? k, Object? v) => MapEntry('$k', v)));
      }
      for (final Object? raw in (payload['messages'] as List? ?? const <Object?>[])) {
        _upsertRowMap('messages', (raw as Map).map((Object? k, Object? v) => MapEntry('$k', v)));
      }
      for (final Object? raw in (payload['swipes'] as List? ?? const <Object?>[])) {
        _upsertRowMap(
            'message_swipes', (raw as Map).map((Object? k, Object? v) => MapEntry('$k', v)));
      }
      final Object? outlineRaw = payload['outline'];
      if (outlineRaw is Map) {
        _upsertRowMap(
            'story_outlines', outlineRaw.map((Object? k, Object? v) => MapEntry('$k', v)));
      }
      if (payload['outlineNodes'] is List) {
        runtime.db.db.execute('DELETE FROM outline_nodes WHERE story_id = ?', <Object?>[_story.id]);
        for (final Object? raw in payload['outlineNodes']! as List) {
          _upsertRowMap(
              'outline_nodes', (raw as Map).map((Object? k, Object? v) => MapEntry('$k', v)));
        }
      }
      final Object? stateRaw = payload['stateBefore'];
      if (stateRaw is Map) {
        final StoryState state =
            StoryState.fromJson(stateRaw.map((Object? k, Object? v) => MapEntry('$k', v)));
        runtime.states.insertSnapshot(
          id: runtime.newId(),
          storyId: _story.id,
          branchId: branch.id,
          version: nextHead,
          seq: runtime.messages.nextSeq(branch.id) - 1,
          state: state,
          reason: 'edit-undo',
          createdAt: now,
        );
      }
      if (payload['variablesBefore'] is Map) {
        runtime.progress.writeVariables(
          branch.id,
          (payload['variablesBefore']! as Map).map((Object? k, Object? v) => MapEntry('$k', v)),
          now,
        );
      }
      final int maxEventRow = (payload['progressMaxRowId'] as num?)?.toInt() ?? 0;
      runtime.db.db.execute(
        'DELETE FROM progress_events WHERE branch_id = ? AND rowid > ?',
        <Object?>[branch.id, maxEventRow],
      );
      runtime.db.db.execute('DELETE FROM edit_undo_snapshots WHERE id = ?', <Object?>[entry['id']]);
    });
    load();
    return true;
  }

  /// Undoes the newest complete turn (or whole group beat) and rolls back its
  /// applied state snapshot. Returns the removed player text for draft recovery.
  String? undoLastMessage() {
    final List<Message> tail = runtime.messages.visibleTail(branchId: branch.id, limit: 12);
    if (tail.isEmpty) return null;

    final Message last = tail.first;
    final Map<String, Message> removedMap = <String, Message>{last.id: last};
    final Set<String> beatIds = <String>{};
    final Turn? lastTurn = last.turnId == null ? null : runtime.turns.byId(last.turnId!);
    if (lastTurn?.beatId != null) {
      final TurnBeat? beat = runtime.beats.byId(lastTurn!.beatId!);
      for (final TurnBeatItem item in runtime.beats.items(lastTurn.beatId!)) {
        if (item.messageId != null) {
          final Message? m = runtime.messages.byId(item.messageId!);
          if (m != null && !m.deleted) removedMap[m.id] = m;
        }
      }
      if (beat?.userMessageId != null) {
        final Message? m = runtime.messages.byId(beat!.userMessageId!);
        if (m != null && !m.deleted) removedMap[m.id] = m;
      }
      beatIds.add(lastTurn.beatId!);
    } else if (last.turnId != null) {
      for (final Map<String, Object?> row in runtime.db.query(
        'SELECT * FROM messages WHERE branch_id = ? AND turn_id = ? AND deleted = 0',
        <Object?>[branch.id, last.turnId],
      )) {
        final Message m = Message.fromRow(row);
        removedMap[m.id] = m;
      }
      if (lastTurn?.playerMessageId != null) {
        final Message? player = runtime.messages.byId(lastTurn!.playerMessageId!);
        if (player != null && !player.deleted) removedMap[player.id] = player;
      }
    } else if (last.kind != MessageKind.image &&
        last.role != MessageRole.user &&
        tail.length > 1 &&
        tail[1].role == MessageRole.user) {
      removedMap[tail[1].id] = tail[1];
    }

    final List<Message> removed = removedMap.values.toList()
      ..sort((Message a, Message b) => a.seq.compareTo(b.seq));
    final int firstSeq = removed.map((Message m) => m.seq).reduce(math.min);
    final int targetSeq = firstSeq - 1;
    final List<Message> rowsFromFirst = runtime.db
        .query(
          'SELECT * FROM messages WHERE branch_id = ? AND seq >= ? ORDER BY seq',
          <Object?>[branch.id, firstSeq],
        )
        .map(Message.fromRow)
        .toList(growable: false);
    final Set<String> removeIds = rowsFromFirst.map((Message m) => m.id).toSet();
    final Set<String> turnIds = <String>{
      for (final Message m in rowsFromFirst)
        if (m.turnId != null) m.turnId!,
      for (final Map<String, Object?> row in runtime.db.query(
        'SELECT id FROM turns WHERE branch_id = ? AND player_message_id IN (${List<String>.filled(removed.length, '?').join(',')})',
        <Object?>[branch.id, for (final Message m in removed) m.id],
      ))
        '${row['id']}',
    };
    final List<Turn> candidateTurns =
        turnIds.map(runtime.turns.byId).whereType<Turn>().toList(growable: false);
    for (final Turn t in candidateTurns) {
      if (t.beatId != null) beatIds.add(t.beatId!);
    }
    final List<String> droppableTurns = turnIds.where((String tid) {
      final List<Map<String, Object?>> survivors = runtime.db.query(
        'SELECT id FROM messages WHERE branch_id = ? AND turn_id = ?',
        <Object?>[branch.id, tid],
      );
      return survivors.every((Map<String, Object?> r) => removeIds.contains('${r['id']}'));
    }).toList(growable: false);

    final List<int> baseVersions = <int>[
      for (final Turn t in candidateTurns)
        if (droppableTurns.contains(t.id)) t.baseVersion,
    ];
    final int newHead = baseVersions.isNotEmpty
        ? baseVersions.reduce(math.min)
        : removed.map((Message m) => m.version).reduce(math.min);
    final Turn? earliestTurn = candidateTurns
        .where((Turn t) => droppableTurns.contains(t.id) && t.baseVersion == newHead)
        .firstOrNull;
    final StoryState? beforeById = earliestTurn?.stateBeforeSnapshotId == null
        ? null
        : runtime.states.byId(earliestTurn!.stateBeforeSnapshotId!);
    final StoryState? previous = beforeById ??
        runtime.states.atOrBefore(branch.id, newHead) ??
        runtime.states.atSeq(branch.id, math.max(0, targetSeq));
    final Map<String, Object?> undo = _buildEditUndoPayload(
      operation: 'undo',
      summary: 'undo from seq $firstSeq',
      messages: rowsFromFirst,
    )..['postHeadVersion'] = newHead;

    String? playerText = <Message?>[
      for (final Message m in removed) m.role == MessageRole.user ? m : null,
    ].whereType<Message>().firstOrNull?.content;
    if (playerText == null) {
      for (final Turn t in candidateTurns) {
        if (t.playerMessageId != null) {
          playerText = runtime.messages.byId(t.playerMessageId!)?.content;
          if (playerText != null) break;
        }
      }
    }

    final int expectedHead = branch.headVersion;
    final DateTime undoAt = runtime.clock.nowUtc();
    runtime.db.write(() {
      runtime.progress.saveEditUndo(
        id: runtime.newId(),
        branchId: branch.id,
        summary: 'undo from seq $firstSeq',
        payload: undo,
        createdAt: undoAt,
      );
      runtime.db.db.execute(
        'DELETE FROM messages WHERE branch_id = ? AND seq >= ?',
        <Object?>[branch.id, firstSeq],
      );
      for (final String beatId in beatIds) {
        runtime.db.db.execute('DELETE FROM turn_beats WHERE id = ?', <Object?>[beatId]);
      }
      for (final String tid in droppableTurns) {
        runtime.db.db.execute(
          'DELETE FROM state_patches WHERE branch_id = ? AND turn_id = ?',
          <Object?>[branch.id, tid],
        );
        runtime.db.db.execute(
          'DELETE FROM turn_post_commit_tasks WHERE turn_id = ?',
          <Object?>[tid],
        );
        runtime.db.db.execute(
          'DELETE FROM request_ledger WHERE turn_id = ?',
          <Object?>[tid],
        );
        runtime.db.db.execute('DELETE FROM turns WHERE id = ?', <Object?>[tid]);
      }
      runtime.db.db.execute(
        'DELETE FROM state_snapshots WHERE branch_id = ? AND version >= ?',
        <Object?>[branch.id, newHead],
      );
      if (previous != null) {
        runtime.states.insertSnapshot(
          id: runtime.newId(),
          storyId: _story.id,
          branchId: branch.id,
          version: newHead,
          seq: targetSeq,
          state: previous,
          reason: 'undo',
          createdAt: undoAt,
        );
      }
      _cleanupCastForTurns(turnIds, undoAt);
      runtime.outlines.resetCompletedFrom(_story.id, firstSeq);
      runtime.memory.invalidateRangeInBranch(_story.id, branch.id, firstSeq);
      _restoreVariablesAt(branch.id, targetSeq, undoAt);
      final Map<String, Object?>? head = runtime.db.queryOne(
        'SELECT id FROM messages WHERE branch_id = ? ORDER BY seq DESC LIMIT 1',
        <Object?>[branch.id],
      );
      runtime.db.db.execute(
        'UPDATE branches SET head_version = ?, head_message_id = ? '
        'WHERE id = ? AND head_version = ?',
        <Object?>[newHead, head?['id'], branch.id, expectedHead],
      );
      if (runtime.db.db.updatedRows != 1) {
        throw AppException(FailureKind.versionConflict, '撤销时分支版本已变化');
      }
      runtime.states.pruneSuperseded(branch.id);
    });
    load();
    return playerText;
  }

  /// Creates a branch that diverges at [seq].
  Branch forkAt(int seq, String name) {
    final Message? at =
        runtime.messages.between(branchId: branch.id, fromSeq: seq, toSeq: seq).firstOrNull;
    if (at == null) throw AppException(FailureKind.storage, '分叉点不存在');
    final String fromBranchId = branch.id;
    final DateTime now = runtime.clock.nowUtc();
    final Branch created = runtime.turns.fork(
      source: branch,
      newBranchId: runtime.newId(),
      name: name,
      fromMessageId: at.id,
      fromSeq: seq,
      now: now,
      newId: runtime.newId,
      messages: _RuntimeMessageWriter(runtime),
      states: _RuntimeStateWriter(runtime),
    );
    // Fork copies only the memories that already happened at or before the
    // fork point; later facts must not leak into the new timeline.
    runtime.db.write(() {
      runtime.memory.copyBranchMemories(
        storyId: _story.id,
        fromBranchId: fromBranchId,
        toBranchId: created.id,
        fromSeq: seq,
        newId: runtime.newId,
        now: now,
      );
      // P-03: branch-scoped variables and version snapshots copy at fork point.
      final Map<String, Object?> varsAtFork =
          runtime.progress.variableSnapshotAt(fromBranchId, seq) ??
              runtime.progress.variables(fromBranchId);
      runtime.progress.writeVariables(created.id, varsAtFork, now);
      final List<Map<String, Object?>> snaps = runtime.db.query(
        'SELECT * FROM branch_variable_snapshots WHERE branch_id = ? AND seq_anchor <= ? '
        'ORDER BY seq_anchor ASC, rowid ASC',
        <Object?>[fromBranchId, seq],
      );
      for (final Map<String, Object?> s in snaps) {
        runtime.db.db.execute(
          'INSERT INTO branch_variable_snapshots(id, branch_id, seq_anchor, version_anchor, '
          'turn_id, variables_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            runtime.newId(),
            created.id,
            s['seq_anchor'],
            s['version_anchor'] ?? 0,
            s['turn_id'],
            s['variables_json'] ?? '{}',
            s['created_at'] ?? now.millisecondsSinceEpoch,
          ],
        );
      }
    });
    runtime.stories.setActiveBranch(_story.id, created.id);
    load();
    return created;
  }

  // ------------------------------------------------------------------ setup

  _Prepared _prepare(
    String input, {
    required bool persistUser,
    required bool audit,
    List<String> imagePaths = const <String>[],
    Character? speaker,
    String? requestId,
    String? directorNote,
    String? excludeMessageId,
    bool inputAlreadyFiltered = false,
    Set<String>? disabledPresetBlockIds,
  }) {
    final DateTime now = runtime.clock.nowUtc();
    final ProviderProfile provider = runtime.requireTextProvider(_story.settings);
    runtime.auth.assertAllowed(
      storyId: _story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );
    if (audit) _assertDailyBudget(_story.settings);

    // P-04: DB keeps the user's verbatim input; input rules only transform the
    // prompt copy each compile (so retry/group follow-up on a raw stored line
    // must apply them exactly once on that copy).
    final String filtered = _applyRegex(input, RegexStage.input);
    // The player's line is built here but only written after the budget and
    // authorization checks pass below: a rejected request must not leave an
    // orphaned bubble that never gets a reply.
    Message? userMessage;
    if (persistUser) {
      userMessage = Message(
        id: runtime.newId(),
        storyId: _story.id,
        branchId: branch.id,
        seq: runtime.messages.nextSeq(branch.id),
        role: MessageRole.user,
        kind: imagePaths.isEmpty ? MessageKind.text : MessageKind.image,
        content: input,
        imagePaths: imagePaths,
        version: branch.headVersion,
        meta: const <String, Object?>{'rawProseAvailable': true},
        createdAt: now,
      );
    }

    final int effectiveBudget = SamplingPlan.resolveContextBudget(
      _story.settings,
      providerContextWindow: provider.contextWindow,
    );
    final List<Message> transcript = runtime.messages
        .tail(branchId: branch.id, limit: _transcriptWindow(effectiveBudget))
        .where((Message m) =>
            (userMessage == null || m.id != userMessage.id) && m.id != excludeMessageId)
        .toList(growable: false);

    // A follow-up speaker turn has no player input of its own; the last player
    // message is what everyone is reacting to.
    final DateTime macroNow = _macroClockFor(
      '${branch.id}|$nextSeq|$filtered|${directorNote ?? ''}',
      now,
    );
    final String playerInput = filtered.isNotEmpty
        ? filtered
        : transcript.lastWhereOrNull((Message m) => m.role == MessageRole.user)?.content ??
            transcript.lastOrNull?.content ??
            '';

    final ({
      List<MemoryRecord> memories,
      List<MemoryRecord> shared,
      List<MemoryTraceCandidate> diagnostics,
    }) gathered = _gatherMemories(
      speaker: speaker,
      currentSeq: nextSeq,
      transcript: transcript,
      playerInput: playerInput,
      limit: _story.settings.memoryRecallLimit,
    );

    final StyleProfile? style = _resolveStyle();

    // With a utility model configured the main model must not emit a state
    // block, so it is compiled as if state writes were user-only.
    final ProviderProfile? utilityProvider = _resolveUtilityProvider(_story.settings);
    final StorySettings bounded = _story.settings.copyWith(
      maxContextTokens: effectiveBudget,
      reservedOutputTokens: SamplingPlan.effectiveReservedOutputTokens(_story.settings),
      allowModelStateWrites: utilityProvider == null &&
          _story.settings.allowModelStateWrites &&
          _story.settings.stateWriteMode != StateWriteMode.off,
      characterIntakeMode:
          utilityProvider == null ? _story.settings.characterIntakeMode : CharacterIntakeMode.off,
    );
    final SamplingPlan sampling = SamplingPlan.resolve(
      settings: _story.settings,
      caps: provider.capabilities,
    );

    final Character? narrator = _story.settings.narratorCharacterId == null
        ? runtime.worlds.narrator(_story.worldId)
        : runtime.worlds.characterById(_story.settings.narratorCharacterId!);
    final List<LoreEntry> lore = runtime.worlds.lore(
      _story.worldId,
      storyId: _story.id,
      onlyEnabled: true,
    );
    final String threadsDigest = runtime.narrative.digest(_story.id, nextSeq);
    final String outlineDigest = runtime.outlineService.digest(_story.id, branchId: branch.id);
    final int replyCount = runtime.messages.replyCountInBranch(branch.id);
    final List<PromptNote> pluginNotes = _pluginPromptNotes(playerInput);
    final String? repetitionNote = _repetitionNote(transcript);
    final List<KnowledgeEntry> knowledge = _speakerKnowledge(speaker);
    final Preset? activePreset = _resolveActivePreset(_story.settings);
    final CharacterPromptFields? cardFields =
        _primaryCardPromptFields(speaker: speaker, settings: _story.settings);

    CompiledPrompt build(StorySettings settings) {
      final Story compileStory = _story.copyWith(settings: settings);
      return runtime.compiler.compile(CompileRequest(
        story: compileStory,
        world: world,
        characters: _cast,
        persona: _persona,
        state: _state,
        transcript: transcript,
        playerInput: playerInput,
        lore: lore,
        memories: gathered.memories,
        sharedMemories: gathered.shared,
        threadsDigest: threadsDigest,
        outlineDigest: outlineDigest,
        storyReplyCount: replyCount,
        style: style,
        narrator: narrator,
        nextSeq: nextSeq,
        activeSpeaker: speaker,
        presetPlan: activePreset == null
            ? null
            : PresetPromptPlan.fromPreset(
                activePreset,
                authorNoteRole: settings.authorNoteRole,
              ),
        primaryCard: cardFields,
        disabledPresetBlockIds: disabledPresetBlockIds ?? _temporaryDisabledPresetIds,
        branchVariables: runtime.progress.variables(branch.id),
        macroSeed: macroSeedFor(
          _story.id,
          branch.id,
          nextSeq,
          reroll: _intVal(_story.settings.extraSettings['macroSeedReroll'], 0),
        ),
        promptRegexRules: _story.settings.regexEnabled
            ? runtime.regexes.forStory(_story.id)
            : const <RegexRule>[],
        loreRegexRules: _story.settings.regexEnabled
            ? runtime.regexes.forStory(_story.id)
            : const <RegexRule>[],
        loreIgnoreProbabilityIds: _temporaryIgnoreLoreProbabilityIds,
        providerNativePrefill:
            provider.capabilities.prefixCompletion || provider.kind == ProviderKind.anthropic,
        extraSystemNotes: <String>[
          if (activePreset == null && settings.promptMode == PromptMode.asterEnhanced)
            ..._legacyCardDirectiveNotes(speaker: speaker),
          if (repetitionNote != null) repetitionNote,
        ],
        promptNotes: pluginNotes,
        knowledge: knowledge,
        awayCharacterIds: _story.settings.awayCharacterIds.toSet(),
        memoryDiagnostics: gathered.diagnostics,
        directorNote: directorNote,
        now: macroNow,
      ));
    }

    final CompiledPrompt compiled = _compileWithDegrade(
      bounded: bounded,
      provider: provider,
      build: build,
      sampling: sampling,
    );

    _lastMacroSnapshot = compiled.macroSnapshot;
    final int estimate = compiled.trace.totalInputTokens;
    _assertFitsWindow(provider, estimate, sampling);

    // Everything that can fail has now been checked, so the player's line can be
    // persisted before the audit trail is written.
    final Message? pendingUser = userMessage;
    if (pendingUser != null) {
      runtime.db.write(() => runtime.messages.insert(pendingUser));
    }

    if (audit) {
      runtime.auth.record(
        id: runtime.newId(),
        storyId: _story.id,
        providerId: provider.id,
        category: DataCategory.chat,
        destination: sanitizeDestination(provider.baseUrl),
        model: _story.settings.modelId ?? provider.defaultModel,
        estimatedTokens: estimate,
        at: now,
      );
    }

    final GenerationRequest generation = GenerationRequest(
      model: _story.settings.modelId ?? provider.defaultModel,
      messages: compiled.messages
          .map((PromptMessage m) => ChatMessage(m.role, m.content, name: m.name))
          .toList(growable: false),
      temperature: sampling.temperature,
      topP: sampling.topP,
      maxTokens: sampling.maxTokens,
      stream: _story.settings.streamingEnabled && provider.capabilities.streaming,
      stop: sampling.stopSequences,
      frequencyPenalty: sampling.frequencyPenalty,
      presencePenalty: sampling.presencePenalty,
      minP: sampling.minP,
      extraBody: _story.settings.extraBody,
      reasoningEffort: _story.settings.reasoningEffort,
    );

    return _Prepared(
      prompt: compiled,
      generation: generation,
      provider: provider,
      utilityProvider: utilityProvider,
      userMessage: userMessage,
      baseVersion: branch.headVersion,
      requestId: requestId ?? runtime.newId(),
      variableMutations: compiled.macroSnapshot?.persistentMutations ?? const <MacroMutation>[],
    );
  }

  /// Story-level daily token guard (0 = unlimited). Fails loudly with
  /// [BudgetExceededException] instead of silently stopping mid-story.
  void _assertDailyBudget(StorySettings settings) {
    final int budget = settings.dailyTokenBudget;
    if (budget <= 0) return;
    final DateTime now = runtime.clock.nowUtc();
    final DateTime dayStart = DateTime.utc(now.year, now.month, now.day);
    final int used = runtime.db.scalarInt(
      'SELECT COALESCE(SUM(prompt_tokens + completion_tokens), 0) FROM turns '
      'WHERE story_id = ? AND created_at >= ?',
      <Object?>[_story.id, dayStart.millisecondsSinceEpoch],
    );
    if (used >= budget) {
      throw BudgetExceededException(
        '今日 token 预算已用尽：$used / $budget；可在设置 → 高级中调整每日预算',
        estimated: used,
        limit: budget,
      );
    }
  }

  /// Hard budget gate: the provider window bounds input *and* the requested
  /// reply together, so a large max_tokens cannot silently overrun the model's
  /// context after the prompt was already trimmed to fit on its own.
  void _assertFitsWindow(ProviderProfile provider, int inputTokens, SamplingPlan sampling) {
    final int window = provider.contextWindow;
    if (window <= 0) return;
    if (inputTokens > window) {
      throw BudgetExceededException(
        '本次请求约 $inputTokens tokens，超过接口上下文上限 $window',
        estimated: inputTokens,
        limit: window,
      );
    }
    final int total = inputTokens + sampling.maxTokens;
    if (total > window) {
      throw BudgetExceededException(
        '输入约 $inputTokens tokens 加回复上限 ${sampling.maxTokens}，超过接口上下文上限 $window；'
        '请调低回复上限/预留输出 token、开启窗口自动预算，或修改接口窗口',
        estimated: total,
        limit: window,
      );
    }
  }

  /// How many recent messages are fed to the compiler as transcript.
  ///
  /// Scales with the story's context budget instead of a hardcoded 60: short
  /// bubbles in a long scene need more lines, long prose needs fewer. The
  /// compiler still performs the real token-budget trim afterwards, so this is
  /// only a cheap upper bound on the DB read.
  int _transcriptWindow([int? budget]) {
    final int effective = budget ?? _story.settings.maxContextTokens;
    return math.max(60, math.min(2000, effective ~/ 24));
  }

  /// One-off "stop repeating yourself" note built from the recent replies.
  String? _repetitionNote(List<Message> transcript) {
    final List<String> replies = <String>[
      for (final Message m in transcript)
        if (!m.isPlayer && m.content.isNotEmpty) m.content,
    ];
    return _repetitionGuard.avoidanceNote(replies);
  }

  /// The expert "second model" path: the main model writes prose only and a
  /// cheaper model extracts both the state patch and the cast proposal in a
  /// single utility call (never two requests).
  ///
  /// Failures are deliberately soft: a broken utility response must not lose the
  /// player's reply, so it degrades to "no state change / no cast" and logs.
  Future<({StatePatch patch, String? castBlock})> _utilityExtract(
    String prose,
    Turn turn,
  ) async {
    final bool castEnabled = _story.settings.characterIntakeMode != CharacterIntakeMode.off;
    final int maxTokens = castEnabled ? 900 : 600;
    final String castInstruction = castEnabled
        ? '\n如果正文里首次出现了值得保留的新角色，再追加一个 ```cast 代码块：'
            '{"create":[{"name":"角色名","role":"身份","persona":"人设","appearance":"外貌",'
            '"speechStyle":"说话方式","background":"背景","goals":["目标"],"aliases":["别名"],'
            '"importance":2,"reason":"为何值得加入","evidence":"正文原句"}]}。'
            '最多 2 个；evidence 必须逐字来自正文；没有就不要输出该块。'
        : '';
    final String instruction = '你是剧情状态记录员。根据本回合正文，输出唯一一个 ```state 代码块，'
        '内容为 JSON：{"ops":[{"kind":"set|merge|remove|increment|append|appendUnique",'
        '"path":"a.b","value":...,"reason":"一句话依据"}]}。'
        'path 每段只能含字母、数字、下划线、连字符，层级用点号分隔；'
        '只记录正文里确实发生的事实；没有变化就输出 {"ops":[]}。$castInstruction不要输出别的文字。';
    try {
      final outcome = await runtime.modelRouter.completeWithFallback(
        settings: _story.settings,
        task: ModelTask.utilityExtract,
        storyId: _story.id,
        category: DataCategory.chat,
        messages: <ChatMessage>[
          ChatMessage('system', instruction),
          ChatMessage(
            'user',
            '当前状态（v${_state.revision}）：\n${_state.toJsonString()}\n\n本回合正文：\n$prose',
          ),
        ],
        maxTokens: maxTokens,
        temperature: 0.2,
        topP: 0.9,
      );
      final String resultText = outcome.result.text;
      final String block = extractFencedBlock(resultText, tag: 'state') ?? resultText;
      StatePatch patch = StatePatch.parseModelBlock(
        block,
        baseRevision: _state.revision,
        turnId: turn.id,
      );
      final PatchValidation validation = runtime.patchEngine.validate(
        _state,
        patch,
        source: PatchSource.model,
      );
      if (!validation.ok) {
        runtime.log.warn(
          'utility',
          'state patch rejected: ${validation.errors.map((PatchIssue e) => e.message).join('; ')}',
        );
        patch = StatePatch.none;
      }
      return (
        patch: patch,
        castBlock: castEnabled ? extractFencedBlock(resultText, tag: 'cast') : null,
      );
    } on Object catch (e) {
      runtime.log.warn('utility', 'utility model failed: $e');
      return (patch: StatePatch.none, castBlock: null);
    }
  }

  /// Null unless expert mode is on *and* a usable utility provider is configured.
  ProviderProfile? _resolveUtilityProvider(StorySettings s) {
    if (!s.useUtilityModel) return null;
    final String? id = s.utilityProviderId;
    if (id == null) return null;
    final ProviderProfile? profile = runtime.providers.byId(id);
    if (profile == null ||
        !profile.enabled ||
        !profile.kind.isTextKind ||
        !profile.capabilities.text) {
      return null;
    }
    return profile;
  }

  String _applyRegex(String text, RegexStage stage, {int? depth}) {
    if (!_story.settings.regexEnabled) return text;
    final List<RegexRule> rules = runtime.regexes.forStory(_story.id);
    if (rules.isEmpty) return text;
    return runtime.regexPipeline.apply(rules, text, stage, storyId: _story.id, depth: depth).text;
  }

  /// Pure display-layer regex over already-stored message text. Never touches
  /// DB rows and never affects compiler input.
  String applyDisplayRegex(String text, {int depth = 0}) =>
      _applyRegex(text, RegexStage.display, depth: depth);

  /// Explicit binding wins; otherwise fall back to a profile marked default,
  /// then to a story-scoped one, then to the only profile that exists.
  ///
  /// A story that never bound a style must still get a voice — otherwise the
  /// whole style feature is a switch that silently does nothing, which is the
  /// worst of both worlds.
  StyleProfile? _resolveStyle() {
    final String? bound = _story.settings.styleProfileId;
    if (bound != null) {
      final StyleProfile? picked = runtime.styles.byId(bound);
      if (picked != null) return picked;
    }
    final List<StyleProfile> candidates = runtime.styles.all(storyId: _story.id);
    if (candidates.isEmpty) return null;
    for (final StyleProfile p in candidates) {
      if (p.isDefault) return p;
    }
    final List<StyleProfile> scoped =
        candidates.where((StyleProfile p) => p.storyId == _story.id).toList(growable: false);
    if (scoped.isNotEmpty) return scoped.first;
    return candidates.length == 1 ? candidates.first : null;
  }

  static String _hash(List<Object?> parts) =>
      sha256.convert(utf8.encode(jsonEncode(parts))).toString();

  /// Adds routing/degradation metadata (e.g. fallback provider) to the stored
  /// generation trace without touching its existing entries.
  static String _mergeTraceJson(String raw, Map<String, Object?>? extra) {
    if (extra == null || extra.isEmpty || raw.trim().isEmpty) return raw;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return raw;
      final Map<String, Object?> merged =
          decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
      merged.addAll(extra);
      return jsonEncode(merged);
    } on FormatException {
      return raw;
    }
  }

  /// Resolves the preset used by both preview and send (activePresetId wins over
  /// story default, which wins over global default; never an arbitrary preset).
  Preset? _resolveActivePreset(StorySettings settings) =>
      runtime.presets.defaultFor(_story.id, activePresetId: settings.activePresetId);

  /// Builds the Tavern card-field payload without flattening directives into
  /// system notes. `creator_notes` is intentionally never mapped here.
  CharacterPromptFields? _primaryCardPromptFields({
    Character? speaker,
    required StorySettings settings,
  }) {
    Character? pick(Character? c) => c != null && !c.isNarrator ? c : null;
    Character? main = pick(speaker);
    if (main == null && settings.pinnedSpeakerId != null) {
      main = pick(_cast.where((Character c) => c.id == settings.pinnedSpeakerId).firstOrNull);
    }
    if (main == null && settings.primaryCharacterId != null) {
      main = pick(_cast.where((Character c) => c.id == settings.primaryCharacterId).firstOrNull);
    }
    main ??= CastDossier.ranked(_cast).firstOrNull;
    main ??= settings.narratorCharacterId == null
        ? runtime.worlds.narrator(_story.worldId)
        : runtime.worlds.characterById(settings.narratorCharacterId!);
    if (main == null) return null;

    final Character c = main;
    final String postHistoryRole = (c.extra['postHistoryRole'] as String?) ?? '';
    final int? postHistoryDepth =
        c.extra['postHistoryDepth'] is num ? (c.extra['postHistoryDepth']! as num).toInt() : null;
    return CharacterPromptFields(
      name: c.name,
      description: c.cardDescription,
      personality: c.cardPersonality,
      scenario: c.cardScenario,
      mesExample: c.mesExampleRaw,
      systemPrompt: c.cardSystemPrompt,
      postHistoryInstructions: c.postHistoryInstructions,
      depthPrompt: c.depthPromptText,
      depthPromptDepth: c.depthPromptDepth,
      depthPromptRole: c.depthPromptRole,
      postHistoryDepth: postHistoryDepth,
      postHistoryRole:
          postHistoryRole == 'system' || postHistoryRole == 'user' || postHistoryRole == 'assistant'
              ? postHistoryRole
              : null,
      // Explicit opt-in only; default creator_notes never enters the prompt.
      creatorNotes: c.injectCreatorNotes ? c.creatorNotesText : '',
    );
  }

  /// Legacy `asterEnhanced` sessions without a preset still feed card directives
  /// through `extraSystemNotes` (the legacy compiler branch consumes that list).
  List<String> _legacyCardDirectiveNotes({Character? speaker}) {
    final Character? narrator = _story.settings.narratorCharacterId == null
        ? runtime.worlds.narrator(_story.worldId)
        : runtime.worlds.characterById(_story.settings.narratorCharacterId!);
    final List<Character> targets = <Character>[];
    void addTarget(Character? c) {
      if (c == null || targets.any((Character e) => e.id == c.id)) return;
      targets.add(c);
    }

    addTarget(narrator);
    addTarget(speaker);
    if (speaker == null) {
      int added = 0;
      for (final Character c in CastDossier.ranked(_cast)) {
        final bool hasDirective =
            ((c.extra['postHistoryInstructions'] as String?)?.trim().isNotEmpty ?? false) ||
                c.extra['depthPrompt'] != null;
        if (!hasDirective) continue;
        addTarget(c);
        if (++added >= 3) break;
      }
    }
    final List<String> notes = <String>[];
    for (final Character c in targets) {
      final String post = (c.extra['postHistoryInstructions'] as String?)?.trim() ?? '';
      if (post.isNotEmpty) notes.add('【角色历史后指令 · ${c.name}】\n$post');
      final Object? dp = c.extra['depthPrompt'];
      final String depthText = dp is Map
          ? (dp['prompt'] as String? ?? '').trim()
          : dp is String
              ? dp.trim()
              : '';
      if (depthText.isNotEmpty) {
        notes.add('【角色深度提示 · ${c.name}】\n${CastDossier.clip(depthText, 400)}');
      }
    }
    return notes;
  }

  static List<Map<String, Object?>> _macroMutationMaps(Object? raw) {
    if (raw is! List) return const <Map<String, Object?>>[];
    return <Map<String, Object?>>[
      for (final Object? e in raw)
        if (e is Map) e.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v)),
    ];
  }

  List<MacroMutation> _turnPersistentMutations(Turn turn) {
    Map<String, Object?> decoded;
    try {
      final Object? raw = jsonDecode(turn.traceJson);
      if (raw is! Map) return const <MacroMutation>[];
      decoded = raw.map((Object? k, Object? v) => MapEntry('$k', v));
    } on FormatException {
      return const <MacroMutation>[];
    }
    final List<MacroMutation> out = <MacroMutation>[];
    for (final Map<String, Object?> m in _macroMutationMaps(decoded['variableMutations'])) {
      if (m['persistent'] == false) continue;
      out.add(MacroMutation(
        name: '${m['name']}',
        value: '${m['value'] ?? ''}',
        persistent: true,
      ));
    }
    return out;
  }

  /// Must be called INSIDE the turn's commit transaction. Applies persistent
  /// setvar values, writes inverse progress_events and anchor snapshots.
  void _applyTurnVariableMutations({
    required Turn turn,
    required String branchId,
    required int replySeq,
    required int version,
    required DateTime now,
  }) {
    // Idempotency guard: one variable application per turn id, even after restart.
    final int already = runtime.db.scalarInt(
      'SELECT COUNT(*) FROM progress_events WHERE turn_id = ? AND kind = ?',
      <Object?>[turn.id, 'variable'],
    );
    if (already > 0) return;

    final Map<String, Object?> before = runtime.progress.variables(branchId);
    // Baseline anchor at seq 0 lets swipe of the very first message restore vars.
    final int baseSnaps = runtime.db.scalarInt(
      'SELECT COUNT(*) FROM branch_variable_snapshots WHERE branch_id = ? AND seq_anchor = 0',
      <Object?>[branchId],
    );
    if (baseSnaps == 0) {
      runtime.db.db.execute(
        'INSERT INTO branch_variable_snapshots(id, branch_id, seq_anchor, version_anchor, '
        'turn_id, variables_json, created_at) VALUES(?, ?, 0, 0, NULL, ?, ?)',
        <Object?>[runtime.newId(), branchId, jsonEncode(before), now.millisecondsSinceEpoch],
      );
    }

    final List<MacroMutation> mutations = _turnPersistentMutations(turn);
    final Map<String, Object?> after = Map<String, Object?>.of(before);
    final Set<String> touched = <String>{};
    for (final MacroMutation m in mutations) {
      after[m.name] = m.value;
      touched.add(m.name);
    }
    final Map<String, Object?> changedAfter = <String, Object?>{};
    final Map<String, Object?> oldValues = <String, Object?>{};
    final List<String> removeNames = <String>[];
    for (final String name in touched) {
      final Object? newVal = after[name];
      if (!before.containsKey(name) || before[name] != newVal) {
        changedAfter[name] = newVal;
        if (before.containsKey(name)) {
          oldValues[name] = before[name];
        } else {
          removeNames.add(name);
        }
      }
    }
    runtime.progress.writeVariables(branchId, after, now);
    if (mutations.isNotEmpty) {
      runtime.progress.recordEvent(
        id: runtime.newId(),
        storyId: _story.id,
        branchId: branchId,
        seqAnchor: replySeq,
        versionAnchor: version,
        turnId: turn.id,
        kind: 'variable',
        payload: <String, Object?>{'values': changedAfter},
        inverse: <String, Object?>{
          'set': oldValues,
          'remove': removeNames,
          'values': oldValues,
        },
        createdAt: now,
      );
    }
    runtime.progress.saveVariableSnapshot(
      id: runtime.newId(),
      branchId: branchId,
      seqAnchor: replySeq,
      versionAnchor: version,
      turnId: turn.id,
      createdAt: now,
    );
  }

  static int _intVal(Object? v, [int fallback = 0]) {
    if (v is num) return v.toInt();
    return int.tryParse('${v ?? ''}') ?? fallback;
  }
}

class MessageEditImpact {
  const MessageEditImpact({
    required this.seq,
    required this.appliedPatchOps,
    required this.variableEvents,
    required this.laterMessages,
    required this.hasSideEffects,
  });

  final int seq;
  final int appliedPatchOps;
  final int variableEvents;
  final int laterMessages;
  final bool hasSideEffects;
}

class PromptPreviewBundle {
  const PromptPreviewBundle({
    required this.prompt,
    required this.generation,
    required this.provider,
    required this.wireBody,
    required this.sampling,
  });

  final CompiledPrompt prompt;
  final GenerationRequest generation;
  final ProviderProfile provider;
  final Map<String, Object?> wireBody;
  final SamplingPlan sampling;
}

class _Prepared {
  const _Prepared({
    required this.prompt,
    required this.generation,
    required this.provider,
    required this.userMessage,
    required this.baseVersion,
    required this.requestId,
    this.utilityProvider,
    this.variableMutations = const <MacroMutation>[],
  });

  final CompiledPrompt prompt;
  final GenerationRequest generation;
  final ProviderProfile provider;

  /// Set only in expert "second model" mode; when non-null the main model skips
  /// the state contract and this provider produces the patch instead.
  final ProviderProfile? utilityProvider;
  final Message? userMessage;
  final int baseVersion;
  final String requestId;
  final List<MacroMutation> variableMutations;
}

class _CommitResult {
  const _CommitResult({
    required this.outcome,
    required this.reply,
    this.patch = StatePatch.none,
  });

  final CommitOutcome outcome;
  final Message reply;
  final StatePatch patch;
}

/// Internal control-flow signal: prose committed, patch waiting for the user.
class _NeedsConfirmation implements Exception {
  _NeedsConfirmation(this.turn, this.reply);

  final Turn turn;
  final Message reply;
}

class _RuntimeMessageWriter implements MessageTransactionWriter {
  _RuntimeMessageWriter(this.runtime);

  final AppRuntime runtime;

  @override
  void writeMessages(List<Message> messages) => runtime.messages.insertAll(messages);
}

class _RuntimeStateWriter implements StateTransactionWriter {
  _RuntimeStateWriter(this.runtime);

  final AppRuntime runtime;

  @override
  void writeSnapshot({
    required String id,
    required String storyId,
    required String branchId,
    required int version,
    required int seq,
    required StoryState state,
    required DateTime createdAt,
    String reason = 'turn',
    String? turnId,
  }) {
    runtime.states.insertSnapshot(
      id: id,
      storyId: storyId,
      branchId: branchId,
      version: version,
      seq: seq,
      state: state,
      createdAt: createdAt,
      reason: reason,
      turnId: turnId,
    );
  }

  @override
  void writePatch({
    required String id,
    required String storyId,
    required String branchId,
    required StatePatch patch,
    required int baseRevision,
    required int resultRevision,
    required bool applied,
    required DateTime createdAt,
    List<PatchIssue> issues = const <PatchIssue>[],
    String? turnId,
  }) {
    runtime.states.recordPatch(
      id: id,
      storyId: storyId,
      branchId: branchId,
      patch: patch,
      baseRevision: baseRevision,
      resultRevision: resultRevision,
      applied: applied,
      createdAt: createdAt,
      issues: issues,
      turnId: turnId,
    );
  }

  @override
  StoryState? latestAtOrBefore(String branchId, int seq) => runtime.states.atSeq(branchId, seq);
}
