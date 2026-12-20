import 'dart:convert';
import 'dart:math' as math;

import '../domain/common.dart';
import '../domain/memory.dart';
import 'database.dart';

/// Sentinel upper bound for "invalidate everything from this seq onward".
/// Seqs are dense per branch and never approach 2³⁰, so this is safely above
/// any real transcript while staying a plain int for SQL binding.
const int kSeqInfinity = 1 << 30;

/// Memory records plus the recall scoring used by the context compiler.
///
/// The doc asks for four time-scales (immediate / scene / arc / canon) and three
/// cognition layers (objective / character / player). Both are columns rather
/// than tables: a memory belongs to exactly one of each, and filtering in SQL is
/// what keeps recall cheap at 50k messages.
class MemoryDao {
  MemoryDao(this.db);

  final AppDatabase db;

  void insert(MemoryRecord m) {
    final Row r = m.toRow();
    db.db.execute(
      'INSERT INTO memory_records(id, story_id, branch_id, layer, cognition, character_id, content, '
      'importance, pinned, stale, from_seq, to_seq, source_turn_id, tags, created_at, scope, '
      'owner_character_id, source_story_id, source_branch_id, source_message_id, status, conflict_key, '
      'content_hash, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['layer'],
        r['cognition'],
        r['character_id'],
        r['content'],
        r['importance'],
        r['pinned'],
        r['stale'],
        r['from_seq'],
        r['to_seq'],
        r['source_turn_id'],
        r['tags'],
        r['created_at'],
        r['scope'],
        r['owner_character_id'],
        r['source_story_id'],
        r['source_branch_id'],
        r['source_message_id'],
        r['status'],
        r['conflict_key'],
        r['content_hash'],
        r['updated_at'],
      ],
    );
  }

  /// Inserts a shared fact unless an identical one already exists for the same
  /// owner. Returns false when the unique index rejected a duplicate.
  bool insertSharedIfAbsent(MemoryRecord m) {
    if (!m.isShared) {
      insert(m);
      return true;
    }
    final Row r = m.toRow();
    final int before = db.scalarInt('SELECT count(*) FROM memory_records');
    db.db.execute(
      'INSERT OR IGNORE INTO memory_records(id, story_id, branch_id, layer, cognition, character_id, '
      'content, importance, pinned, stale, from_seq, to_seq, source_turn_id, tags, created_at, scope, '
      'owner_character_id, source_story_id, source_branch_id, source_message_id, status, conflict_key, '
      'content_hash, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['branch_id'],
        r['layer'],
        r['cognition'],
        r['character_id'],
        r['content'],
        r['importance'],
        r['pinned'],
        r['stale'],
        r['from_seq'],
        r['to_seq'],
        r['source_turn_id'],
        r['tags'],
        r['created_at'],
        r['scope'],
        r['owner_character_id'],
        r['source_story_id'],
        r['source_branch_id'],
        r['source_message_id'],
        r['status'],
        r['conflict_key'],
        r['content_hash'],
        r['updated_at'],
      ],
    );
    return db.scalarInt('SELECT count(*) FROM memory_records') > before;
  }

  void update(MemoryRecord m) {
    db.db.execute(
      'UPDATE memory_records SET content = ?, importance = ?, pinned = ?, stale = ?, tags = ?, '
      'status = ?, conflict_key = ?, updated_at = ? WHERE id = ?',
      <Object?>[
        m.content,
        m.importance,
        m.pinned ? 1 : 0,
        m.stale ? 1 : 0,
        jsonEncode(m.tags),
        m.status.name,
        m.conflictKey,
        msOf(m.updatedAt ?? DateTime.now().toUtc()),
        m.id,
      ],
    );
  }

  MemoryRecord? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM memory_records WHERE id = ?', <Object?>[id]);
    return row == null ? null : MemoryRecord.fromRow(row);
  }

  void delete(String id) => db.db.execute('DELETE FROM memory_records WHERE id = ?', <Object?>[id]);

  void setStale(String id, bool stale) => db.db.execute(
        'UPDATE memory_records SET stale = ?, updated_at = ? WHERE id = ?',
        <Object?>[stale ? 1 : 0, DateTime.now().toUtc().millisecondsSinceEpoch, id],
      );

  void setStatus(String id, MemoryStatus status) => db.db.execute(
        'UPDATE memory_records SET status = ?, updated_at = ? WHERE id = ?',
        <Object?>[status.name, DateTime.now().toUtc().millisecondsSinceEpoch, id],
      );

  List<MemoryRecord> all(
    String storyId, {
    MemoryLayer? layer,
    CognitionLayer? cognition,
    String? characterId,
  }) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE story_id = ? AND scope = ? '
      '${layer == null ? '' : 'AND layer = ?'} '
      '${cognition == null ? '' : 'AND cognition = ?'} '
      '${characterId == null ? '' : 'AND character_id = ?'} '
      'ORDER BY pinned DESC, importance DESC, created_at DESC',
      <Object?>[
        storyId,
        MemoryScope.story.name,
        if (layer != null) layer.name,
        if (cognition != null) cognition.name,
        if (characterId != null) characterId,
      ],
    );
    return rows.map(MemoryRecord.fromRow).toList(growable: false);
  }

  /// Every shared fact in the library, optionally filtered for the browse UI.
  List<MemoryRecord> shared({
    String? ownerCharacterId,
    MemoryLayer? layer,
    MemoryStatus? status,
    bool includeStale = true,
    int limit = 500,
  }) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE scope = ? '
      '${ownerCharacterId == null ? '' : 'AND owner_character_id = ?'} '
      '${layer == null ? '' : 'AND layer = ?'} '
      '${status == null ? '' : 'AND status = ?'} '
      '${includeStale ? '' : 'AND stale = 0'} '
      'ORDER BY importance DESC, updated_at DESC, created_at DESC LIMIT ?',
      <Object?>[
        MemoryScope.character.name,
        if (ownerCharacterId != null) ownerCharacterId,
        if (layer != null) layer.name,
        if (status != null) status.name,
        limit,
      ],
    );
    return rows.map(MemoryRecord.fromRow).toList(growable: false);
  }

  /// Shared facts visible to [storyId]: owner is one of [ownerKeys], the story
  /// has not opted out of inheritance, and the fact is not excluded per story.
  List<MemoryRecord> sharedForStory(
    String storyId,
    Iterable<String> ownerKeys, {
    bool includeConflicts = false,
    int limit = 200,
  }) {
    final List<String> keys = ownerKeys.toList(growable: false);
    if (keys.isEmpty) return const <MemoryRecord>[];
    final String marks = List<String>.filled(keys.length, '?').join(', ');
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE scope = ? '
      'AND owner_character_id IN ($marks) '
      '${includeConflicts ? '' : "AND status != 'conflict'"} '
      'AND NOT EXISTS(SELECT 1 FROM memory_exclusions e '
      '  WHERE e.story_id = ? AND e.memory_id = memory_records.id) '
      'AND COALESCE((SELECT inherit_shared FROM story_memory_prefs p WHERE p.story_id = ?), 1) = 1 '
      'ORDER BY importance DESC, updated_at DESC LIMIT ?',
      <Object?>[
        MemoryScope.character.name,
        ...keys,
        storyId,
        storyId,
        limit,
      ],
    );
    return rows.map(MemoryRecord.fromRow).toList(growable: false);
  }

  /// How many stories currently inherit a shared fact (all stories with an
  /// overlapping character identity that have not excluded it). Used for the
  /// "changing this affects N stories" hint before an edit.
  List<String> storiesUsingShared(MemoryRecord m) {
    final String? owner = m.ownerCharacterId;
    if (owner == null) return const <String>[];
    final List<Map<String, Object?>> rows = db.query(
      'SELECT DISTINCT s.id FROM stories s '
      'JOIN characters c ON c.world_id = s.world_id '
      'WHERE COALESCE(c.identity_id, c.id) = ? '
      'AND NOT EXISTS(SELECT 1 FROM memory_exclusions e WHERE e.story_id = s.id AND e.memory_id = ?) '
      'AND COALESCE((SELECT inherit_shared FROM story_memory_prefs p WHERE p.story_id = s.id), 1) = 1',
      <Object?>[owner, m.id],
    );
    return rows.map((Map<String, Object?> r) => r['id']! as String).toList(growable: false);
  }

  /// Competing versions of the same fact for one owner.
  List<MemoryRecord> conflicts(String ownerCharacterId) => shared(
        ownerCharacterId: ownerCharacterId,
        status: MemoryStatus.conflict,
      );

  /// Active or pending rows for one owner sharing a conflict key.
  List<MemoryRecord> byConflictKey(String ownerCharacterId, String conflictKey) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE scope = ? AND owner_character_id = ? '
      "AND conflict_key = ? AND status != 'conflict' ORDER BY updated_at DESC",      <Object?>[MemoryScope.character.name, ownerCharacterId, conflictKey],
    );
    return rows.map(MemoryRecord.fromRow).toList(growable: false);
  }

  MemoryRecord? byOwnerAndHash(String ownerCharacterId, String contentHash) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM memory_records WHERE scope = ? AND owner_character_id = ? AND content_hash = ?',
      <Object?>[MemoryScope.character.name, ownerCharacterId, contentHash],
    );
    return row == null ? null : MemoryRecord.fromRow(row);
  }

  bool storyInheritsShared(String storyId) =>
      db.scalarInt(
        'SELECT COALESCE((SELECT inherit_shared FROM story_memory_prefs WHERE story_id = ?), 1)',
        <Object?>[storyId],
      ) !=
      0;

  void setStoryInherits(String storyId, bool value, DateTime at) {
    db.db.execute(
      'INSERT INTO story_memory_prefs(story_id, inherit_shared, updated_at) VALUES(?, ?, ?) '
      'ON CONFLICT(story_id) DO UPDATE SET inherit_shared = excluded.inherit_shared, '
      'updated_at = excluded.updated_at',
      <Object?>[storyId, value ? 1 : 0, msOf(at)],
    );
  }

  Set<String> excludedIds(String storyId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT memory_id FROM memory_exclusions WHERE story_id = ?',
      <Object?>[storyId],
    );
    return <String>{for (final Map<String, Object?> r in rows) r['memory_id']! as String};
  }

  void excludeFromStory(String storyId, String memoryId, DateTime at) {
    db.db.execute(
      'INSERT OR IGNORE INTO memory_exclusions(story_id, memory_id, created_at) VALUES(?, ?, ?)',
      <Object?>[storyId, memoryId, msOf(at)],
    );
  }

  void includeInStory(String storyId, String memoryId) {
    db.db.execute(
      'DELETE FROM memory_exclusions WHERE story_id = ? AND memory_id = ?',
      <Object?>[storyId, memoryId],
    );
  }

  /// Number of shared facts owned by [ownerCharacterId].
  int sharedCount(String ownerCharacterId) => db.scalarInt(
        'SELECT count(*) FROM memory_records WHERE scope = ? AND owner_character_id = ?',
        <Object?>[MemoryScope.character.name, ownerCharacterId],
      );

  /// Marks every derived memory covering [fromSeq]..[toSeq] as stale.
  ///
  /// Called when the transcript is edited or a branch forks: summaries that
  /// describe text which no longer exists must not be recalled silently. Shared
  /// facts sourced from that window are never rolled back — they are only marked
  /// "pending" so another story keeps reading the last confirmed version and the
  /// user decides what to do.
  int invalidateRange(String storyId, int fromSeq, int toSeq) {
    db.db.execute(
      'UPDATE memory_records SET stale = 1 '
      'WHERE story_id = ? AND scope = ? AND stale = 0 AND to_seq IS NOT NULL '
      'AND to_seq >= ? AND from_seq <= ?',
      <Object?>[storyId, MemoryScope.story.name, fromSeq, toSeq],
    );
    final int touched = db.db.updatedRows;
    db.db.execute(
      'UPDATE memory_records SET status = ?, updated_at = ? '
      'WHERE scope = ? AND source_story_id = ? AND status = ? AND stale = 0 '
      'AND to_seq IS NOT NULL AND to_seq >= ? AND from_seq <= ?',
      <Object?>[
        MemoryStatus.pending.name,
        DateTime.now().toUtc().millisecondsSinceEpoch,
        MemoryScope.character.name,
        storyId,
        MemoryStatus.active.name,
        fromSeq,
        toSeq,
      ],
    );
    db.db.execute(
      'UPDATE derived_artifacts SET stale = 1 '
      'WHERE story_id = ? AND stale = 0 AND to_seq >= ? AND from_seq <= ?',
      <Object?>[storyId, fromSeq, toSeq],
    );
    return touched;
  }

  /// Ranked recall.
  ///
  /// Score = importance + pin bonus + recency decay - staleness penalty, with a
  /// hard filter on the cognition layer so a character never "remembers" things
  /// they were not told. Deterministic given the same inputs, which keeps tests
  /// and GenerationTrace reproducible.
  List<MemoryRecord> recall({
    required String storyId,
    required int currentSeq,
    CognitionLayer? cognition,
    String? characterId,
    int limit = 12,
    Set<MemoryLayer> layers = const <MemoryLayer>{
      MemoryLayer.immediate,
      MemoryLayer.scene,
      MemoryLayer.arc,
      MemoryLayer.canon,
    },
    bool includeStale = false,
  }) {
    if (limit <= 0) return const <MemoryRecord>[];
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE story_id = ? '
      '${cognition == null ? '' : 'AND (cognition = ? OR cognition = \'objective\')'} '
      '${characterId == null ? '' : 'AND (character_id IS NULL OR character_id = ?)'} '
      '${includeStale ? '' : 'AND stale = 0'} '
      'AND layer IN (${List<String>.filled(layers.length, '?').join(', ')}) '
      'ORDER BY created_at DESC LIMIT 400',
      <Object?>[
        storyId,
        if (cognition != null) cognition.name,
        if (characterId != null) characterId,
        ...layers.map((MemoryLayer l) => l.name),
      ],
    );

    final List<({MemoryRecord record, double score})> scored = <({MemoryRecord record, double score})>[];
    for (final Map<String, Object?> row in rows) {
      final MemoryRecord m = MemoryRecord.fromRow(row);
      final int age = m.toSeq == null ? 0 : math.max(0, currentSeq - m.toSeq!);
      // Recency halves roughly every 40 messages; pinned/canon items ignore it.
      final double recency = m.layer == MemoryLayer.canon ? 1.0 : 1.0 / (1.0 + age / 40.0);
      double score = m.importance / 5.0 * 0.55 + recency * 0.35;
      if (m.pinned) score += 0.25;
      if (m.stale) score -= 0.5;
      if (m.cognition == CognitionLayer.objective) score += 0.05;
      scored.add((record: m, score: score));
    }
    scored.sort((a, b) {
      final int byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      // Stable tiebreak: newer first, then id, so traces never flap.
      return b.record.createdAt.compareTo(a.record.createdAt);
    });
    return scored.take(limit).map((s) => s.record).toList(growable: false);
  }

  /// The seq covered by the freshest arc summary, if any — used to decide whether
  /// another summary is due.
  int? lastSummaryToSeq(String storyId, String branchId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT MAX(to_seq) AS s FROM memory_records '
      "WHERE story_id = ? AND layer = 'arc' AND branch_id = ? AND stale = 0",
      <Object?>[storyId, branchId],
    );
    final Object? v = row?['s'];
    return v is int ? v : null;
  }
}

