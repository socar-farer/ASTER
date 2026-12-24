import 'dart:convert';

import '../domain/common.dart';
import '../domain/story.dart';
import 'database.dart';

/// Reads and writes for stories, their settings and their branch timelines.
class StoryDao {
  StoryDao(this.db);

  final AppDatabase db;

  Story? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM stories WHERE id = ?', <Object?>[id]);
    return row == null ? null : Story.fromRow(row);
  }

  List<Story> forWorld(
    String worldId, {
    bool includeArchived = false,
    int limit = 200,
    int offset = 0,
    String query = '',
  }) {
    final String q = query.trim();
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM stories WHERE world_id = ? ${includeArchived ? '' : "AND status = 'active'"} '
      '${q.isEmpty ? '' : 'AND (title LIKE ? OR synopsis LIKE ?)'} '
      'ORDER BY COALESCE(last_played_at, created_at) DESC LIMIT ? OFFSET ?',
      <Object?>[
        worldId,
        if (q.isNotEmpty) ...<Object?>['%$q%', '%$q%'],
        limit,
        offset,
      ],
    );
    return rows.map(Story.fromRow).toList(growable: false);
  }

  /// Message counts for a page of stories in one aggregate query.
  ///
  /// The shelf used to print `title.length` here; a single grouped count keeps
  /// the list honest without an N+1 query per card.
  Map<String, int> messageCounts(Iterable<String> storyIds) {
    final List<String> ids = storyIds.toList(growable: false);
    if (ids.isEmpty) return const <String, int>{};
    final String marks = List<String>.filled(ids.length, '?').join(', ');
    final List<Map<String, Object?>> rows = db.query(
      'SELECT story_id, count(*) AS n FROM messages WHERE deleted = 0 '
      'AND story_id IN ($marks) GROUP BY story_id',
      ids,
    );
    return <String, int>{
      for (final Map<String, Object?> r in rows) (r['story_id'] as String): intOr(r['n'], 0),
    };
  }

  int messageCount(String storyId) => db.scalarInt(
        'SELECT count(*) FROM messages WHERE story_id = ? AND deleted = 0',
        <Object?>[storyId],
      );

  /// Archives instead of deleting: the story and its transcript stay readable.
  void archive(String storyId, {bool archived = true}) => setStatus(
        storyId,
        archived ? EntityStatus.archived : EntityStatus.active,
      );

  /// Most recently played stories across all worlds (home screen).
  List<Story> recent({int limit = 20, bool includeArchived = false}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM stories ${includeArchived ? '' : "WHERE status = 'active'"} '
      'ORDER BY COALESCE(last_played_at, created_at) DESC LIMIT ?',
      <Object?>[limit],
    );
    return rows.map(Story.fromRow).toList(growable: false);
  }

  /// Inserts a story and its first branch atomically; a story with no branch
  /// would be a state the UI cannot render.
  void create(Story story, Branch mainBranch) {
    db.write(() {
      _insertStory(story);
      _insertBranch(mainBranch);
      db.db.execute(
        'UPDATE stories SET active_branch_id = ? WHERE id = ?',
        <Object?>[mainBranch.id, story.id],
      );
    });
  }

  void update(Story story) {
    final Row r = story.toRow();
    db.db.execute(
      'UPDATE stories SET world_id = ?, title = ?, synopsis = ?, persona_id = ?, '
      'active_branch_id = ?, cover_path = ?, status = ?, settings = ?, updated_at = ?, '
      'last_played_at = ? WHERE id = ?',
      <Object?>[
        r['world_id'],
        r['title'],
        r['synopsis'],
        r['persona_id'],
        r['active_branch_id'],
        r['cover_path'],
        r['status'],
        r['settings'],
        r['updated_at'],
        r['last_played_at'],
        r['id'],
      ],
    );
  }

  void updateSettings(String storyId, StorySettings settings) {
    db.db.execute(
      'UPDATE stories SET settings = ?, updated_at = ? WHERE id = ?',
      <Object?>[
        jsonEncode(settings.toJson()),
        DateTime.now().toUtc().millisecondsSinceEpoch,
        storyId
      ],
    );
  }

  void setActiveBranch(String storyId, String branchId) {
    db.db.execute(
      'UPDATE stories SET active_branch_id = ?, updated_at = ? WHERE id = ?',
      <Object?>[branchId, DateTime.now().toUtc().millisecondsSinceEpoch, storyId],
    );
  }

  void touchPlayed(String storyId, DateTime at) {
    db.db.execute(
      'UPDATE stories SET last_played_at = ?, updated_at = ? WHERE id = ?',
      <Object?>[msOf(at), msOf(at), storyId],
    );
  }

  void setStatus(String storyId, EntityStatus status) {
    db.db.execute(
      'UPDATE stories SET status = ?, updated_at = ? WHERE id = ?',
      <Object?>[
        kStatusName[status],
        DateTime.now().toUtc().millisecondsSinceEpoch,
        storyId,
      ],
    );
  }

  void delete(String storyId) {
    db.db.execute('DELETE FROM stories WHERE id = ?', <Object?>[storyId]);
  }

  /// Permanently deletes a story and every row that belongs to it.
  ///
  /// Most child tables declare `ON DELETE CASCADE`, but a few keep a plain
  /// `story_id` column without a foreign key (styles, regex rules, tavern
  /// presets, story lore, the request ledger and the outbound audit). Those are
  /// cleared here. Generated pictures are **kept**: they are moved to
  /// "unclassified" (story id cleared, world kept) because another story or a
  /// character may use them, and deleting a story must not destroy shared art.
  void deleteCascade(String storyId) {
    db.write(() {
      // Clean non-FK tasks/phrases before turns and beats disappear.
      db.db.execute(
        'DELETE FROM turn_post_commit_tasks WHERE turn_id IN '
        '(SELECT id FROM turns WHERE story_id = ?) OR turn_id IN '
        '(SELECT id FROM turn_beats WHERE story_id = ?)',
        <Object?>[storyId, storyId],
      );
      db.db.execute(
        "DELETE FROM banned_phrases WHERE story_id = ? OR (scope = 'story' AND scope_id = ?) "
        "OR (scope = 'branch' AND scope_id IN (SELECT id FROM branches WHERE story_id = ?))",
        <Object?>[storyId, storyId, storyId],
      );
      for (final String table in <String>[
        'style_profiles',
        'regex_rules',
        'presets',
        'outbound_audit',
        'request_ledger',
        'outline_nodes',
        'story_outlines',
        'fact_candidates',
        'outline_suggestions',
        'progress_events',
        'turn_beats',
      ]) {
        db.db.execute('DELETE FROM $table WHERE story_id = ?', <Object?>[storyId]);
      }
      // v4 dropped the grants foreign key so library-scope grants could exist,
      // so this cascade is now explicit. The sentinel scope is never a story id
      // and is therefore untouched.
      db.db.execute('DELETE FROM provider_grants WHERE story_id = ?', <Object?>[storyId]);
      db.db.execute('DELETE FROM image_tasks WHERE story_id = ?', <Object?>[storyId]);
      db.db.execute(
        'UPDATE images SET story_id = NULL, updated_at = ? WHERE story_id = ?',
        <Object?>[DateTime.now().toUtc().millisecondsSinceEpoch, storyId],
      );
      db.db.execute(
        'DELETE FROM art_refs WHERE owner_id = ? OR owner_id LIKE ?',
        <Object?>[storyId, '$storyId:%'],
      );
      db.db.execute('DELETE FROM lore_entries WHERE story_id = ?', <Object?>[storyId]);
      db.db.execute('DELETE FROM stories WHERE id = ?', <Object?>[storyId]);
      if (db.scalarInt("SELECT count(*) FROM sqlite_master WHERE name = 'messages_fts'") > 0) {
        db.db.execute('DELETE FROM messages_fts WHERE story_id = ?', <Object?>[storyId]);
      }
    });
  }

  // ---------------------------------------------------------------- branches

  Branch? branchById(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM branches WHERE id = ?', <Object?>[id]);
    return row == null ? null : Branch.fromRow(row);
  }

  List<Branch> branches(String storyId, {bool includeArchived = false}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM branches WHERE story_id = ? ${includeArchived ? '' : 'AND archived = 0'} '
      'ORDER BY is_main DESC, created_at ASC',
      <Object?>[storyId],
    );
    return rows.map(Branch.fromRow).toList(growable: false);
  }

  Branch? mainBranch(String storyId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM branches WHERE story_id = ? AND is_main = 1 LIMIT 1',
      <Object?>[storyId],
    );
    return row == null ? null : Branch.fromRow(row);
  }

  Branch? activeBranch(Story story) {
    final String? id = story.activeBranchId;
    if (id != null) {
      final Branch? b = branchById(id);
      if (b != null) return b;
    }
    return mainBranch(story.id);
  }

  void insertBranch(Branch branch) => _insertBranch(branch);

  void updateBranch(Branch branch) {
    db.db.execute(
      'UPDATE branches SET name = ?, head_version = ?, head_message_id = ?, archived = ?, '
      'is_main = ? WHERE id = ?',
      <Object?>[
        branch.name,
        branch.headVersion,
        branch.headMessageId,
        branch.archived ? 1 : 0,
        branch.isMain ? 1 : 0,
        branch.id,
      ],
    );
  }

  void archiveBranch(String branchId, {bool archived = true}) {
    db.db.execute(
        'UPDATE branches SET archived = ? WHERE id = ?', <Object?>[archived ? 1 : 0, branchId]);
  }

  void renameBranch(String branchId, String name) {
    db.db.execute('UPDATE branches SET name = ? WHERE id = ?', <Object?>[name, branchId]);
  }

  /// Deletes a branch and every row that belongs only to it.
  ///
  /// Messages, turns, snapshots, patches and swipes go through foreign-key
  /// cascades. Story-scoped memories, threads, derived artifacts and image
  /// tasks use a plain `branch_id` column, so they are removed explicitly;
  /// shared character memories are deliberately left alone.
  void deleteBranch(String storyId, String branchId) {
    db.write(() {
      if (db.scalarInt("SELECT count(*) FROM sqlite_master WHERE name = 'messages_fts'") > 0) {
        db.db.execute(
          'DELETE FROM messages_fts WHERE message_id IN '
          '(SELECT id FROM messages WHERE branch_id = ?)',
          <Object?>[branchId],
        );
      }
      db.db.execute(
        "DELETE FROM memory_records WHERE story_id = ? AND branch_id = ? AND scope = 'story'",
        <Object?>[storyId, branchId],
      );
      db.db.execute('DELETE FROM narrative_threads WHERE branch_id = ?', <Object?>[branchId]);
      db.db.execute('DELETE FROM derived_artifacts WHERE branch_id = ?', <Object?>[branchId]);
      db.db.execute('DELETE FROM image_tasks WHERE branch_id = ?', <Object?>[branchId]);
      db.db.execute(
        'DELETE FROM turn_post_commit_tasks WHERE turn_id IN '
        '(SELECT id FROM turns WHERE branch_id = ?) OR turn_id IN '
        '(SELECT id FROM turn_beats WHERE branch_id = ?)',
        <Object?>[branchId, branchId],
      );
      db.db.execute('DELETE FROM fact_candidates WHERE branch_id = ?', <Object?>[branchId]);
      db.db.execute('DELETE FROM outline_suggestions WHERE branch_id = ?', <Object?>[branchId]);
      db.db.execute(
        "DELETE FROM banned_phrases WHERE scope = 'branch' AND scope_id = ?",
        <Object?>[branchId],
      );
      db.db.execute('DELETE FROM branches WHERE id = ?', <Object?>[branchId]);
    });
  }

  void _insertStory(Story story) {
    final Row r = story.toRow();
    db.db.execute(
      'INSERT INTO stories(id, world_id, title, synopsis, persona_id, active_branch_id, cover_path, '
      'status, settings, created_at, updated_at, last_played_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['world_id'],
        r['title'],
        r['synopsis'],
        r['persona_id'],
        r['active_branch_id'],
        r['cover_path'],
        r['status'],
        r['settings'],
        r['created_at'],
        r['updated_at'],
        r['last_played_at'],
      ],
    );
  }

  void _insertBranch(Branch b) {
    final Row r = b.toRow();
    db.db.execute(
      'INSERT INTO branches(id, story_id, name, parent_branch_id, fork_message_id, head_version, '
      'head_message_id, is_main, archived, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['name'],
        r['parent_branch_id'],
        r['fork_message_id'],
        r['head_version'],
        r['head_message_id'],
        r['is_main'],
        r['archived'],
        r['created_at'],
      ],
    );
  }
}
