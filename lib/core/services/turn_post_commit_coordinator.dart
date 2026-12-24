import 'dart:async';

import '../domain/message.dart';
import '../domain/turn.dart';
import 'app_runtime.dart';
import 'memory_service.dart';
import 'story_session.dart';

/// Optional non-memory background jobs supplied by the presentation layer.
///
/// Null callbacks are recorded as `skipped` rather than silently pretending a
/// job ran. The coordinator owns ordering, persistence and once-per-key claims.
class PostCommitHooks {
  const PostCommitHooks({
    this.summaryRoll,
    this.suggestions,
    this.critic,
    this.autoImage,
  });

  final FutureOr<void> Function(Turn turn)? summaryRoll;
  final FutureOr<void> Function(Turn turn)? suggestions;
  final FutureOr<void> Function(Turn turn)? critic;
  final FutureOr<void> Function(Turn turn)? autoImage;
}

/// Idempotent post-commit runner shared by auto commits, patch resolution,
/// patch rejection and whole group beats.
///
/// The anchor turn's real `turns.id` is the database idempotency key. For a group
/// beat all turns are passed together and the last committed turn is the anchor,
/// so speaker gaps never trigger extra summary/suggestion/image passes.
class TurnPostCommitCoordinator {
  TurnPostCommitCoordinator(this.runtime);

  final AppRuntime runtime;

  static const String memoryImmediate = 'memoryImmediate';
  static const String summaryRoll = 'summaryRoll';
  static const String suggestions = 'suggestions';
  static const String critic = 'critic';
  static const String autoImage = 'autoImage';

  static const List<String> taskKinds = <String>[
    memoryImmediate,
    summaryRoll,
    suggestions,
    critic,
    autoImage,
  ];

  static final Set<String> _scopesInThisProcess = <String>{};

  Future<bool> runForTurn(
    StorySession session,
    Turn turn, {
    PostCommitHooks hooks = const PostCommitHooks(),
  }) =>
      runForTurns(session, <Turn>[turn], hooks: hooks);

  Future<bool> runForTurns(
    StorySession session,
    List<Turn> turns, {
    PostCommitHooks hooks = const PostCommitHooks(),
    String? scopeKey,
  }) async {
    final List<Turn> valid = turns
        .where((Turn t) => t.status != TurnStatus.cancelled && t.status != TurnStatus.failed)
        .toList(growable: false);
    if (valid.isEmpty) return false;
    final Turn anchor = valid.last;
    final String scopeId = scopeKey ?? anchor.id;
    if (_scopesInThisProcess.contains(scopeId)) return false;
    _scopesInThisProcess.add(scopeId);
    try {
      final List<String> kinds = <String>[...taskKinds];
      // Recover a task left `running` by a process death. Concurrent callers in
      // this isolate are excluded by _scopesInThisProcess above.
      runtime.db.db.execute(
        "UPDATE turn_post_commit_tasks SET status = 'pending', updated_at = ? "
        "WHERE turn_id = ? AND status = 'running'",
        <Object?>[DateTime.now().millisecondsSinceEpoch, scopeId],
      );
      bool ranAny = false;
      for (final String kind in kinds) {
        final bool claimed = runtime.auxiliary.claimPostCommitTask(
          scopeId,
          kind,
          runtime.clock.nowUtc(),
        );
        if (!claimed) continue;
        ranAny = true;
        try {
          switch (kind) {
            case memoryImmediate:
              _writeImmediate(session, valid, anchor);
              break;
            case summaryRoll:
              final fn = hooks.summaryRoll;
              if (fn == null) {
                runtime.auxiliary
                    .completePostCommitTask(scopeId, kind, 'skipped', runtime.clock.nowUtc());
                continue;
              }
              await fn(anchor);
              break;
            case suggestions:
              final fn = hooks.suggestions;
              if (fn == null) {
                runtime.auxiliary
                    .completePostCommitTask(scopeId, kind, 'skipped', runtime.clock.nowUtc());
                continue;
              }
              await fn(anchor);
              break;
            case critic:
              final fn = hooks.critic;
              if (fn == null) {
                runtime.auxiliary
                    .completePostCommitTask(scopeId, kind, 'skipped', runtime.clock.nowUtc());
                continue;
              }
              await fn(anchor);
              break;
            case autoImage:
              final fn = hooks.autoImage;
              if (fn == null) {
                runtime.auxiliary
                    .completePostCommitTask(scopeId, kind, 'skipped', runtime.clock.nowUtc());
                continue;
              }
              await fn(anchor);
              break;
          }
          runtime.auxiliary.completePostCommitTask(scopeId, kind, 'done', runtime.clock.nowUtc());
        } on Object catch (e) {
          runtime.auxiliary
              .completePostCommitTask(scopeId, kind, 'failed', runtime.clock.nowUtc(), '$e');
          runtime.log.warn('turn', 'post-commit task $kind failed for $scopeId: $e');
        }
      }
      return ranAny;
    } finally {
      _scopesInThisProcess.remove(scopeId);
    }
  }

  List<Map<String, Object?>> taskStates(String anchorTurnId) =>
      runtime.auxiliary.postCommitTasksFor(anchorTurnId);

  void _writeImmediate(StorySession session, List<Turn> turns, Turn anchor) {
    final Map<String, Message> unique = <String, Message>{};
    for (final Turn turn in turns) {
      final String? playerId = turn.playerMessageId;
      if (playerId != null) {
        final Message? player = runtime.messages.byId(playerId);
        if (player != null && !player.deleted) unique[player.id] = player;
      }
      for (final String id in turn.messageIds) {
        final Message? reply = runtime.messages.byId(id);
        if (reply != null && !reply.deleted) unique[reply.id] = reply;
      }
    }
    final List<Message> exchange = unique.values.toList()
      ..sort((Message a, Message b) => a.seq.compareTo(b.seq));
    if (exchange.isEmpty) return;
    MemoryService(runtime).noteExchange(
      session: session,
      messages: exchange,
      turnId: anchor.id,
    );
  }
}
