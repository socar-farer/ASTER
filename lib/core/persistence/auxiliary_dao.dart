import 'database.dart';

/// Idempotent post-commit tasks and the banned-phrase blacklist (schema v11).
class AuxiliaryDao {
  AuxiliaryDao(this.db);

  final AppDatabase db;

  static const int _staleRunningMs = 10 * 60 * 1000;

  Map<String, Object?>? postCommitTask(String scopeId, String kind) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM turn_post_commit_tasks WHERE turn_id = ? AND task_kind = ?',
      <Object?>[scopeId, kind],
    );
    return row == null ? null : _taskMap(row);
  }

  /// Atomically claims a task for execution: inserts a running row (attempts=1)
  /// when absent, or transitions `pending`/`failed`/`cancelled` to `running`
  /// (attempts+1). Fresh `running`, `done` and `skipped` rows are not claimed.
  /// A `running` row untouched for over 10 minutes is treated as stale and can
  /// also be claimed (in addition to [resetRunningTasks] at startup).
  bool claimPostCommitTask(String scopeId, String kind, DateTime now) {
    return db.write(() {
      final int nowMs = now.toUtc().millisecondsSinceEpoch;
      final Map<String, Object?>? existing = db.queryOne(
        'SELECT status, updated_at FROM turn_post_commit_tasks WHERE turn_id = ? AND task_kind = ?',
        <Object?>[scopeId, kind],
      );
      if (existing == null) {
        db.db.execute(
          'INSERT INTO turn_post_commit_tasks(turn_id, task_kind, status, attempts, last_error, updated_at) '
          "VALUES(?, ?, 'running', 1, NULL, ?)",
          <Object?>[scopeId, kind, nowMs],
        );
        return true;
      }
      final String status = (existing['status'] as String?) ?? '';
      final int updatedAt = existing['updated_at'] is int ? existing['updated_at']! as int : 0;
      final bool stale = status == 'running' && nowMs - updatedAt >= _staleRunningMs;
      final bool claimable =
          status == 'pending' || status == 'failed' || status == 'cancelled' || stale;
      if (!claimable) return false;
      db.db.execute(
        "UPDATE turn_post_commit_tasks SET status = 'running', attempts = attempts + 1, "
        'last_error = NULL, updated_at = ? WHERE turn_id = ? AND task_kind = ?',
        <Object?>[nowMs, scopeId, kind],
      );
      return true;
    });
  }

  void completePostCommitTask(
    String scopeId,
    String kind,
    String status,
    DateTime now, [
    String? error,
  ]) {
    db.db.execute(
      'UPDATE turn_post_commit_tasks SET status = ?, last_error = ?, updated_at = ? '
      'WHERE turn_id = ? AND task_kind = ?',
      <Object?>[status, error, now.toUtc().millisecondsSinceEpoch, scopeId, kind],
    );
  }

  List<Map<String, Object?>> postCommitTasksFor(String scopeId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM turn_post_commit_tasks WHERE turn_id = ? ORDER BY task_kind ASC',
      <Object?>[scopeId],
    );
    return <Map<String, Object?>>[for (final Map<String, Object?> r in rows) _taskMap(r)];
  }

  /// Resets all `running` tasks back to `pending` so an app restart or runner
  /// coordinator can reclaim work that died mid-flight. Returns affected rows.
  int resetRunningTasks() {
    db.db.execute(
      "UPDATE turn_post_commit_tasks SET status = 'pending', updated_at = ? WHERE status = 'running'",
      <Object?>[DateTime.now().toUtc().millisecondsSinceEpoch],
    );
    return db.db.updatedRows;
  }

  /// Inserts (or replaces on [id] conflict) one banned phrase row. Returns void;
  /// read rows back with [bannedPhrases].
  void insertBannedPhrase({
    required String id,
    required String scope,
    required String scopeId,
    String? storyId,
    required String phrase,
    String note = '',
    required DateTime createdAt,
  }) {
    db.db.execute(
      'INSERT INTO banned_phrases(id, scope, scope_id, story_id, phrase, note, enabled, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, 1, ?) '
      'ON CONFLICT(id) DO UPDATE SET scope = excluded.scope, scope_id = excluded.scope_id, '
      'story_id = excluded.story_id, phrase = excluded.phrase, note = excluded.note',
      <Object?>[
        id,
        scope,
        scopeId,
        storyId,
        phrase,
        note,
        createdAt.toUtc().millisecondsSinceEpoch
      ],
    );
  }

  List<Map<String, Object?>> bannedPhrases({
    String? scope,
    String? scopeId,
    bool enabledOnly = true,
  }) {
    final List<Object?> params = <Object?>[];
    final List<String> where = <String>[];
    if (scope != null) {
      where.add('scope = ?');
      params.add(scope);
    }
    if (scopeId != null) {
      where.add('scope_id = ?');
      params.add(scopeId);
    }
    if (enabledOnly) where.add('enabled = 1');
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM banned_phrases ${where.isEmpty ? '' : 'WHERE ${where.join(' AND ')}'} '
      'ORDER BY created_at ASC, rowid ASC',
      params,
    );
    return <Map<String, Object?>>[
      for (final Map<String, Object?> r in rows) _phraseMap(r),
    ];
  }

  void setBannedPhraseEnabled(String id, bool enabled) {
    db.db.execute(
      'UPDATE banned_phrases SET enabled = ? WHERE id = ?',
      <Object?>[enabled ? 1 : 0, id],
    );
  }

  void deleteBannedPhrase(String id) {
    db.db.execute('DELETE FROM banned_phrases WHERE id = ?', <Object?>[id]);
  }

  static Map<String, Object?> _taskMap(Map<String, Object?> r) => <String, Object?>{
        ...r,
        'scopeId': r['turn_id'],
        'kind': r['task_kind'],
        'lastError': r['last_error'],
        'updatedAt': r['updated_at'],
      };

  static Map<String, Object?> _phraseMap(Map<String, Object?> r) => <String, Object?>{
        ...r,
        'scopeId': r['scope_id'],
        'storyId': r['story_id'],
        'createdAt': r['created_at'],
      };
}
