import 'dart:convert';

import '../domain/common.dart';
import '../domain/narrative.dart';
import 'database.dart';
import 'memory_dao.dart' show kSeqInfinity;

/// Story threads, beats and scheduled offscreen events.
///
/// A "thread" is the unit the narrator is asked to keep alive; "beats" are the
/// small reversible movements inside it (pressure, twist, payoff). Keeping both
/// gives the model a short list of live threads instead of the whole history.
class NarrativeDao {
  NarrativeDao(this.db);

  final AppDatabase db;

  // ---------------------------------------------------------------- threads

  void upsertThread(NarrativeThread t) {
    final Row r = t.toRow();
    db.db.execute(
      'INSERT INTO narrative_threads(id, story_id, branch_id, title, summary, status, priority, '
      'opened_seq, closed_seq, stakes, next_beat_hint, tags, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET title = excluded.title, summary = excluded.summary, '
      'status = excluded.status, priority = excluded.priority, closed_seq = excluded.closed_seq, '
      'stakes = excluded.stakes, next_beat_hint = excluded.next_beat_hint, tags = excluded.tags',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['title'],
        r['summary'],
        r['status'],
        r['priority'],
        r['opened_seq'],
        r['closed_seq'],
        r['stakes'],
        r['next_beat_hint'],
        r['tags'],
        r['created_at'],
      ],
    );
  }

  NarrativeThread? threadById(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM narrative_threads WHERE id = ?', <Object?>[id]);
    return row == null ? null : NarrativeThread.fromRow(row);
  }

  List<NarrativeThread> threads(
    String storyId, {
    Set<ThreadStatus> statuses = const <ThreadStatus>{ThreadStatus.active, ThreadStatus.simmering},
    int limit = 20,
  }) {
    if (statuses.isEmpty) return const <NarrativeThread>[];
    final String placeholders = List<String>.filled(statuses.length, '?').join(', ');
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM narrative_threads WHERE story_id = ? AND status IN ($placeholders) '
      'ORDER BY priority DESC, opened_seq ASC LIMIT ?',
      <Object?>[storyId, ...statuses.map((ThreadStatus s) => s.name), limit],
    );
    return rows.map(NarrativeThread.fromRow).toList(growable: false);
  }

  void deleteThread(String id) =>
      db.db.execute('DELETE FROM narrative_threads WHERE id = ?', <Object?>[id]);

  // ------------------------------------------------------------------ beats

  void insertBeat(NarrativeBeat b) {
    final Row r = b.toRow();
    db.db.execute(
      'INSERT INTO narrative_beats(id, story_id, thread_id, kind, note, seq, turn_id, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[r['id'], r['story_id'], r['thread_id'], r['kind'], r['note'], r['seq'], r['turn_id'], r['created_at']],
    );
  }

  List<NarrativeBeat> beats(String threadId, {int limit = 40}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM narrative_beats WHERE thread_id = ? ORDER BY seq ASC LIMIT ?',
      <Object?>[threadId, limit],
    );
    return rows.map(NarrativeBeat.fromRow).toList(growable: false);
  }

  // -------------------------------------------------------------- offscreen

  void upsertOffscreen(OffscreenEvent e) {
    final Row r = e.toRow();
    db.db.execute(
      'INSERT INTO offscreen_events(id, story_id, thread_id, actor_id, description, due_seq, resolved, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET description = excluded.description, due_seq = excluded.due_seq, '
      'resolved = excluded.resolved',
      <Object?>[
        r['id'],
        r['story_id'],
        r['thread_id'],
        r['actor_id'],
        r['description'],
        r['due_seq'],
        r['resolved'],
        r['created_at'],
      ],
    );
  }

  /// Events that should surface at or before [seq] — the "meanwhile, elsewhere"
  /// material that keeps the world feeling alive between scenes.
  List<OffscreenEvent> due(String storyId, int seq, {int limit = 5}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM offscreen_events WHERE story_id = ? AND resolved = 0 AND due_seq <= ? '
      'ORDER BY due_seq ASC LIMIT ?',
      <Object?>[storyId, seq, limit],
    );
    return rows.map(OffscreenEvent.fromRow).toList(growable: false);
  }

  void resolve(String id) =>
      db.db.execute('UPDATE offscreen_events SET resolved = 1 WHERE id = ?', <Object?>[id]);

  /// Compact digest handed to the narrator: live threads + open offscreen events.
  String digest(String storyId, int seq) {
    final List<NarrativeThread> live = threads(storyId);
    final List<OffscreenEvent> open = due(storyId, seq);
    if (live.isEmpty && open.isEmpty) return '';
    final StringBuffer buf = StringBuffer();
    if (live.isNotEmpty) {
      buf.writeln('Open threads:');
      for (final NarrativeThread t in live) {
        buf.writeln('- ${t.title} (${t.status.name}): ${t.summary}');
        if (t.nextBeatHint.isNotEmpty) buf.writeln('  next: ${t.nextBeatHint}');
      }
    }
    if (open.isNotEmpty) {
      buf.writeln('Meanwhile, elsewhere:');
      for (final OffscreenEvent e in open) {
        buf.writeln('- ${e.description}');
      }
    }
    return buf.toString().trimRight();
  }

  /// Serialized form used by tests and backup exports.
  String debugDump(String storyId) => jsonEncode(<String, Object?>{
        'threads': threads(storyId, statuses: ThreadStatus.values.toSet())
            .map((NarrativeThread t) => t.toRow())
            .toList(),
        'offscreen': due(storyId, kSeqInfinity).map((OffscreenEvent e) => e.toRow()).toList(),
      });
}
