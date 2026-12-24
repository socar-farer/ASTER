import '../domain/common.dart';
import '../domain/style.dart';
import '../text/regex_pipeline.dart';
import 'database.dart';

/// Style profiles and regex rules — the "voice" layer of a story.
class StyleDao {
  StyleDao(this.db);

  final AppDatabase db;

  void upsert(StyleProfile p, {DateTime? at}) {
    final Row r = p.toRow();
    db.db.execute(
      'INSERT INTO style_profiles(id, name, story_id, narrative_style, dialogue_style, scene_style, '
      'pov, tense, sentence_rhythm, banned_phrases, samples, is_default, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET name = excluded.name, narrative_style = excluded.narrative_style, '
      'dialogue_style = excluded.dialogue_style, scene_style = excluded.scene_style, pov = excluded.pov, '
      'tense = excluded.tense, sentence_rhythm = excluded.sentence_rhythm, '
      'banned_phrases = excluded.banned_phrases, samples = excluded.samples, '
      'is_default = excluded.is_default',
      <Object?>[
        r['id'],
        r['name'],
        r['story_id'],
        r['narrative_style'],
        r['dialogue_style'],
        r['scene_style'],
        r['pov'],
        r['tense'],
        r['sentence_rhythm'],
        r['banned_phrases'],
        r['samples'],
        r['is_default'],
        // StyleProfile.toRow() carries no timestamp, and created_at is NOT NULL,
        // so this DAO owns the clock. Without `at` the seed crashed the whole
        // first launch (SQLITE_CONSTRAINT_NOTNULL).
        msOf(at ?? DateTime.now()),
      ],
    );
  }

  StyleProfile? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM style_profiles WHERE id = ?', <Object?>[id]);
    return row == null ? null : StyleProfile.fromRow(row);
  }

  List<StyleProfile> all({String? storyId}) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM style_profiles WHERE story_id IS NULL OR story_id = ? '
      'ORDER BY is_default DESC, name ASC',
      <Object?>[storyId],
    );
    return rows.map(StyleProfile.fromRow).toList(growable: false);
  }

  void delete(String id) => db.db.execute('DELETE FROM style_profiles WHERE id = ?', <Object?>[id]);
}

class RegexDao {
  RegexDao(this.db);

  final AppDatabase db;

  void upsert(RegexRule rule, {DateTime? at}) {
    final Row r = rule.toRow();
    db.db.execute(
      'INSERT INTO regex_rules(id, story_id, name, pattern, replacement, stage, enabled, order_no, '
      'case_sensitive, placement, prompt_only, display_only, min_depth, max_depth, run_on_edit, '
      'substitute_regex, source_json, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET story_id = excluded.story_id, name = excluded.name, pattern = excluded.pattern, '
      'replacement = excluded.replacement, stage = excluded.stage, enabled = excluded.enabled, '
      'order_no = excluded.order_no, case_sensitive = excluded.case_sensitive, '
      'placement = excluded.placement, prompt_only = excluded.prompt_only, '
      'display_only = excluded.display_only, min_depth = excluded.min_depth, '
      'max_depth = excluded.max_depth, run_on_edit = excluded.run_on_edit, '
      'substitute_regex = excluded.substitute_regex, source_json = excluded.source_json',
      <Object?>[
        r['id'],
        r['story_id'],
        r['name'],
        r['pattern'],
        r['replacement'],
        r['stage'],
        r['enabled'],
        r['order_no'],
        r['case_sensitive'],
        r['placement'],
        r['prompt_only'],
        r['display_only'],
        r['min_depth'],
        r['max_depth'],
        r['run_on_edit'],
        r['substitute_regex'],
        r['source_json'],
        // RegexRule.toRow() carries no timestamp either; the DAO owns the clock
        // here for the same reason as StyleDao (created_at is NOT NULL).
        msOf(at ?? DateTime.now()),
      ],
    );
  }

