import '../domain/preset.dart';
import 'database.dart';

/// Storage for prompt presets.
///
/// Presets are either global library entries (`story_id IS NULL`) or per-story
/// overrides, mirroring how lore entries resolve.
class PresetDao {
  PresetDao(this.db);

  final AppDatabase db;

  List<Preset> all({String? storyId, bool enabledOnly = false}) {
    final List<Map<String, Object?>> rows = storyId == null
        ? db.query(
            'SELECT * FROM presets ${enabledOnly ? 'WHERE enabled = 1' : ''} ORDER BY is_default DESC, name ASC',
          )
        : db.query(
            'SELECT * FROM presets WHERE (story_id IS NULL OR story_id = ?) '
            '${enabledOnly ? 'AND enabled = 1' : ''} ORDER BY is_default DESC, name ASC',
            <Object?>[storyId],
          );
    return rows.map(Preset.fromRow).toList(growable: false);
  }

  Preset? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM presets WHERE id = ?', <Object?>[id]);
    return row == null ? null : Preset.fromRow(row);
  }

  /// The preset a story should use: its own default, else the global default,
  /// else the first enabled one.
  Preset? defaultFor(String storyId) {
    final List<Preset> candidates = all(storyId: storyId, enabledOnly: true);
    for (final Preset p in candidates) {
      if (p.isDefault) return p;
    }
    return candidates.isEmpty ? null : candidates.first;
  }

  void upsert(Preset preset) {
    final row = preset.toRow();
    db.db.execute(
      'INSERT INTO presets (id, story_id, name, description, blocks, prefill, authors_note, '
      'authors_note_depth, enabled, is_default, prompt_order, prompt_order_groups, sampling_json, '
      'raw_extensions, source, revision, created_at, updated_at) '
      'VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?) '
      'ON CONFLICT(id) DO UPDATE SET story_id = excluded.story_id, name = excluded.name, '
      'description = excluded.description, blocks = excluded.blocks, prefill = excluded.prefill, '
      'authors_note = excluded.authors_note, authors_note_depth = excluded.authors_note_depth, '
      'enabled = excluded.enabled, is_default = excluded.is_default, '
      'prompt_order = excluded.prompt_order, prompt_order_groups = excluded.prompt_order_groups, '
      'sampling_json = excluded.sampling_json, raw_extensions = excluded.raw_extensions, '
      'source = excluded.source, revision = excluded.revision, updated_at = excluded.updated_at',
      <Object?>[
        row['id'],
        row['story_id'],
        row['name'],
        row['description'],
        row['blocks'],
        row['prefill'],
        row['authors_note'],
        row['authors_note_depth'],
        row['enabled'],
        row['is_default'],
        row['prompt_order'],
        row['prompt_order_groups'],
        row['sampling_json'],
        row['raw_extensions'],
        row['source'],
        row['revision'],
        row['created_at'],
        row['updated_at'],
      ],
    );
  }

  /// Makes [id] the only default in its scope (global presets and per-story
  /// presets each keep one default).
  void setDefault(String id, {DateTime? at}) {
    final Preset? target = byId(id);
    if (target == null) return;
    final int now = (at ?? DateTime.now()).millisecondsSinceEpoch;
    db.write(() {
      if (target.storyId == null) {
        db.query(
            'UPDATE presets SET is_default = 0, updated_at = ? WHERE story_id IS NULL AND id <> ?',
            <Object?>[now, id]);
      } else {
        db.query('UPDATE presets SET is_default = 0, updated_at = ? WHERE story_id = ? AND id <> ?',
            <Object?>[now, target.storyId, id]);
      }
      db.query(
          'UPDATE presets SET is_default = 1, updated_at = ? WHERE id = ?', <Object?>[now, id]);
    });
  }

  void delete(String id) {
    db.query('DELETE FROM presets WHERE id = ?', <Object?>[id]);
  }
}
