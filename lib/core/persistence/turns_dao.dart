import 'dart:convert';

import '../domain/cast_proposal.dart';
import '../domain/common.dart';
import '../domain/message.dart';
import '../domain/state_patch.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/turn.dart';
import '../failures.dart';
import 'database.dart';

/// Result of a successful commit.
class CommitOutcome {
  const CommitOutcome({
    required this.version,
    required this.appliedPatch,
    required this.state,
    required this.messageIds,
    this.warnings = const <PatchIssue>[],
  });

  final int version;
  final bool appliedPatch;
  final StoryState state;
  final List<String> messageIds;
  final List<PatchIssue> warnings;
}

/// Turn persistence and — most importantly — the atomic commit.
///
/// The CAS lives in SQL, not in Dart: `UPDATE branches SET head_version =
/// head_version + 1 ... WHERE id = ? AND head_version = ?`. The doc's requirement
/// is that a turn either lands completely (messages + state + snapshot + audit)
/// or not at all, and that two devices cannot interleave commits. Both follow
/// from doing the version bump, the inserts and the snapshot inside one
/// `BEGIN IMMEDIATE`.
class TurnDao {
  TurnDao(this.db, this._messages, this._states);

  final AppDatabase db;
  final MessageTransactionWriter _messages;
  final StateTransactionWriter _states;

