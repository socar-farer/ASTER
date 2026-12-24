import 'dart:convert';

import '../domain/common.dart';
import 'database.dart';

/// Progress events, per-branch variables and edit-undo snapshots (schema v11).
class ProgressDao {
  ProgressDao(this.db);

  final AppDatabase db;

  String recordEvent({
    required String id,
    required String storyId,
    required String branchId,
    required int seqAnchor,
    int versionAnchor = 0,
    String? turnId,
    required String kind,
    required Map<String, Object?> payload,
    Map<String, Object?> inverse = const <String, Object?>{},
    required DateTime createdAt,
  }) {
    db.db.execute(
      'INSERT INTO progress_events(id, story_id, branch_id, seq_anchor, version_anchor, turn_id, '
      'kind, payload_json, inverse_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        id,
        storyId,
        branchId,
        seqAnchor,
        versionAnchor,
        turnId,
        kind,
        jsonEncode(payload),
        jsonEncode(inverse),
        msOf(createdAt),
      ],
    );
    return id;
  }

  /// Events strictly after [seqAnchor], ordered by `(seq_anchor, created_at) ASC`.
  List<Map<String, Object?>> eventsAfter(
    String branchId,
    int seqAnchor, {
    String? kind,
    String? turnId,
  }) {
    final List<Object?> params = <Object?>[branchId, seqAnchor];
    String where = 'branch_id = ? AND seq_anchor > ?';
    if (kind != null) {
      where += ' AND kind = ?';
      params.add(kind);
    }
    if (turnId != null) {
      where += ' AND turn_id = ?';
      params.add(turnId);
    }
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM progress_events WHERE $where '
      'ORDER BY seq_anchor ASC, created_at ASC, rowid ASC',
      params,
    );
    return <Map<String, Object?>>[for (final Map<String, Object?> r in rows) _eventMap(r)];
  }

  void deleteEventsFrom(String branchId, int seqAnchor) {
    db.db.execute(
      'DELETE FROM progress_events WHERE branch_id = ? AND seq_anchor >= ?',
      <Object?>[branchId, seqAnchor],
    );
  }

  Map<String, Object?> variables(String branchId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT name, value_json FROM branch_variables WHERE branch_id = ? ORDER BY name ASC',
      <Object?>[branchId],
    );
    return <String, Object?>{
      for (final Map<String, Object?> r in rows)
        r['name']! as String: _decodeValue(r['value_json']),
    };
  }

  /// Replaces every variable of [branchId]. Safe inside a caller transaction.
  void writeVariables(String branchId, Map<String, Object?> values, DateTime now) {
    db.write(() {
      db.db.execute(
        'DELETE FROM branch_variables WHERE branch_id = ?',
        <Object?>[branchId],
      );
      for (final MapEntry<String, Object?> e in values.entries) {
        db.db.execute(
          'INSERT INTO branch_variables(branch_id, name, value_json, updated_at) '
          'VALUES(?, ?, ?, ?)',
          <Object?>[branchId, e.key, jsonEncode(e.value), msOf(now)],
        );
      }
    });
  }

  /// Snapshots the branch's current variables at [seqAnchor].
  void saveVariableSnapshot({
    required String id,
    required String branchId,
    required int seqAnchor,
    int versionAnchor = 0,
    String? turnId,
    required DateTime createdAt,
  }) {
    db.write(() {
      final Map<String, Object?> current = variables(branchId);
      db.db.execute(
        'INSERT INTO branch_variable_snapshots(id, branch_id, seq_anchor, version_anchor, turn_id, '
        'variables_json, created_at) VALUES(?, ?, ?, ?, ?, ?, ?)',
        <Object?>[
          id,
          branchId,
          seqAnchor,
          versionAnchor,
          turnId,
          jsonEncode(current),
          msOf(createdAt),
        ],
      );
    });
  }

  /// Variables captured by the newest snapshot at or before [seqAnchor].
  Map<String, Object?>? variableSnapshotAt(String branchId, int seqAnchor) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT variables_json FROM branch_variable_snapshots '
      'WHERE branch_id = ? AND seq_anchor <= ? '
      'ORDER BY seq_anchor DESC, created_at DESC, rowid DESC LIMIT 1',
      <Object?>[branchId, seqAnchor],
    );
    if (row == null) return null;
    return _decodeMap(row['variables_json']);
  }

  String saveEditUndo({
    required String id,
    required String branchId,
    required String summary,
    required Map<String, Object?> payload,
    required DateTime createdAt,
  }) {
    return db.write(() {
      db.db.execute(
        'INSERT INTO edit_undo_snapshots(id, branch_id, created_at, summary, payload_json) '
        'VALUES(?, ?, ?, ?, ?)',
        <Object?>[id, branchId, msOf(createdAt), summary, jsonEncode(payload)],
      );
      // Keep only the newest 20 undo snapshots per branch.
      db.db.execute(
        'DELETE FROM edit_undo_snapshots WHERE branch_id = ? AND id NOT IN '
        '(SELECT id FROM edit_undo_snapshots WHERE branch_id = ? '
        'ORDER BY created_at DESC, rowid DESC LIMIT 20)',
        <Object?>[branchId, branchId],
      );
      return id;
    });
  }

  Map<String, Object?>? latestEditUndo(String branchId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM edit_undo_snapshots WHERE branch_id = ? '
      'ORDER BY created_at DESC, rowid DESC LIMIT 1',
      <Object?>[branchId],
    );
    if (row == null) return null;
    final int ms = intOr(row['created_at'], 0);
    return <String, Object?>{
      'id': row['id'],
      'branchId': row['branch_id'],
      'summary': row['summary'],
      'payload': _decodeMap(row['payload_json']),
      'createdAt': dtOf(ms).toIso8601String(),
      'createdAtMs': ms,
    };
  }

  void deleteEditUndo(String id) {
    db.db.execute(
      'DELETE FROM edit_undo_snapshots WHERE id = ?',
      <Object?>[id],
    );
  }

  static Map<String, Object?> _eventMap(Map<String, Object?> r) {
    final int ms = intOr(r['created_at'], 0);
    return <String, Object?>{
      'id': r['id'],
      'storyId': r['story_id'],
      'branchId': r['branch_id'],
      'seqAnchor': r['seq_anchor'],
      'versionAnchor': r['version_anchor'],
      'turnId': r['turn_id'],
      'kind': r['kind'],
      'payload': _decodeMap(r['payload_json']),
      'inverse': _decodeMap(r['inverse_json']),
      'createdAt': dtOf(ms).toIso8601String(),
      'createdAtMs': ms,
    };
  }

  static Object? _decodeValue(Object? raw) {
    if (raw is! String) return null;
    try {
      return jsonDecode(raw);
    } on FormatException {
      return null;
    }
  }

  static Map<String, Object?> _decodeMap(Object? raw) {
    if (raw is! String || raw.trim().isEmpty) return <String, Object?>{};
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is Map) {
        return decoded.map((Object? k, Object? v) => MapEntry<String, Object?>('$k', v));
      }
    } on FormatException {
      // fall through
    }
    return <String, Object?>{};
  }
}
