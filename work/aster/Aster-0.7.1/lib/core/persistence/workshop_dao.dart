import '../domain/workshop.dart';
import 'database.dart';

/// Persistence for the creation workshop's single resumable session.
///
/// One row ("current") holds the whole conversation + draft as JSON. The row
/// exists only while there is unfinished work: the page deletes it after a
/// save-and-leave or an explicit discard, so reopening the workshop either
/// resumes exactly where the user left off or starts clean.
class WorkshopDao {
  WorkshopDao(this.db);

  final AppDatabase db;

  static const String _rowId = 'current';

  WorkshopSession? load() {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT state FROM workshop_sessions WHERE id = ?',
      <Object?>[_rowId],
    );
    final String? raw = row?['state'] as String?;
    return raw == null ? null : WorkshopSession.tryDecode(raw);
  }

  void save(WorkshopSession session) {
    db.db.execute(
      'INSERT INTO workshop_sessions(id, state, created_at, updated_at) VALUES(?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET state = excluded.state, updated_at = excluded.updated_at',
      <Object?>[
        _rowId,
        session.encode(),
        session.createdAt.millisecondsSinceEpoch,
        session.updatedAt.millisecondsSinceEpoch,
      ],
    );
  }

  void clear() {
    db.db.execute('DELETE FROM workshop_sessions WHERE id = ?', <Object?>[_rowId]);
  }
}