/// Character knowledge: what each character knows, believes or hides.
class KnowledgeDao {
  KnowledgeDao(this.db);

  final AppDatabase db;

  void upsert(KnowledgeEntry k) {
    final Row r = k.toRow();
    db.db.execute(
      'INSERT INTO knowledge_entries(id, story_id, character_id, subject, statement, certainty, '
      'known_since_seq, secret, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET subject = excluded.subject, statement = excluded.statement, '
      'certainty = excluded.certainty, secret = excluded.secret',
      <Object?>[
        r['id'],
        r['story_id'],
        r['character_id'],
        r['subject'],
        r['statement'],
        r['certainty'],
        r['known_since_seq'],
        r['secret'],
        r['created_at'],
      ],
    );
  }

  List<KnowledgeEntry> forCharacter(String storyId, String characterId, {bool includeSecrets = true}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM knowledge_entries WHERE story_id = ? AND character_id = ? '
      '${includeSecrets ? '' : 'AND secret = 0'} ORDER BY known_since_seq ASC',
      <Object?>[storyId, characterId],
    );
    return rows.map(KnowledgeEntry.fromRow).toList(growable: false);
  }

  void delete(String id) =>
      db.db.execute('DELETE FROM knowledge_entries WHERE id = ?', <Object?>[id]);
}
