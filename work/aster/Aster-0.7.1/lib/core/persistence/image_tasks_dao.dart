import '../domain/image_task.dart';
import 'database.dart';

/// Durable image-job history, so a restart can mark impossible jobs as
/// interrupted and offer a retry instead of leaving a spinner forever.
class ImageTaskDao {
  ImageTaskDao(this.db);

  final AppDatabase db;

  void insert(ImageTask task) {
    final Map<String, Object?> r = task.toRow();
    db.db.execute(
      'INSERT INTO image_tasks(id, story_id, branch_id, provider_id, mode, state, request, prompt, '
      'negative_prompt, error_kind, error_message, asset_id, message_id, attempts, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['provider_id'],
        r['mode'],
        r['state'],
        r['request'],
        r['prompt'],
        r['negative_prompt'],
        r['error_kind'],
        r['error_message'],
        r['asset_id'],
        r['message_id'],
        r['attempts'],
        r['created_at'],
        r['updated_at'],
      ],
    );
  }

  void update(ImageTask task) {
    db.db.execute(
      'UPDATE image_tasks SET state = ?, prompt = ?, negative_prompt = ?, request = ?, '
      'error_kind = ?, error_message = ?, asset_id = ?, message_id = ?, attempts = ?, '
      'updated_at = ? WHERE id = ?',
      <Object?>[
        task.state.name,
        task.prompt,
        task.negativePrompt,
        task.requestJson,
        task.errorKind,
        task.errorMessage,
        task.assetId,
        task.messageId,
        task.attempts,
        task.updatedAt.millisecondsSinceEpoch,
        task.id,
      ],
    );
  }

  ImageTask? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM image_tasks WHERE id = ?', <Object?>[id]);
    return row == null ? null : ImageTask.fromRow(row);
  }

  List<ImageTask> forStory(String storyId, {int limit = 50}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM image_tasks WHERE story_id = ? ORDER BY created_at DESC LIMIT ?',
      <Object?>[storyId, limit],
    );
    return rows.map(ImageTask.fromRow).toList(growable: false);
  }

  /// Jobs that were queued/running when the process died.
  List<ImageTask> unfinished() {
    final List<Map<String, Object?>> rows = db.query(
      "SELECT * FROM image_tasks WHERE state IN ('queued', 'running', 'cancelling')",
    );
    return rows.map(ImageTask.fromRow).toList(growable: false);
  }

  /// Marks every non-terminal job as interrupted. Returns how many changed.
  int markInterrupted(DateTime at) {
    db.db.execute(
      "UPDATE image_tasks SET state = 'interrupted', error_kind = 'interrupted', "
      "error_message = '应用重启，任务已中断，可重试', updated_at = ? "
      "WHERE state IN ('queued', 'running', 'cancelling')",
      <Object?>[at.millisecondsSinceEpoch],
    );
    return db.db.updatedRows;
  }

  void delete(String id) => db.db.execute('DELETE FROM image_tasks WHERE id = ?', <Object?>[id]);

  void deleteForStory(String storyId) => db.db.execute(
        'DELETE FROM image_tasks WHERE story_id = ?',
        <Object?>[storyId],
      );
}
