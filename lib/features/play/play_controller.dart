import 'dart:async';
import 'dart:io';

import 'package:collection/collection.dart';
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
import '../../core/domain/turn_beat.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/auto_image_prompt_service.dart';
import '../../core/services/group_chat.dart';
import '../../core/services/story_session.dart';
import '../../core/services/turn_orchestrator.dart';
import '../../core/services/turn_post_commit_coordinator.dart';
import '../../core/services/turn_run_guard.dart';
import '../../data/adapters/text_generation.dart';
import '../../l10n/strings.dart';

enum PlayRunPhase {
  idle,
  preparing,
  generating,
  awaitingConfirmation,
  committing,
  finalizingBackground,
  cancelling,
  failed,
}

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
    this.phase = PlayRunPhase.idle,
    this.resumableBeatId,
    this.restoredDraft,
    this.draftVersion = 0,
    this.swipingMessageId,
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
  final PlayRunPhase phase;
  final String? resumableBeatId;
  final String? restoredDraft;
  final int draftVersion;
  final String? swipingMessageId;

  bool get canRetryGeneration {
    if (busy) return false;
    if (messages.isNotEmpty && messages.last.role == MessageRole.user) return true;
    if (resumableBeatId != null) return true;
    return error != null && lastTurn?.status == TurnStatus.failed;
  }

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
    PlayRunPhase? phase,
    String? resumableBeatId,
    bool clearResumableBeat = false,
    String? restoredDraft,
    int? draftVersion,
    String? swipingMessageId,
    bool clearSwipeTarget = false,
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
      pendingProposal: clearProposal ? null : (pendingProposal ?? this.pendingProposal),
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
      phase: phase ?? this.phase,
      resumableBeatId: clearResumableBeat ? null : (resumableBeatId ?? this.resumableBeatId),
      restoredDraft: restoredDraft ?? this.restoredDraft,
      draftVersion: draftVersion ?? this.draftVersion,
      swipingMessageId: clearSwipeTarget ? null : (swipingMessageId ?? this.swipingMessageId),
    );
  }
}

class PlayController extends StateNotifier<PlayState> {
  PlayController(
    this.ref,
    this.storyId, {
    TurnPostCommitCoordinator? postCommitCoordinator,
  })  : _injectedCoordinator = postCommitCoordinator,
        super(const PlayState());

  final Ref ref;
  final String storyId;
  final TurnPostCommitCoordinator? _injectedCoordinator;
  late final TurnPostCommitCoordinator _coordinator =
      _injectedCoordinator ?? TurnPostCommitCoordinator(ref.read(runtimeProvider));

  StreamSubscription<Object?>? _sub;
  TurnRunGuard? _activeRun;
  TurnRunGuard? _swipeRun;
  String? _activeBeatId;
  String _activeInput = '';
  final Set<String> _coordinatedTurns = <String>{};
  bool _disposed = false;
  final Set<String> _criticInFlight = <String>{};

  // Streaming deltas are coalesced into ~30fps state updates. Rebuilding the
  // message list per token (and re-concatenating the whole prose each time)
  // made long replies O(n²) and dropped frames on slow devices.
  final StringBuffer _pendingProse = StringBuffer();
  final StringBuffer _pendingReasoning = StringBuffer();
  Timer? _flushTimer;

  void _scheduleFlush() {
    _flushTimer ??= Timer(const Duration(milliseconds: 100), _flushStreaming);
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
    ref.read(runtimeProvider).stories.touchPlayed(
          storyId,
          ref.read(runtimeProvider).clock.nowUtc(),
        );
    final bool needsSetup = ref
        .read(runtimeProvider)
        .providers
        .all(enabledOnly: true)
        .every((ProviderProfile p) => !p.kind.isTextKind || !p.capabilities.text);
    final List<Message> initial = session.recent(limit: 80);
    final Turn? pending = session.pendingConfirmation();
    final String? lastUserId =
        initial.lastWhereOrNull((Message m) => m.role == MessageRole.user)?.id;
    final latestBeat = ref.read(runtimeProvider).beats.latestForBranch(session.branch.id);
    final String? resumableBeatId = latestBeat != null &&
            (latestBeat.status == 'failed' || latestBeat.status == 'interrupted') &&
            (latestBeat.userMessageId == null || latestBeat.userMessageId == lastUserId)
        ? latestBeat.id
        : null;
    state = state.copyWith(
      session: session,
      messages: initial,
      hasOlder: initial.length >= 80,
      needsSetup: needsSetup,
      busy: false,
      phase: PlayRunPhase.idle,
      pending: pending,
      clearPending: pending == null,
      pendingProposal: pending == null ? null : _proposalText(pending),
      clearProposal: pending == null,
      resumableBeatId: resumableBeatId,
      clearResumableBeat: resumableBeatId == null,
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
    unawaited(_sub?.cancel());
    _sub = null;
    final TurnRunGuard guard = _newGuard(session);
    _activeRun = guard;
    _activeInput = text;
    _activeBeatId = null;
    state = state.copyWith(
      busy: true,
      phase: PlayRunPhase.preparing,
      streaming: '',
      streamingReasoning: '',
      clearError: true,
      clearInfo: true,
      suggestions: const <String>[],
      clearSpeaker: true,
      clearNextSpeaker: true,
      clearResumableBeat: true,
      clearSwipeTarget: true,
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
        guard: guard,
      );
      return true;
    }
    _runSingle(
      session,
      text,
      imagePaths,
      speaker: speaker,
      directorNote: directorNote,
      guard: guard,
    );
    return true;
  }

