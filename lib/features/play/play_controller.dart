import 'dart:async';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../app/providers.dart';
import '../../core/context/context_compiler.dart';
import '../../core/domain/asset.dart';
import '../../core/domain/cast_proposal.dart';
import '../../core/domain/image_task.dart';
import '../../core/domain/message.dart';
import '../../core/domain/narrative_segments.dart';
import '../../core/domain/provider.dart';
import '../../core/domain/sampling.dart';
import '../../core/domain/state_patch.dart';
import '../../core/domain/story.dart';
import '../../core/domain/turn.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/auto_image_prompt_service.dart';
import '../../core/services/group_chat.dart';
import '../../core/services/story_session.dart';
import '../../core/services/turn_orchestrator.dart';
import '../../data/adapters/text_generation.dart';
import '../../l10n/strings.dart';

/// Mutable view of one story play session.
class PlayState {
  const PlayState({
    this.session,
    this.messages = const <Message>[],
    this.streaming = '',
    this.streamingReasoning = '',
    this.streamingSpeaker,
    this.busy = false,
    this.error,
    this.suggestions = const <String>[],
    this.trace,
    this.pending,
    this.pendingProposal,
    this.hasOlder = true,
    this.groupMode = false,
    this.anchorSeq,
    this.needsSetup = false,
    this.info,
    this.speakers = const <String>[],
    this.awayCharacterIds = const <String>{},
    this.nextSpeaker,
    this.stage,
    this.castProposals = const <CastProposal>[],
    this.lastTurn,
  });

  final StorySession? session;
  final List<Message> messages;

  /// Text streaming in right now, not yet committed.
  final String streaming;

  /// Chain-of-thought streaming in right now, shown in its own collapsed panel.
  final String streamingReasoning;
  final Character? streamingSpeaker;
  final bool busy;
  final AppException? error;
  final List<String> suggestions;
  final GenerationTrace? trace;

  /// A turn whose state patch is waiting for the user's confirmation.
  final Turn? pending;
  final String? pendingProposal;
  final bool hasOlder;
  final bool groupMode;

  /// When set, the list shows a window around this seq instead of the tail.
  final int? anchorSeq;

  /// True when no enabled text provider exists, so playing cannot work yet.
  final bool needsSetup;

  final String? info;
  final List<String> speakers;

  /// Characters the reader marked as off stage. View-only: the model still
  /// sees the whole cast in context, this only dims them in the ribbon.
  final Set<String> awayCharacterIds;

  /// Character picked to speak on the next turn ("点名"), consumed by [send].
  final Character? nextSpeaker;

  /// Coarse turn stage for progress feedback (never chain-of-thought).
  final TurnStage? stage;

  /// Pending AI cast proposals waiting for the reader.
  final List<CastProposal> castProposals;

  /// Most recent turn, kept for the read-only diagnostics panel.
  final Turn? lastTurn;

  PlayState copyWith({
    StorySession? session,
    List<Message>? messages,
    String? streaming,
    String? streamingReasoning,
    Character? streamingSpeaker,
    bool clearSpeaker = false,
    bool? busy,
    AppException? error,
    bool clearError = false,
    List<String>? suggestions,
    GenerationTrace? trace,
    Turn? pending,
    bool clearPending = false,
    String? pendingProposal,
    bool clearProposal = false,
    bool? hasOlder,
    bool? groupMode,
    int? anchorSeq,
    bool clearAnchor = false,
    bool? needsSetup,
    String? info,
    bool clearInfo = false,
    List<String>? speakers,
    Set<String>? awayCharacterIds,
    Character? nextSpeaker,
    bool clearNextSpeaker = false,
    TurnStage? stage,
    bool clearStage = false,
    List<CastProposal>? castProposals,
    Turn? lastTurn,
  }) {
    return PlayState(
      session: session ?? this.session,
      messages: messages ?? this.messages,
      streaming: streaming ?? this.streaming,
      streamingReasoning: streamingReasoning ?? this.streamingReasoning,
      streamingSpeaker: clearSpeaker ? null : (streamingSpeaker ?? this.streamingSpeaker),
      busy: busy ?? this.busy,
      error: clearError ? null : (error ?? this.error),
      suggestions: suggestions ?? this.suggestions,
      trace: trace ?? this.trace,
      pending: clearPending ? null : (pending ?? this.pending),
      pendingProposal:
          clearProposal ? null : (pendingProposal ?? this.pendingProposal),
      hasOlder: hasOlder ?? this.hasOlder,
      groupMode: groupMode ?? this.groupMode,
      anchorSeq: clearAnchor ? null : (anchorSeq ?? this.anchorSeq),
      needsSetup: needsSetup ?? this.needsSetup,
      info: clearInfo ? null : (info ?? this.info),
      speakers: speakers ?? this.speakers,
      awayCharacterIds: awayCharacterIds ?? this.awayCharacterIds,
      nextSpeaker: clearNextSpeaker ? null : (nextSpeaker ?? this.nextSpeaker),
      stage: clearStage ? null : (stage ?? this.stage),
      castProposals: castProposals ?? this.castProposals,
      lastTurn: lastTurn ?? this.lastTurn,
    );
  }
}

