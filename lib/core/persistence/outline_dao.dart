import '../domain/common.dart';
import '../domain/outline.dart';
import 'database.dart';

/// Story outline header + ordered plot nodes.
class OutlineDao {
  OutlineDao(this.db);

  final AppDatabase db;

  StoryOutline? outline(String storyId) {
    final Row? row =
        db.queryOne('SELECT * FROM story_outlines WHERE story_id = ?', <Object?>[storyId]);
    return row == null ? null : StoryOutline.fromRow(row);
  }

  void upsertOutline(StoryOutline o) {
    final Row r = o.toRow();
    db.db.execute(
      'INSERT INTO story_outlines(story_id, text, enabled, min_turns, max_turns, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(story_id) DO UPDATE SET text = excluded.text, enabled = excluded.enabled, '
      'min_turns = excluded.min_turns, max_turns = excluded.max_turns, '
      'updated_at = excluded.updated_at',
      <Object?>[
        r['story_id'],
        r['text'],
        r['enabled'],
        r['min_turns'],
        r['max_turns'],
        r['updated_at'],
      ],
    );
  }

  List<OutlineNode> nodes(String storyId) {
    final List<Row> rows = db.query(
      'SELECT * FROM outline_nodes WHERE story_id = ? ORDER BY position ASC, created_at ASC',
      <Object?>[storyId],
    );
    return rows.map(OutlineNode.fromRow).toList(growable: false);
  }

  OutlineNode? nodeById(String id) {
    final Row? row = db.queryOne('SELECT * FROM outline_nodes WHERE id = ?', <Object?>[id]);
    return row == null ? null : OutlineNode.fromRow(row);
  }

  void upsertNode(OutlineNode n) {
    final Row r = n.toRow();
    db.db.execute(
      'INSERT INTO outline_nodes(id, story_id, position, title, detail, status, completed_seq, created_at, '
      'world_ref, source) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET position = excluded.position, title = excluded.title, '
      'detail = excluded.detail, status = excluded.status, completed_seq = excluded.completed_seq, '
      'world_ref = excluded.world_ref, source = excluded.source',
      <Object?>[
        r['id'],
        r['story_id'],
        r['position'],
        r['title'],
        r['detail'],
        r['status'],
        r['completed_seq'],
        r['created_at'],
        r['world_ref'],
        r['source'],
      ],
    );
  }

  void deleteNode(String id) =>
      db.db.execute('DELETE FROM outline_nodes WHERE id = ?', <Object?>[id]);

  void deleteNodes(String storyId) =>
      db.db.execute('DELETE FROM outline_nodes WHERE story_id = ?', <Object?>[storyId]);

  /// Rolls completion back when the transcript is rewound: any node completed
  /// by a reply at or after [fromSeq] becomes pending again.
  void resetCompletedFrom(String storyId, int fromSeq) {
    db.db.execute(
      "UPDATE outline_nodes SET status = 'pending', completed_seq = NULL "
      'WHERE story_id = ? AND completed_seq IS NOT NULL AND completed_seq >= ?',
      <Object?>[storyId, fromSeq],
    );
  }
}