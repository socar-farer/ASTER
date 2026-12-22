import 'dart:convert';
import 'dart:math' as math;

import '../domain/common.dart';
import '../domain/memory.dart';
import 'database.dart';

/// Sentinel upper bound for "invalidate everything from this seq onward".
/// Seqs are dense per branch and never approach 2³⁰, so this is safely above
/// any real transcript while staying a plain int for SQL binding.
const int kSeqInfinity = 1 << 30;

/// One candidate considered by [MemoryDao.recallForTurn], with the reason it
/// was kept or skipped. Written into the generation trace so preview can answer
/// "why wasn't this memory injected?".
class RecallDiagnostic {
  const RecallDiagnostic({
    required this.record,
    required this.score,
    required this.reason,
    required this.selected,
    this.relevance = 0,
  });

  final MemoryRecord record;
  final double score;
  final double relevance;
  final String reason;
  final bool selected;
}

class RecallResult {
  const RecallResult({required this.selected, required this.diagnostics});

  final List<MemoryRecord> selected;
  final List<RecallDiagnostic> diagnostics;

  List<RecallDiagnostic> get skipped =>
      diagnostics.where((RecallDiagnostic d) => !d.selected).toList(growable: false);
}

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
      'content_hash, updated_at, meta_json, supersedes_id) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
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
        r['meta_json'],
        r['supersedes_id'],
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
      'content_hash, updated_at, meta_json, supersedes_id) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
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
        r['meta_json'],
        r['supersedes_id'],
      ],
    );
    return db.scalarInt('SELECT count(*) FROM memory_records') > before;
  }

  void update(MemoryRecord m) {
    db.db.execute(
      'UPDATE memory_records SET layer = ?, cognition = ?, character_id = ?, content = ?, '
      'importance = ?, pinned = ?, stale = ?, tags = ?, status = ?, conflict_key = ?, '
      'updated_at = ?, meta_json = ?, supersedes_id = ? WHERE id = ?',
      <Object?>[
        m.layer.name,
        m.cognition.name,
        m.characterId,
        m.content,
        m.importance,
        m.pinned ? 1 : 0,
        m.stale ? 1 : 0,
        jsonEncode(m.tags),
        m.status.name,
        m.conflictKey,
        msOf(m.updatedAt ?? DateTime.now().toUtc()),
        jsonEncode(m.meta),
        m.supersedesId,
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
    String? branchId,
    bool includeStale = true,
    int? limit,
  }) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE story_id = ? AND scope = ? '
      '${branchId == null ? '' : 'AND (branch_id = ? OR branch_id IS NULL)'} '
      '${layer == null ? '' : 'AND layer = ?'} '
      '${cognition == null ? '' : 'AND cognition = ?'} '
      '${characterId == null ? '' : 'AND character_id = ?'} '
      '${includeStale ? '' : 'AND stale = 0'} '
      'ORDER BY pinned DESC, importance DESC, created_at DESC '
      '${limit == null ? '' : 'LIMIT ?'}',
      <Object?>[
        storyId,
        MemoryScope.story.name,
        if (branchId != null) branchId,
        if (layer != null) layer.name,
        if (cognition != null) cognition.name,
        if (characterId != null) characterId,
        if (limit != null) limit,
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

  /// Active story-scoped record with the same normalised content, if any. Used
  /// to keep fact/summary/reflection writes idempotent under retries without
  /// matching stale or superseded history.
  MemoryRecord? byStoryHash(String storyId, String contentHash, {String? branchId}) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM memory_records WHERE story_id = ? AND scope = ? AND content_hash = ? '
      "AND stale = 0 AND status != 'superseded' "
      '${branchId == null ? '' : 'AND (branch_id = ? OR branch_id IS NULL) '}'
      'LIMIT 1',
      <Object?>[
        storyId,
        MemoryScope.story.name,
        contentHash,
        if (branchId != null) branchId,
      ],
    );
    return row == null ? null : MemoryRecord.fromRow(row);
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

  MemoryRecord? immediateForTurn(String storyId, String sourceTurnId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM memory_records WHERE story_id = ? AND scope = ? AND layer = ? '
      'AND source_turn_id = ? LIMIT 1',
      <Object?>[storyId, MemoryScope.story.name, MemoryLayer.immediate.name, sourceTurnId],
    );
    return row == null ? null : MemoryRecord.fromRow(row);
  }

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
  ///
  /// [branchId] (when given) isolates recall to that branch; [queryText] and
  /// [entities] enable the deterministic relevance score used by
  /// [recallForTurn]; [minScore] applies an explicit floor.
  List<MemoryRecord> recall({
    required String storyId,
    required int currentSeq,
    String? branchId,
    CognitionLayer? cognition,
    String? characterId,
    String? queryText,
    Iterable<String> entities = const <String>[],
    int limit = 12,
    double minScore = 0,
    Set<MemoryLayer> layers = const <MemoryLayer>{
      MemoryLayer.immediate,
      MemoryLayer.scene,
      MemoryLayer.arc,
      MemoryLayer.canon,
    },
    bool includeStale = false,
  }) {
    return recallForTurn(
      storyId: storyId,
      currentSeq: currentSeq,
      branchId: branchId,
      cognition: cognition,
      characterId: characterId,
      queryText: queryText,
      entities: entities,
      limit: limit,
      minScore: minScore,
      layers: layers,
      includeStale: includeStale,
    ).selected;
  }

  /// Same as [recall], but also returns diagnostics for every candidate: its
  /// score, relevance, and why it was skipped (gate / budget / stale / branch).
  /// Never throws; a missing runtime field simply yields no lexical relevance.
  RecallResult recallForTurn({
    required String storyId,
    required int currentSeq,
    String? branchId,
    CognitionLayer? cognition,
    String? characterId,
    Set<String>? awayCharacterIds,
    String? queryText,
    Iterable<String> entities = const <String>[],
    int limit = 12,
    double minScore = 0,
    double minRelevance = 0.06,
    Set<MemoryLayer> layers = const <MemoryLayer>{
      MemoryLayer.immediate,
      MemoryLayer.scene,
      MemoryLayer.arc,
      MemoryLayer.canon,
    },
    bool includeStale = false,
    bool applyGate = true,
    int maxCandidates = 1500,
  }) {
    if (limit <= 0) {
      return const RecallResult(selected: <MemoryRecord>[], diagnostics: <RecallDiagnostic>[]);
    }
    final List<String> layerNames = layers.map((MemoryLayer l) => l.name).toList(growable: false);
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE story_id = ? AND scope = ? '
      '${branchId == null ? '' : 'AND (branch_id = ? OR branch_id IS NULL)'} '
      '${cognition == null ? '' : "AND (cognition = ? OR cognition = 'objective')"} '
      '${characterId == null ? '' : 'AND (character_id IS NULL OR character_id = ?)'} '
      '${includeStale ? '' : 'AND stale = 0'} '
      "AND status NOT IN ('superseded', 'conflict') "
      'AND layer IN (${List<String>.filled(layerNames.length, '?').join(', ')}) '
      'ORDER BY pinned DESC, importance DESC, COALESCE(to_seq, 0) DESC, created_at DESC LIMIT ?',
      <Object?>[
        storyId,
        MemoryScope.story.name,
        if (branchId != null) branchId,
        if (cognition != null) cognition.name,
        if (characterId != null) characterId,
        ...layerNames,
        maxCandidates,
      ],
    );

    final Set<String> queryTokens = _tokens((queryText ?? '').trim());
    final List<String> entityList = <String>[
      for (final String e in entities)
        if (e.trim().isNotEmpty) e.trim().toLowerCase(),
    ];
    final bool hasQuerySignal = queryTokens.isNotEmpty || entityList.isNotEmpty;
    final bool gateEnabled = applyGate && hasQuerySignal;
    final List<RecallDiagnostic> diagnostics = <RecallDiagnostic>[];
    final List<({MemoryRecord record, double score})> eligible =
        <({MemoryRecord record, double score})>[];

    for (final Map<String, Object?> row in rows) {
      final MemoryRecord m = MemoryRecord.fromRow(row);
      if (!includeStale && m.stale) {
        diagnostics.add(RecallDiagnostic(record: m, score: -1, reason: 'stale', selected: false));
        continue;
      }
      // A record covering a future seq belongs to a timeline that has not
      // happened yet in this branch. Structured meta can override the row
      // window (validFromSeq / validToSeq); an expired fact is filtered unless
      // the caller explicitly asks to see history.
      if (!m.isValidAt(currentSeq)) {
        final int? from = m.explicitValidFromSeq ?? m.fromSeq;
        final bool future = from != null && from > currentSeq;
        diagnostics.add(RecallDiagnostic(
          record: m,
          score: -1,
          reason: future ? 'future_seq' : 'expired',
          selected: false,
        ));
        continue;
      }
      if (m.fromSeq != null && m.fromSeq! > currentSeq) {
        diagnostics.add(RecallDiagnostic(record: m, score: -1, reason: 'future_seq', selected: false));
        continue;
      }
      if (m.toSeq != null && m.toSeq! > currentSeq) {
        diagnostics.add(RecallDiagnostic(record: m, score: -1, reason: 'future_seq', selected: false));
        continue;
      }
      if (awayCharacterIds != null &&
          m.characterId != null &&
          awayCharacterIds.contains(m.characterId) &&
          m.cognition == CognitionLayer.character) {
        diagnostics.add(RecallDiagnostic(record: m, score: -1, reason: 'away', selected: false));
        continue;
      }
      final int age = m.toSeq == null ? 0 : math.max(0, currentSeq - m.toSeq!);
      final double recency = m.layer == MemoryLayer.canon ? 1.0 : 1.0 / (1.0 + age / 40.0);
      final double relevance = _relevance(m, queryTokens, entityList);
      double score = m.importance / 5.0 * 0.55 + recency * 0.35;
      if (m.pinned) score += 0.25;
      if (m.stale) score -= 0.5;
      if (m.cognition == CognitionLayer.objective) score += 0.05;
      score += relevance * 0.45;
      if (m.layer == MemoryLayer.canon) score += 0.12;
      if (m.layer == MemoryLayer.arc) score += 0.04;
      if (m.status == MemoryStatus.pending) score -= 0.08;
      // Player-confirmed / pinned facts outrank inferred summaries; structured
      // entity references are a stronger signal than raw substring overlap.
      score += (m.confidence - 0.7) * 0.25;
      final double metaBoost = _metaEntityBoost(m, entityList);
      if (metaBoost > 0) score += metaBoost;

      if (gateEnabled) {
        final bool qualifies = m.pinned ||
            m.layer == MemoryLayer.canon ||
            relevance >= minRelevance ||
            (m.layer == MemoryLayer.arc && m.importance >= 4) ||
            (m.layer == MemoryLayer.immediate && age <= 4);
        if (!qualifies) {
          diagnostics.add(RecallDiagnostic(
            record: m,
            score: score,
            relevance: relevance,
            reason: 'below_relevance_threshold',
            selected: false,
          ));
          continue;
        }
      }
      if (minScore > 0 && score < minScore) {
        diagnostics.add(RecallDiagnostic(
          record: m,
          score: score,
          relevance: relevance,
          reason: 'below_min_score',
          selected: false,
        ));
        continue;
      }
      eligible.add((record: m, score: score));
      diagnostics.add(RecallDiagnostic(
        record: m,
        score: score,
        relevance: relevance,
        reason: 'candidate',
        selected: false,
      ));
    }

    eligible.sort((a, b) {
      final int byScore = b.score.compareTo(a.score);
      if (byScore != 0) return byScore;
      return b.record.createdAt.compareTo(a.record.createdAt);
    });
    // Deduplicate by normalised content hash, keeping the higher-ranked copy
    // (canon/pinned outranks summaries via the score above).
    final Set<String> seenHashes = <String>{};
    final List<MemoryRecord> selected = <MemoryRecord>[];
    final Set<String> selectedIds = <String>{};
    for (final ({MemoryRecord record, double score}) s in eligible) {
      if (selected.length >= limit) {
        _markDiagnostic(diagnostics, s.record.id, 'over_limit', s.score);
        continue;
      }
      if (!seenHashes.add(s.record.contentHash)) {
        _markDiagnostic(diagnostics, s.record.id, 'duplicate_content', s.score);
        continue;
      }
      selected.add(s.record);
      selectedIds.add(s.record.id);
      _markDiagnostic(diagnostics, s.record.id, 'selected', s.score, selected: true);
    }
    for (final RecallDiagnostic d in diagnostics) {
      if (selectedIds.contains(d.record.id)) continue;
      if (d.reason == 'candidate') continue;
    }
    return RecallResult(selected: selected, diagnostics: diagnostics);
  }

  static void _markDiagnostic(
    List<RecallDiagnostic> list,
    String recordId,
    String reason,
    double score, {
    bool selected = false,
  }) {
    for (int i = 0; i < list.length; i += 1) {
      if (list[i].record.id != recordId) continue;
      list[i] = RecallDiagnostic(
        record: list[i].record,
        score: score,
        relevance: list[i].relevance,
        reason: reason,
        selected: selected,
      );
      return;
    }
  }

  static double _relevance(MemoryRecord m, Set<String> queryTokens, List<String> entities) {
    if (queryTokens.isEmpty && entities.isEmpty) return 0;
    final String metaEntities = m.metaEntities.join(' ');
    final String haystack = '${m.content} ${m.tags.join(' ')} $metaEntities'.toLowerCase();
    if (haystack.trim().isEmpty) return 0;
    double score = 0;
    if (queryTokens.isNotEmpty) {
      final Set<String> tokens = _tokens(haystack);
      int hits = 0;
      for (final String q in queryTokens) {
        if (tokens.contains(q) || haystack.contains(q)) hits += 1;
      }
      score += hits / queryTokens.length;
    }
    if (entities.isNotEmpty) {
      int entityHits = 0;
      for (final String e in entities) {
        if (e.length >= 2 && haystack.contains(e)) entityHits += 1;
      }
      if (entityHits > 0) score += math.min(0.5, 0.25 * entityHits);
      final double boost = _metaEntityBoost(m, entities);
      if (boost > 0) score += boost;
    }
    return score.clamp(0.0, 1.5).toDouble();
  }

  /// Extra score when a structured `meta.entities` reference matches a query
  /// entity (id / name / alias). Alias equivalence is supplied by the caller:
  /// [StorySession] puts both ids and names/aliases in the entity list.
  static double _metaEntityBoost(MemoryRecord m, List<String> entities) {
    if (entities.isEmpty) return 0;
    final List<String> own = m.metaEntities.map((String e) => e.toLowerCase()).toList(growable: false);
    if (own.isEmpty) return 0;
    int hits = 0;
    for (final String e in entities) {
      if (e.length < 2) continue;
      for (final String o in own) {
        if (o.length < 2) continue;
        if (o == e || o.contains(e) || e.contains(o)) {
          hits += 1;
          break;
        }
      }
    }
    return math.min(0.35, 0.18 * hits);
  }

  /// CJK text has no spaces, so bigrams are the smallest deterministic unit
  /// that still carries meaning; Latin runs are lower-cased words.
  static Set<String> _tokens(String text) {
    final Set<String> out = <String>{};
    if (text.isEmpty) return out;
    final String lower = text.toLowerCase();
    for (final RegExpMatch m in RegExp(r'[a-z0-9_]{2,}').allMatches(lower)) {
      out.add(m.group(0)!);
    }
    for (final RegExpMatch m in RegExp('[\u4e00-\u9fff]+').allMatches(lower)) {
      final String run = m.group(0)!;
      if (run.length == 1) {
        out.add(run);
        continue;
      }
      for (int i = 0; i < run.length - 1; i += 1) {
        out.add(run.substring(i, i + 2));
      }
    }
    return out;
  }

  /// Copies story memories that cover only `seq <= fromSeq` into a forked
  /// branch. Future facts never cross the fork boundary.
  int copyBranchMemories({
    required String storyId,
    required String fromBranchId,
    required String toBranchId,
    required int fromSeq,
    required String Function() newId,
    required DateTime now,
  }) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM memory_records WHERE story_id = ? AND scope = ? AND branch_id = ? '
      'AND (to_seq IS NULL OR to_seq <= ?) ORDER BY from_seq ASC',
      <Object?>[storyId, MemoryScope.story.name, fromBranchId, fromSeq],
    );
    int copied = 0;
    for (final Map<String, Object?> row in rows) {
      final MemoryRecord m = MemoryRecord.fromRow(row);
      if (m.stale || m.isSuperseded) continue;
      final MemoryRecord copy = MemoryRecord(
        id: newId(),
        storyId: m.storyId,
        branchId: toBranchId,
        layer: m.layer,
        cognition: m.cognition,
        characterId: m.characterId,
        content: m.content,
        importance: m.importance,
        pinned: m.pinned,
        stale: false,
        fromSeq: m.fromSeq,
        toSeq: m.toSeq,
        sourceTurnId: m.sourceTurnId,
        tags: m.tags,
        createdAt: now,
        scope: m.scope,
        ownerCharacterId: m.ownerCharacterId,
        sourceStoryId: m.sourceStoryId,
        sourceBranchId: m.sourceBranchId,
        sourceMessageId: m.sourceMessageId,
        status: m.status,
        conflictKey: m.conflictKey,
        updatedAt: now,
        meta: m.meta,
        supersedesId: null,
      );
      insert(copy);
      copied += 1;
    }
    return copied;
  }

  /// Marks story memories overlapping `[fromSeq, ...]` on a branch stale (used
  /// by undo / edit / delete). Shared facts are only marked pending, never
  /// rolled back.
  int invalidateRangeInBranch(String storyId, String branchId, int fromSeq) {
    final int at = DateTime.now().toUtc().millisecondsSinceEpoch;
    db.db.execute(
      'UPDATE memory_records SET stale = 1, updated_at = ? '
      'WHERE story_id = ? AND scope = ? AND branch_id = ? AND stale = 0 '
      'AND (from_seq IS NULL OR from_seq >= ? OR to_seq >= ?)',
      <Object?>[
        at,
        storyId,
        MemoryScope.story.name,
        branchId,
        fromSeq,
        fromSeq,
      ],
    );
    // Derived artifacts scoped to the same branch follow the same rule.
    db.db.execute(
      'UPDATE derived_artifacts SET stale = 1 '
      'WHERE story_id = ? AND branch_id = ? AND stale = 0 AND to_seq >= ?',
      <Object?>[storyId, branchId, fromSeq],
    );
    return db.db.updatedRows;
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

  List<KnowledgeEntry> forStory(String storyId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM knowledge_entries WHERE story_id = ? ORDER BY known_since_seq ASC, created_at ASC',
      <Object?>[storyId],
    );
    return rows.map(KnowledgeEntry.fromRow).toList(growable: false);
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