  Turn? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM turns WHERE id = ?', <Object?>[id]);
    return row == null ? null : Turn.fromRow(row);
  }

  List<Turn> recent(String branchId, {int limit = 20}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM turns WHERE branch_id = ? ORDER BY created_at DESC LIMIT ?',
      <Object?>[branchId, limit],
    );
    return rows.map(Turn.fromRow).toList(growable: false);
  }

  void upsert(Turn turn) {
    final Row r = turn.toRow();
    db.db.execute(
      'INSERT INTO turns(id, story_id, branch_id, base_version, status, player_message_id, message_ids, '
      'request_id, prompt_tokens, completion_tokens, ttft_ms, total_ms, estimated, trace_id, trace_json, '
      'patch, applied_patch, failure_kind, failure_message, beat_id, directive_note, '
      'state_before_snapshot_id, meta, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET status = excluded.status, message_ids = excluded.message_ids, '
      'prompt_tokens = excluded.prompt_tokens, completion_tokens = excluded.completion_tokens, '
      'ttft_ms = excluded.ttft_ms, total_ms = excluded.total_ms, '
      'estimated = excluded.estimated, trace_id = excluded.trace_id, trace_json = excluded.trace_json, '
      'patch = excluded.patch, '
      'applied_patch = excluded.applied_patch, failure_kind = excluded.failure_kind, '
      'failure_message = excluded.failure_message, beat_id = excluded.beat_id, '
      'directive_note = excluded.directive_note, '
      'state_before_snapshot_id = excluded.state_before_snapshot_id, meta = excluded.meta, '
      'updated_at = excluded.updated_at',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['base_version'],
        r['status'],
        r['player_message_id'],
        r['message_ids'],
        r['request_id'],
        r['prompt_tokens'],
        r['completion_tokens'],
        r['ttft_ms'],
        r['total_ms'],
        r['estimated'],
        r['trace_id'],
        r['trace_json'],
        r['patch'],
        r['applied_patch'],
        r['failure_kind'],
        r['failure_message'],
        r['beat_id'],
        r['directive_note'],
        r['state_before_snapshot_id'],
        r['meta'],
        r['created_at'],
        r['updated_at'],
      ],
    );
  }

  /// Hash already stored for a request id, used for idempotent replay detection.
  String? requestHash(String requestId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT payload_hash FROM request_ledger WHERE request_id = ?',
      <Object?>[requestId],
    );
    return row?['payload_hash'] as String?;
  }

  /// Executes an already-prechecked commit atomically.
  ///
  /// Throws [AppException] of kind `versionConflict` if the branch head moved
  /// between the precheck and this transaction — the precheck is a fast path, the
  /// WHERE clause is the truth.
  CommitOutcome commit({
    required CommitRequest request,
    required PrecheckPass pass,
    required StoryState nextState,
    required String snapshotId,
    required String patchRecordId,
    required DateTime now,
    required String Function() newSnapshotId,
  }) {
    return db.write(() {
      final Map<String, Object?>? head = db.queryOne(
        'SELECT head_version FROM branches WHERE id = ?',
        <Object?>[request.branchId],
      );
      final int current = head == null ? -1 : intOr(head['head_version'], -1);
      if (current != request.expectedVersion) {
        throw AppException(
          FailureKind.versionConflict,
          'branch head is $current, expected ${request.expectedVersion}',
        );
      }

      // 1. CAS bump. A patch-only commit has no new message, so the previous
      // head_message_id is kept rather than nulled out.
      db.db.execute(
        'UPDATE branches SET head_version = head_version + 1, '
        'head_message_id = COALESCE(?, head_message_id) '
        'WHERE id = ? AND head_version = ?',
        <Object?>[
          request.messages.isEmpty ? null : request.messages.last.id,
          request.branchId,
          request.expectedVersion
        ],
      );
      if (db.db.updatedRows != 1) {
        throw AppException(
          FailureKind.versionConflict,
          'commit lost the compare-and-swap for branch ${request.branchId}',
        );
      }

      // 2. Messages.
      _messages.writeMessages(request.messages);

      // 2b. Cast proposals land in the same transaction as the reply so a
      // confirm-mode prose-only commit still keeps them (and a crash cannot
      // strand one without its turn).
      for (final CastProposal p in request.proposals) {
        final Row r = p.toRow();
        db.db.execute(
          'INSERT OR IGNORE INTO character_proposals(id, story_id, branch_id, turn_id, message_id, '
          'payload_json, status, character_id, created_at, resolved_at) '
          'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            r['id'],
            r['story_id'],
            r['branch_id'],
            r['turn_id'],
            r['message_id'],
            r['payload_json'],
            r['status'],
            r['character_id'],
            r['created_at'],
            r['resolved_at'],
          ],
        );
      }

      // 3. State snapshot (only when the patch actually lands).
      if (pass.applyPatch) {
        _states.writeSnapshot(
          id: snapshotId,
          storyId: request.storyId,
          branchId: request.branchId,
          version: pass.nextVersion,
          seq: request.messages.isEmpty ? 0 : request.messages.last.seq,
          state: nextState,
          turnId: request.turnId,
          createdAt: now,
        );
      }

      // 4. Patch record (kept even when not applied: it is a proposal).
      _states.writePatch(
        id: patchRecordId,
        storyId: request.storyId,
        branchId: request.branchId,
        patch: request.patch,
        baseRevision: request.state.revision,
        resultRevision: nextState.revision,
        applied: pass.applyPatch,
        issues: pass.warnings,
        turnId: request.turnId,
        createdAt: now,
      );

      // 5. Idempotency ledger.
      db.db.execute(
        'INSERT INTO request_ledger(request_id, story_id, payload_hash, turn_id, created_at) '
        'VALUES(?, ?, ?, ?, ?)',
        <Object?>[
          request.requestId,
          request.storyId,
          request.payloadHash,
          request.turnId,
          msOf(now)
        ],
      );

      // 6. Mark the turn committed inside the same transaction. Doing it in a
      // second transaction (as the caller used to) leaves a "head, messages and
      // snapshot landed but the turn still says drafting" state if the process
      // dies in between, and such a turn can never be confirmed afterwards.
      db.db.execute(
        "UPDATE turns SET status = 'committed', applied_patch = ?, updated_at = ? WHERE id = ?",
        <Object?>[pass.applyPatch ? 1 : 0, msOf(now), request.turnId],
      );

      return CommitOutcome(
        version: pass.nextVersion,
        appliedPatch: pass.applyPatch,
        state: nextState,
        messageIds: request.messages.map((Message m) => m.id).toList(growable: false),
        warnings: pass.warnings,
      );
    });
  }

  /// Forks a branch at [fromMessageId]: copies messages up to that seq and the
  /// state snapshot at that version, so the new timeline is self-consistent.
  Branch fork({
    required Branch source,
    required String newBranchId,
    required String name,
    required String fromMessageId,
    required int fromSeq,
    required DateTime now,
    required String Function() newId,
    required MessageTransactionWriter messages,
    required StateTransactionWriter states,
  }) {
    return db.write(() {
      final Branch created = Branch(
        id: newBranchId,
        storyId: source.storyId,
        name: name,
        parentBranchId: source.id,
        forkMessageId: fromMessageId,
        headVersion: 0,
        createdAt: now,
      );
      db.db.execute(
        'INSERT INTO branches(id, story_id, name, parent_branch_id, fork_message_id, head_version, '
        'head_message_id, is_main, archived, created_at) VALUES(?, ?, ?, ?, ?, 0, ?, 0, 0, ?)',
        <Object?>[
          created.id,
          source.storyId,
          name,
          source.id,
          fromMessageId,
          fromMessageId,
          msOf(now)
        ],
      );

      // Copy transcript rows, remapping seq to stay dense in the new branch.
      final List<Map<String, Object?>> rows = db.query(
        'SELECT * FROM messages WHERE branch_id = ? AND seq <= ? ORDER BY seq ASC',
        <Object?>[source.id, fromSeq],
      );
      int seq = 0;
      String? lastCopiedId;
      for (final Map<String, Object?> row in rows) {
        seq += 1;
        final Message m = Message.fromRow(row);
        final Message copy = Message(
          id: newId(),
          storyId: m.storyId,
          branchId: created.id,
          seq: seq,
          role: m.role,
          kind: m.kind,
          content: m.content,
          characterId: m.characterId,
          imagePaths: m.imagePaths,
          version: 0,
          turnId: m.turnId,
          replyToId: m.replyToId,
          edited: m.edited,
          deleted: m.deleted,
          includeInPrompt: m.includeInPrompt,
          createdAt: m.createdAt,
          meta: m.meta,
          segments: m.segments,
          activeSwipeIndex: m.activeSwipeIndex,
          reasoning: m.reasoning,
        );
        messages.writeMessages(<Message>[copy]);
        lastCopiedId = copy.id;
      }

      final StoryState? state = states.latestAtOrBefore(source.id, fromSeq);
      if (state != null) {
        states.writeSnapshot(
          id: newId(),
          storyId: source.storyId,
          branchId: created.id,
          version: seq,
          seq: seq,
          state: state,
          reason: 'fork',
          createdAt: now,
        );
      }
      // Restore variables as they stood at fromSeq (not later head state).
      Map<String, Object?> initialForkVars = <String, Object?>{
        for (final Map<String, Object?> v in db.query(
          'SELECT name, value_json FROM branch_variables WHERE branch_id = ?',
          <Object?>[source.id],
        ))
          v['name']! as String: _decodeVar(v['value_json']),
      };
      final Map<String, Object?>? anchorVarSnap = db.queryOne(
        'SELECT variables_json FROM branch_variable_snapshots '
        'WHERE branch_id = ? AND seq_anchor <= ? '
        'ORDER BY seq_anchor DESC, created_at DESC, rowid DESC LIMIT 1',
        <Object?>[source.id, fromSeq],
      );
      if (anchorVarSnap?['variables_json'] is String) {
        initialForkVars = _decodeVarMap(anchorVarSnap!['variables_json']! as String);
      }
      db.db.execute(
        'DELETE FROM branch_variables WHERE branch_id = ?',
        <Object?>[created.id],
      );
      for (final MapEntry<String, Object?> e in initialForkVars.entries) {
        db.db.execute(
          'INSERT INTO branch_variables(branch_id, name, value_json, updated_at) '
          'VALUES(?, ?, ?, ?)',
          <Object?>[created.id, e.key, jsonEncode(e.value), msOf(now)],
        );
      }
      for (final Map<String, Object?> event in db.query(
        'SELECT * FROM progress_events WHERE branch_id = ? AND seq_anchor <= ? '
        'ORDER BY seq_anchor ASC, created_at ASC',
        <Object?>[source.id, fromSeq],
      )) {
        db.db.execute(
          'INSERT INTO progress_events(id, story_id, branch_id, seq_anchor, version_anchor, turn_id, '
          'kind, payload_json, inverse_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            newId(),
            created.storyId,
            created.id,
            event['seq_anchor'],
            event['version_anchor'],
            event['turn_id'],
            event['kind'],
            event['payload_json'],
            event['inverse_json'],
            event['created_at'],
          ],
        );
      }
      for (final Map<String, Object?> snap in db.query(
        'SELECT * FROM branch_variable_snapshots WHERE branch_id = ? AND seq_anchor <= ? '
        'ORDER BY seq_anchor ASC, created_at ASC',
        <Object?>[source.id, fromSeq],
      )) {
        db.db.execute(
          'INSERT INTO branch_variable_snapshots(id, branch_id, seq_anchor, version_anchor, turn_id, '
          'variables_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?)',
          <Object?>[
            newId(),
            created.id,
            snap['seq_anchor'],
            snap['version_anchor'],
            snap['turn_id'],
            snap['variables_json'],
            snap['created_at'],
          ],
        );
      }
      final Map<String, Object?> forkVars = initialForkVars;
      db.db.execute(
        'INSERT INTO branch_variable_snapshots(id, branch_id, seq_anchor, version_anchor, turn_id, '
        'variables_json, created_at) VALUES(?, ?, ?, ?, NULL, ?, ?)',
        <Object?>[newId(), created.id, seq, seq, jsonEncode(forkVars), msOf(now)],
      );

      db.db.execute(
        'UPDATE branches SET head_version = ?, head_message_id = ? WHERE id = ?',
        <Object?>[seq, lastCopiedId, created.id],
      );
      return created.copyWith(headVersion: seq);
    });
  }

  int messageCount(String branchId) =>
      db.scalarInt('SELECT count(*) FROM messages WHERE branch_id = ?', <Object?>[branchId]);
}

/// Narrow write interfaces so the commit path cannot accidentally read state
/// through a different connection.
Object? _decodeVar(Object? raw) {
  if (raw is! String) return null;
  try {
    return jsonDecode(raw);
  } on FormatException {
    return null;
  }
}

Map<String, Object?> _decodeVarMap(String raw) {
  try {
    final Object? decoded = jsonDecode(raw);
    if (decoded is Map) {
      return decoded.map((Object? k, Object? v) => MapEntry('$k', v));
    }
  } on FormatException {
    // Fall through to empty variables.
  }
  return <String, Object?>{};
}

abstract class MessageTransactionWriter {
  void writeMessages(List<Message> messages);
}

abstract class StateTransactionWriter {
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
  });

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
  });

  StoryState? latestAtOrBefore(String branchId, int seq);
}
