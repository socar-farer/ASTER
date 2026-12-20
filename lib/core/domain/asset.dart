import 'dart:convert';

import 'common.dart';

/// Where an indexed picture came from.
enum ArtSource { bundled, imported, generated }

/// How a generated picture was produced. Kept as a string in the DB so new
/// modes can be added without a migration that rewrites old rows.
enum ImageMode { text2img, img2img, characterRef }

ImageMode imageModeFrom(String? raw) => ImageMode.values.firstWhere(
      (ImageMode m) => m.name == raw,
      orElse: () => ImageMode.text2img,
    );

/// What an asset is currently used for. A row here is the single source of
/// truth for covers, avatars, chat backgrounds and generation references, so
/// deleting or moving an asset can check its impact first.
enum ArtRefKind { worldCover, storyCover, characterAvatar, chatBackground, reference }

ArtRefKind? artRefKindFrom(String? raw) {
  for (final ArtRefKind k in ArtRefKind.values) {
    if (k.name == raw) return k;
  }
  return null;
}

/// One picture in the unified library.
///
/// The file itself stays on disk; this row is the index. It deliberately keeps
/// both [storyId] (where it was produced) and [worldId] (where it is filed), so
/// re-filing a picture never rewrites its history.
class ArtAsset {
  const ArtAsset({
    required this.id,
    required this.localPath,
    required this.createdAt,
    this.storyId,
    this.worldId,
    this.characterId,
    this.messageId,
    this.contentHash = '',
    this.mime = '',
    this.width = 0,
    this.height = 0,
    this.byteSize = 0,
    this.source = ArtSource.generated,
    this.prompt = '',
    this.negativePrompt = '',
    this.providerId,
    this.model = '',
    this.mode = ImageMode.text2img,
    this.seed,
    this.refAssetIds = const <String>[],
    this.tags = const <String>[],
    this.missing = false,
    this.updatedAt,
  });

  final String id;
  final String localPath;
  final DateTime createdAt;

  /// Story that produced the asset, null after the story is deleted or for
  /// imports that were filed directly under a world.
  final String? storyId;

  /// World classification. Null means "unclassified".
  final String? worldId;
  final String? characterId;
  final String? messageId;

  final String contentHash;
  final String mime;
  final int width;
  final int height;
  final int byteSize;
  final ArtSource source;
  final String prompt;
  final String negativePrompt;
  final String? providerId;
  final String model;
  final ImageMode mode;
  final int? seed;

  /// Other assets used as input (img2img / character reference).
  final List<String> refAssetIds;

  final List<String> tags;

  /// File existence is checked when the library loads, not stored as a fact.
  final bool missing;

  final DateTime? updatedAt;

  String get label => prompt.trim().isEmpty ? _fileLabel : _firstLine(prompt);

  String get _fileLabel => localPath.split(RegExp(r'[/\\]')).last;

  String get extension {
    final int dot = localPath.lastIndexOf('.');
    return dot < 0 ? 'png' : localPath.substring(dot + 1).toLowerCase();
  }

