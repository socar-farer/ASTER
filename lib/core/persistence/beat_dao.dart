import '../domain/turn_beat.dart';
import 'database.dart';

/// Persistence for multi-speaker turn beats and their ordered items.
class BeatDao {
  BeatDao(this.db);

  final AppDatabase db;

  TurnBeat? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM turn_beats WHERE id = ?', <Object?>[id]);
    return row == null ? null : TurnBeat.fromRow(row);
  }

  TurnBeat? latestForBranch(String branchId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM turn_beats WHERE branch_id = ? '
      'ORDER BY updated_at DESC, created_at DESC, rowid DESC LIMIT 1',
      <Object?>[branchId],
    );
    return row == null ? null : TurnBeat.fromRow(row);
  }

  /// Latest beat that still has work to do after a crash or failure. A beat in
  /// `running` is resumable after restart; items stuck in `committing` are reset
  /// by the runner before it continues.
  TurnBeat? latestResumable(String branchId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT b.* FROM turn_beats b WHERE b.branch_id = ? '
      "AND b.status IN ('failed', 'running', 'interrupted') "
      'AND EXISTS (SELECT 1 FROM turn_beat_items i WHERE i.beat_id = b.id '
      "AND i.status NOT IN ('committed', 'cancelled')) "
      'ORDER BY b.updated_at DESC, b.created_at DESC, b.rowid DESC LIMIT 1',
      <Object?>[branchId],
    );
    return row == null ? null : TurnBeat.fromRow(row);
  }

  List<TurnBeatItem> items(String beatId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM turn_beat_items WHERE beat_id = ? ORDER BY position ASC',
      <Object?>[beatId],
    );
    return rows.map(TurnBeatItem.fromRow).toList(growable: false);
  }

  void createBeat(TurnBeat beat, List<TurnBeatItem> items) {
    db.write(() {
      _insertBeat(beat);
      for (final TurnBeatItem item in items) {
        _insertItem(item);
      }
    });
  }

  void updateBeat(TurnBeat beat) {
    final Map<String, Object?> r = beat.toRow();
    db.db.execute(
      'UPDATE turn_beats SET story_id = ?, branch_id = ?, user_message_id = ?, base_version = ?, '
      'status = ?, plan_json = ?, last_error_kind = ?, last_error_message = ?, updated_at = ? '
      'WHERE id = ?',
      <Object?>[
        r['story_id'],
        r['branch_id'],
        r['user_message_id'],
        r['base_version'],
        r['status'],
        r['plan_json'],
        r['last_error_kind'],
        r['last_error_message'],
        r['updated_at'],
        r['id'],
      ],
    );
  }

  void updateItem(TurnBeatItem item) {
    final Map<String, Object?> r = item.toRow();
    db.db.execute(
      'UPDATE turn_beat_items SET beat_id = ?, position = ?, speaker_character_id = ?, '
      'speaker_name = ?, status = ?, turn_id = ?, message_id = ?, failure_message = ?, '
      'updated_at = ? WHERE id = ?',
      <Object?>[
        r['beat_id'],
        r['position'],
        r['speaker_character_id'],
        r['speaker_name'],
        r['status'],
        r['turn_id'],
        r['message_id'],
        r['failure_message'],
        r['updated_at'],
        r['id'],
      ],
    );
  }

  /// Cancels unfinished items without clearing their turn/message links.
  void cancelUnfinished(String beatId, DateTime now) {
    db.db.execute(
      'UPDATE turn_beat_items SET status = ?, updated_at = ? WHERE beat_id = ? '
      "AND status IN ('pending', 'generating', 'failed')",
      <Object?>[BeatStatus.cancelled, now.toUtc().millisecondsSinceEpoch, beatId],
    );
  }

  void _insertBeat(TurnBeat beat) {
    final Map<String, Object?> r = beat.toRow();
    db.db.execute(
      'INSERT INTO turn_beats(id, story_id, branch_id, user_message_id, base_version, status, '
      'plan_json, last_error_kind, last_error_message, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['user_message_id'],
        r['base_version'],
        r['status'],
        r['plan_json'],
        r['last_error_kind'],
        r['last_error_message'],
        r['created_at'],
        r['updated_at'],
      ],
    );
  }

  void _insertItem(TurnBeatItem item) {
    final Map<String, Object?> r = item.toRow();
    db.db.execute(
      'INSERT INTO turn_beat_items(id, beat_id, position, speaker_character_id, speaker_name, '
      'status, turn_id, message_id, failure_message, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['beat_id'],
        r['position'],
        r['speaker_character_id'],
        r['speaker_name'],
        r['status'],
        r['turn_id'],
        r['message_id'],
        r['failure_message'],
        r['updated_at'],
      ],
    );
  }
}
