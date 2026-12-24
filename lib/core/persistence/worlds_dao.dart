import '../domain/common.dart';
import '../domain/memory.dart';
import '../domain/world.dart';
import 'database.dart';

/// Reads and writes for worlds, their cast, personas and lore.
class WorldDao {
  WorldDao(this.db);

  final AppDatabase db;

  // ------------------------------------------------------------------ worlds

  World? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM worlds WHERE id = ?', <Object?>[id]);
    return row == null ? null : World.fromRow(row);
  }

  List<World> list({int limit = 50, int offset = 0, String? nameFilter}) {
    final bool filtered = nameFilter != null && nameFilter.trim().isNotEmpty;
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM worlds WHERE status != ? '
      '${filtered ? 'AND (title LIKE ? OR premise LIKE ?)' : ''} '
      'ORDER BY updated_at DESC LIMIT ? OFFSET ?',
      <Object?>[
        kStatusName[EntityStatus.deleted],
        if (filtered) ...<Object?>['%${nameFilter.trim()}%', '%${nameFilter.trim()}%'],
        limit,
        offset,
      ],
    );
    return rows.map(World.fromRow).toList(growable: false);
  }

  void upsert(World world) {
    final Row r = world.toRow();
    db.db.execute(
      'INSERT INTO worlds(id, title, premise, setting, rules, tone, cover_path, status, extra, created_at, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET title = excluded.title, premise = excluded.premise, '
      'setting = excluded.setting, rules = excluded.rules, tone = excluded.tone, '
      'cover_path = excluded.cover_path, status = excluded.status, extra = excluded.extra, '
      'updated_at = excluded.updated_at',
      <Object?>[
        r['id'],
        r['title'],
        r['premise'],
        r['setting'],
        r['rules'],
        r['tone'],
        r['cover_path'],
        r['status'],
        r['extra'],
        r['created_at'],
        r['updated_at'],
      ],
    );
  }

  void delete(String worldId) {
    db.db.execute('DELETE FROM worlds WHERE id = ?', <Object?>[worldId]);
  }

  /// Permanently deletes a world, its cast/personas/lore and every story that
  /// belongs to it.
  ///
  /// `worlds`, `stories`, `characters`, `lore_entries` and the rest of the
  /// story graph cascade, but the story-scoped tables without a foreign key
  /// (styles, regex rules, images, presets, request ledger, outbound audit) do
  /// not. Their rows are removed explicitly so a deleted world leaves nothing
  /// behind.
  void deleteCascade(String worldId) {
    db.write(() {
      final List<String> storyIds = db
          .query('SELECT id FROM stories WHERE world_id = ?', <Object?>[worldId])
          .map((Map<String, Object?> row) => row['id']! as String)
          .toList(growable: false);
      if (storyIds.isNotEmpty) {
        final String marks = List<String>.filled(storyIds.length, '?').join(', ');
        for (final String table in <String>[
          'style_profiles',
          'regex_rules',
          'presets',
          'outbound_audit',
          'request_ledger',
          'outline_nodes',
          'story_outlines',
        ]) {
          db.db.execute('DELETE FROM $table WHERE story_id IN ($marks)', storyIds);
        }
        db.db.execute('DELETE FROM image_tasks WHERE story_id IN ($marks)', storyIds);
        // Pictures outlive the world; they become unclassified rather than
        // disappearing with a world the user may re-import.
        db.db.execute(
          'UPDATE images SET story_id = NULL, world_id = NULL, updated_at = ? '
          'WHERE story_id IN ($marks) OR world_id = ?',
          <Object?>[DateTime.now().toUtc().millisecondsSinceEpoch, ...storyIds, worldId],
        );
        db.db.execute('DELETE FROM art_refs WHERE owner_id IN ($marks) OR owner_id LIKE ?',
            <Object?>[...storyIds, '$worldId%']);
        db.db.execute('DELETE FROM lore_entries WHERE story_id IN ($marks)', storyIds);
        db.db.execute(
          'DELETE FROM turn_post_commit_tasks WHERE turn_id IN '
          '(SELECT id FROM turns WHERE story_id IN ($marks)) OR turn_id IN '
          '(SELECT id FROM turn_beats WHERE story_id IN ($marks))',
          <Object?>[...storyIds, ...storyIds],
        );
        db.db.execute(
          'DELETE FROM banned_phrases WHERE story_id IN ($marks) OR scope_id IN ($marks)',
          <Object?>[...storyIds, ...storyIds],
        );
        if (db.scalarInt("SELECT count(*) FROM sqlite_master WHERE name = 'messages_fts'") > 0) {
          db.db.execute('DELETE FROM messages_fts WHERE story_id IN ($marks)', storyIds);
        }
      }
      // Character avatars referencing this world's cast are refs, not files.
      for (final Map<String, Object?> row in db.query(
        'SELECT id FROM characters WHERE world_id = ?',
        <Object?>[worldId],
      )) {
        db.db.execute('DELETE FROM art_refs WHERE owner_id = ?', <Object?>[row['id']]);
      }
      db.db.execute(
          'DELETE FROM art_refs WHERE kind = ? AND owner_id = ?', <Object?>['worldCover', worldId]);
      db.db.execute('DELETE FROM worlds WHERE id = ?', <Object?>[worldId]);
    });
  }

  int storyCount(String worldId) =>
      db.scalarInt('SELECT count(*) FROM stories WHERE world_id = ?', <Object?>[worldId]);

  // ------------------------------------------------------------ world search

  /// Full-text search across every story in a world.
  ///
  /// Uses the `messages_fts` trigram index first; if the query cannot be parsed
  /// by FTS (pure punctuation, very short CJK run) it falls back to LIKE so the
  /// search never silently returns nothing.
  List<WorldMessageHit> searchMessages(
    String worldId,
    String query, {
    int limit = 50,
    int offset = 0,
  }) {
    final String q = query.trim();
    if (q.isEmpty) return const <WorldMessageHit>[];
    const String select = 'SELECT m.id AS message_id, m.story_id, s.title AS story_title, '
        'm.branch_id, COALESCE(b.name, \'\') AS branch_name, m.seq, m.role, m.character_id, '
        'm.content, m.created_at FROM messages m '
        'JOIN stories s ON s.id = m.story_id '
        'LEFT JOIN branches b ON b.id = m.branch_id ';
    List<Map<String, Object?>> rows = const <Map<String, Object?>>[];
    if (db.scalarInt("SELECT count(*) FROM sqlite_master WHERE name = 'messages_fts'") > 0) {
      final String escaped = q.replaceAll('"', '""');
      try {
        rows = db.query(
          '$select JOIN messages_fts f ON f.message_id = m.id '
          'WHERE messages_fts MATCH ? AND s.world_id = ? AND m.deleted = 0 '
          'ORDER BY m.created_at DESC LIMIT ? OFFSET ?',
          <Object?>['"$escaped"', worldId, limit, offset],
        );
      } on Object {
        rows = const <Map<String, Object?>>[];
      }
    }
    if (rows.isEmpty) {
      rows = db.query(
        '$select WHERE s.world_id = ? AND m.deleted = 0 AND m.content LIKE ? '
        'ORDER BY m.created_at DESC LIMIT ? OFFSET ?',
        <Object?>[worldId, '%$q%', limit, offset],
      );
    }
    return rows.map(_hitFromRow).toList(growable: false);
  }

  WorldMessageHit _hitFromRow(Map<String, Object?> r) => WorldMessageHit(
        messageId: r['message_id']! as String,
        storyId: r['story_id']! as String,
        storyTitle: (r['story_title'] as String?) ?? '',
        branchId: (r['branch_id'] as String?) ?? '',
        branchName: (r['branch_name'] as String?) ?? '',
        seq: intOr(r['seq'], 0),
        role: (r['role'] as String?) ?? 'narrator',
        characterId: strOrNull(r['character_id']),
        content: (r['content'] as String?) ?? '',
        createdAt: dtOf(r['created_at'] as int?),
      );

  // -------------------------------------------------------------- characters

  List<Character> characters(String worldId, {bool includeArchived = false}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM characters WHERE world_id = ? ${includeArchived ? '' : 'AND status = ?'} '
      'ORDER BY is_narrator DESC, sort_order ASC, name ASC',
      <Object?>[worldId, if (!includeArchived) kStatusName[EntityStatus.active]],
    );
    return rows.map(Character.fromRow).toList(growable: false);
  }

  Character? characterById(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM characters WHERE id = ?', <Object?>[id]);
    return row == null ? null : Character.fromRow(row);
  }

  void upsertCharacter(Character c) {
    final Row r = c.toRow();
    db.db.execute(
      'INSERT INTO characters(id, world_id, name, role, persona, speech_style, appearance, background, '
      'goals, forbidden, sort_order, is_narrator, status, avatar_path, speech_examples, theme_color, '
      'identity_id, importance, aliases, extra, card_json) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET name = excluded.name, role = excluded.role, '
      'persona = excluded.persona, speech_style = excluded.speech_style, '
      'appearance = excluded.appearance, background = excluded.background, goals = excluded.goals, '
      'forbidden = excluded.forbidden, sort_order = excluded.sort_order, '
      'is_narrator = excluded.is_narrator, status = excluded.status, '
      'avatar_path = excluded.avatar_path, speech_examples = excluded.speech_examples, '
      'theme_color = excluded.theme_color, identity_id = excluded.identity_id, '
      'importance = excluded.importance, aliases = excluded.aliases, extra = excluded.extra, '
      'card_json = excluded.card_json',
      <Object?>[
        r['id'],
        r['world_id'],
        r['name'],
        r['role'],
        r['persona'],
        r['speech_style'],
        r['appearance'],
        r['background'],
        r['goals'],
        r['forbidden'],
        r['sort_order'],
        r['is_narrator'],
        r['status'],
        r['avatar_path'],
        r['speech_examples'],
        r['theme_color'],
        r['identity_id'],
        r['importance'],
        r['aliases'],
        r['extra'],
        r['card_json'],
      ],
    );
  }

  /// Links two characters as the same person. Both rows get the same
  /// [Character.identityId]; shared memory keyed by the old identity is not
  /// touched, so linking never merges facts behind the user's back.
  void linkIdentity(List<String> characterIds, String identityId, DateTime at) {
    if (characterIds.isEmpty) return;
    db.write(() {
      for (final String id in characterIds) {
        // Facts written before the link are owned by the character id; move
        // them to the identity key so linking does not silently hide them.
        // OR IGNORE tolerates two characters that already share identical text.
        db.db.execute(
          'UPDATE OR IGNORE memory_records SET owner_character_id = ? '
          "WHERE scope = 'character' AND owner_character_id = ?",
          <Object?>[identityId, id],
        );
        db.db.execute(
          'UPDATE characters SET identity_id = ? WHERE id = ?',
          <Object?>[identityId, id],
        );
        db.db.execute(
          'INSERT INTO character_links(source_character_id, identity_id, created_at) VALUES(?, ?, ?) '
          'ON CONFLICT(source_character_id) DO UPDATE SET identity_id = excluded.identity_id',
          <Object?>[id, identityId, msOf(at)],
        );
      }
    });
  }

  void unlinkIdentity(String characterId) {
    db.db.execute('UPDATE characters SET identity_id = NULL WHERE id = ?', <Object?>[characterId]);
    db.db.execute(
        'DELETE FROM character_links WHERE source_character_id = ?', <Object?>[characterId]);
  }

  /// All characters that share [memoryKey] (a character id or a linked global
  /// identity), across every world.
  List<Character> charactersByMemoryKey(String memoryKey) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM characters WHERE COALESCE(NULLIF(identity_id, \'\'), id) = ?',
      <Object?>[memoryKey],
    );
    return rows.map(Character.fromRow).toList(growable: false);
  }

  /// Every character row, used by the "link as same character" picker.
  List<Character> allCharacters({bool includeArchived = false}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM characters WHERE world_id IN (SELECT id FROM worlds) '
      '${includeArchived ? '' : 'AND status = ?'} ORDER BY world_id, sort_order, name',
      <Object?>[if (!includeArchived) kStatusName[EntityStatus.active]],
    );
    return rows.map(Character.fromRow).toList(growable: false);
  }

  void deleteCharacter(String id) {
    db.write(() {
      final Map<String, Object?>? row = db.queryOne(
        'SELECT COALESCE(NULLIF(identity_id, \'\'), id) AS memory_key FROM characters WHERE id = ?',
        <Object?>[id],
      );
      final String? memoryKey = row?['memory_key'] as String?;
      // Embedded book entries stay in the world lore (the player may still want
      // them) but lose their now-dangling card owner.
      db.db.execute(
        'UPDATE lore_entries SET character_id = NULL WHERE character_id = ?',
        <Object?>[id],
      );
      // Character-private data would otherwise be a dead reference: nobody can
      // ever be the speaker for it again, and UI pickers cannot resolve the id.
      db.db.execute(
        'DELETE FROM knowledge_entries WHERE character_id = ?',
        <Object?>[id],
      );
      db.db.execute(
        "DELETE FROM memory_records WHERE scope = 'story' AND cognition = 'character' "
        'AND character_id = ?',
        <Object?>[id],
      );
      db.db.execute('DELETE FROM character_links WHERE source_character_id = ?', <Object?>[id]);
      // AI intake history keeps the proposal row but drops the dangling link.
      db.db.execute(
        'UPDATE character_proposals SET character_id = NULL WHERE character_id = ?',
        <Object?>[id],
      );
      db.db.execute('DELETE FROM characters WHERE id = ?', <Object?>[id]);
      // Shared facts belong to the identity, not one row: only drop them when
      // no remaining character still carries that identity.
      if (memoryKey != null && memoryKey.isNotEmpty) {
        final int remaining = db.scalarInt(
          'SELECT count(*) FROM characters '
          "WHERE COALESCE(NULLIF(identity_id, ''), id) = ?",
          <Object?>[memoryKey],
        );
        if (remaining == 0) {
          db.db.execute(
            "DELETE FROM memory_records WHERE scope = 'character' AND owner_character_id = ?",
            <Object?>[memoryKey],
          );
        }
      }
    });
  }

  Character? narrator(String worldId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM characters WHERE world_id = ? AND is_narrator = 1 LIMIT 1',
      <Object?>[worldId],
    );
    return row == null ? null : Character.fromRow(row);
  }

  // ---------------------------------------------------------------- personas

  List<Persona> personas(String worldId) {
    final List<Map<String, Object?>> rows =
        db.query('SELECT * FROM personas WHERE world_id = ? ORDER BY name', <Object?>[worldId]);
    return rows.map(Persona.fromRow).toList(growable: false);
  }

  Persona? personaById(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM personas WHERE id = ?', <Object?>[id]);
    return row == null ? null : Persona.fromRow(row);
  }

  void upsertPersona(Persona p) {
    final Row r = p.toRow();
    db.db.execute(
      'INSERT INTO personas(id, world_id, name, description, appearance, speech_style, pronouns, extra) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET name = excluded.name, description = excluded.description, '
      'appearance = excluded.appearance, speech_style = excluded.speech_style, '
      'pronouns = excluded.pronouns, extra = excluded.extra',
      <Object?>[
        r['id'],
        r['world_id'],
        r['name'],
        r['description'],
        r['appearance'],
        r['speech_style'],
        r['pronouns'],
        r['extra'],
      ],
    );
  }

  void deletePersona(String id) {
    db.db.execute('DELETE FROM personas WHERE id = ?', <Object?>[id]);
  }

  // -------------------------------------------------------------------- lore

  /// Reserved id of the world's overall-setting entry.
  ///
  /// It is stored as an ordinary [LoreEntry] (constant, before_char, high
  /// priority) so it participates in scanning, export and backups like any
  /// other lore row, while this deterministic id lets the UI pin it at the top
  /// of the lore editor and update it in place.
  static String worldviewId(String worldId) => 'worldview:$worldId';

  LoreEntry? loreById(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM lore_entries WHERE id = ?', <Object?>[id]);
    return row == null ? null : LoreEntry.fromRow(row);
  }

  /// The world's overall-setting entry, if it has been created.
  LoreEntry? worldview(String worldId) => loreById(worldviewId(worldId));

  /// World lore plus optional per-story overrides.
  List<LoreEntry> lore(String worldId, {String? storyId, bool onlyEnabled = true}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM lore_entries WHERE world_id = ? AND (story_id IS NULL OR story_id = ?) '
      '${onlyEnabled ? 'AND enabled = 1' : ''} '
      'ORDER BY priority DESC, insertion_order ASC, title',
      <Object?>[worldId, storyId],
    );
    final List<LoreEntry> out = rows.map(LoreEntry.fromRow).toList(growable: false);
    // A story override wins over the world entry with the same title.
    final Map<String, LoreEntry> byTitle = <String, LoreEntry>{};
    for (final LoreEntry e in out) {
      final LoreEntry? existing = byTitle[e.title];
      if (existing == null) {
        byTitle[e.title] = e;
      } else if (existing.storyId == null && e.storyId != null) {
        byTitle[e.title] = e;
      }
    }
    final List<LoreEntry> merged = byTitle.values.toList();
    merged.sort((LoreEntry a, LoreEntry b) {
      final int byPriority = b.priority.compareTo(a.priority);
      if (byPriority != 0) return byPriority;
      final int byOrder = a.insertionOrder.compareTo(b.insertionOrder);
      return byOrder != 0 ? byOrder : a.title.compareTo(b.title);
    });
    return merged;
  }

  void upsertLore(LoreEntry e) {
    final Row r = e.toRow();
    db.db.execute(
      'INSERT INTO lore_entries(id, world_id, story_id, title, content, keys, secondary_keys, '
      'priority, enabled, constant, case_sensitive, probability, position, depth, recursive, '
      'insertion_order, selective, selective_logic, match_whole_words, character_id, '
      'source_kind, source_ref, use_regex, injection_role, budget_protected) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET world_id = excluded.world_id, story_id = excluded.story_id, '
      'title = excluded.title, content = excluded.content, keys = excluded.keys, '
      'secondary_keys = excluded.secondary_keys, '
      'priority = excluded.priority, enabled = excluded.enabled, constant = excluded.constant, '
      'case_sensitive = excluded.case_sensitive, probability = excluded.probability, '
      'position = excluded.position, depth = excluded.depth, recursive = excluded.recursive, '
      'insertion_order = excluded.insertion_order, selective = excluded.selective, '
      'selective_logic = excluded.selective_logic, match_whole_words = excluded.match_whole_words, '
      'character_id = excluded.character_id, source_kind = excluded.source_kind, '
      'source_ref = excluded.source_ref, use_regex = excluded.use_regex, '
      'injection_role = excluded.injection_role, budget_protected = excluded.budget_protected',
      <Object?>[
        r['id'],
        r['world_id'],
        r['story_id'],
        r['title'],
        r['content'],
        r['keys'],
        r['secondary_keys'],
        r['priority'],
        r['enabled'],
        r['constant'],
        r['case_sensitive'],
        r['probability'],
        r['position'],
        r['depth'],
        r['recursive'],
        r['insertion_order'],
        r['selective'],
        r['selective_logic'],
        r['match_whole_words'],
        r['character_id'],
        r['source_kind'],
        r['source_ref'],
        r['use_regex'],
        r['injection_role'],
        r['budget_protected'],
      ],
    );
  }

  /// Deletes entries previously written by one import batch (e.g. a card's
  /// embedded book re-imported after the author edited it). Manual entries are
  /// never touched, even if they share the same character binding.
  int deleteLoreBySource(String worldId, {required String sourceKind, String? sourceRef}) {
    int removed = 0;
    for (final LoreEntry entry in lore(worldId, onlyEnabled: false)) {
      if (entry.sourceKind != sourceKind) continue;
      if (sourceRef != null && entry.sourceRef != sourceRef) continue;
      deleteLore(entry.id);
      removed += 1;
    }
    return removed;
  }

  /// Entries embedded from one card's `character_book`.
  List<LoreEntry> loreOfCharacter(String characterId, {bool onlyEnabled = false}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM lore_entries WHERE character_id = ? '
      '${onlyEnabled ? 'AND enabled = 1 ' : ''}'
      'ORDER BY priority DESC, insertion_order ASC, title',
      <Object?>[characterId],
    );
    return rows.map(LoreEntry.fromRow).toList(growable: false);
  }

  void deleteLore(String id) {
    db.db.execute('DELETE FROM lore_entries WHERE id = ?', <Object?>[id]);
  }
}
