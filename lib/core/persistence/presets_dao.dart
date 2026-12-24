import '../domain/preset.dart';
import '../domain/story.dart';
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

  /// Effective preset for [storyId]:
  /// explicit in-scope [activePresetId] -> story default -> global default -> null.
  ///
  /// Explicit selection wins even when `enabled` or `isDefault` is false, and
  /// enabled non-default candidates are never used as an implicit fallback.
  Preset? defaultFor(String storyId, {String? activePresetId}) {
    if (activePresetId != null) {
      final Preset? selected = byId(activePresetId);
      if (selected != null && (selected.storyId == null || selected.storyId == storyId)) {
        return selected;
      }
    }
    final Map<String, Object?>? storyRow = db.queryOne(
      'SELECT * FROM presets WHERE story_id = ? AND is_default = 1 AND enabled = 1 '
      'ORDER BY updated_at DESC, name ASC LIMIT 1',
      <Object?>[storyId],
    );
    if (storyRow != null) return Preset.fromRow(storyRow);
    final Map<String, Object?>? globalRow = db.queryOne(
      'SELECT * FROM presets WHERE story_id IS NULL AND is_default = 1 AND enabled = 1 '
      'ORDER BY updated_at DESC, name ASC LIMIT 1',
    );
    return globalRow == null ? null : Preset.fromRow(globalRow);
  }

  /// Resolves using the story's explicit `activePresetId` preference.
  Preset? resolveForStory(String storyId, StorySettings settings) =>
      defaultFor(storyId, activePresetId: settings.activePresetId);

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

  /// Optimistic-concurrency write. Returns false when the stored revision no
  /// longer matches [expectedRevision] (or a non-zero [expectedRevision] is
  /// supplied for a row that does not exist).
  bool upsertWithRevision(Preset preset, {int? expectedRevision}) {
    return db.write<bool>(() {
      final Preset? existing = byId(preset.id);
      if (expectedRevision != null) {
        final int currentRevision = existing?.revision ?? 0;
        if (currentRevision != expectedRevision) return false;
      }
      final int nextRevision =
          existing == null ? (preset.revision <= 0 ? 1 : preset.revision) : existing.revision + 1;
      upsert(preset.copyWith(revision: nextRevision));
      return true;
    });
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
