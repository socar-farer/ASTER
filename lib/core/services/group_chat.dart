import 'dart:convert';

import 'package:collection/collection.dart';

import '../domain/message.dart';
import '../domain/turn_beat.dart';
import '../domain/world.dart';
import '../failures.dart';
import 'scene_manager.dart';
import 'story_session.dart';
import 'turn_orchestrator.dart';
import 'turn_run_guard.dart';

/// Who speaks in the next beat, and why.
///
/// The scheduler is deliberately a pure function of (cast, recent transcript,
/// player input): no randomness, no hidden state, so the same beat always
/// produces the same order and a test can assert on it.
class SpeakerPlan {
  const SpeakerPlan({
    required this.speakers,
    required this.scores,
    required this.notes,
  });

  final List<Character> speakers;
  final Map<String, double> scores;
  final List<String> notes;

  bool get isEmpty => speakers.isEmpty;
}

/// Bounded, per-character turn taking.
///
/// Rules the doc asks for are all expressed as weights here: characters who have
/// not spoken in a while drift up, whoever just spoke is pushed down, and a
/// character whose name the player just used jumps to the front.
class GroupChatScheduler {
  GroupChatScheduler({
    this.maxSpeakersPerBeat = 3,
    this.hardMaxSpeakers = 4,
    this.maxConsecutiveSame = 2,
    this.mentionWeight = 3.2,
    this.recencyPenalty = 2.4,
    this.silenceWeight = 0.45,
  });

  final int maxSpeakersPerBeat;
  final int hardMaxSpeakers;
  final int maxConsecutiveSame;
  final double mentionWeight;
  final double recencyPenalty;
  final double silenceWeight;

  SpeakerPlan plan({
    required List<Character> cast,
    required List<Message> recent,
    required String playerInput,
    int? maxSpeakers,
    Set<String> excludedCharacterIds = const <String>{},
    String? preferredSpeakerId,
    Iterable<String> sceneKeywords = const <String>[],
  }) {
    final List<Character> pool = cast
        .where((Character c) =>
            !c.isNarrator && c.status.name == 'active' && !excludedCharacterIds.contains(c.id))
        .toList(growable: false);
    if (pool.isEmpty) {
      return const SpeakerPlan(
          speakers: <Character>[], scores: <String, double>{}, notes: <String>['没有可发言的角色']);
    }

    final int budget = (maxSpeakers ?? maxSpeakersPerBeat).clamp(1, hardMaxSpeakers);
    final List<Message> window = recent.length <= 12 ? recent : recent.sublist(recent.length - 12);
    final String haystack = <String>[
      playerInput,
      if (window.isNotEmpty) window.last.content,
    ].join('\n');

    final String? lastSpeaker =
        window.lastWhereOrNull((Message m) => m.role == MessageRole.character)?.characterId;
    final Map<String, double> scores = <String, double>{};

    for (final Character c in pool) {
      double score = 0;
      final int lastIndex = window.lastIndexWhere((Message m) => m.characterId == c.id);
      if (lastIndex < 0) {
        score += silenceWeight * 8;
      } else {
        final int silence = window.length - 1 - lastIndex;
        score += silenceWeight * silence.clamp(0, 8);
        final int said = window.where((Message m) => m.characterId == c.id).length;
        score -= recencyPenalty * (said / 4).clamp(0.0, 1.0);
      }
      if (lastSpeaker == c.id) score -= recencyPenalty;
      if (c.mentionNames.any((String name) => _mentions(haystack, name))) {
        score += mentionWeight;
      }
      // Core cast members carry more narrative weight than walk-ons even when
      // nobody named them explicitly. Importance 3 (default) adds nothing, so
      // legacy rows and existing scheduler assertions stay neutral.
      score += (c.importance - 3) * 0.5;
      if (c.goals.isNotEmpty && c.goals.any(haystack.contains)) score += 0.6;
      if (c.forbidden.isNotEmpty && c.forbidden.any(haystack.contains)) score -= 1.0;
      // Scene relevance: a character whose role/goals/persona share keywords
      // with the current scene is slightly more likely to step in, without
      // letting newly-introduced (importance 2) characters steal the spotlight.
      final List<String> keywords = sceneKeywords
          .map((String e) => e.trim().toLowerCase())
          .where((String e) => e.length >= 2)
          .toList(growable: false);
      if (keywords.isNotEmpty) {
        final String profile = '${c.role} ${c.goals.join(' ')} ${c.persona} '
                '${c.aliases.join(' ')} ${c.name}'
            .toLowerCase();
        int hits = 0;
        for (final String k in keywords) {
          if (profile.contains(k)) hits += 1;
        }
        if (hits > 0) score += 0.35 + 0.15 * (hits.clamp(0, 2) - 1);
      }
      if (preferredSpeakerId != null && c.id == preferredSpeakerId) {
        score += 100;
      }
      scores[c.id] = score;
    }

    final List<Character> ordered = pool.toList()
      ..sort((Character a, Character b) {
        final int byScore = (scores[b.id] ?? 0).compareTo(scores[a.id] ?? 0);
        return byScore != 0 ? byScore : a.sortOrder.compareTo(b.sortOrder);
      });

    final List<Character> picked = _avoidImmediateRepeat(
      ordered.take(budget).toList(growable: false),
      lastSpeaker,
      preferredSpeakerId: preferredSpeakerId,
    );

    final List<String> notes = <String>[
      if (lastSpeaker != null)
        '上一位发言者：${pool.firstWhereOrNull((Character c) => c.id == lastSpeaker)?.name ?? lastSpeaker}',
      for (final Character c in picked) '${c.name} 得分 ${(scores[c.id] ?? 0).toStringAsFixed(2)}',
    ];

    return SpeakerPlan(speakers: picked, scores: scores, notes: notes);
  }

