import 'dart:convert';

import '../domain/asset.dart';
import '../domain/common.dart';
import 'database.dart';

/// Index of every picture the app can show.
///
/// Deliberately built on the existing `images` table: the gallery, the cover
/// picker and the character avatar picker all read the same rows instead of
/// growing separate shelves. All paths are absolute; the file itself is owned by
/// `ArtService`, this DAO only records metadata.
class ArtAssetDao {
  ArtAssetDao(this.db);

  final AppDatabase db;

  void insert(ArtAsset asset) {
    final Row r = asset.toRow();
    db.db.execute(
      'INSERT INTO images(id, story_id, message_id, local_path, prompt, negative_prompt, provider_id, '
      'seed, width, height, created_at, world_id, character_id, content_hash, mime, byte_size, '
      'source_type, model, mode, ref_asset_ids, tags, missing, updated_at) '
      'VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
      <Object?>[
        r['id'],
        r['story_id'],
        r['message_id'],
        r['local_path'],
        r['prompt'],
        r['negative_prompt'],
        r['provider_id'],
        r['seed'],
        r['width'],
        r['height'],
        r['created_at'],
        r['world_id'],
        r['character_id'],
        r['content_hash'],
        r['mime'],
        r['byte_size'],
        r['source_type'],
        r['model'],
        r['mode'],
        r['ref_asset_ids'],
        r['tags'],
        r['missing'],
        r['updated_at'],
      ],
    );
  }

  ArtAsset? byId(String id) {
    final Map<String, Object?>? row =
        db.queryOne('SELECT * FROM images WHERE id = ?', <Object?>[id]);
    return row == null ? null : ArtAsset.fromRow(row);
  }

