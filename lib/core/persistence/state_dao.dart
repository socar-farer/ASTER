import 'dart:convert';

import '../domain/common.dart';
import '../domain/state_patch.dart';
import '../domain/story_state.dart';
import 'database.dart';

/// Story-state persistence: snapshots, applied patches and locked facts.
///
/// Storage model: one row per *committed version* in [state_snapshots]. State is
/// small (a few KB), and keeping a row per version makes undo, branch forks and
/// "what changed" panels O(1). A CRDT/event-log design would shrink storage but
/// make the common operation (load current state) a replay.
class StateDao {
  StateDao(this.db);

  final AppDatabase db;

  StoryState? latest(String branchId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM state_snapshots WHERE branch_id = ? ORDER BY version DESC LIMIT 1',
      <Object?>[branchId],
    );
    if (row == null) return null;
    return StoryState.fromString(row['state_json'] as String?);
  }

  /// The snapshot at or before [version], used when forking a branch at an
  /// earlier message.
  StoryState? atOrBefore(String branchId, int version) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM state_snapshots WHERE branch_id = ? AND version <= ? ORDER BY version DESC LIMIT 1',
      <Object?>[branchId, version],
    );
    if (row == null) return null;
    return StoryState.fromString(row['state_json'] as String?);
  }

  StoryState? exact(String branchId, int version) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM state_snapshots WHERE branch_id = ? AND version = ? LIMIT 1',
      <Object?>[branchId, version],
    );
    if (row == null) return null;
    return StoryState.fromString(row['state_json'] as String?);
  }

  /// State as of message [seq] — used when forking a branch mid-transcript.
  StoryState? atSeq(String branchId, int seq) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM state_snapshots WHERE branch_id = ? AND seq <= ? ORDER BY seq DESC, version DESC LIMIT 1',
      <Object?>[branchId, seq],
    );
    if (row == null) return null;
    return StoryState.fromString(row['state_json'] as String?);
  }

  /// One specific snapshot by row id. Swipes point at the snapshot their
  /// candidate implies, so switching a swipe must be able to load it directly
  /// instead of re-deriving it from the branch head.
  StoryState? byId(String snapshotId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM state_snapshots WHERE id = ? LIMIT 1',
      <Object?>[snapshotId],
    );
    if (row == null) return null;
    return StoryState.fromString(row['state_json'] as String?);
  }

  /// Row id of the snapshot written for [version], so callers can point at a
  /// snapshot without copying its payload around.
  String? snapshotIdAt(String branchId, int version) => db.queryOne(
        'SELECT id FROM state_snapshots WHERE branch_id = ? AND version = ? LIMIT 1',
        <Object?>[branchId, version],
      )?['id'] as String?;

  void insertSnapshot({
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
    db.db.execute(
      'INSERT INTO state_snapshots(id, story_id, branch_id, version, seq, revision, state_json, reason, turn_id, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        id,
        storyId,
        branchId,
        version,
        seq,
        state.revision,
        state.toJsonString(),
        reason,
        turnId,
        msOf(createdAt),
      ],
    );
  }

  List<Map<String, Object?>> snapshots(String branchId, {int limit = 100}) => db.query(
        'SELECT version, revision, reason, turn_id, created_at FROM state_snapshots '
        'WHERE branch_id = ? ORDER BY version DESC LIMIT ?',
        <Object?>[branchId, limit],
      );

  /// Storage hygiene for long-lived branches.
  ///
  /// Two kinds of rows accumulate without ever being read again:
  ///  * `swipe` re-stamps superseded at the same seq — [atSeq] only ever picks
  ///    the highest version per seq, so older re-stamps are dead weight;
  ///  * version-0 `swipe-candidate` snapshots whose swipe row was deleted
  ///    (undo cascades swipes away, but snapshots have no FK to them).
  ///
  /// Both deletes are conservative: anything a swipe still points at, and the
  /// newest snapshot at every seq, is kept, so undo/fork/regenerate semantics
  /// are unchanged. Returns the number of rows removed.
  int pruneSuperseded(String branchId) {
    int removed = 0;
    db.db.execute(
      'DELETE FROM state_snapshots WHERE branch_id = ? AND reason = ? AND version > 0 '
      'AND version < (SELECT MAX(s2.version) FROM state_snapshots s2 '
      'WHERE s2.branch_id = state_snapshots.branch_id AND s2.seq = state_snapshots.seq)',
      <Object?>[branchId, 'swipe'],
    );
    removed += db.db.updatedRows;
    db.db.execute(
      'DELETE FROM state_snapshots WHERE branch_id = ? AND version = 0 AND reason = ? '
      'AND id NOT IN (SELECT state_snapshot_id FROM message_swipes '
      'WHERE state_snapshot_id IS NOT NULL)',
      <Object?>[branchId, 'swipe-candidate'],
    );
    removed += db.db.updatedRows;
    return removed;
  }

  void recordPatch({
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
    db.db.execute(
      'INSERT INTO state_patches(id, story_id, branch_id, turn_id, base_revision, result_revision, '
      'ops_json, validation, applied, source, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        id,
        storyId,
        branchId,
        turnId,
        baseRevision,
        resultRevision,
        jsonEncode(patch.toJson()),
        jsonEncode(<String, Object?>{
          'issues': issues
              .map((PatchIssue i) => <String, Object?>{
                    'severity': i.severity.name,
                    'code': i.code,
                    'message': i.message,
                    'path': i.path,
                  })
              .toList(),
        }),
        applied ? 1 : 0,
        patch.source.name,
        msOf(createdAt),
      ],
    );
  }

  List<Map<String, Object?>> patchesForBranch(String branchId, {int limit = 50}) => db.query(
        'SELECT * FROM state_patches WHERE branch_id = ? ORDER BY created_at DESC LIMIT ?',
        <Object?>[branchId, limit],
      );

  /// Patch rows written for one turn (including validation issues) — used by
  /// the read-only turn diagnostics panel.
  List<Map<String, Object?>> patchesForTurn(String turnId) => db.query(
        'SELECT * FROM state_patches WHERE turn_id = ? ORDER BY created_at ASC',
        <Object?>[turnId],
      );

  // ------------------------------------------------------------ locked facts

  LockedFacts lockedFacts(String storyId) {
    final List<Map<String, Object?>> rows =
        db.query('SELECT path, reason FROM locked_facts WHERE story_id = ?', <Object?>[storyId]);
    return LockedFacts(<String, String>{
      for (final Map<String, Object?> r in rows) r['path']! as String: (r['reason'] as String?) ?? '',
    });
  }

  void lock(String storyId, String path, String reason, DateTime at) {
    db.db.execute(
      'INSERT INTO locked_facts(story_id, path, reason, created_at) VALUES(?, ?, ?, ?) '
      'ON CONFLICT(story_id, path) DO UPDATE SET reason = excluded.reason',
      <Object?>[storyId, normalizePath(path), reason, msOf(at)],
    );
  }

  void unlock(String storyId, String path) {
    db.db.execute(
      'DELETE FROM locked_facts WHERE story_id = ? AND path = ?',
      <Object?>[storyId, normalizePath(path)],
    );
  }
}