  /// Whether [name] is actually being addressed in [haystack].
  ///
  /// Latin names must match on word boundaries, or "Ann" gets summoned by
  /// "Anniversary" and "Sam" by "sample". CJK text has no word boundaries, so
  /// those names keep the substring match.
  static bool _mentions(String haystack, String name) {
    if (name.isEmpty) return false;
    if (RegExp(r'^[\x20-\x7E]+$').hasMatch(name)) {
      return RegExp(
        '(?<![A-Za-z0-9])${RegExp.escape(name)}(?![A-Za-z0-9])',
        caseSensitive: false,
      ).hasMatch(haystack);
    }
    return haystack.contains(name);
  }

  /// Keeps one character from monopolising two beats in a row. An explicit
  /// player pin ("点名") overrides the anti-repeat swap.
  List<Character> _avoidImmediateRepeat(
    List<Character> picked,
    String? lastSpeaker, {
    String? preferredSpeakerId,
  }) {
    if (picked.length < 2 || lastSpeaker == null || picked.first.id != lastSpeaker) return picked;
    if (preferredSpeakerId != null && picked.first.id == preferredSpeakerId) return picked;
    final List<Character> swapped = picked.toList()
      ..[0] = picked[1]
      ..[1] = picked[0];
    return swapped;
  }
}

sealed class GroupChatEvent {
  const GroupChatEvent();
}

class GroupPlanEvent extends GroupChatEvent {
  const GroupPlanEvent(this.plan, {this.scenePlan, this.beatId});

  final SpeakerPlan plan;

  /// Deterministic scene/director summary for this beat (optional, additive).
  final ScenePlan? scenePlan;

  final String? beatId;
}

/// Wraps a single speaker's turn so the UI can label the bubble.
class GroupTurnEvent extends GroupChatEvent {
  const GroupTurnEvent(this.event, this.speaker, {this.beatId});

  final TurnEvent event;
  final Character? speaker;
  final String? beatId;
}

class GroupFinishedEvent extends GroupChatEvent {
  const GroupFinishedEvent({
    required this.spoken,
    this.stoppedByFailure = false,
    this.cancelled = false,
    this.beatId,
    this.totalCommitted,
  });

  final int spoken;
  final bool stoppedByFailure;
  final bool cancelled;
  final String? beatId;
  final int? totalCommitted;
}