  ArtAsset copyWith({
    String? localPath,
    String? worldId,
    String? characterId,
    bool clearWorld = false,
    bool clearCharacter = false,
    String? storyId,
    bool clearStory = false,
    String? contentHash,
    String? mime,
    int? width,
    int? height,
    int? byteSize,
    ArtSource? source,
    String? prompt,
    String? negativePrompt,
    String? providerId,
    String? model,
    ImageMode? mode,
    int? seed,
    List<String>? refAssetIds,
    List<String>? tags,
    bool? missing,
    DateTime? updatedAt,
  }) =>
      ArtAsset(
        id: id,
        localPath: localPath ?? this.localPath,
        createdAt: createdAt,
        storyId: clearStory ? null : (storyId ?? this.storyId),
        worldId: clearWorld ? null : (worldId ?? this.worldId),
        characterId: clearCharacter ? null : (characterId ?? this.characterId),
        messageId: messageId,
        contentHash: contentHash ?? this.contentHash,
        mime: mime ?? this.mime,
        width: width ?? this.width,
        height: height ?? this.height,
        byteSize: byteSize ?? this.byteSize,
        source: source ?? this.source,
        prompt: prompt ?? this.prompt,
        negativePrompt: negativePrompt ?? this.negativePrompt,
        providerId: providerId ?? this.providerId,
        model: model ?? this.model,
        mode: mode ?? this.mode,
        seed: seed ?? this.seed,
        refAssetIds: refAssetIds ?? this.refAssetIds,
        tags: tags ?? this.tags,
        missing: missing ?? this.missing,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  static ArtAsset fromRow(Row r) => ArtAsset(
        id: r['id']! as String,
        localPath: (r['local_path'] as String?) ?? '',
        createdAt: dtOf(r['created_at'] as int?),
        storyId: strOrNull(r['story_id']),
        worldId: strOrNull(r['world_id']),
        characterId: strOrNull(r['character_id']),
        messageId: strOrNull(r['message_id']),
        contentHash: (r['content_hash'] as String?) ?? '',
        mime: (r['mime'] as String?) ?? '',
        width: intOr(r['width'], 0),
        height: intOr(r['height'], 0),
        byteSize: intOr(r['byte_size'], 0),
        source: ArtSource.values.firstWhere(
          (ArtSource s) => s.name == r['source_type'],
          orElse: () => ArtSource.generated,
        ),
        prompt: (r['prompt'] as String?) ?? '',
        negativePrompt: (r['negative_prompt'] as String?) ?? '',
        providerId: strOrNull(r['provider_id']),
        model: (r['model'] as String?) ?? '',
        mode: imageModeFrom(r['mode'] as String?),
        seed: r['seed'] as int?,
        refAssetIds: r['ref_asset_ids'] is String
            ? _list(r['ref_asset_ids']! as String)
            : const <String>[],
        tags: r['tags'] is String ? _list(r['tags']! as String) : const <String>[],
        missing: intOr(r['missing'], 0) != 0,
        updatedAt: r['updated_at'] == null ? null : dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'message_id': messageId,
        'local_path': localPath,
        'prompt': prompt,
        'negative_prompt': negativePrompt,
        'provider_id': providerId,
        'seed': seed,
        'width': width,
        'height': height,
        'created_at': msOf(createdAt),
        'world_id': worldId,
        'character_id': characterId,
        'content_hash': contentHash,
        'mime': mime,
        'byte_size': byteSize,
        'source_type': source.name,
        'model': model,
        'mode': mode.name,
        'ref_asset_ids': jsonEncode(refAssetIds),
        'tags': jsonEncode(tags),
        'missing': missing ? 1 : 0,
        'updated_at': msOf(updatedAt ?? createdAt),
      };
}

/// Index row: asset X is used as [kind] by [ownerId]
/// (world, story, character or `story:<id>:background`).
class ArtRef {
  const ArtRef({
    required this.id,
    required this.assetId,
    required this.kind,
    required this.ownerId,
    required this.createdAt,
  });

  final String id;
  final String assetId;
  final ArtRefKind kind;
  final String ownerId;
  final DateTime createdAt;

  static ArtRef fromRow(Row r) => ArtRef(
        id: r['id']! as String,
        assetId: r['asset_id']! as String,
        kind: artRefKindFrom(r['kind'] as String?) ?? ArtRefKind.reference,
        ownerId: (r['owner_id'] as String?) ?? '',
        createdAt: dtOf(r['created_at'] as int?),
      );
}

/// Query for the library. All filters are ANDed; null means "any".
class ArtFilter {
  const ArtFilter({
    this.worldId,
    this.storyId,
    this.characterId,
    this.source,
    this.mode,
    this.query = '',
    this.onlyUnclassified = false,
    this.limit = 60,
    this.offset = 0,
  });

  final String? worldId;
  final String? storyId;
  final String? characterId;
  final ArtSource? source;
  final ImageMode? mode;
  final String query;
  final bool onlyUnclassified;
  final int limit;
  final int offset;

  ArtFilter copyWith({
    String? worldId,
    bool clearWorld = false,
    String? storyId,
    bool clearStory = false,
    String? characterId,
    bool clearCharacter = false,
    ArtSource? source,
    bool clearSource = false,
    ImageMode? mode,
    bool clearMode = false,
    String? query,
    bool? onlyUnclassified,
    int? limit,
    int? offset,
  }) =>
      ArtFilter(
        worldId: clearWorld ? null : (worldId ?? this.worldId),
        storyId: clearStory ? null : (storyId ?? this.storyId),
        characterId: clearCharacter ? null : (characterId ?? this.characterId),
        source: clearSource ? null : (source ?? this.source),
        mode: clearMode ? null : (mode ?? this.mode),
        query: query ?? this.query,
        onlyUnclassified: onlyUnclassified ?? this.onlyUnclassified,
        limit: limit ?? this.limit,
        offset: offset ?? this.offset,
      );
}

List<String> _list(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) return v.whereType<String>().toList(growable: false);
  } on FormatException {
    return const <String>[];
  }
  return const <String>[];
}

String _firstLine(String value) {
  final String line = value.split('\n').first.trim();
  return line.length <= 80 ? line : '${line.substring(0, 80)}…';
}
