import '../domain/common.dart';
import '../domain/message_swipe.dart';
import 'database.dart';

/// Candidate versions of an assistant message ("swipes").
///
/// Slot 0 always mirrors the version the turn committed with, so the reader can
/// treat every assistant message the same way: `1 / N` with N ≥ 1. Extra slots
/// are appended by regenerate; each one carries the state snapshot it implies,
/// which is what makes switching a swipe a state change rather than a text swap.
class SwipeDao {
  SwipeDao(this.db);

  final AppDatabase db;

  List<MessageSwipe> forMessage(String messageId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM message_swipes WHERE message_id = ? ORDER BY swipe_index ASC',
      <Object?>[messageId],
    );
    return <MessageSwipe>[for (final Map<String, Object?> r in rows) MessageSwipe.fromRow(r)];
  }

  MessageSwipe? at(String messageId, int swipeIndex) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM message_swipes WHERE message_id = ? AND swipe_index = ? LIMIT 1',
      <Object?>[messageId, swipeIndex],
    );
    return row == null ? null : MessageSwipe.fromRow(row);
  }

  MessageSwipe? byId(String id) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM message_swipes WHERE id = ? LIMIT 1',
      <Object?>[id],
    );
    return row == null ? null : MessageSwipe.fromRow(row);
  }

  int count(String messageId) => db
      .scalarInt('SELECT COUNT(*) FROM message_swipes WHERE message_id = ?', <Object?>[messageId]);

  int nextIndex(String messageId) {
    final int max = db.scalarInt(
      'SELECT COALESCE(MAX(swipe_index), -1) FROM message_swipes WHERE message_id = ?',
      <Object?>[messageId],
    );
    return max + 1;
  }

  void insert(MessageSwipe swipe) {
    final Row r = swipe.toRow();
    db.db.execute(
      'INSERT INTO message_swipes(id, message_id, branch_id, swipe_index, content, segments, reasoning, '
      'state_patch_id, state_snapshot_id, turn_id, patch_id, state_snapshot_seq, meta, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['message_id'],
        r['branch_id'],
        r['swipe_index'],
        r['content'],
        r['segments'],
        r['reasoning'],
        r['state_patch_id'],
        r['state_snapshot_id'],
        r['turn_id'],
        r['patch_id'],
        r['state_snapshot_seq'],
        r['meta'],
        r['created_at'],
      ],
    );
  }

  void deleteFrom(String messageId, int swipeIndex) {
    db.db.execute(
      'DELETE FROM message_swipes WHERE message_id = ? AND swipe_index >= ?',
      <Object?>[messageId, swipeIndex],
    );
  }

  void deleteAll(String messageId) {
    db.db.execute('DELETE FROM message_swipes WHERE message_id = ?', <Object?>[messageId]);
  }
}