/// Drives a persistent multi-speaker beat: one player message, then up to N turns.
///
/// Beat and item rows are written through [StorySession.runtime] so an interrupted
/// run can resume from the remaining uncommitted items without duplicating the
/// player message or replaying speakers that already committed.
class GroupChatRunner {
  GroupChatRunner(this.session, {GroupChatScheduler? scheduler})
      : scheduler = scheduler ?? GroupChatScheduler();

  final StorySession session;
  final GroupChatScheduler scheduler;

  Stream<GroupChatEvent> run(
    String input, {
    int? maxSpeakers,
    List<String> imagePaths = const <String>[],
    String? directorNote,
    Set<String> awayCharacterIds = const <String>{},
    String? preferredSpeakerId,
    TurnRunGuard? runGuard,
    String? resumeBeatId,
  }) async* {
    if (resumeBeatId != null) {
      yield* resumeBeat(resumeBeatId, runGuard: runGuard, directorNote: directorNote);
      return;
    }

    // Local snapshot and scheduler only: never await session.planScene (LLM)
    // before the first speaker request.
    final SceneSnapshot snapshot = session.sceneSnapshot();
    final int effectiveMax = maxSpeakers ?? session.story.settings.groupMaxSpeakers;
    final List<Message> recent = session.recent(limit: 12);
    final List<String> sceneKeywords = <String>[
      for (final Object? v in session.state.readMap('scene').values)
        if (v is String && v.trim().isNotEmpty) v.trim(),
    ];
    final SpeakerPlan plan = scheduler.plan(
      cast: session.cast,
      recent: recent,
      playerInput: input,
      maxSpeakers: effectiveMax,
      excludedCharacterIds: awayCharacterIds,
      preferredSpeakerId: preferredSpeakerId,
      sceneKeywords: sceneKeywords,
    );
    final List<String> plannedIds =
        plan.speakers.map((Character c) => c.id).toList(growable: false);
    final ScenePlan scenePlan = SceneManager.planScene(
      snapshot,
      playerInput: input,
      speakerIds: plannedIds,
      speakerCount: plan.isEmpty ? 1 : plannedIds.length,
    );

    final SpeakerPlan effectivePlan;
    final List<Character?> beatSpeakers;
    if (plan.isEmpty) {
      // No speakable cast: one narrator item keeps finalization uniform.
      effectivePlan = SpeakerPlan(
        speakers: const <Character>[],
        scores: plan.scores,
        notes: plan.notes,
      );
      beatSpeakers = const <Character?>[null];
    } else {
      // Optional Director/ScenePlan may narrow or reorder the speakers.
      final List<Character> directed = <Character>[];
      for (final String id in scenePlan.allowedSpeakerIds) {
        final Character? match = session.cast.where((Character c) => c.id == id).firstOrNull;
        if (match != null && !directed.any((Character c) => c.id == match.id)) {
          directed.add(match);
        }
      }
      List<Character> speakers = directed.isNotEmpty ? directed : plan.speakers;
      final int cap = scenePlan.maxSpeakers.clamp(1, 4);
      if (speakers.length > cap) {
        speakers = speakers.take(cap).toList(growable: false);
      }
      effectivePlan = SpeakerPlan(
        speakers: speakers,
        scores: plan.scores,
        notes: plan.notes,
      );
      beatSpeakers = speakers;
    }

    final String? requestedBeatId = runGuard?.token.beatId;
    final String beatId =
        requestedBeatId != null && session.runtime.beats.byId(requestedBeatId) == null
            ? requestedBeatId
            : session.runtime.newId();
    final DateTime now = session.runtime.clock.nowUtc();
    final TurnBeat beat = TurnBeat(
      id: beatId,
      storyId: session.story.id,
      branchId: session.branch.id,
      userMessageId: null,
      baseVersion: session.headVersion,
      status: BeatStatus.running,
      planJson: jsonEncode(<String, Object?>{
        'speakerIds': <String>[
          for (final Character? c in beatSpeakers)
            if (c != null) c.id,
        ],
        'input': input,
      }),
      lastErrorKind: null,
      lastErrorMessage: null,
      createdAt: now,
      updatedAt: now,
    );
    final List<TurnBeatItem> items = <TurnBeatItem>[
      for (int i = 0; i < beatSpeakers.length; i++)
        TurnBeatItem(
          id: session.runtime.newId(),
          beatId: beatId,
          position: i,
          speakerCharacterId: beatSpeakers[i]?.id,
          speakerName: beatSpeakers[i]?.name ?? '旁白',
          status: BeatStatus.pending,
          turnId: null,
          messageId: null,
          failureMessage: null,
          updatedAt: now,
        ),
    ];
    session.runtime.beats.createBeat(beat, items);

    final TurnRunGuard guard = runGuard ??
        TurnRunGuard(
          token: TurnRunToken(
            storyId: session.story.id,
            branchId: session.branch.id,
            branchHeadVersion: session.headVersion,
            beatId: beatId,
          ),
        );

    yield* _executeBeat(
      beat: beat,
      planEvent: effectivePlan,
      scenePlan: scenePlan,
      directorNote: directorNote,
      fallbackInput: input,
      imagePaths: imagePaths,
      guard: guard,
    );
  }

