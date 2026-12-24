import 'dart:convert';

import '../domain/common.dart';
import '../domain/message.dart';
import '../domain/narrative_segments.dart';
import 'database.dart';

/// A page of transcript rows plus the cursor needed to fetch the next one.
class MessagePage {
  const MessagePage(this.messages, {this.hasMore = false});

  final List<Message> messages;
  final bool hasMore;
}

/// Transcript reads/writes.
///
/// Pagination is keyset-based (`seq < cursor`) rather than OFFSET-based: with
/// 50k messages in a branch, `LIMIT ? OFFSET 40000` degrades linearly while a
/// keyset scan stays on the unique index.
class MessageDao {
  MessageDao(this.db);

  final AppDatabase db;

  /// Next free seq in a branch. Must be called inside a write transaction.
  int nextSeq(String branchId) => db.scalarInt(
      'SELECT COALESCE(MAX(seq), 0) + 1 FROM messages WHERE branch_id = ?', <Object?>[branchId]);

  Message? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM messages WHERE id = ?', <Object?>[id]);
    return row == null ? null : Message.fromRow(row);
  }

  /// Newest-first page, e.g. "load older".
  MessagePage pageBefore({
    required String branchId,
    int? beforeSeq,
    int limit = 40,
    bool includeDeleted = false,
  }) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM messages WHERE branch_id = ? '
      '${beforeSeq == null ? '' : 'AND seq < ?'} '
      '${includeDeleted ? '' : 'AND deleted = 0'} '
      'ORDER BY seq DESC LIMIT ?',
      <Object?>[branchId, if (beforeSeq != null) beforeSeq, limit + 1],
    );
    final bool hasMore = rows.length > limit;
    final List<Message> page = rows.take(limit).map(Message.fromRow).toList(growable: false);
    return MessagePage(page, hasMore: hasMore);
  }

  /// Oldest-first tail, used by the context compiler.
  List<Message> tail({
    required String branchId,
    int limit = 30,
    bool includeDeleted = false,
    bool promptOnly = true,
  }) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM messages WHERE branch_id = ? '
      '${includeDeleted ? '' : 'AND deleted = 0'} '
      '${promptOnly ? 'AND include_in_prompt = 1' : ''} '
      'ORDER BY seq DESC LIMIT ?',
      <Object?>[branchId, limit],
    );
    final List<Message> out = rows.map(Message.fromRow).toList();
    return out.reversed.toList(growable: false);
  }

  /// Soft-deleted rows for one branch, newest first, so the reader can restore
  /// a message they hid earlier.
  List<Message> deletedInBranch(String branchId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM messages WHERE branch_id = ? AND deleted = 1 ORDER BY seq DESC',
      <Object?>[branchId],
    );
    return rows.map(Message.fromRow).toList(growable: false);
  }

  /// Visible transcript newest-first, for the chat list which renders top-down.
  List<Message> visibleTail({required String branchId, int limit = 60}) {
    final List<Map<String, Object?>> rows = db.query(
      "SELECT * FROM messages WHERE branch_id = ? AND deleted = 0 AND kind != 'systemNote' "
      'ORDER BY seq DESC LIMIT ?',
      <Object?>[branchId, limit],
    );
    return rows.map(Message.fromRow).toList(growable: false);
  }

  List<Message> between({required String branchId, required int fromSeq, required int toSeq}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM messages WHERE branch_id = ? AND seq >= ? AND seq <= ? ORDER BY seq ASC',
      <Object?>[branchId, fromSeq, toSeq],
    );
    return rows.map(Message.fromRow).toList(growable: false);
  }

  /// Context window around a seq, for "jump to search hit".
  List<Message> around({required String branchId, required int seq, int radius = 6}) {
    return between(branchId: branchId, fromSeq: seq - radius, toSeq: seq + radius);
  }

  void insert(Message m) {
    final Row r = m.toRow();
    db.db.execute(
      'INSERT INTO messages(id, story_id, branch_id, seq, role, kind, content, character_id, '
      'image_paths, version, turn_id, reply_to_id, edited, deleted, include_in_prompt, meta, created_at, '
      'segments, active_swipe_index, reasoning) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['seq'],
        r['role'],
        r['kind'],
        r['content'],
        r['character_id'],
        r['image_paths'],
        r['version'],
        r['turn_id'],
        r['reply_to_id'],
        r['edited'],
        r['deleted'],
        r['include_in_prompt'],
        r['meta'],
        r['created_at'],
        r['segments'],
        r['active_swipe_index'],
        r['reasoning'],
      ],
    );
  }

  void insertAll(List<Message> messages) {
    for (final Message m in messages) {
      insert(m);
    }
  }

  /// Edits a message and stores the previous text as a revision.
  ///
  /// Callers must run this inside [AppDatabase.write] together with whatever
  /// invalidation the edit implies (derived summaries covering this seq).
  void editContent(
    Message original,
    String newContent, {
    required MessageRevision revision,
    List<NarrativeSegment>? segments,
    Map<String, Object?>? meta,
  }) {
    db.write(() {
      insertRevision(revision);
      updateMessageContentAndSegments(
        original.id,
        newContent,
        segments: segments,
        meta: meta ?? original.meta,
      );
    });
  }

  /// Updates content and segments together so the structured view never goes
  /// stale. When [segments] is omitted they are re-parsed from [content]; meta
  /// is only overwritten when [meta] is non-null.
  void updateMessageContentAndSegments(
    String messageId,
    String content, {
    List<NarrativeSegment>? segments,
    Map<String, Object?>? meta,
  }) {
    final List<NarrativeSegment> nextSegments = segments ?? _reparseSegments(content);
    db.db.execute(
      'UPDATE messages SET content = ?, edited = 1, segments = ?, '
      'meta = COALESCE(?, meta) WHERE id = ?',
      <Object?>[
        content,
        segmentsToJson(nextSegments),
        meta == null ? null : jsonEncode(meta),
        messageId,
      ],
    );
  }

  static List<NarrativeSegment> _reparseSegments(String content) {
    final List<NarrativeSegment> parsed = const SegmentParser().parse(content).segments;
    if (parsed.isNotEmpty) return parsed;
    if (content.trim().isEmpty) return const <NarrativeSegment>[];
    return <NarrativeSegment>[NarrativeSegment.narration(content)];
  }

  /// Points the message at another candidate version and rewrites the visible
  /// text to match it. State synchronisation is the caller's job (see
  /// `StorySession.swipeTo`), because it must move the branch head atomically.
  void setActiveSwipe({
    required String messageId,
    required int index,
    required String content,
    required List<NarrativeSegment> segments,
    required String reasoning,
    bool edited = false,
  }) {
    db.db.execute(
      'UPDATE messages SET active_swipe_index = ?, content = ?, segments = ?, reasoning = ?, edited = ? '
      'WHERE id = ?',
      <Object?>[index, content, segmentsToJson(segments), reasoning, edited ? 1 : 0, messageId],
    );
  }

  /// Replaces the segment list of one message without touching its text, used
  /// by the per-block editor when only the narration/dialogue split changed.
  void setSegments(String messageId, List<NarrativeSegment> segments) {
    db.db.execute(
      'UPDATE messages SET segments = ? WHERE id = ?',
      <Object?>[segmentsToJson(segments), messageId],
    );
  }

  void softDelete(String messageId) {
    db.db.execute('UPDATE messages SET deleted = 1 WHERE id = ?', <Object?>[messageId]);
  }

  /// Reverses [softDelete]; the row and its seq are untouched by hiding, so
  /// restoring never collides with later messages.
  void restoreMessage(String messageId) {
    db.db.execute('UPDATE messages SET deleted = 0 WHERE id = ?', <Object?>[messageId]);
  }

  void setIncludeInPrompt(String messageId, bool include) {
    db.db.execute(
      'UPDATE messages SET include_in_prompt = ? WHERE id = ?',
      <Object?>[include ? 1 : 0, messageId],
    );
  }

  List<MessageRevision> revisions(String messageId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM message_revisions WHERE message_id = ? ORDER BY created_at DESC',
      <Object?>[messageId],
    );
    return rows.map(MessageRevision.fromRow).toList(growable: false);
  }

  int countInBranch(String branchId) =>
      db.scalarInt('SELECT count(*) FROM messages WHERE branch_id = ?', <Object?>[branchId]);

  /// Assistant/narrator replies visible in a branch. Drives the outline-free
  /// story phase hint without loading the whole transcript.
  int replyCountInBranch(String branchId) => db.scalarInt(
        "SELECT count(*) FROM messages WHERE branch_id = ? AND deleted = 0 "
        "AND role != 'user' AND kind != 'systemNote'",
        <Object?>[branchId],
      );

  /// Visible rows only, for branch pickers that should not advertise hidden
  /// messages as part of the transcript.
  int visibleCountInBranch(String branchId) => db.scalarInt(
        "SELECT count(*) FROM messages WHERE branch_id = ? AND deleted = 0 AND kind != 'systemNote'",
        <Object?>[branchId],
      );

  int characterCount(String branchId, String characterId) => db.scalarInt(
        'SELECT count(*) FROM messages WHERE branch_id = ? AND character_id = ?',
        <Object?>[branchId, characterId],
      );

  /// Most recent seq authored by a character, used by the group-chat scheduler to
  /// avoid letting one character dominate consecutive turns.
  int? lastSeqOfCharacter(String branchId, String characterId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT MAX(seq) AS s FROM messages WHERE branch_id = ? AND character_id = ?',
      <Object?>[branchId, characterId],
    );
    final Object? v = row?['s'];
    return v is int ? v : null;
  }

  /// Full-text search. Returns rows with the containing branch/seq so the UI can
  /// jump.
  ///
  /// The trigram tokenizer only indexes terms of at least three characters.
  /// Long terms go through the FTS index; 1–2 character terms (the common case
  /// for Chinese words) cannot be indexed by trigrams and are applied as LIKE
  /// filters. When a query mixes both, FTS narrows the candidates first and the
  /// LIKE filter only scans those rows; a query of *only* short terms still
  /// scans the story's messages, which is the honest cost of trigram FTS.
  List<Map<String, Object?>> search(String storyId, String text, {int limit = 60}) {
    final List<String> terms = _terms(text);
    if (terms.isEmpty) return const <Map<String, Object?>>[];

    final List<String> long =
        terms.where((String t) => t.runes.length >= 3).toList(growable: false);
    final List<String> short =
        terms.where((String t) => t.runes.length < 3).toList(growable: false);
    if (long.isNotEmpty) {
      final String query = long.map((String t) => '"$t"').join(' AND ');
      final String extra = short.map((String _) => r"m.content LIKE ? ESCAPE '\'").join(' AND ');
      try {
        return db.query(
          'SELECT m.id, m.branch_id, m.seq, m.content, m.role, m.character_id, m.created_at, '
          'b.name AS branch_name '
          'FROM messages_fts f JOIN messages m ON m.id = f.message_id '
          'JOIN branches b ON b.id = m.branch_id '
          'WHERE f.story_id = ? AND messages_fts MATCH ? AND m.deleted = 0 '
          '${extra.isEmpty ? '' : 'AND $extra '}'
          'ORDER BY m.seq ASC LIMIT ?',
          <Object?>[storyId, query, ...short.map(_likePattern), limit],
        );
      } on Object {
        // FTS table missing or tokenizer refused the query: fall back to LIKE.
      }
    }
    return _likeSearch(storyId, terms, limit);
  }

  List<Map<String, Object?>> _likeSearch(String storyId, List<String> terms, int limit) {
    final String clauses = terms.map((String _) => r"m.content LIKE ? ESCAPE '\'").join(' AND ');
    return db.query(
      'SELECT m.id, m.branch_id, m.seq, m.content, m.role, m.character_id, m.created_at, '
      'b.name AS branch_name '
      'FROM messages m JOIN branches b ON b.id = m.branch_id '
      'WHERE m.story_id = ? AND m.deleted = 0 AND $clauses '
      'ORDER BY m.seq ASC LIMIT ?',
      <Object?>[storyId, ...terms.map(_likePattern), limit],
    );
  }

  /// Escapes LIKE wildcards so a user typing `%` searches for a literal percent.
  static String _likePattern(String term) =>
      '%${term.replaceAllMapped(RegExp(r'[\\%_]'), (Match m) => '\\${m[0]}')}%';

  /// Splits on whitespace, drops FTS5 operators, keeps at most eight terms.
  static List<String> _terms(String text) => text
      .split(RegExp(r'\s+'))
      .map((String t) => t.replaceAll('"', '').trim())
      .where((String t) => t.isNotEmpty)
      .take(8)
      .toList(growable: false);

  // --------------------------------------------------------------- revisions

  void insertRevision(MessageRevision r) {
    final Row row = r.toRow();
    db.db.execute(
      'INSERT INTO message_revisions(id, message_id, content, reason, edited_by, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?)',
      <Object?>[
        row['id'],
        row['message_id'],
        row['content'],
        row['reason'],
        row['edited_by'],
        row['created_at']
      ],
    );
  }
}