  /// First asset with the same bytes. Used to deduplicate re-imports while the
  /// UI still offers "keep as a separate record".
  ArtAsset? firstByHash(String hash) {
    if (hash.isEmpty) return null;
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM images WHERE content_hash = ? ORDER BY created_at ASC LIMIT 1',
      <Object?>[hash],
    );
    return row == null ? null : ArtAsset.fromRow(row);
  }

  List<ArtAsset> page(ArtFilter filter) {
    final _Where w = _where(filter);
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM images ${w.sql} ORDER BY created_at DESC LIMIT ? OFFSET ?',
      <Object?>[...w.params, filter.limit, filter.offset],
    );
    return rows.map(ArtAsset.fromRow).toList(growable: false);
  }

  int count(ArtFilter filter) {
    final _Where w = _where(filter);
    return db.scalarInt('SELECT count(*) FROM images ${w.sql}', w.params);
  }

  void updateAsset(ArtAsset asset) {
    db.db.execute(
      'UPDATE images SET local_path = ?, world_id = ?, story_id = ?, character_id = ?, '
      'content_hash = ?, mime = ?, width = ?, height = ?, byte_size = ?, source_type = ?, '
      'prompt = ?, negative_prompt = ?, provider_id = ?, model = ?, mode = ?, seed = ?, '
      'ref_asset_ids = ?, tags = ?, missing = ?, updated_at = ? WHERE id = ?',
      <Object?>[
        asset.localPath,
        asset.worldId,
        asset.storyId,
        asset.characterId,
        asset.contentHash,
        asset.mime,
        asset.width,
        asset.height,
        asset.byteSize,
        asset.source.name,
        asset.prompt,
        asset.negativePrompt,
        asset.providerId,
        asset.model,
        asset.mode.name,
        asset.seed,
        jsonEncode(asset.refAssetIds),
        jsonEncode(asset.tags),
        asset.missing ? 1 : 0,
        msOf(asset.updatedAt ?? DateTime.now().toUtc()),
        asset.id,
      ],
    );
  }

  void setClassification(
    String assetId, {
    String? worldId,
    String? characterId,
    bool clearWorld = false,
    bool clearCharacter = false,
  }) {
    db.db.execute(
      'UPDATE images SET world_id = ?, character_id = ?, updated_at = ? WHERE id = ?',
      <Object?>[
        clearWorld ? null : worldId,
        clearCharacter ? null : characterId,
        DateTime.now().toUtc().millisecondsSinceEpoch,
        assetId,
      ],
    );
  }

  void setMissing(String assetId, bool missing) => db.db.execute(
        'UPDATE images SET missing = ?, updated_at = ? WHERE id = ?',
        <Object?>[missing ? 1 : 0, DateTime.now().toUtc().millisecondsSinceEpoch, assetId],
      );

  void deleteRow(String assetId) =>
      db.db.execute('DELETE FROM images WHERE id = ?', <Object?>[assetId]);

  /// Assets filed under a world, used by the world detail page.
  List<ArtAsset> forWorld(String worldId, {int limit = 60, int offset = 0}) => page(
        ArtFilter(worldId: worldId, limit: limit, offset: offset),
      );

  /// World buckets for the filter chips. Unclassified pictures are reported
  /// separately so they are never invisible.
  Map<String, int> worldCounts() {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT world_id, count(*) AS n FROM images GROUP BY world_id',
    );
    final Map<String, int> out = <String, int>{};
    for (final Map<String, Object?> row in rows) {
      out[(row['world_id'] as String?) ?? ''] = intOr(row['n'], 0);
    }
    return out;
  }

  // ------------------------------------------------------------------- refs

  void setRef({
    required String id,
    required String assetId,
    required ArtRefKind kind,
    required String ownerId,
    required DateTime at,
  }) {
    db.write(() {
      db.db.execute(
        'DELETE FROM art_refs WHERE kind = ? AND owner_id = ?',
        <Object?>[kind.name, ownerId],
      );
      db.db.execute(
        'INSERT INTO art_refs(id, asset_id, kind, owner_id, created_at) VALUES(?, ?, ?, ?, ?)',
        <Object?>[id, assetId, kind.name, ownerId, msOf(at)],
      );
    });
  }

  ArtRef? refFor(ArtRefKind kind, String ownerId) {
    final Map<String, Object?>? row = db.queryOne(
      'SELECT * FROM art_refs WHERE kind = ? AND owner_id = ?',
      <Object?>[kind.name, ownerId],
    );
    return row == null ? null : ArtRef.fromRow(row);
  }

  List<ArtRef> refsForAsset(String assetId) {
    final List<Map<String, Object?>> rows = db.query(
      'SELECT * FROM art_refs WHERE asset_id = ?',
      <Object?>[assetId],
    );
    return rows.map(ArtRef.fromRow).toList(growable: false);
  }

  /// How many transcript messages still embed this file path. Deleting an
  /// asset referenced by a message would leave a broken picture in the story.
  int messageRefCount(String localPath) {
    if (localPath.isEmpty) return 0;
    return db.scalarInt(
      'SELECT count(*) FROM messages WHERE deleted = 0 AND image_paths LIKE ?',
      <Object?>['%${localPath.replaceAll('%', '\\%')}%'],
    );
  }

  void clearRef(ArtRefKind kind, String ownerId) => db.db.execute(
        'DELETE FROM art_refs WHERE kind = ? AND owner_id = ?',
        <Object?>[kind.name, ownerId],
      );

  /// Removes refs owned by a story (covers/backgrounds). Called when a story is
  /// deleted; the assets themselves stay in the library.
  void clearRefsOwnedBy(String ownerPrefix) => db.db.execute(
        'DELETE FROM art_refs WHERE owner_id = ? OR owner_id LIKE ?',
        <Object?>[ownerPrefix, '$ownerPrefix:%'],
      );

  static _Where _where(ArtFilter f) {
    final List<String> parts = <String>[];
    final List<Object?> params = <Object?>[];
    if (f.worldId != null) {
      parts.add('world_id = ?');
      params.add(f.worldId);
    }
    if (f.onlyUnclassified) {
      parts.add('world_id IS NULL');
    }
    if (f.storyId != null) {
      parts.add('story_id = ?');
      params.add(f.storyId);
    }
    if (f.characterId != null) {
      parts.add('character_id = ?');
      params.add(f.characterId);
    }
    if (f.source != null) {
      parts.add('source_type = ?');
      params.add(f.source!.name);
    }
    if (f.mode != null) {
      parts.add('mode = ?');
      params.add(f.mode!.name);
    }
    final String q = f.query.trim();
    if (q.isNotEmpty) {
      parts.add('(prompt LIKE ? OR negative_prompt LIKE ? OR tags LIKE ? OR local_path LIKE ?)');
      params.addAll(<Object?>['%$q%', '%$q%', '%$q%', '%$q%']);
    }
    return _Where(parts.isEmpty ? '' : 'WHERE ${parts.join(' AND ')}', params);
  }
}

class _Where {
  const _Where(this.sql, this.params);

  final String sql;
  final List<Object?> params;
}