  /// Resumes an unfinished beat on its original story and branch.
  ///
  /// Already committed items are skipped; failed/generating/interrupted items
  /// return to pending and run again without re-inserting the player message.
  Stream<GroupChatEvent> resumeBeat(
    String beatId, {
    TurnRunGuard? runGuard,
    String? directorNote,
  }) async* {
    final SceneSnapshot snapshot = session.sceneSnapshot();
    final TurnBeat? stored = session.runtime.beats.byId(beatId);
    if (stored == null) {
      throw StateError('Beat not found: $beatId');
    }
    if (stored.storyId != session.story.id || stored.branchId != session.branch.id) {
      throw StateError('Beat $beatId belongs to a different story or branch');
    }

    final DateTime now = session.runtime.clock.nowUtc();
    final List<TurnBeatItem> storedItems = session.runtime.beats.items(beatId);
    for (final TurnBeatItem item in storedItems) {
      if (item.status != BeatStatus.committed &&
          (item.status != BeatStatus.pending || item.failureMessage != null)) {
        session.runtime.beats.updateItem(_itemWith(
          item,
          status: BeatStatus.pending,
          turnId: item.turnId,
          messageId: item.messageId,
          failureMessage: null,
          updatedAt: now,
        ));
      }
    }

    String? userMessageId = stored.userMessageId;
    Message? playerMessage =
        userMessageId == null ? null : session.runtime.messages.byId(userMessageId);
    if (userMessageId == null) {
      for (final TurnBeatItem item in storedItems) {
        final String? turnId = item.turnId;
        if (turnId == null) continue;
        final String? candidate = session.runtime.turns.byId(turnId)?.playerMessageId;
        if (candidate != null && session.runtime.messages.byId(candidate) != null) {
          userMessageId = candidate;
          playerMessage = session.runtime.messages.byId(candidate);
          break;
        }
      }
    }

    final TurnBeat beat = _beatWith(
      stored,
      status: BeatStatus.running,
      userMessageId: userMessageId,
      lastErrorKind: null,
      lastErrorMessage: null,
      updatedAt: now,
    );
    session.runtime.beats.updateBeat(beat);

    final String originalInput = playerMessage?.content ?? _inputFromPlanJson(beat.planJson);
    final List<String> speakerIds = beat.speakerIds;
    final ScenePlan scenePlan = SceneManager.planScene(
      snapshot,
      playerInput: originalInput,
      speakerIds: speakerIds.isEmpty ? null : speakerIds,
    );

    final TurnRunGuard guard = runGuard ??
        TurnRunGuard(
          token: TurnRunToken(
            storyId: session.story.id,
            branchId: session.branch.id,
            branchHeadVersion: session.headVersion,
            beatId: beat.id,
          ),
        );

    yield* _executeBeat(
      beat: beat,
      planEvent: null,
      scenePlan: scenePlan,
      directorNote: directorNote,
      fallbackInput: originalInput,
      imagePaths: const <String>[],
      guard: guard,
    );
  }