  /// Rules active for a story: globals plus story overrides, in application order.
  List<RegexRule> forStory(String? storyId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM regex_rules WHERE story_id IS NULL OR story_id = ? ORDER BY order_no ASC, name ASC',
      <Object?>[storyId],
    );
    return rows.map(RegexRule.fromRow).toList(growable: false);
  }

  void delete(String id) => db.db.execute('DELETE FROM regex_rules WHERE id = ?', <Object?>[id]);
}

/// Generated images: the file lives on disk, the prompt that produced it lives
/// here so regeneration is possible.
class ImageDao {
  ImageDao(this.db);

  final AppDatabase db;

  void insert({
    required String id,
    required String? storyId,
    required String? messageId,
    required String localPath,
    required String prompt,
    String negativePrompt = '',
    String? providerId,
    int? seed,
    int width = 0,
    int height = 0,
    required DateTime createdAt,
  }) {
    db.db.execute(
      'INSERT INTO images(id, story_id, message_id, local_path, prompt, negative_prompt, provider_id, '
      'seed, width, height, created_at) VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        id,
        storyId,
        messageId,
        localPath,
        prompt,
        negativePrompt,
        providerId,
        seed,
        width,
        height,
        msOf(createdAt),
      ],
    );
  }

  List<Map<String, Object?>> forStory(String storyId, {int limit = 60}) => db.query(
        'SELECT * FROM images WHERE story_id = ? ORDER BY created_at DESC LIMIT ?',
        <Object?>[storyId, limit],
      );

  List<Map<String, Object?>> forMessage(String messageId) => db.query(
        'SELECT * FROM images WHERE message_id = ? ORDER BY created_at ASC',
        <Object?>[messageId],
      );

  void delete(String id) => db.db.execute('DELETE FROM images WHERE id = ?', <Object?>[id]);
}

/// Derived artifacts (arc summaries, memory digests, suggested replies) with the
/// seq range they cover.
///
/// The range is what makes invalidation tractable: editing message 40 marks every
/// artifact whose window contains 40 stale, instead of recomputing the world.
class DerivedDao {
  DerivedDao(this.db);

  final AppDatabase db;

  void put({
    required String id,
    required String storyId,
    required String? branchId,
    required String kind,
    required int fromSeq,
    required int toSeq,
    required String payload,
    required DateTime createdAt,
  }) {
    db.db.execute(
      'INSERT INTO derived_artifacts(id, story_id, branch_id, kind, from_seq, to_seq, stale, payload, created_at) '
      'VALUES(?, ?, ?, ?, ?, ?, 0, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET payload = excluded.payload, stale = 0, to_seq = excluded.to_seq',
      <Object?>[id, storyId, branchId, kind, fromSeq, toSeq, payload, msOf(createdAt)],
    );
  }

  String? latestPayload(String storyId, String kind, {String? branchId}) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT payload FROM derived_artifacts WHERE story_id = ? AND kind = ? AND stale = 0 '
      '${branchId == null ? '' : 'AND branch_id = ?'} ORDER BY to_seq DESC LIMIT 1',
      <Object?>[storyId, kind, if (branchId != null) branchId],
    );
    return row?['payload'] as String?;
  }

  List<Map<String, Object?>> list(String storyId, {String? kind, bool includeStale = false}) =>
      db.query(
        'SELECT * FROM derived_artifacts WHERE story_id = ? '
        '${kind == null ? '' : 'AND kind = ?'} ${includeStale ? '' : 'AND stale = 0'} '
        'ORDER BY created_at DESC',
        <Object?>[storyId, if (kind != null) kind],
      );
}

/// Simple key/value store for app-level settings that are not story-scoped.
class SettingsDao {
  SettingsDao(this.db);

  final AppDatabase db;

  String? get(String key) => db.meta(key);

  String getOr(String key, String fallback) => db.meta(key) ?? fallback;

  void set(String key, String value) => db.setMeta(key, value);

  bool getBool(String key, {bool fallback = false}) {
    final String? v = db.meta(key);
    if (v == null) return fallback;
    return v == '1' || v == 'true';
  }

  int getInt(String key, {int fallback = 0}) => intOr(int.tryParse(db.meta(key) ?? ''), fallback);

  void remove(String key) => db.db.execute('DELETE FROM app_meta WHERE key = ?', <Object?>[key]);
}
