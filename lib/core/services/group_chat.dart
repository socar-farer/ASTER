import 'package:collection/collection.dart';

import '../domain/message.dart';
import '../domain/world.dart';
import 'scene_manager.dart';
import 'story_session.dart';
import 'turn_orchestrator.dart';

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
            !c.isNarrator &&
            c.status.name == 'active' &&
            !excludedCharacterIds.contains(c.id))
        .toList(growable: false);
    if (pool.isEmpty) {
      return const SpeakerPlan(speakers: <Character>[], scores: <String, double>{}, notes: <String>['没有可发言的角色']);
    }

    final int budget = (maxSpeakers ?? maxSpeakersPerBeat).clamp(1, hardMaxSpeakers);
    final List<Message> window = recent.length <= 12 ? recent : recent.sublist(recent.length - 12);
    final String haystack = <String>[
      playerInput,
      if (window.isNotEmpty) window.last.content,
    ].join('\n');

    final String? lastSpeaker = window.lastWhereOrNull((Message m) => m.role == MessageRole.character)?.characterId;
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
      for (final Character c in picked)
        '${c.name} 得分 ${(scores[c.id] ?? 0).toStringAsFixed(2)}',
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
  const GroupPlanEvent(this.plan, {this.scenePlan});

  final SpeakerPlan plan;

  /// Deterministic scene/director summary for this beat (optional, additive).
  final ScenePlan? scenePlan;
}

/// Wraps a single speaker's turn so the UI can label the bubble.
class GroupTurnEvent extends GroupChatEvent {
  const GroupTurnEvent(this.event, this.speaker);

  final TurnEvent event;
  final Character? speaker;
}

class GroupFinishedEvent extends GroupChatEvent {
  const GroupFinishedEvent({required this.spoken, this.stoppedByFailure = false});

  final int spoken;
  final bool stoppedByFailure;
}

/// Drives a multi-speaker beat: one player message, then up to N character turns.
///
/// Only the first turn stores the player message; the rest are pure follow-ups,
/// which is what keeps the transcript from gaining four copies of the same line.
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
  }) async* {
    final int? effectiveMax = maxSpeakers ?? session.story.settings.groupMaxSpeakers;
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
    final ScenePlan scenePlan = await session.planScene(
      playerInput: input,
      speakerIds: plan.speakers.map((Character c) => c.id).toList(growable: false),
      speakerCount: plan.speakers.length,
    );

    final TurnOrchestrator orchestrator = TurnOrchestrator(session);
    if (plan.isEmpty) {
      // No speakable cast: fall back to a single narrator turn rather than fail.
      await for (final TurnEvent e in orchestrator.send(
        input,
        imagePaths: imagePaths,
        directorNote: directorNote,
        scenePlan: scenePlan,
      )) {
        yield GroupTurnEvent(e, null);
        if (e is TurnFailed) {
          yield const GroupFinishedEvent(spoken: 0, stoppedByFailure: true);
          return;
        }
      }
      yield const GroupFinishedEvent(spoken: 1);
      return;
    }

    // Optional Director/ScenePlan may narrow or reorder the speakers. Respect
    // its allowed list/order and maxSpeakers cap; fall back to the scheduler
    // plan when it yields nothing usable.
    final List<Character> directed = <Character>[];
    for (final String id in scenePlan.allowedSpeakerIds) {
      final Character? match =
          session.cast.where((Character c) => c.id == id).firstOrNull;
      if (match != null && !directed.any((Character c) => c.id == match.id)) {
        directed.add(match);
      }
    }
    List<Character> speakers = directed.isNotEmpty ? directed : plan.speakers;
    final int cap = scenePlan.maxSpeakers.clamp(1, 4);
    if (speakers.length > cap) {
      speakers = speakers.take(cap).toList(growable: false);
    }
    final SpeakerPlan effectivePlan = SpeakerPlan(
      speakers: speakers,
      scores: plan.scores,
      notes: plan.notes,
    );
    yield GroupPlanEvent(effectivePlan, scenePlan: scenePlan);

    int spoken = 0;
    for (final Character speaker in effectivePlan.speakers) {
      final bool first = spoken == 0;
      await for (final TurnEvent e in orchestrator.send(
        first ? input : '',
        speaker: speaker,
        persistInput: first,
        imagePaths: first ? imagePaths : const <String>[],
        directorNote: directorNote,
        scenePlan: scenePlan,
      )) {
        yield GroupTurnEvent(e, speaker);
        if (e is TurnFailed) {
          yield GroupFinishedEvent(spoken: spoken, stoppedByFailure: true);
          return;
        }
      }
      spoken++;
    }
    yield GroupFinishedEvent(spoken: spoken);
  }
}