  Stream<GroupChatEvent> _executeBeat({
    required TurnBeat beat,
    required SpeakerPlan? planEvent,
    required ScenePlan scenePlan,
    required String? directorNote,
    required String fallbackInput,
    required List<String> imagePaths,
    required TurnRunGuard guard,
  }) async* {
    final String beatId = beat.id;
    final TurnOrchestrator orchestrator = TurnOrchestrator(session);
    final List<TurnBeatItem> items = session.runtime.beats.items(beatId);
    final Set<String> committedIds = <String>{
      for (final TurnBeatItem item in items)
        if (item.status == BeatStatus.committed) item.id,
    };
    int newSpoken = 0;
    bool finished = false;
    TurnBeat currentBeat = beat;

    void writeBeat({
      required String status,
      String? userMessageId,
      String? lastErrorKind,
      String? lastErrorMessage,
    }) {
      currentBeat = _beatWith(
        currentBeat,
        status: status,
        userMessageId: userMessageId,
        lastErrorKind: lastErrorKind,
        lastErrorMessage: lastErrorMessage,
        updatedAt: session.runtime.clock.nowUtc(),
      );
      session.runtime.beats.updateBeat(currentBeat);
    }

    void writeItem(TurnBeatItem value) {
      session.runtime.beats.updateItem(value);
    }

    void cancelBeatRows() {
      session.cancelActiveGeneration();
      session.runtime.beats.cancelUnfinished(beatId, session.runtime.clock.nowUtc());
      writeBeat(
        status: BeatStatus.cancelled,
        userMessageId: currentBeat.userMessageId,
        lastErrorKind: null,
        lastErrorMessage: null,
      );
    }

    void safeCancelBeatRows() {
      try {
        cancelBeatRows();
      } on Object catch (e) {
        session.runtime.log.warn('group_chat', 'beat cancel failed: $e');
      }
    }

    GroupFinishedEvent finishEvent({
      required int spoken,
      required bool stoppedByFailure,
      required bool cancelled,
    }) {
      finished = true;
      return GroupFinishedEvent(
        spoken: spoken,
        stoppedByFailure: stoppedByFailure,
        cancelled: cancelled,
        beatId: beatId,
        totalCommitted: committedIds.length,
      );
    }

    final void Function()? previousOnCancel = guard.onCancel;
    late final void Function() chainedOnCancel;
    chainedOnCancel = () {
      if (previousOnCancel != null) {
        try {
          previousOnCancel();
        } on Object {
          // Still cancel this beat if an earlier callback failed.
        }
      }
      safeCancelBeatRows();
    };
    guard.onCancel = chainedOnCancel;

    try {
      if (currentBeat.status != BeatStatus.running ||
          currentBeat.lastErrorKind != null ||
          currentBeat.lastErrorMessage != null) {
        writeBeat(
          status: BeatStatus.running,
          userMessageId: currentBeat.userMessageId,
          lastErrorKind: null,
          lastErrorMessage: null,
        );
      }

      if (planEvent != null) {
        yield GroupPlanEvent(planEvent, scenePlan: scenePlan, beatId: beatId);
      }

      for (final TurnBeatItem originalItem in items) {
        if (guard.isCancelled) {
          safeCancelBeatRows();
          yield finishEvent(
            spoken: committedIds.length,
            stoppedByFailure: false,
            cancelled: true,
          );
          return;
        }
        if (originalItem.status == BeatStatus.committed || committedIds.contains(originalItem.id)) {
          continue;
        }

        TurnBeatItem item = originalItem;
        final String? userMessageId = currentBeat.userMessageId;
        final Message? playerMessage =
            userMessageId == null ? null : session.runtime.messages.byId(userMessageId);
        final String originalPlayerInput = playerMessage?.content ?? fallbackInput;
        final bool persistPlayer = userMessageId == null &&
            item.position == 0 &&
            (fallbackInput.isNotEmpty || imagePaths.isNotEmpty);
        final String sendInput = persistPlayer ? fallbackInput : originalPlayerInput;
        final String? excludeMessageId = persistPlayer ? null : userMessageId;
        final bool inputAlreadyFiltered = persistPlayer ? false : playerMessage != null;

        item = _itemWith(
          item,
          status: BeatStatus.generating,
          turnId: item.turnId,
          messageId: null,
          failureMessage: null,
          updatedAt: session.runtime.clock.nowUtc(),
        );
        writeItem(item);

        final String? speakerId = item.speakerCharacterId;
        final Character? speaker = speakerId == null
            ? null
            : session.cast.where((Character c) => c.id == speakerId).firstOrNull;

        bool committedThisItem = false;
        bool cancelRequested = false;

        void markCommitted(String turnId, String messageId) {
          item = _itemWith(
            item,
            status: BeatStatus.committed,
            turnId: turnId,
            messageId: messageId,
            failureMessage: null,
            updatedAt: session.runtime.clock.nowUtc(),
          );
          writeItem(item);
          if (!committedThisItem) {
            committedThisItem = true;
            newSpoken++;
          }
          committedIds.add(item.id);
        }

        await for (final TurnEvent e in orchestrator.send(
          sendInput,
          speaker: speaker,
          persistInput: persistPlayer,
          imagePaths: persistPlayer ? imagePaths : const <String>[],
          directorNote: directorNote,
          excludeMessageId: excludeMessageId,
          inputAlreadyFiltered: inputAlreadyFiltered,
          scenePlan: scenePlan,
          runGuard: guard,
          beatId: beatId,
          deferPostCommit: true,
        )) {
          if (guard.isCancelled && e is! TurnCommitted && e is! TurnAwaitingConfirmation) {
            cancelRequested = true;
            session.cancelActiveGeneration();
            break;
          }

          if (e is TurnStarted) {
            final String? uid = e.userMessage?.id ?? e.turn.playerMessageId;
            if (currentBeat.userMessageId == null && uid != null) {
              writeBeat(
                status: currentBeat.status,
                userMessageId: uid,
                lastErrorKind: currentBeat.lastErrorKind,
                lastErrorMessage: currentBeat.lastErrorMessage,
              );
            }
            item = _itemWith(
              item,
              status: BeatStatus.generating,
              turnId: e.turn.id,
              messageId: item.messageId,
              failureMessage: null,
              updatedAt: session.runtime.clock.nowUtc(),
            );
            writeItem(item);
            yield GroupTurnEvent(e, speaker, beatId: beatId);
          } else if (e is TurnCommitted) {
            if (currentBeat.userMessageId == null && e.turn.playerMessageId != null) {
              writeBeat(
                status: currentBeat.status,
                userMessageId: e.turn.playerMessageId,
                lastErrorKind: currentBeat.lastErrorKind,
                lastErrorMessage: currentBeat.lastErrorMessage,
              );
            }
            markCommitted(e.turn.id, e.reply.id);
            yield GroupTurnEvent(e, speaker, beatId: beatId);
          } else if (e is TurnAwaitingConfirmation) {
            if (currentBeat.userMessageId == null && e.turn.playerMessageId != null) {
              writeBeat(
                status: currentBeat.status,
                userMessageId: e.turn.playerMessageId,
                lastErrorKind: currentBeat.lastErrorKind,
                lastErrorMessage: currentBeat.lastErrorMessage,
              );
            }
            markCommitted(e.turn.id, e.reply.id);
            yield GroupTurnEvent(e, speaker, beatId: beatId);
          } else if (e is TurnFailed) {
            if (guard.isCancelled || e.error.kind == FailureKind.cancelled) {
              cancelRequested = true;
              session.cancelActiveGeneration();
              break;
            }
            final String? uid = e.turn?.playerMessageId;
            if (currentBeat.userMessageId == null && uid != null) {
              writeBeat(
                status: currentBeat.status,
                userMessageId: uid,
                lastErrorKind: currentBeat.lastErrorKind,
                lastErrorMessage: currentBeat.lastErrorMessage,
              );
            }
            item = _itemWith(
              item,
              status: BeatStatus.failed,
              turnId: e.turn?.id ?? item.turnId,
              messageId: item.messageId,
              failureMessage: e.error.message,
              updatedAt: session.runtime.clock.nowUtc(),
            );
            writeItem(item);
            writeBeat(
              status: BeatStatus.failed,
              userMessageId: currentBeat.userMessageId,
              lastErrorKind: e.error.kind.name,
              lastErrorMessage: e.error.message,
            );
            yield GroupTurnEvent(e, speaker, beatId: beatId);
            yield finishEvent(
              spoken: committedIds.length,
              stoppedByFailure: true,
              cancelled: false,
            );
            return;
          } else {
            yield GroupTurnEvent(e, speaker, beatId: beatId);
          }
        }

        if (guard.isCancelled || cancelRequested) {
          safeCancelBeatRows();
          yield finishEvent(
            spoken: committedIds.length,
            stoppedByFailure: false,
            cancelled: true,
          );
          return;
        }
        if (!committedThisItem) {
          const String message = 'speaker stream ended before commit';
          item = _itemWith(
            item,
            status: BeatStatus.failed,
            turnId: item.turnId,
            messageId: item.messageId,
            failureMessage: message,
            updatedAt: session.runtime.clock.nowUtc(),
          );
          writeItem(item);
          writeBeat(
            status: BeatStatus.failed,
            userMessageId: currentBeat.userMessageId,
            lastErrorKind: 'unknown',
            lastErrorMessage: message,
          );
          yield finishEvent(
            spoken: committedIds.length,
            stoppedByFailure: true,
            cancelled: false,
          );
          return;
        }
      }

      // Last-resort backfill if no event exposed the stored player message id.
      if (currentBeat.userMessageId == null) {
        for (final TurnBeatItem it in session.runtime.beats.items(beatId)) {
          final String? tid = it.turnId;
          final String? pid = tid == null ? null : session.runtime.turns.byId(tid)?.playerMessageId;
          if (pid != null) {
            writeBeat(
              status: currentBeat.status,
              userMessageId: pid,
              lastErrorKind: currentBeat.lastErrorKind,
              lastErrorMessage: currentBeat.lastErrorMessage,
            );
            break;
          }
        }
      }

      writeBeat(
        status: BeatStatus.completed,
        userMessageId: currentBeat.userMessageId,
        lastErrorKind: null,
        lastErrorMessage: null,
      );
      yield finishEvent(
        spoken: newSpoken,
        stoppedByFailure: false,
        cancelled: false,
      );
    } finally {
      if (identical(guard.onCancel, chainedOnCancel)) {
        guard.onCancel = previousOnCancel;
      }
      if (!finished) {
        // Outer listener cancelled (e.g. controller stop/dispose): do not leave
        // a running beat or an open HTTP request behind.
        safeCancelBeatRows();
      }
    }
  }