class PlayController extends StateNotifier<PlayState> {
  PlayController(this.ref, this.storyId) : super(const PlayState());

  final Ref ref;
  final String storyId;

  StreamSubscription<Object?>? _sub;
  bool _disposed = false;
  bool _rolling = false;
  final Set<String> _criticInFlight = <String>{};

  // Streaming deltas are coalesced into ~30fps state updates. Rebuilding the
  // message list per token (and re-concatenating the whole prose each time)
  // made long replies O(n²) and dropped frames on slow devices.
  final StringBuffer _pendingProse = StringBuffer();
  final StringBuffer _pendingReasoning = StringBuffer();
  Timer? _flushTimer;

  void _scheduleFlush() {
    _flushTimer ??= Timer(const Duration(milliseconds: 33), _flushStreaming);
  }

  void _flushStreaming() {
    _flushTimer?.cancel();
    _flushTimer = null;
    if (_disposed || (_pendingProse.isEmpty && _pendingReasoning.isEmpty)) return;
    final String prose = _pendingProse.toString();
    final String reasoning = _pendingReasoning.toString();
    _pendingProse.clear();
    _pendingReasoning.clear();
    state = state.copyWith(
      streaming: prose.isEmpty ? null : state.streaming + prose,
      streamingReasoning: reasoning.isEmpty ? null : state.streamingReasoning + reasoning,
    );
  }

  /// Drops any buffered deltas: the turn ended, so the committed message (or
  /// the error banner) replaces whatever was still in flight.
  void _discardStreaming() {
    _flushTimer?.cancel();
    _flushTimer = null;
    _pendingProse.clear();
    _pendingReasoning.clear();
  }

  Future<void> init() async {
    final Story? story = ref.read(runtimeProvider).stories.byId(storyId);
    if (story == null) {
      state = state.copyWith(
        error: AppException(FailureKind.storage, '故事不存在'),
      );
      return;
    }
    final StorySession session = StorySession(ref.read(runtimeProvider), story: story)..load();
    ref.read(runtimeProvider).stories.touchPlayed(storyId, ref.read(runtimeProvider).clock.nowUtc());
    // Surface the dead end up front: without a text provider every send fails
    // with notConfigured, but only after the user has typed a whole message.
    final bool needsSetup = ref
        .read(runtimeProvider)
        .providers
        .all(enabledOnly: true)
        .every((ProviderProfile p) => !p.kind.isTextKind || !p.capabilities.text);
    final List<Message> initial = session.recent(limit: 80);
    state = state.copyWith(
      session: session,
      messages: initial,
      hasOlder: initial.length >= 80,
      needsSetup: needsSetup,
      // Presence is persisted per story; the pinned speaker is not.
      awayCharacterIds: story.settings.awayCharacterIds.toSet(),
      castProposals: session.pendingCastProposals(),
      clearNextSpeaker: true,
      clearError: true,
      clearStage: true,
    );
    await _refreshSuggestions();
  }

  Future<void> loadOlder() async {
    final StorySession? session = state.session;
    if (session == null || state.messages.isEmpty) return;
    if (state.anchorSeq != null) return;
    final List<Message> older = session.older(beforeSeq: state.messages.first.seq, limit: 40);
    if (older.isEmpty) {
      state = state.copyWith(hasOlder: false);
      return;
    }
    state = state.copyWith(
      messages: <Message>[...older, ...state.messages],
      hasOlder: older.length >= 40,
    );
  }

  void toggleGroupMode() => state = state.copyWith(groupMode: !state.groupMode);

  /// Marks a character as on/off stage and persists the choice on the story.
  ///
  /// Presence affects the prompt (away characters' private memories and
  /// knowledge are excluded, and their cast line is marked absent), so it must
  /// survive reloads rather than living only in widget state. World state
  /// itself is untouched.
  void togglePresence(String characterId) {
    final Set<String> next = <String>{...state.awayCharacterIds};
    if (!next.remove(characterId)) next.add(characterId);
    state = state.copyWith(awayCharacterIds: next);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(storyId);
    if (story != null) {
      runtime.stories.updateSettings(
        storyId,
        story.settings.copyWith(awayCharacterIds: next.toList(growable: false)),
      );
      state.session?.load();
      state = state.copyWith(session: state.session);
    }
  }

  /// Picks who speaks next. Picking the same character again clears the pick.
  void pinNextSpeaker(Character? character) {
    if (character == null || state.nextSpeaker?.id == character.id) {
      state = state.copyWith(clearNextSpeaker: true);
      return;
    }
    state = state.copyWith(nextSpeaker: character);
  }

  /// Applies a user edit from the in-chat status bar and repaints immediately.
  void setUserStateValue(String path, Object? value) {
    final StorySession? session = state.session;
    if (session == null) return;
    session.setUserStateValue(path, value);
    state = state.copyWith(session: session);
    ref.read(dataRevisionProvider.notifier).state++;
  }

