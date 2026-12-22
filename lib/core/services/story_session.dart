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
import '../domain/provider.dart';
import '../domain/sampling.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/state_patch.dart';
import '../domain/style.dart';
import '../domain/turn.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../json_x.dart';
import '../logger.dart';
import '../persistence/memory_dao.dart' show RecallDiagnostic, RecallResult;
import '../persistence/messages_dao.dart';
import '../persistence/turns_dao.dart';
import '../text/regex_pipeline.dart';
import '../text/repetition_guard.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'outline_service.dart';
import 'memory_service.dart';
import 'model_router.dart';
import 'narrative_critic.dart';
import 'plugin_manager.dart';
import 'scene_manager.dart';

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

  static const RepetitionGuard _repetitionGuard = RepetitionGuard();

  /// Aborts the in-flight generation, if any. Safe to call when idle.
  void cancelActiveGeneration() => _activeAdapter?.cancelCurrent();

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
        if (!c.isNarrator && !away.contains(c.id))
          ...<String>[c.id, c.name, ...c.aliases],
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
        trace: retry.trace.withWarning('context degraded to $attempt tokens to fit provider window'),
        stateRevision: retry.stateRevision,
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
    final Message message = Message(
      id: runtime.newId(),
      storyId: _story.id,
      branchId: current.id,
      seq: runtime.messages.nextSeq(current.id),
      role: characterId == null ? MessageRole.narrator : MessageRole.character,
      content: segments.isEmpty ? body : segmentsToPlainText(segments),
      characterId: characterId,
      segments: segments,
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

  /// Everything the next request would contain, without sending it.
  ///
  /// This backs the "preview what will be sent" affordance the doc asks for; it
  /// runs the exact same compile path as [send], so the preview cannot drift.
  CompiledPrompt preview(String input, {Character? speaker, String? directorNote}) =>
      _prepare(
        input,
        persistUser: false,
        audit: false,
        speaker: speaker,
        directorNote: directorNote,
      ).prompt;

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
  }) async* {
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
      );
      turn = Turn(
        id: runtime.newId(),
        storyId: _story.id,
        branchId: branch.id,
        baseVersion: prepped.baseVersion,
        playerMessageId: prepped.userMessage?.id,
        requestId: prepped.requestId,
        traceId: runtime.newId(),
        traceJson: jsonEncode(<String, Object?>{
          ...prepped.prompt.trace.toJson(),
          if (scenePlan != null) 'scenePlan': scenePlan.toJson(),
        }),
        status: TurnStatus.drafting,
        createdAt: now,
        updatedAt: now,
      );
      runtime.turns.upsert(turn);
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
        log.info('session', 'fallback to ${fb.name}/${route.model} after ${lastStreamError?.kind.name}');
        yield const TurnStageEvent(TurnStage.generating);
      }
      streamSettled = false;
      try {
        await for (final GenerationChunk chunk in adapter.stream(attemptRequest)) {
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
        // Anything that is not an AppException would otherwise escape as a raw
        // stream error and leave the turn stuck in `drafting` forever.
        final AppException wrapped = AppException(
          FailureKind.server,
          '生成失败：$e',
          cause: st,
        );
        final bool canRetry = !isFallback &&
            prose.isEmpty &&
            reasoning.isEmpty &&
            attempt + 1 < maxAttempts;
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
          runtime.turns.upsert(turn.copyWith(
            status: TurnStatus.cancelled,
            updatedAt: runtime.clock.nowUtc(),
          ));
        }
      }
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
    final String cleanProse = stripFencedBlock(
      stripFencedBlock(stripFencedBlock(raw, tag: 'state'), tag: 'outline'),
      tag: 'cast',
    ).trim();
    final int ttftMs = firstVisibleAt == null
        ? 0
        : math.max(0, firstVisibleAt.difference(turnStartedAt).inMilliseconds);
    final int totalMs = math.max(0, runtime.clock.nowUtc().difference(turnStartedAt).inMilliseconds);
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
        }
        patch = StatePatch.parseModelBlock(
          stateBlock,
          baseRevision: _state.revision,
          turnId: turn.id,
        );
        castForProposals = castBlock;
      } else {
        final ({StatePatch patch, String? castBlock}) extracted =
            await _utilityExtract(prepped, cleanProse, turn);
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
          'accepted': castParsed.accepted.map((CastProposalDraft d) => d.name).toList(growable: false),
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
      yield const TurnStageEvent(TurnStage.committing);
      final _CommitResult result = _commitReply(
        turn: turn,
        prose: cleanProse,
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
      final Map<String, Object?>? outlineAction =
          _applyOutlineReport(outlineBlock, c.reply.seq);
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

  /// Applies a patch that was held back by confirm mode.
  Future<CommitOutcome> confirmPatch(Turn turn) async {
    final Message? reply = turn.messageIds.isEmpty ? null : runtime.messages.byId(turn.messageIds.last);
    if (reply == null) {
      throw AppException(FailureKind.storage, '这条回合的正文已不存在，无法应用状态变更');
    }
    // The prose was already committed, so the branch head has moved on and the
    // original request id is spent in the ledger. The follow-up commit therefore
    // expects the *current* head and uses its own request id.
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final bool hadUsage = turn.promptTokens > 0 || turn.completionTokens > 0;
    final _CommitResult result = _commitReply(
      turn: turn,
      prose: reply.content,
      patch: turn.patch,
      userConfirmed: true,
      usage: hadUsage
          ? TokenUsage(
              promptTokens: turn.promptTokens,
              completionTokens: turn.completionTokens,
            )
          : null,
      estimated: hadUsage ? turn.estimated : true,
      reuseReply: reply,
      baseVersionOverride: current.headVersion,
      requestIdOverride: '${turn.requestId ?? turn.id}:state',
      speaker: reply.characterId == null ? null : runtime.worlds.characterById(reply.characterId!),
      ttftMs: turn.ttftMs,
      totalMs: turn.totalMs,
    );
    return result.outcome;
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
    final List<CastProposalDraft> accepted = payload is List<CastProposalDraft>
        ? payload
        : const <CastProposalDraft>[];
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
    final List<Object?> issues = criticMap['issues'] is List
        ? List<Object?>.of(criticMap['issues']! as List)
        : <Object?>[];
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
    final int sortOrder = _cast.isEmpty
        ? 0
        : _cast.map((Character c) => c.sortOrder).reduce(math.max) + 1;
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
        final bool autoCreated = intake is Map &&
            intake['auto'] == true &&
            intake['sourceTurnId'] == turnId;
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
  }) {
    final DateTime now = runtime.clock.nowUtc();
    // tidyProse normalises model whitespace (stray blank lines, trailing
    // spaces) at commit time only; the streaming buffer is never reflowed.
    final String cleaned = tidyProse(sanitizeProse(prose));
    final String rendered = _applyRegex(cleaned, RegexStage.output);
    final int seq = runtime.messages.nextSeq(branch.id);
    final Branch current = runtime.stories.branchById(branch.id) ?? branch;
    final int expectedVersion = baseVersionOverride ?? turn.baseVersion;

    final List<NarrativeSegment> segments = _segmentReply(rendered, speaker);
    // The stored text is the reader-facing prose: segment tags are structure, not
    // content, so bubble mode, search and export all see clean words.
    final String content = segments.isEmpty ? rendered : segmentsToPlainText(segments);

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
      allowModelStateWrites: s.allowModelStateWrites,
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
          );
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
          final Turn waiting = turn.copyWith(
            status: TurnStatus.awaitingConfirmation,
            messageIds: <String>[proseOnly.reply.id],
            patch: patch,
            promptTokens: usage?.promptTokens ?? 0,
            completionTokens: usage?.completionTokens ?? 0,
            estimated: estimated,
            ttftMs: ttftMs,
            totalMs: totalMs,
            traceJson: _mergeTraceJson(turn.traceJson, confirmExtra),
            updatedAt: runtime.clock.nowUtc(),
          );
          runtime.turns.upsert(waiting);
          throw _NeedsConfirmation(waiting, proseOnly.reply);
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
        final StoryState next = pass.applyPatch ? runtime.patchEngine.apply(_state, effective) : _state;
        final CommitOutcome outcome = runtime.turns.commit(
          request: request,
          pass: pass,
          nextState: next,
          snapshotId: runtime.newId(),
          patchRecordId: runtime.newId(),
          now: now,
          newSnapshotId: runtime.newId,
        );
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
        _recordFirstSwipe(reply, segments, pass.applyPatch ? outcome.version : null, now);
        if (proposals.isNotEmpty) {
          _afterProposalsCommitted(proposals);
        }
        // Write the raw exchange into long-term memory immediately after the
        // commit, idempotently per turn: retries / confirmPatch never duplicate
        // it, and a memory failure must never fail a committed reply.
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
  void _recordFirstSwipe(Message reply, List<NarrativeSegment> segments, int? version, DateTime now) {
    if (reply.isPlayer || reply.segments.isEmpty) return;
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
  Future<MessageSwipe> regenerateSwipe(String messageId, {String? directorNote}) async {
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
    final StoryState baseState = (baseSeq >= 1 ? runtime.states.atSeq(branch.id, baseSeq) : null) ?? _state;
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
      allowModelStateWrites: utilityProvider == null
          ? _story.settings.allowModelStateWrites
          : false,
      characterIntakeMode: utilityProvider == null
          ? _story.settings.characterIntakeMode
          : CharacterIntakeMode.off,
    );
    final SamplingPlan sampling = SamplingPlan.resolve(
      settings: _story.settings,
      caps: provider.capabilities,
    );
    final Character? narrator = _story.settings.narratorCharacterId == null
        ? runtime.worlds.narrator(_story.worldId)
        : runtime.worlds.characterById(_story.settings.narratorCharacterId!);
    final ({List<MemoryRecord> memories, List<MemoryRecord> shared, List<MemoryTraceCandidate> diagnostics})
        gathered = _gatherMemories(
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
    final List<String> presetNotes = _presetNotes();
    final List<PromptNote> pluginNotes = _pluginPromptNotes(playerInput);
    final List<String> charNotes = _characterDirectiveNotes(speaker: speaker);
    final String? repetitionNote = _repetitionNote(transcript);
    final List<KnowledgeEntry> knowledge = _speakerKnowledge(speaker);

    CompiledPrompt build(StorySettings settings) =>
        runtime.compiler.compile(CompileRequest(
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
          extraSystemNotes: <String>[
            ...presetNotes,
            ...charNotes,
            if (repetitionNote != null) repetitionNote,
          ],
          promptNotes: pluginNotes,
          knowledge: knowledge,
          awayCharacterIds: _story.settings.awayCharacterIds.toSet(),
          memoryDiagnostics: gathered.diagnostics,
          directorNote: directorNote,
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

    final GenerationRequest request = GenerationRequest(
      model: _story.settings.modelId ?? provider.defaultModel,
      messages: compiled.messages
          .map((PromptMessage m) => ChatMessage(m.role, m.content))
          .toList(growable: false),
      temperature: sampling.temperature,
      topP: sampling.topP,
      maxTokens: sampling.maxTokens,
      stream: false,
      stop: sampling.stopSequences,
      frequencyPenalty: sampling.frequencyPenalty,
      presencePenalty: sampling.presencePenalty,
      minP: sampling.minP,
    );
    final TextAdapter adapter = runtime.textAdapter(provider);
    _activeAdapter = adapter;
    final GenerationResult result = await adapter.complete(request);
    final String cleaned = tidyProse(sanitizeProse(result.text));
    if (cleaned.trim().isEmpty) {
      throw AppException(FailureKind.invalidOutput, '模型这次没有返回正文，换个说法或重试');
    }
    final String rendered = _applyRegex(cleaned, RegexStage.output);
    final List<NarrativeSegment> segments = _segmentReply(rendered, speaker);
    final String content = segments.isEmpty ? rendered : segmentsToPlainText(segments);

    // The candidate's world state: only kept when the patch validates against
    // the state this reply was written from.
    StatePatch patch = StatePatch.none;
    StoryState? candidateState;
    try {
      // Read the patch from the raw completion: sanitizeProse's whole job is to
      // remove the ```state fence, so extracting after it always finds nothing.
      final String? block = extractFencedBlock(result.text, tag: 'state');
      patch = StatePatch.parseModelBlock(
        block,
        baseRevision: baseState.revision,
        turnId: target.turnId,
      );
      if (patch.ops.isNotEmpty) {
        final PatchValidation check = runtime.patchEngine.validate(baseState, patch, prose: rendered);
        if (check.ok) {
          candidateState = runtime.patchEngine.apply(baseState, patch);
        } else {
          log.warn('session', 'swipe patch rejected: ${check.errors.map((PatchIssue i) => i.code).join(',')}');
        }
      }
    } on Object catch (e) {
      log.warn('session', 'swipe patch unparsable: $e');
    }

    final String swipeId = runtime.newId();
    String? snapshotId;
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
          turnId: target.turnId,
        );
      }
      runtime.swipes.insert(
        MessageSwipe(
          id: swipeId,
          messageId: target.id,
          branchId: branch.id,
          swipeIndex: runtime.swipes.nextIndex(target.id),
          content: content,
          segments: segments,
          reasoning: '',
          stateSnapshotId: snapshotId,
          turnId: target.turnId,
          createdAt: now,
        ),
      );
    });
    log.info('session', 'regenerated swipe for seq ${target.seq}');
    return runtime.swipes.forMessage(target.id).last;
  }

  // ---------------------------------------------------------------- editing

  /// Revision rows written for [messageId], newest first.
  List<MessageRevision> revisions(String messageId) =>
      runtime.messages.revisions(messageId);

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
    final String targetPath =
        CharacterStateResolver.canonicalizePath(_state, normalized, _cast);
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
  void deleteMessage(String messageId) {
    final Message? original = runtime.messages.byId(messageId);
    if (original == null) throw AppException(FailureKind.storage, '消息不存在');
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      runtime.messages.softDelete(messageId);
      runtime.memory.invalidateRangeInBranch(_story.id, original.branchId, original.seq);
      runtime.outlines.resetCompletedFrom(_story.id, original.seq);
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
  void editMessage(String messageId, String newText) {
    final Message? original = runtime.messages.byId(messageId);
    if (original == null) throw AppException(FailureKind.storage, '消息不存在');
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      runtime.messages.editContent(
        original,
        newText,
        revision: MessageRevision(
          id: runtime.newId(),
          messageId: messageId,
          content: original.content,
          reason: 'user edit',
          editedBy: RevisionAuthor.user,
          createdAt: now,
        ),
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
  }

  /// Deletes the newest message and rolls the branch head back one version.
  ///
  /// Undo is a real rollback, not a soft flag: state and transcript must agree, or
  /// the next generation will believe both versions at once.
  void undoLastMessage() {
    final List<Message> tail =
        runtime.messages.visibleTail(branchId: branch.id, limit: 8);
    if (tail.isEmpty) return;

    // Undo reverts a whole reply: the narration plus the player line that
    // produced it, so the player can retype instead of being left with an
    // orphaned input whose reply was deleted.
    final Message last = tail.first;
    final List<Message> removed = <Message>[last];
    if (last.role != MessageRole.user && tail.length > 1) {
      final Message prev = tail[1];
      final bool sameTurn = last.turnId == null ||
          prev.turnId == null ||
          prev.turnId == last.turnId;
      if (prev.role == MessageRole.user && sameTurn) removed.add(prev);
    }

    final int firstSeq = removed.map((Message m) => m.seq).reduce(math.min);
    final int target = firstSeq - 1;
    final StoryState? previous = runtime.states.atSeq(branch.id, target);
    final Set<String> turnIds = removed
        .map((Message m) => m.turnId)
        .whereType<String>()
        .toSet();

    // A turn record may only be dropped when every message it produced is going
    // away. An illustration borrows the text turn's id, so blindly deleting the
    // turn would erase the audit trail of a reply that is still on screen.
    final List<String> droppableTurns = turnIds
        .where((String turnId) {
          final int survivors = runtime.db.scalarInt(
            'SELECT count(*) FROM messages WHERE branch_id = ? AND turn_id = ? AND seq < ?',
            <Object?>[branch.id, turnId, firstSeq],
          );
          return survivors == 0;
        })
        .toList(growable: false);

    // head_version counts commits, revision counts applied patches; rolling the
    // head back to the *version the earliest removed message was written at*
    // keeps the counter monotonic in the way the CAS relies on.
    final int newHead = removed.map((Message m) => m.version).reduce(math.min);
    final int expectedHead = branch.headVersion;
    final DateTime undoAt = runtime.clock.nowUtc();

    runtime.db.write(() {
      for (final String turnId in droppableTurns) {
        runtime.db.db.execute(
          'DELETE FROM state_patches WHERE branch_id = ? AND turn_id = ?',
          <Object?>[branch.id, turnId],
        );
        runtime.db.db.execute('DELETE FROM turns WHERE id = ?', <Object?>[turnId]);
      }
      runtime.db.db.execute(
        'DELETE FROM state_snapshots WHERE branch_id = ? AND seq > ?',
        <Object?>[branch.id, target],
      );
      if (previous != null) {
        runtime.states.insertSnapshot(
          id: runtime.newId(),
          storyId: _story.id,
          branchId: branch.id,
          version: previous.revision,
          seq: target,
          state: previous,
          reason: 'undo',
          createdAt: runtime.clock.nowUtc(),
        );
      }
      runtime.db.db.execute(
        'DELETE FROM messages WHERE branch_id = ? AND seq >= ?',
        <Object?>[branch.id, firstSeq],
      );
      // Pending cast proposals from removed turns disappear with them; an
      // auto-created character is removed only if nothing else references it.
      _cleanupCastForTurns(turnIds, undoAt);
      // Outline completions ride on the replies that reported them: undo the
      // reply, undo the progress.
      runtime.outlines.resetCompletedFrom(_story.id, firstSeq);
      // Memory derived from the removed turns must never be recalled again
      // (shared character memories stay global, but stale story rows drop out).
      runtime.memory.invalidateRangeInBranch(_story.id, branch.id, firstSeq);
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
        // Someone advanced the branch while we were undoing: refuse rather than
        // silently writing a version that no longer matches the transcript.
        throw AppException(
          FailureKind.versionConflict,
          '故事在上一次操作期间发生了变化，撤销已取消，请刷新后重试',
        );
      }
      runtime.states.pruneSuperseded(branch.id);
    });
    load();
  }

  /// Creates a branch that diverges at [seq].
  Branch forkAt(int seq, String name) {
    final Message? at = runtime.messages
        .between(branchId: branch.id, fromSeq: seq, toSeq: seq)
        .firstOrNull;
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
  }) {
    final DateTime now = runtime.clock.nowUtc();
    final ProviderProfile provider = runtime.requireTextProvider(_story.settings);
    runtime.auth.assertAllowed(
      storyId: _story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );
    if (audit) _assertDailyBudget(_story.settings);

    // Retry reuses the stored player line, which already went through the input
    // rules once; filtering it twice would double-apply substitution rules.
    final String filtered = inputAlreadyFiltered ? input : _applyRegex(input, RegexStage.input);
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
        content: filtered,
        imagePaths: imagePaths,
        version: branch.headVersion,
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
      allowModelStateWrites: utilityProvider == null
          ? _story.settings.allowModelStateWrites
          : false,
      characterIntakeMode: utilityProvider == null
          ? _story.settings.characterIntakeMode
          : CharacterIntakeMode.off,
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
    final List<String> presetNotes = _presetNotes();
    final List<PromptNote> pluginNotes = _pluginPromptNotes(playerInput);
    final List<String> charNotes = _characterDirectiveNotes(speaker: speaker);
    final String? repetitionNote = _repetitionNote(transcript);
    final List<KnowledgeEntry> knowledge = _speakerKnowledge(speaker);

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
        extraSystemNotes: <String>[
          ...presetNotes,
          ...charNotes,
          if (repetitionNote != null) repetitionNote,
        ],
        promptNotes: pluginNotes,
        knowledge: knowledge,
        awayCharacterIds: _story.settings.awayCharacterIds.toSet(),
        memoryDiagnostics: gathered.diagnostics,
        directorNote: directorNote,
        now: now,
      ));
    }

    final CompiledPrompt compiled = _compileWithDegrade(
      bounded: bounded,
      provider: provider,
      build: build,
      sampling: sampling,
    );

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
          .map((PromptMessage m) => ChatMessage(m.role, m.content))
          .toList(growable: false),
      temperature: sampling.temperature,
      topP: sampling.topP,
      maxTokens: sampling.maxTokens,
      stream: _story.settings.streamingEnabled && provider.capabilities.streaming,
      stop: sampling.stopSequences,
      frequencyPenalty: sampling.frequencyPenalty,
      presencePenalty: sampling.presencePenalty,
      minP: sampling.minP,
    );

    return _Prepared(
      prompt: compiled,
      generation: generation,
      provider: provider,
      utilityProvider: utilityProvider,
      userMessage: userMessage,
      baseVersion: branch.headVersion,
      requestId: requestId ?? runtime.newId(),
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
        '输入约 $inputTokens tokens 加回复上限 ${sampling.maxTokens}，超过接口上下文上限 $window；请调低回复上限或上下文预算',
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
    _Prepared prepped,
    String prose,
    Turn turn,
  ) async {
    final ProviderProfile provider = prepped.utilityProvider!;
    runtime.auth.assertAllowed(
      storyId: _story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );
    final bool castEnabled = _story.settings.characterIntakeMode != CharacterIntakeMode.off;
    final int maxTokens = castEnabled ? 900 : 600;
    final ModelRoute? route = runtime.modelRouter.route(
      _story.settings,
      ModelTask.utilityExtract,
      maxTokens: maxTokens,
      temperature: 0.2,
    );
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
    final GenerationRequest request = runtime.modelRouter.buildRequest(
      route: route ??
          ModelRoute(
            task: ModelTask.utilityExtract,
            provider: provider,
            model: _story.settings.utilityModelId ?? provider.defaultModel,
          ),
      messages: <ChatMessage>[
        ChatMessage('system', instruction),
        ChatMessage(
          'user',
          '当前状态（v${_state.revision}）：\n${_state.toJsonString()}\n\n本回合正文：\n$prose',
        ),
      ],
      temperature: 0.2,
      topP: 0.9,
      maxTokens: maxTokens,
      stream: false,
    );
    try {
      final GenerationResult result = await runtime.textAdapter(provider).complete(request);
      final String block = extractFencedBlock(result.text, tag: 'state') ?? result.text;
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
      runtime.auth.record(
        id: runtime.newId(),
        storyId: _story.id,
        providerId: provider.id,
        category: DataCategory.chat,
        destination: sanitizeDestination(provider.baseUrl),
        model: request.model,
        estimatedTokens: (prose.length ~/ 3) + request.maxTokens,
        at: runtime.clock.nowUtc(),
      );
      return (
        patch: patch,
        castBlock: castEnabled ? extractFencedBlock(result.text, tag: 'cast') : null,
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

  String _applyRegex(String text, RegexStage stage) {
    if (!_story.settings.regexEnabled) return text;
    final List<RegexRule> rules = runtime.regexes.forStory(_story.id);
    if (rules.isEmpty) return text;
    return runtime.regexPipeline.apply(rules, text, stage, storyId: _story.id).text;
  }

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
    final List<StyleProfile> scoped = candidates
        .where((StyleProfile p) => p.storyId == _story.id)
        .toList(growable: false);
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

  /// Tavern `post_history_instructions` and `depth_prompt` for the active
  /// speaker/narrator, injected as author-note blocks near the tail of the
  /// prompt so card authors' behavioural directives actually take effect.
  List<String> _characterDirectiveNotes({Character? speaker}) {
    final Character? narrator = _story.settings.narratorCharacterId == null
        ? runtime.worlds.narrator(_story.worldId)
        : runtime.worlds.characterById(_story.settings.narratorCharacterId!);
    final List<Character> targets = <Character>[];
    void addTarget(Character? c) {
      if (c == null) return;
      if (targets.any((Character e) => e.id == c.id)) return;
      targets.add(c);
    }

    addTarget(narrator);
    addTarget(speaker);
    if (speaker == null) {
      // Solo/narrator turns have no explicit speaker: still honour card
      // directives from the most important cast members so a Tavern card's
      // post_history_instructions / depth_prompt actually reach the model.
      int added = 0;
      for (final Character c in CastDossier.ranked(_cast)) {
        final bool hasDirective =
            ((c.extra['postHistoryInstructions'] as String?)?.trim().isNotEmpty ?? false) ||
                (c.extra['depthPrompt'] is Map &&
                    ((c.extra['depthPrompt'] as Map)['prompt'] as String?)?.trim().isNotEmpty ==
                        true) ||
                (c.extra['depthPrompt'] is String &&
                    (c.extra['depthPrompt'] as String).trim().isNotEmpty);
        if (!hasDirective) continue;
        addTarget(c);
        added += 1;
        if (added >= 3) break;
      }
    }
    final List<String> notes = <String>[];
    for (final Character c in targets) {
      final String post = (c.extra['postHistoryInstructions'] as String?)?.trim() ?? '';
      if (post.isNotEmpty) notes.add('【角色历史后指令 · ${c.name}】\n$post');
      final Object? depth = c.extra['depthPrompt'];
      String depthText = '';
      if (depth is Map) {
        depthText = (depth['prompt'] as String?)?.trim() ?? '';
      } else if (depth is String) {
        depthText = depth.trim();
      }
      if (depthText.isNotEmpty) {
        notes.add('【角色深度提示 · ${c.name}】\n${CastDossier.clip(depthText, 400)}');
      }
    }
    return notes;
  }

  /// Prompt blocks contributed by the story's active Tavern-style preset.
  ///
  /// Markers (`worldInfoBefore`, `chatHistory`, …) are positional hints from the
  /// Tavern format: the compiler already has fixed slots for those sections, so
  /// they contribute no text here. Disabled blocks are skipped, which is what the
  /// editor's switches mean. Author's note is appended last so it reads as the
  /// most recent instruction rather than as world background.
  List<String> _presetNotes() {
    final Preset? preset = runtime.presets.defaultFor(_story.id);
    if (preset == null || !preset.enabled) return const <String>[];
    final List<String> notes = <String>[];
    for (final PresetBlock block in preset.blocks) {
      if (!block.enabled || block.isMarker) continue;
      final String body = block.content.trim();
      if (body.isEmpty) continue;
      notes.add(body);
    }
    final String note = preset.authorsNote.trim();
    if (note.isNotEmpty) notes.add('作者注：$note');
    // Plugin blocks are injected separately as attributed [PromptNote]s.
    return notes;
  }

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