  /// Re-runs the last player line after a failed turn without duplicating the
  /// player's bubble. Returns false when the transcript is busy.
  Future<bool> retry() async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return false;
    if (state.anchorSeq != null) returnToLatest();
    _discardStreaming();
    final AppRuntime runtime = ref.read(runtimeProvider);
    String? beatId = state.resumableBeatId;
    final TurnBeat? candidate = runtime.beats.latestResumable(session.branch.id);
    if (candidate != null) {
      final List<Message> visible = session.recent(limit: 40);
      final String? lastUserId =
          visible.lastWhereOrNull((Message m) => m.role == MessageRole.user)?.id;
      final bool sameBeat = candidate.userMessageId == null ||
          candidate.userMessageId == lastUserId ||
          candidate.id == beatId;
      final latest = runtime.beats.latestForBranch(session.branch.id);
      if (sameBeat &&
          latest?.id == candidate.id &&
          (latest?.status == 'failed' || latest?.status == 'interrupted')) {
        beatId = candidate.id;
      }
    }
    final String? resumeId =
        beatId != null && _beatBelongsToSession(runtime, beatId) ? beatId : null;
    {
      if (resumeId != null) {
        final TurnBeat? beat = runtime.beats.byId(resumeId);
        _activeInput = beat?.userMessageId == null
            ? ''
            : (runtime.messages.byId(beat!.userMessageId!)?.content ?? '');
        final TurnRunGuard guard = _newGuard(session, beatId: resumeId);
        _activeRun = guard;
        _activeBeatId = resumeId;
        state = state.copyWith(
          busy: true,
          groupMode: true,
          phase: PlayRunPhase.preparing,
          streaming: '',
          streamingReasoning: '',
          clearError: true,
          clearInfo: true,
          suggestions: const <String>[],
          clearSpeaker: true,
          clearNextSpeaker: true,
          stage: TurnStage.preparing,
        );
        _listenGroup(
          GroupChatRunner(session).resumeBeat(
            resumeId,
            runGuard: guard,
          ),
          session,
          guard,
        );
        return true;
      }
    }
    final List<Message> tail = session.recent(limit: 8);
    final Message? lastUser = tail.lastWhereOrNull((Message m) => m.role == MessageRole.user);
    if (tail.isEmpty || tail.last.role != MessageRole.user || lastUser == null) {
      state = state.copyWith(
        error: AppException(FailureKind.badRequest, '没有可重试的发言'),
      );
      return false;
    }
    _activeInput = lastUser.content;
    final TurnRunGuard guard = _newGuard(session);
    _activeRun = guard;
    state = state.copyWith(
      busy: true,
      phase: PlayRunPhase.preparing,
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
      (TurnEvent e) {
        if (_isActiveRun(guard)) _onEvent(e, runGuard: guard);
      },
      onError: (Object e) {
        if (_isActiveRun(guard)) _onError(e);
      },
      onDone: () {
        if (_isActiveRun(guard)) _onDone();
      },
      cancelOnError: false,
    );
    return true;
  }

  bool _beatBelongsToSession(AppRuntime runtime, String? beatId) {
    if (beatId == null) return false;
    final TurnBeat? beat = runtime.beats.byId(beatId);
    return beat != null && state.session != null && beat.branchId == state.session!.branch.id;
  }

  TurnRunGuard _newGuard(StorySession session, {String? beatId}) => TurnRunGuard(
        token: TurnRunToken(
          storyId: storyId,
          branchId: session.branch.id,
          branchHeadVersion: session.headVersion,
          beatId: beatId,
        ),
      );

  bool _isActiveRun(TurnRunGuard guard) =>
      !_disposed &&
      !guard.isCancelled &&
      identical(_activeRun, guard) &&
      state.session != null &&
      state.session!.branch.id == guard.token.branchId;

  void _runSingle(
    StorySession session,
    String text,
    List<String> imagePaths, {
    Character? speaker,
    String? directorNote,
    required TurnRunGuard guard,
  }) {
    _sub = TurnOrchestrator(session)
        .send(
      text,
      imagePaths: imagePaths,
      speaker: speaker,
      directorNote: directorNote,
      runGuard: guard,
    )
        .listen(
      (TurnEvent e) {
        if (_isActiveRun(guard)) _onEvent(e, runGuard: guard);
      },
      onError: (Object e) {
        if (_isActiveRun(guard)) _onError(e);
      },
      onDone: () {
        if (_isActiveRun(guard)) _onDone();
      },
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
    required TurnRunGuard guard,
  }) {
    _listenGroup(
      GroupChatRunner(session).run(
        text,
        imagePaths: imagePaths,
        directorNote: directorNote,
        awayCharacterIds: awayCharacterIds,
        preferredSpeakerId: speaker?.id,
        runGuard: guard,
      ),
      session,
      guard,
    );
  }

  void _listenGroup(
    Stream<GroupChatEvent> stream,
    StorySession session,
    TurnRunGuard guard,
  ) {
    bool finishedEventSeen = false;
    _sub = stream.listen(
      (GroupChatEvent event) {
        if (!_isActiveRun(guard)) return;
        switch (event) {
          case final GroupPlanEvent event:
            if (event.beatId != null) _activeBeatId = event.beatId;
            final SpeakerPlan plan = event.plan;
            final String speakers = plan.speakers.map((Character c) => c.name).join(' → ');
            final String goal = event.scenePlan?.goal.trim() ?? '';
            state = state.copyWith(
              busy: true,
              phase: PlayRunPhase.generating,
              speakers: plan.speakers.map((Character c) => c.name).toList(growable: false),
              info: goal.isEmpty ? speakers : '$speakers · $goal',
            );
          case final GroupTurnEvent turn:
            if (turn.beatId != null) _activeBeatId = turn.beatId;
            _onEvent(
              turn.event,
              speaker: turn.speaker,
              inGroup: true,
              runGuard: guard,
              beatId: turn.beatId ?? _activeBeatId,
            );
          case final GroupFinishedEvent done:
            finishedEventSeen = true;
            _finishGroupBeat(done, session, guard);
        }
      },
      onError: (Object e) {
        if (_isActiveRun(guard)) _onError(e, keepBusy: true);
      },
      onDone: () {
        if (_isActiveRun(guard) && !finishedEventSeen && state.busy) {
          _finishGroupBeat(
            GroupFinishedEvent(
              spoken: 0,
              stoppedByFailure: true,
              beatId: _activeBeatId,
            ),
            session,
            guard,
          );
        }
      },
      cancelOnError: false,
    );
  }

  void _onEvent(
    TurnEvent event, {
    Character? speaker,
    bool inGroup = false,
    TurnRunGuard? runGuard,
    String? beatId,
  }) {
    if (runGuard != null && !_isActiveRun(runGuard)) return;
    switch (event) {
      case final TurnStarted started:
        _discardStreaming();
        final List<Message> messages = <Message>[
          ...state.messages,
          if (started.userMessage != null &&
              !state.messages.any((Message m) => m.id == started.userMessage!.id))
            started.userMessage!,
        ];
        state = state.copyWith(
          messages: messages,
          trace: started.trace,
          busy: true,
          phase: inGroup ? PlayRunPhase.generating : PlayRunPhase.preparing,
          streaming: '',
          streamingReasoning: '',
          streamingSpeaker: speaker ?? state.streamingSpeaker,
          lastTurn: started.turn,
        );
      case final TurnDelta delta:
        if (!inGroup || state.busy) {
          _pendingProse.write(delta.text);
          _scheduleFlush();
        }
      case final TurnReasoningDelta delta:
        _pendingReasoning.write(delta.text);
        _scheduleFlush();
      case final TurnStageEvent stage:
        state = state.copyWith(
          stage: stage.stage,
          phase: stageToPhase(stage.stage),
        );
      case final TurnCommitted committed:
        _finishTurn(
          committed.reply,
          pending: null,
          turn: committed.turn,
          inGroup: inGroup,
        );
      case final TurnAwaitingConfirmation awaiting:
        _finishTurn(
          awaiting.reply,
          pending: awaiting.turn,
          turn: awaiting.turn,
          inGroup: inGroup,
        );
      case final TurnFailed failed:
        if (inGroup) {
          state = state.copyWith(
            lastTurn: failed.turn ?? state.lastTurn,
            resumableBeatId: beatId ?? _activeBeatId,
          );
          _onError(failed.error, keepBusy: true);
        } else {
          state = state.copyWith(clearStage: true, lastTurn: failed.turn);
          _onError(failed.error);
        }
    }
  }

  PlayRunPhase stageToPhase(TurnStage stage) => switch (stage) {
        TurnStage.preparing || TurnStage.recalling => PlayRunPhase.preparing,
        TurnStage.generating || TurnStage.validating => PlayRunPhase.generating,
        TurnStage.committing => PlayRunPhase.committing,
      };

  void _finishTurn(
    Message reply, {
    Turn? pending,
    Turn? turn,
    bool inGroup = false,
  }) {
    final StorySession? session = state.session;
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
      clearPending: pending == null && !inGroup,
      pendingProposal: pending == null ? null : _proposalText(pending),
      clearProposal: pending == null && !inGroup,
      clearAnchor: true,
      lastTurn: turn,
      busy: inGroup,
      phase: inGroup
          ? (pending != null ? PlayRunPhase.awaitingConfirmation : PlayRunPhase.generating)
          : (pending != null
              ? PlayRunPhase.awaitingConfirmation
              : PlayRunPhase.finalizingBackground),
      clearResumableBeat: !inGroup,
    );
    _refreshCastProposals();
    if (!inGroup && pending != null) return;
    if (!inGroup && turn != null) {
      _reportAcceptedCast(turn);
      unawaited(_runSinglePostCommit(turn, session));
    }
  }

  void _reportAcceptedCast(Turn turn) {
    try {
      final List<CastProposal> resolved = ref.read(runtimeProvider).castProposals.forTurn(turn.id);
      final List<CastProposal> accepted = resolved
          .where(
              (CastProposal p) => p.status == CastProposalStatus.accepted && p.characterId != null)
          .toList(growable: false);
      if (accepted.isNotEmpty) {
        final String names = accepted.map((CastProposal p) => p.draft.name).join('、');
        state = state.copyWith(
          info: ref.read(stringsProvider).t(
            'play.castAccepted',
            <String, Object?>{'name': names},
          ),
        );
      }
    } on Object {
      // Best-effort feedback only.
    }
  }

  void _finishGroupBeat(
    GroupFinishedEvent done,
    StorySession session,
    TurnRunGuard guard,
  ) {
    if (!_isActiveRun(guard)) return;
    final String? beatId = done.beatId ?? _activeBeatId;
    final Map<String, Turn> turnsById = <String, Turn>{};
    if (beatId != null) {
      for (final TurnBeatItem item in ref.read(runtimeProvider).beats.items(beatId)) {
        final String? tid = item.turnId;
        if (tid == null) continue;
        final Turn? t = ref.read(runtimeProvider).turns.byId(tid);
        if (t != null && t.status != TurnStatus.failed && t.status != TurnStatus.cancelled) {
          turnsById[t.id] = t;
        }
      }
    }
    final List<Turn> turns = turnsById.values.toList();
    final bool hasPendingPatches =
        turns.any((Turn t) => t.status == TurnStatus.awaitingConfirmation);
    _activeBeatId = null;
    _discardStreaming();
    state = state.copyWith(
      messages: session.recent(limit: 120),
      streaming: '',
      streamingReasoning: '',
      busy: false,
      phase: hasPendingPatches
          ? PlayRunPhase.awaitingConfirmation
          : (turns.isEmpty || done.stoppedByFailure
              ? (done.cancelled ? PlayRunPhase.idle : PlayRunPhase.failed)
              : PlayRunPhase.finalizingBackground),
      clearStage: true,
      clearSpeaker: true,
      clearAnchor: true,
      resumableBeatId: done.stoppedByFailure ? beatId : null,
      clearResumableBeat: !done.stoppedByFailure,
      clearInfo: done.cancelled,
    );
    _refreshCastProposals();
    if (!done.stoppedByFailure && turns.isNotEmpty && !hasPendingPatches) {
      unawaited(_runBeatPostCommit(session, turns, beatId));
    } else if (state.phase == PlayRunPhase.failed && state.error == null) {
      state = state.copyWith(phase: PlayRunPhase.idle);
    }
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
        info: ref
            .read(stringsProvider)
            .t('play.castAccepted', <String, Object?>{'name': created.name}),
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

  PostCommitHooks _postCommitHooks(StorySession session) => PostCommitHooks(
        summaryRoll: (Turn _) async {
          await ref.read(memoryServiceProvider).maybeRoll(
                session: session,
                uptoSeq: session.nextSeq,
              );
        },
        suggestions: (Turn _) => _refreshSuggestions(
          expectedBranchId: session.branch.id,
          expectedHeadVersion: session.headVersion,
        ),
        critic: (Turn turn) => _runOptionalCritic(session, turn: turn),
        autoImage: (Turn _) => _maybeAutoIllustrate(session),
      );

  Future<void> _runSinglePostCommit(Turn turn, StorySession? session) async {
    if (session == null || !_coordinatedTurns.add(turn.id)) return;
    final String branchId = session.branch.id;
    try {
      final Turn current = ref.read(runtimeProvider).turns.byId(turn.id) ?? turn;
      await _coordinator.runForTurn(
        session,
        current,
        hooks: _postCommitHooks(session),
      );
    } on Object catch (e) {
      ref.read(runtimeProvider).log.warn('turn', 'post-commit coordinator failed: $e');
    } finally {
      if (!_disposed &&
          session.branch.id == branchId &&
          !state.busy &&
          state.phase == PlayRunPhase.finalizingBackground) {
        state = state.copyWith(phase: PlayRunPhase.idle);
      }
    }
  }

  Future<void> _runBeatPostCommit(
    StorySession session,
    List<Turn> turns,
    String? beatId,
  ) async {
    final String branchId = session.branch.id;
    try {
      await _coordinator.runForTurns(
        session,
        turns,
        scopeKey: beatId == null ? null : 'beat:$beatId',
        hooks: _postCommitHooks(session),
      );
    } on Object catch (e) {
      ref.read(runtimeProvider).log.warn('turn', 'beat coordinator failed: $e');
    } finally {
      if (!_disposed &&
          session.branch.id == branchId &&
          !state.busy &&
          state.phase == PlayRunPhase.finalizingBackground) {
        state = state.copyWith(phase: PlayRunPhase.idle);
      }
    }
  }

  Future<void> _runOptionalCritic(StorySession session, {Turn? turn}) async {
    final Turn? resolvedTurn = turn ?? state.lastTurn;
    if (resolvedTurn == null || !session.story.settings.enableCritic) return;
    final Turn activeTurn = resolvedTurn;
    if (!_criticInFlight.add(activeTurn.id)) return;
    try {
      final AppRuntime runtime = ref.read(runtimeProvider);
      final Message? reply =
          activeTurn.messageIds.isEmpty ? null : runtime.messages.byId(activeTurn.messageIds.last);
      if (reply == null) return;
      final Character? speaker =
          reply.characterId == null ? null : runtime.worlds.characterById(reply.characterId!);
      await session.reviewOptionalCritic(turn: activeTurn, reply: reply, speaker: speaker);
    } on Object catch (e) {
      ref.read(runtimeProvider).log.warn('critic', 'post-commit critic skipped: $e');
    } finally {
      _criticInFlight.remove(activeTurn.id);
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
      final ProviderProfile? provider =
          imageProviders.where((ProviderProfile p) => p.id == remembered).firstOrNull ??
              imageProviders.firstOrNull;
      if (provider == null) return;

      // The draft is a text call, so it needs the chat grant; the picture itself
      // needs the image-prompt grant. Both are checked by the services, but
      // checking here avoids spending a model call that is bound to be refused.
      if (!runtime.auth.isAllowed(session.story.id, provider.id, DataCategory.imagePrompt)) {
        return;
      }

      final AutoImageDraft draft = await runtime.autoImagePromptService.draft(session: session);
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

  Future<void> _refreshSuggestions({
    String? expectedBranchId,
    int? expectedHeadVersion,
  }) async {
    final StorySession? session = state.session;
    if (session == null || !session.story.settings.suggestionsEnabled) return;
    final String branchId = expectedBranchId ?? session.branch.id;
    final int head = expectedHeadVersion ?? session.headVersion;
    try {
      final List<String> items = await ref.read(suggestionServiceProvider).suggest(
            session: session,
            count: session.story.settings.suggestionCount,
          );
      if (!_disposed &&
          items.isNotEmpty &&
          state.session?.branch.id == branchId &&
          session.headVersion == head &&
          !state.busy) {
        state = state.copyWith(suggestions: items);
      } else if (!_disposed && items.isNotEmpty) {
        ref.read(runtimeProvider).log.info(
              'suggestions',
              'discarded superseded suggestion result for $branchId',
            );
      }
    } on Object {
      // Suggestions are optional.
    }
  }

  void _onError(Object error, {bool keepBusy = false}) {
    final AppException e =
        error is AppException ? error : AppException(FailureKind.server, error.toString());
    _discardStreaming();
    if (e.kind == FailureKind.cancelled) {
      // The user pressed stop (or the adapter aborted): not an error worth a
      // red banner, just return the composer to idle.
      state = state.copyWith(
        streaming: '',
        streamingReasoning: '',
        busy: keepBusy,
        phase: keepBusy ? state.phase : PlayRunPhase.idle,
        clearStage: !keepBusy,
        clearSpeaker: !keepBusy,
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
          busy: keepBusy,
          clearStage: !keepBusy,
          clearAnchor: true,
          clearSpeaker: !keepBusy,
          phase: keepBusy ? state.phase : PlayRunPhase.failed,
        );
        _refreshCastProposals();
        return;
      }
    }
    state = state.copyWith(
      streaming: '',
      streamingReasoning: '',
      busy: keepBusy,
      phase: keepBusy ? state.phase : PlayRunPhase.failed,
      error: e,
      clearStage: !keepBusy,
      clearSpeaker: !keepBusy,
      lastTurn: state.lastTurn,
    );
  }

  void _onDone() {
    if (_disposed) return;
    _discardStreaming();
    _sub = null;
    final StorySession? session = state.session;
    state = state.copyWith(
      messages:
          session != null && state.anchorSeq != null ? session.recent(limit: 120) : state.messages,
      streaming: '',
      streamingReasoning: '',
      busy: false,
      phase: state.pending != null ? PlayRunPhase.awaitingConfirmation : PlayRunPhase.idle,
      clearStage: true,
      clearAnchor: true,
      clearSpeaker: true,
    );
  }

  /// Always reachable during preparing, streaming, swipe regeneration and group
  /// beats. Partial prose goes to the composer draft; swipe previews are dropped.
  void stop() => unawaited(cancelActiveRun());

  Future<void> cancelActiveRun() async {
    final bool wasSwipe = _swipeRun != null;
    final String partial = '${state.streaming}${_pendingProse.toString()}';
    final TurnRunGuard? activeGuard = _activeRun;
    final TurnRunGuard? swipeGuard = _swipeRun;
    final String? beatId = _activeBeatId;
    final String originalInput = _activeInput;
    _activeRun = null;
    _swipeRun = null;
    _activeBeatId = null;
    final StreamSubscription<Object?>? subscription = _sub;
    _sub = null;

    activeGuard?.cancel();
    swipeGuard?.cancel();
    final StorySession? session = state.session;
    session?.cancelActiveGeneration();
    if (beatId != null && session != null) {
      session.cancelActiveBeat(beatId);
    }
    _discardStreaming();
    state = state.copyWith(
      busy: false,
      phase: PlayRunPhase.cancelling,
      clearStage: true,
      clearSpeaker: true,
    );
    if (subscription != null) {
      // Never make the stop button wait on a stalled Dart generator: HTTP
      // cancellation and DB terminal status were already issued synchronously,
      // and run-token checks reject any late callbacks.
      unawaited(subscription.cancel().then<void>((_) {}, onError: (Object _) {}));
    }

    String? restored;
    if (!wasSwipe && session != null) {
      final String existingDraft = draftText();
      final bool lastIsUser = session.recent(limit: 1).lastOrNull?.role == MessageRole.user;
      if (partial.trim().isNotEmpty && existingDraft.trim().isEmpty) {
        restored = partial;
      } else if (partial.trim().isEmpty &&
          !lastIsUser &&
          originalInput.trim().isNotEmpty &&
          existingDraft.trim().isEmpty) {
        restored = originalInput;
      }
      if (restored != null) {
        saveDraft(text: restored, director: directorDraftText());
      }
    }
    if (_disposed) return;
    final AppStrings s = ref.read(stringsProvider);
    state = state.copyWith(
      busy: false,
      phase: PlayRunPhase.idle,
      streaming: '',
      streamingReasoning: '',
      clearStage: true,
      clearSpeaker: true,
      clearError: true,
      clearSwipeTarget: true,
      restoredDraft: restored,
      draftVersion: restored == null ? state.draftVersion : state.draftVersion + 1,
      info: restored != null ? s['play.cancelledDraft'] : null,
    );
  }

  Future<void> applyPending({List<int>? selectedIndices}) async {
    final StorySession? session = state.session;
    final Turn? pending = state.pending ?? session?.pendingConfirmation();
    if (session == null || pending == null || state.busy) return;
    state = state.copyWith(
      busy: true,
      phase: PlayRunPhase.committing,
      clearError: true,
    );
    try {
      await session.resolvePatch(pending, selectedIndices: selectedIndices);
      final Turn applied = ref.read(runtimeProvider).turns.byId(pending.id) ?? pending;
      final Turn? nextPending = session.pendingConfirmation();
      state = state.copyWith(
        messages: session.recent(limit: 120),
        pending: nextPending,
        clearPending: nextPending == null,
        pendingProposal: nextPending == null ? null : _proposalText(nextPending),
        clearProposal: nextPending == null,
        lastTurn: applied,
        busy: false,
        phase: nextPending == null
            ? PlayRunPhase.finalizingBackground
            : PlayRunPhase.awaitingConfirmation,
        info: ref.read(stringsProvider)['play.stateUpdated'],
      );
      _refreshCastProposals();
      ref.read(dataRevisionProvider.notifier).state++;
      _schedulePostCommitAfterPatchResolution(session, applied);
    } on AppException catch (e) {
      state = state.copyWith(busy: false, phase: PlayRunPhase.failed, error: e);
    }
  }

  void _schedulePostCommitAfterPatchResolution(
    StorySession session,
    Turn resolvedTurn,
  ) {
    final String? beatId = resolvedTurn.beatId;
    if (beatId == null) {
      unawaited(_runSinglePostCommit(resolvedTurn, session));
      return;
    }
    unawaited(() async {
      final int stillPending = ref.read(runtimeProvider).db.scalarInt(
        "SELECT count(*) FROM turns WHERE beat_id = ? AND status = 'awaitingConfirmation'",
        <Object?>[beatId],
      );
      if (stillPending > 0) return;
      final List<Turn> beatTurns = ref
          .read(runtimeProvider)
          .db
          .query('SELECT * FROM turns WHERE beat_id = ?', <Object?>[beatId])
          .map(Turn.fromRow)
          .toList(growable: false);
      await _runBeatPostCommit(session, beatTurns, beatId);
    }());
  }

  Future<void> rejectPending() => discardPending();

  Future<void> discardPending() async {
    final StorySession? session = state.session;
    final Turn? pending = state.pending ?? session?.pendingConfirmation();
    if (session == null || pending == null || state.busy) return;
    state = state.copyWith(
      busy: true,
      phase: PlayRunPhase.committing,
      clearError: true,
    );
    try {
      final Turn rejected = await session.rejectPatch(pending.id);
      final Turn? nextPending = session.pendingConfirmation();
      state = state.copyWith(
        messages: session.recent(limit: 120),
        pending: nextPending,
        clearPending: nextPending == null,
        pendingProposal: nextPending == null ? null : _proposalText(nextPending),
        clearProposal: nextPending == null,
        lastTurn: rejected,
        busy: false,
        phase: nextPending == null
            ? PlayRunPhase.finalizingBackground
            : PlayRunPhase.awaitingConfirmation,
        info: ref.read(stringsProvider)['play.stateDiscarded'],
      );
      _refreshCastProposals();
      _schedulePostCommitAfterPatchResolution(session, rejected);
    } on AppException catch (e) {
      state = state.copyWith(busy: false, phase: PlayRunPhase.failed, error: e);
    }
  }

  void dismissError() => state = state.copyWith(
      clearError: true,
      phase: state.phase == PlayRunPhase.failed ? PlayRunPhase.idle : state.phase);

  void dismissInfo() => state = state.copyWith(clearInfo: true);

  Future<void> undo() async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true, phase: PlayRunPhase.committing);
    try {
      final String? playerText = session.undoLastMessage();
      final String existingDraft = draftText();
      String? restoredDraft;
      if (playerText != null && playerText.trim().isNotEmpty && existingDraft.trim().isEmpty) {
        restoredDraft = playerText;
        saveDraft(text: playerText, director: directorDraftText());
      }
      final Turn? pending = session.pendingConfirmation();
      state = state.copyWith(
        messages: session.recent(limit: 120),
        pending: pending,
        clearPending: pending == null,
        pendingProposal: pending == null ? null : _proposalText(pending),
        clearProposal: pending == null,
        info: ref.read(stringsProvider)['play.undone'],
        clearAnchor: true,
        suggestions: const <String>[],
        phase: PlayRunPhase.idle,
        restoredDraft: restoredDraft,
        draftVersion: restoredDraft == null ? state.draftVersion : state.draftVersion + 1,
      );
      ref.read(dataRevisionProvider.notifier).state++;
      _refreshCastProposals();
    } on AppException catch (e) {
      state = state.copyWith(error: e, phase: PlayRunPhase.failed);
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  Future<bool> undoLastEdit() async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return false;
    state = state.copyWith(busy: true, phase: PlayRunPhase.committing);
    try {
      final bool ok = session.undoLastEdit();
      if (ok) {
        state = state.copyWith(
          messages: _windowFor(session),
          info: ref.read(stringsProvider)['play.undone'],
          phase: PlayRunPhase.idle,
        );
        ref.read(dataRevisionProvider.notifier).state++;
      }
      return ok;
    } on AppException catch (e) {
      state = state.copyWith(error: e, phase: PlayRunPhase.failed);
      return false;
    } finally {
      if (!_disposed) state = state.copyWith(busy: false);
    }
  }

  Future<void> editMessage(
    String id,
    String text, {
    bool rollbackState = false,
    bool replayLaterPatches = false,
  }) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return;
    state = state.copyWith(busy: true, clearError: true);
    try {
      session.editMessage(
        id,
        text,
        rollbackState: rollbackState,
        replayLaterPatches: replayLaterPatches,
      );
      state = state.copyWith(messages: _windowFor(session));
      ref.read(dataRevisionProvider.notifier).state++;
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

  List<MessageRevision> revisionsOf(String id) => ref.read(runtimeProvider).messages.revisions(id);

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
    if (state.busy) await cancelActiveRun();
    state = state.copyWith(busy: true, phase: PlayRunPhase.preparing, clearError: true);
    try {
      runtime.stories.setActiveBranch(storyId, branchId);
      session.load();
      final List<Message> tail = session.recent(limit: 120);
      final Turn? pending = session.pendingConfirmation();
      state = state.copyWith(
        messages: tail,
        hasOlder: tail.length >= 120,
        clearAnchor: true,
        pending: pending,
        clearPending: pending == null,
        pendingProposal: pending == null ? null : _proposalText(pending),
        clearProposal: pending == null,
        clearSpeaker: true,
        clearNextSpeaker: true,
        clearResumableBeat: true,
        phase: PlayRunPhase.idle,
        suggestions: const <String>[],
        awayCharacterIds:
            runtime.stories.byId(storyId)?.settings.awayCharacterIds.toSet() ?? const <String>{},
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
  Future<int?> regenerateSwipe(
    String messageId, {
    String? directorNote,
    String? regenerateNote,
  }) async {
    final StorySession? session = state.session;
    if (session == null || state.busy) return null;
    _discardStreaming();
    final TurnRunGuard guard = _newGuard(session);
    _swipeRun = guard;
    state = state.copyWith(
      busy: true,
      phase: PlayRunPhase.generating,
      streaming: '',
      streamingReasoning: '',
      clearError: true,
      clearInfo: true,
      swipingMessageId: messageId,
    );
    try {
      await session.regenerateSwipe(
        messageId,
        directorNote: directorNote,
        regenerateNote: regenerateNote,
        runGuard: guard,
        onDelta: (String delta) {
          if (!_disposed && identical(_swipeRun, guard)) {
            _pendingProse.write(delta);
            _scheduleFlush();
          }
        },
      );
      if (_disposed || !identical(_swipeRun, guard)) return null;
      state = state.copyWith(messages: session.recent(limit: 120));
      ref.read(dataRevisionProvider.notifier).state++;
      return session.swipesOf(messageId).length;
    } on AppException catch (e) {
      if (identical(_swipeRun, guard) && e.kind != FailureKind.cancelled && !_disposed) {
        state = state.copyWith(error: e);
      }
      return null;
    } on Object catch (e) {
      if (identical(_swipeRun, guard) && !_disposed) {
        state = state.copyWith(error: AppException(FailureKind.server, '$e'));
      }
      return null;
    } finally {
      if (!_disposed && identical(_swipeRun, guard)) {
        _swipeRun = null;
        _discardStreaming();
        state = state.copyWith(
          busy: false,
          phase: PlayRunPhase.idle,
          streaming: '',
          streamingReasoning: '',
          clearStage: true,
          clearSpeaker: true,
          clearSwipeTarget: true,
        );
      }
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
        content: message?.content ?? '',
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
      await session.selectOpeningGreeting(trimmed);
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
    if (_disposed) return;
    _disposed = true;
    _activeRun?.cancel();
    _swipeRun?.cancel();
    _activeRun = null;
    _swipeRun = null;
    if (_activeBeatId != null) {
      state.session?.cancelActiveBeat(_activeBeatId!);
    } else {
      state.session?.cancelActiveGeneration();
    }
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