  static String _inputFromPlanJson(String planJson) {
    try {
      final Object? decoded = jsonDecode(planJson);
      if (decoded is Map<String, Object?>) {
        final Object? raw = decoded['input'];
        if (raw is String) return raw;
      }
    } on Object {
      // Legacy or malformed planJson falls back to empty input.
    }
    return '';
  }

  static TurnBeat _beatWith(
    TurnBeat beat, {
    required String status,
    String? userMessageId,
    String? lastErrorKind,
    String? lastErrorMessage,
    required DateTime updatedAt,
  }) {
    return TurnBeat(
      id: beat.id,
      storyId: beat.storyId,
      branchId: beat.branchId,
      userMessageId: userMessageId,
      baseVersion: beat.baseVersion,
      status: status,
      planJson: beat.planJson,
      lastErrorKind: lastErrorKind,
      lastErrorMessage: lastErrorMessage,
      createdAt: beat.createdAt,
      updatedAt: updatedAt,
    );
  }

  static TurnBeatItem _itemWith(
    TurnBeatItem item, {
    required String status,
    String? turnId,
    String? messageId,
    String? failureMessage,
    required DateTime updatedAt,
  }) {
    return TurnBeatItem(
      id: item.id,
      beatId: item.beatId,
      position: item.position,
      speakerCharacterId: item.speakerCharacterId,
      speakerName: item.speakerName,
      status: status,
      turnId: turnId,
      messageId: messageId,
      failureMessage: failureMessage,
      updatedAt: updatedAt,
    );
  }
}