  /// Turns the optional in-chat status bar on or off for this story.
  Future<void> setStatusBarEnabled(bool value) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(storyId);
    if (story == null || story.settings.statusBarEnabled == value) return;
    runtime.stories.updateSettings(
      storyId,
      story.settings.copyWith(statusBarEnabled: value),
    );
    state.session?.load();
    state = state.copyWith(session: state.session);
    ref.read(dataRevisionProvider.notifier).state++;
  }

  /// Persists the reading mode so the next session opens the same way.
  Future<void> setScrollAvg(bool value) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(storyId);
    if (story == null || story.settings.scrollAvg == value) return;
    runtime.stories.updateSettings(storyId, story.settings.copyWith(scrollAvg: value));
    state.session?.load();
    ref.read(dataRevisionProvider.notifier).state++;
  }

  /// Returns true when the turn was accepted. False means the transcript is
  /// busy (or uninitialised) and the caller should keep the typed text.
  ///
  /// [text] may be empty: sending nothing is a legitimate way to ask the story
  /// to advance on its own.
  Future<bool> send(
    String text, {
    List<String> imagePaths = const <String>[],
    String? directorNote,
  }) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return false;
    // Writing from a search window would strand the transcript; go back first.
    if (state.anchorSeq != null) returnToLatest();
    final Character? speaker = state.nextSpeaker;
    final Set<String> away = Set<String>.of(state.awayCharacterIds);
    _discardStreaming();
    state = state.copyWith(
      busy: true,
      streaming: '',
      streamingReasoning: '',
      clearError: true,
      clearInfo: true,
      suggestions: const <String>[],
      clearSpeaker: true,
      clearNextSpeaker: true,
      stage: TurnStage.preparing,
    );

    if (state.groupMode) {
      _runGroup(
        session,
        text,
        imagePaths,
        speaker: speaker,
        directorNote: directorNote,
        awayCharacterIds: away,
      );
      return true;
    }
    _runSingle(session, text, imagePaths, speaker: speaker, directorNote: directorNote);
    return true;
  }

  /// Re-runs the last player line after a failed turn without duplicating the
  /// player's bubble. Returns false when the transcript is busy.
  Future<bool> retry() async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return false;
    if (state.anchorSeq != null) returnToLatest();
    _discardStreaming();
    state = state.copyWith(
      busy: true,
      streaming: '',
      streamingReasoning: '',
      clearError: true,
      clearInfo: true,
      suggestions: const <String>[],
      clearSpeaker: true,
      clearNextSpeaker: true,
      stage: TurnStage.preparing,
    );
    _sub = session.retryLastTurn().listen(
          _onEvent,
          onError: (Object e) => _onError(e),
          onDone: _onDone,
          cancelOnError: false,
        );
    return true;
  }

  void _runSingle(
    StorySession session,
    String text,
    List<String> imagePaths, {
    Character? speaker,
    String? directorNote,
  }) {
    _sub = TurnOrchestrator(session)
        .send(
          text,
          imagePaths: imagePaths,
          speaker: speaker,
          directorNote: directorNote,
        )
        .listen(
          _onEvent,
          onError: (Object e) => _onError(e),
          onDone: _onDone,
          cancelOnError: false,
        );
  }

  void _runGroup(
    StorySession session,
    String text,
    List<String> imagePaths, {
    Character? speaker,
    String? directorNote,
    Set<String> awayCharacterIds = const <String>{},
  }) {
    _sub = GroupChatRunner(session)
        .run(
          text,
          imagePaths: imagePaths,
          directorNote: directorNote,
          awayCharacterIds: awayCharacterIds,
          preferredSpeakerId: speaker?.id,
        )
        .listen(
      (GroupChatEvent event) {
        switch (event) {
          case final GroupPlanEvent event:
            final SpeakerPlan plan = event.plan;
            final String speakers = plan.speakers.map((Character c) => c.name).join(' → ');
            final String goal = event.scenePlan?.goal.trim() ?? '';
            state = state.copyWith(
              speakers: plan.speakers.map((Character c) => c.name).toList(growable: false),
              info: goal.isEmpty ? speakers : '$speakers · $goal',
            );
          case final GroupTurnEvent turn:
            _onEvent(turn.event, speaker: turn.speaker);
          case final GroupFinishedEvent done:
            _onDone(spoken: done.spoken);
        }
      },
      onError: (Object e) => _onError(e),
      onDone: () {
        if (state.busy) _onDone(spoken: 0);
      },
      cancelOnError: false,
    );
  }

  void _onEvent(TurnEvent event, {Character? speaker}) {
    switch (event) {
      case final TurnStarted started:
        _discardStreaming();
        final List<Message> messages = <Message>[
          ...state.messages,
          if (started.userMessage != null) started.userMessage!,
        ];
        state = state.copyWith(
          messages: messages,
          trace: started.trace,
          streaming: '',
          streamingReasoning: '',
          streamingSpeaker: speaker ?? state.streamingSpeaker,
        );
      case final TurnDelta delta:
        _pendingProse.write(delta.text);
        _scheduleFlush();
      case final TurnReasoningDelta delta:
        _pendingReasoning.write(delta.text);
        _scheduleFlush();
      case final TurnStageEvent stage:
        state = state.copyWith(stage: stage.stage);
      case final TurnCommitted committed:
        _finishTurn(committed.reply, pending: null, turn: committed.turn);
      case final TurnAwaitingConfirmation awaiting:
        _finishTurn(awaiting.reply, pending: awaiting.turn, turn: awaiting.turn);
      case final TurnFailed failed:
        state = state.copyWith(clearStage: true);
        _onError(failed.error);
    }
  }

  void _finishTurn(Message reply, {Turn? pending, Turn? turn}) {
    final StorySession? session = state.session;
    // Plugins observe the reply after it is committed; they cannot rewrite it.
    try {
      ref.read(runtimeProvider).pluginManager.afterReply(
            text: reply.content,
            storyId: storyId,
            worldId: session?.story.worldId,
          );
    } on Object {
      // A broken plugin must never break the reading screen.
    }
    _discardStreaming();
    // Append the committed reply instead of re-reading 120 rows after every
    // turn; only a search window (anchor) needs a full reload.
    List<Message> messages = state.messages;
    bool trimmed = false;
    if (session != null) {
      if (state.anchorSeq != null) {
        messages = session.recent(limit: 120);
      } else if (!messages.any((Message m) => m.id == reply.id)) {
        messages = <Message>[...messages, reply];
        if (messages.length > 240) {
          messages = messages.sublist(messages.length - 240);
          trimmed = true;
        }
      }
    }
    state = state.copyWith(
      messages: messages,
      hasOlder: trimmed || state.anchorSeq != null ? true : null,
      streaming: '',
      streamingReasoning: '',
      clearSpeaker: true,
      clearStage: true,
      pending: pending,
      clearPending: pending == null,
      pendingProposal: pending == null ? null : _proposalText(pending),
      clearProposal: pending == null,
      clearAnchor: true,
      lastTurn: turn,
      busy: false,
    );
    _refreshCastProposals();
    if (pending != null) return;
    // Auto-intake: surface a lightweight confirmation instead of a pending card.
    if (turn != null) {
      try {
        final List<CastProposal> resolved =
            ref.read(runtimeProvider).castProposals.forTurn(turn.id);
        final List<CastProposal> accepted = resolved
            .where((CastProposal p) =>
                p.status == CastProposalStatus.accepted &&
                p.characterId != null)
            .toList(growable: false);
        if (accepted.isNotEmpty) {
          final String names = accepted.map((CastProposal p) => p.draft.name).join('、');
          state = state.copyWith(
            info: ref.read(stringsProvider).t('play.castAccepted', <String, Object?>{'name': names}),
          );
        }
      } on Object {
        // Best-effort feedback only.
      }
    }
    unawaited(_afterCommit());
  }

  void _refreshCastProposals() {
    final StorySession? session = state.session;
    if (session == null) return;
    try {
      final List<CastProposal> pending = session.pendingCastProposals();
      state = state.copyWith(castProposals: pending);
    } on Object {
      // Never break the reading screen for an optional card.
    }
  }

  Future<void> acceptCastProposal(String proposalId, {CastProposalDraft? edits}) async {
    final StorySession? session = state.session;
    if (session == null) return;
    try {
      final Character created = session.acceptCastProposal(proposalId, edits: edits);
      _refreshCastProposals();
      ref.read(dataRevisionProvider.notifier).state++;
      state = state.copyWith(
        info: ref.read(stringsProvider).t('play.castAccepted', <String, Object?>{'name': created.name}),
      );
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    }
  }

  void dismissCastProposal(String proposalId) {
    final StorySession? session = state.session;
    if (session == null) return;
    session.dismissCastProposal(proposalId);
    _refreshCastProposals();
  }

  Future<void> acceptAllCastProposals() async {
    final StorySession? session = state.session;
    if (session == null) return;
    final List<CastProposal> pending = List<CastProposal>.of(state.castProposals);
    if (pending.isEmpty) return;
    final List<String> accepted = <String>[];
    final List<String> failed = <String>[];
    for (final CastProposal proposal in pending) {
      try {
        final Character created = session.acceptCastProposal(proposal.id);
        accepted.add(created.name);
      } on AppException catch (e) {
        failed.add('${proposal.draft.name}: ${e.message}');
      }
    }
    _refreshCastProposals();
    if (accepted.isNotEmpty) {
      ref.read(dataRevisionProvider.notifier).state++;
      state = state.copyWith(
        info: ref.read(stringsProvider).t(
          'play.castAccepted',
          <String, Object?>{'name': accepted.join('、')},
        ),
      );
    }
    if (failed.isNotEmpty) {
      state = state.copyWith(
        error: AppException(FailureKind.badRequest, failed.join('; ')),
      );
    }
  }

  void dismissAllCastProposals() {
    final StorySession? session = state.session;
    if (session == null) return;
    for (final CastProposal proposal in List<CastProposal>.of(state.castProposals)) {
      session.dismissCastProposal(proposal.id);
    }
    _refreshCastProposals();
  }

  Future<void> _afterCommit() async {
    final StorySession? session = state.session;
    if (session == null) return;
    // Suggestions and the memory roll are independent: run them concurrently
    // and never let a summary failure or a slow summary delay the follow-up
    // chips. Every failure is swallowed because the turn already committed.
    Future<void> roll() async {
      if (_rolling) return;
      _rolling = true;
      try {
        await ref.read(memoryServiceProvider).maybeRoll(
              session: session,
              uptoSeq: session.nextSeq,
            );
      } on Object catch (e) {
        ref.read(runtimeProvider).log.warn('memory', 'roll after commit failed: $e');
      } finally {
        _rolling = false;
      }
    }

    // Optional LLM critic: only when the reader explicitly enabled it, only
    // after the turn already committed, and never blocking the transcript or
    // suggestions. The result is appended to the stored turn trace so the
    // read-only diagnostics panel never needs to call a model.
    unawaited(_runOptionalCritic(session));

    try {
      await Future.wait<void>(<Future<void>>[
        roll(),
        _refreshSuggestions(),
      ]);
      await _maybeAutoIllustrate(session);
    } on Object {
      // Optional post-commit work must never break play.
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  Future<void> _runOptionalCritic(StorySession session) async {
    final Turn? turn = state.lastTurn;
    if (turn == null || !session.story.settings.enableCritic) return;
    if (!_criticInFlight.add(turn.id)) return;
    try {
      final AppRuntime runtime = ref.read(runtimeProvider);
      final Message? reply = turn.messageIds.isEmpty
          ? null
          : runtime.messages.byId(turn.messageIds.last);
      if (reply == null) return;
      final Character? speaker = reply.characterId == null
          ? null
          : runtime.worlds.characterById(reply.characterId!);
      await session.reviewOptionalCritic(turn: turn, reply: reply, speaker: speaker);
    } on Object catch (e) {
      ref.read(runtimeProvider).log.warn('critic', 'post-commit critic skipped: $e');
    } finally {
      _criticInFlight.remove(turn.id);
    }
  }

  /// Drafts and generates an illustration for the turn that just committed.
  ///
  /// This is the whole of `StorySettings.autoImagePrompt`: the text model writes
  /// the scene, then the picture is produced through the same task service a
  /// manual run uses, so validation, grants, cancellation and the single
  /// transaction all still apply.
  ///
  /// Every failure is swallowed on purpose. An illustration is decoration on top
  /// of a turn that already committed, so a missing image provider, a revoked
  /// grant or a provider error must never surface as a broken reading screen —
  /// and must never make the reader think their reply was lost.
  Future<void> _maybeAutoIllustrate(StorySession session) async {
    if (!session.story.settings.autoImagePrompt) return;
    if (_disposed) return;
    try {
      final AppRuntime runtime = ref.read(runtimeProvider);
      final List<ProviderProfile> imageProviders = runtime.providers
          .all(enabledOnly: true)
          .where((ProviderProfile p) => p.kind.isImageKind && p.capabilities.imageGeneration)
          .toList(growable: false);
      if (imageProviders.isEmpty) return;
      final String? remembered = runtime.settings.get('image.provider.${session.story.id}') ??
          runtime.settings.get('image.providerId');
      final ProviderProfile? provider = imageProviders
              .where((ProviderProfile p) => p.id == remembered)
              .firstOrNull ??
          imageProviders.firstOrNull;
      if (provider == null) return;

      // The draft is a text call, so it needs the chat grant; the picture itself
      // needs the image-prompt grant. Both are checked by the services, but
      // checking here avoids spending a model call that is bound to be refused.
      if (!runtime.auth.isAllowed(session.story.id, provider.id, DataCategory.imagePrompt)) {
        return;
      }

      final AutoImageDraft draft =
          await runtime.autoImagePromptService.draft(session: session);
      if (_disposed) return;

      final ImageRequest request = ImageRequest(
        mode: ImageMode.text2img,
        prompt: draft.prompt,
        negativePrompt: draft.negativePrompt,
        width: draft.frame.width,
        height: draft.frame.height,
      );
      final ImageTask task = runtime.imageTaskService.createDraft(
        mode: ImageMode.text2img,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        storyId: session.story.id,
        branchId: session.branch.id,
        providerId: provider.id,
        request: request,
      );
      runtime.imageTaskService.persistDraft(task);
      final Directory docs = await getApplicationDocumentsDirectory();
      final ImageTask result = await runtime.imageTaskService.run(
        task: task,
        request: request,
        provider: provider,
        imageDir: runtime.imageDir(docs.path),
        worldId: session.story.worldId,
      );
      if (_disposed) return;
      if (result.state == ImageTaskState.success) {
        reloadTranscript();
        ref.read(dataRevisionProvider.notifier).state++;
      }
    } on Object {
      // Deliberately silent: see the method doc.
    }
  }

  Future<void> _refreshSuggestions() async {
    final StorySession? session = state.session;
    if (session == null || !session.story.settings.suggestionsEnabled) return;
    try {
      final List<String> items = await ref.read(suggestionServiceProvider).suggest(
            session: session,
            count: session.story.settings.suggestionCount,
          );
      if (!_disposed && items.isNotEmpty) {
        state = state.copyWith(suggestions: items);
      }
    } on Object {
      // Suggestions are optional.
    }
  }

  void _onError(Object error) {
    final AppException e = error is AppException
        ? error
        : AppException(FailureKind.server, error.toString());
    _discardStreaming();
    if (e.kind == FailureKind.cancelled) {
      // The user pressed stop (or the adapter aborted): not an error worth a
      // red banner, just return the composer to idle.
      state = state.copyWith(
        streaming: '',
        streamingReasoning: '',
        busy: false,
        clearStage: true,
        clearSpeaker: true,
      );
      return;
    }
    if (e.kind == FailureKind.versionConflict || e.kind == FailureKind.requestConflict) {
      final StorySession? session = state.session;
      if (session != null) {
        session.load();
        state = state.copyWith(
          messages: session.recent(limit: 120),
          error: e,
          streaming: '',
          streamingReasoning: '',
          busy: false,
          clearStage: true,
          clearAnchor: true,
          clearSpeaker: true,
        );
        _refreshCastProposals();
        return;
      }
    }
    state = state.copyWith(
      streaming: '',
      streamingReasoning: '',
      busy: false,
      error: e,
      clearStage: true,
      clearSpeaker: true,
    );
  }

  void _onDone({int spoken = 0}) {
    if (_disposed) return;
    _discardStreaming();
    _sub = null;
    final StorySession? session = state.session;
    state = state.copyWith(
      // _finishTurn already appended each committed reply; only a stale search
      // window needs a re-read here.
      messages: session != null && state.anchorSeq != null
          ? session.recent(limit: 120)
          : state.messages,
      streaming: '',
      streamingReasoning: '',
      busy: false,
      clearStage: true,
      clearAnchor: true,
      clearSpeaker: true,
    );
    if (spoken > 0) unawaited(_afterCommit());
  }

  void stop() {
    // Abort the HTTP call itself, not just the Dart listener: a stopped turn
    // must stop consuming provider tokens.
    state.session?.cancelActiveGeneration();
    _sub?.cancel();
    _sub = null;
    _discardStreaming();
    state = state.copyWith(
      busy: false,
      streaming: '',
      streamingReasoning: '',
      clearStage: true,
      clearSpeaker: true,
    );
  }

  Future<void> applyPending() async {
    final StorySession? session = state.session;
    final Turn? pending = state.pending;
    if (session == null || pending == null) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      await session.confirmPatch(pending);
      final Turn? applied = ref.read(runtimeProvider).turns.byId(pending.id);
      state = state.copyWith(
        messages: session.recent(limit: 120),
        clearPending: true,
        clearProposal: true,
        lastTurn: applied ?? state.lastTurn,
        busy: false,
        info: ref.read(stringsProvider)['play.stateUpdated'],
      );
      _refreshCastProposals();
    } on AppException catch (e) {
      // Keep the proposal: the patch may still be applicable after the user
      // resolves whatever blocked it, and discarding it loses their turn.
      state = state.copyWith(busy: false, error: e);
    }
  }

  void discardPending() {
    state = state.copyWith(
      clearPending: true,
      clearProposal: true,
      info: ref.read(stringsProvider)['play.stateDiscarded'],
    );
  }

  void dismissError() => state = state.copyWith(clearError: true);

  void dismissInfo() => state = state.copyWith(clearInfo: true);

  Future<void> undo() async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true);
    try {
      session.undoLastMessage();
      state = state.copyWith(
        messages: session.recent(limit: 120),
        info: ref.read(stringsProvider)['play.undone'],
        clearAnchor: true,
        suggestions: const <String>[],
      );
      _refreshCastProposals();
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      // A failed undo must never leave the composer locked forever.
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  Future<void> editMessage(String id, String text) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      session.editMessage(id, text);
      state = state.copyWith(messages: _windowFor(session));
      _refreshCastProposals();
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// The visible transcript for the current view: a search window keeps its
  /// anchor, the live view reloads the tail.
  List<Message> _windowFor(StorySession session) {
    final int? anchor = state.anchorSeq;
    if (anchor != null) {
      return session
          .around(anchor, radius: 8)
          .where((Message m) => !m.deleted)
          .toList(growable: false);
    }
    return session.recent(limit: 120);
  }

  /// Shows or hides one message from future prompts, leaving it on screen.
  Future<void> setMessageIncluded(String id, {required bool include}) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      session.setMessageIncluded(id, include: include);
      state = state.copyWith(messages: _windowFor(session));
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// Soft-deletes one message. [restoreMessage] reverses it without shifting
  /// the seq of any later message.
  /// Pins a message as story canon (immune to summary invalidation).
  void pinMessageAsCanon(String id) {
    final StorySession? session = state.session;
    if (session == null) return;
    try {
      session.pinMessageAsCanon(id);
      ref.read(dataRevisionProvider.notifier).state++;
      state = state.copyWith(
        info: ref.read(stringsProvider)['play.pinnedCanon'],
      );
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    }
  }

  Future<void> deleteMessage(String id) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      session.deleteMessage(id);
      state = state.copyWith(messages: _windowFor(session));
      _refreshCastProposals();
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  Future<void> restoreMessage(String id) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      session.restoreMessage(id);
      state = state.copyWith(messages: _windowFor(session));
      _refreshCastProposals();
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  List<MessageRevision> revisionsOf(String id) =>
      ref.read(runtimeProvider).messages.revisions(id);

  /// Soft-deleted messages in the active branch, for the restore sheet.
  List<Message> hiddenMessages() {
    final String? branchId = state.session?.branch.id;
    if (branchId == null) return const <Message>[];
    return ref.read(runtimeProvider).messages.deletedInBranch(branchId);
  }

  /// Persists the unsent composer text (and optional director note) for this
  /// story. Empty strings remove the key so abandoned drafts do not linger.
  void saveDraft({required String text, String director = ''}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    if (text.trim().isEmpty) {
      runtime.settings.remove(storyDraftKey(storyId));
    } else {
      runtime.settings.set(storyDraftKey(storyId), text);
    }
    if (director.trim().isEmpty) {
      runtime.settings.remove(storyDirectorDraftKey(storyId));
    } else {
      runtime.settings.set(storyDirectorDraftKey(storyId), director);
    }
  }

  String draftText() => ref.read(runtimeProvider).settings.getOr(storyDraftKey(storyId), '');
  String directorDraftText() =>
      ref.read(runtimeProvider).settings.getOr(storyDirectorDraftKey(storyId), '');

  /// What the next generation will actually send, resolved against the
  /// provider's real capabilities. Null when no text provider is configured.
  SamplingPlan? samplingPlan() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(storyId) ?? state.session?.story;
    if (story == null) return null;
    try {
      final ProviderProfile provider = runtime.requireTextProvider(story.settings);
      return SamplingPlan.resolve(settings: story.settings, caps: provider.capabilities);
    } on AppException {
      return null;
    }
  }

  /// Moves the story to another branch (or reloads after a rename/delete).
  Future<void> switchBranch(String branchId) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Branch? branch = runtime.stories.branchById(branchId);
    if (branch == null || branch.storyId != storyId) return;
    final AppStrings s = ref.read(stringsProvider);
    final StorySession? session = state.session;
    if (session == null) {
      // Opened from a standalone sheet/test before the play controller loaded.
      runtime.stories.setActiveBranch(storyId, branchId);
      ref.read(dataRevisionProvider.notifier).state++;
      state = state.copyWith(
        info: s.t('branch.switched', <String, Object?>{'name': branch.name}),
      );
      return;
    }
    if (state.busy) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      runtime.stories.setActiveBranch(storyId, branchId);
      session.load();
      final List<Message> tail = session.recent(limit: 120);
      state = state.copyWith(
        messages: tail,
        hasOlder: tail.length >= 120,
        clearAnchor: true,
        clearPending: true,
        clearProposal: true,
        clearSpeaker: true,
        clearNextSpeaker: true,
        suggestions: const <String>[],
        awayCharacterIds: const <String>{},
        info: s.t('branch.switched', <String, Object?>{'name': branch.name}),
      );
      _refreshCastProposals();
      ref.read(dataRevisionProvider.notifier).state++;
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// Re-reads session metadata after a rename, without touching the transcript
  /// window or clearing pending suggestions.
  void refreshSession() {
    final StorySession? session = state.session;
    if (session == null) return;
    session.load();
    state = state.copyWith(messages: _windowFor(session));
    _refreshCastProposals();
  }

  /// Switches one assistant message to candidate [index]. The session moves the
  /// branch head and writes a snapshot, so the transcript and the world stay in
  /// agreement; this returns the new head version for the caller's snack bar.
  Future<int?> swipeTo(String messageId, int index) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return null;
    state = state.copyWith(busy: true, clearError: true);
    try {
      await session.swipeTo(messageId, index);
      state = state.copyWith(messages: session.recent(limit: 120));
      _refreshCastProposals();
      return session.headVersion;
    } on AppException catch (e) {
      state = state.copyWith(error: e);
      return null;
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// Asks for one more candidate and leaves the active slot untouched, so the
  /// reader can compare before committing. Returns the new candidate count.
  Future<int?> regenerateSwipe(String messageId) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return null;
    state = state.copyWith(busy: true, clearError: true);
    try {
      await session.regenerateSwipe(messageId);
      return session.swipesOf(messageId).length;
    } on AppException catch (e) {
      // A user-cancelled regeneration is not a failure worth a banner.
      if (e.kind != FailureKind.cancelled) state = state.copyWith(error: e);
      return null;
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// Rewrites the active candidate's prose after a per-block edit. A revision
  /// row is written first so the original wording is never lost.
  Future<void> updateSwipeSegment({
    required String messageId,
    required List<NarrativeSegment> segments,
  }) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    Message? message;
    for (final Message m in state.messages) {
      if (m.id == messageId) {
        message = m;
        break;
      }
    }
    state = state.copyWith(busy: true, clearError: true);
    try {
      if (message != null) {
        runtime.messages.insertRevision(
          MessageRevision(
            id: runtime.newId(),
            messageId: messageId,
            content: message.content,
            reason: 'segment edit',
            editedBy: RevisionAuthor.user,
            createdAt: runtime.clock.nowUtc(),
          ),
        );
      }
      session.updateActiveSwipe(
        messageId: messageId,
        content: segmentsToPlainText(segments),
        segments: segments,
      );
      state = state.copyWith(messages: session.recent(limit: 120));
      _refreshCastProposals();
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// Commits one of the imported openings as the branch's first message. No
  /// model call happens, so this also works for stories without a provider.
  Future<void> startWithGreeting(String text) async {
    final StorySession? session = state.session;
    final String trimmed = text.trim();
    if (session == null || state.busy || trimmed.isEmpty) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      await session.appendOpening(trimmed);
      state = state.copyWith(messages: session.recent(limit: 120), hasOlder: false);
    } on AppException catch (e) {
      state = state.copyWith(error: e);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  /// Re-reads the transcript after a side channel wrote to the branch, such as
  /// a generated illustration. Deliberately skips suggestion refresh so a
  /// local image write never triggers a model request.
  void reloadTranscript() {
    final StorySession? session = state.session;
    if (session == null) return;
    session.load();
    state = state.copyWith(messages: session.recent(limit: 120));
    _refreshCastProposals();
  }

  /// Shows a window around [seq] instead of the live tail, for search hits.
  Future<void> jumpToSeq(int seq) async {
    final StorySession? session = state.session;
    if (session == null) return;
    final List<Message> window = session.around(seq, radius: 8);
    if (window.isEmpty) return;
    state = state.copyWith(
      messages: window,
      anchorSeq: seq,
      hasOlder: false,
      clearInfo: true,
    );
  }

  /// Leaves the search window and shows the live tail again.
  void returnToLatest() {
    final StorySession? session = state.session;
    if (session == null) {
      state = state.copyWith(clearAnchor: true);
      return;
    }
    session.load();
    final List<Message> tail = session.recent(limit: 120);
    state = state.copyWith(
      messages: tail,
      hasOlder: tail.length >= 120,
      clearAnchor: true,
    );
    _refreshCastProposals();
  }

  Future<Branch?> fork(int seq, String name) async {
    final StorySession? session = state.session;
    if (session == null) return null;
    try {
      final Branch branch = session.forkAt(seq, name);
      state = state.copyWith(
        messages: session.recent(limit: 120),
        info: ref.read(stringsProvider).t(
          'play.forked',
          <String, Object?>{'seq': seq, 'name': branch.name},
        ),
      );
      _refreshCastProposals();
      return branch;
    } on AppException catch (e) {
      state = state.copyWith(error: e);
      return null;
    }
  }

  /// The exact request that would be sent for [text], for the preview sheet.
  CompiledPrompt? preview(String text) {
    final StorySession? session = state.session;
    if (session == null) return null;
    try {
      return session.preview(text);
    } on AppException {
      return null;
    }
  }

  String? _proposalText(Turn turn) {
    final StatePatch patch = turn.patch;
    if (patch.ops.isEmpty) return null;
    return patch.ops
        .map((PatchOp op) => '${op.kind.name} ${op.path}'
            '${op.value == null ? '' : ' = ${op.value}'}'
            '${op.reason.isEmpty ? '' : '（${op.reason}）'}')
        .join('\n');
  }

  @override
  void dispose() {
    _disposed = true;
    _flushTimer?.cancel();
    _sub?.cancel();
    super.dispose();
  }
}

/// Per-story composer draft keys in `app_meta`.
///
/// The composer controller lives in the widget, so an accidental back gesture
/// used to throw away a half-written reply. Saving the draft in settings keeps
/// it across navigation and process restarts without adding a table.
String storyDraftKey(String storyId) => 'story.draft.$storyId';
String storyDirectorDraftKey(String storyId) => 'story.director.$storyId';

final StateNotifierProviderFamily<PlayController, PlayState, String> playControllerProvider =
    StateNotifierProvider.family<PlayController, PlayState, String>(
  (Ref ref, String storyId) => PlayController(ref, storyId),
);
