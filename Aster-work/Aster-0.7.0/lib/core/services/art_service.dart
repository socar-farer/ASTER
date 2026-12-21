import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../domain/asset.dart';
import '../failures.dart';
import '../persistence/art_dao.dart';
import 'app_runtime.dart';

/// File-side of the unified art library: validates bytes, writes atomically and
/// keeps the `images` index in sync with what is actually on disk.
///
/// A database row is only written after a complete file exists and its bytes
/// pass the format/size checks, so the library can never advertise a picture
/// that failed to save.
class ArtService {
  ArtService(this.runtime);

  final AppRuntime runtime;

  static const int maxBytes = 40 * 1024 * 1024;

  ArtAssetDao get dao => runtime.art;

  /// Validates and stores bytes as a new asset.
  ///
  /// [targetDir] is deliberately passed in so the service stays testable with a
  /// temp directory instead of a platform path provider.
  Future<ArtAsset> save({
    required List<int> bytes,
    required String targetDir,
    required ArtSource source,
    String? worldId,
    String? storyId,
    String? characterId,
    String? messageId,
    String prompt = '',
    String negativePrompt = '',
    String? providerId,
    String model = '',
    ImageMode mode = ImageMode.text2img,
    int? seed,
    List<String> refAssetIds = const <String>[],
    List<String> tags = const <String>[],
    String? preferredId,
  }) async {
    final StagedArt staged = await stageBytes(
      bytes: bytes,
      targetDir: targetDir,
      preferredId: preferredId,
    );
    final DateTime now = runtime.clock.nowUtc();
    final ArtAsset asset = ArtAsset(
      id: staged.id,
      localPath: staged.path,
      createdAt: now,
      storyId: storyId,
      worldId: worldId,
      characterId: characterId,
      messageId: messageId,
      contentHash: staged.hash,
      mime: staged.probe.mime,
      width: staged.probe.width,
      height: staged.probe.height,
      byteSize: staged.byteSize,
      source: source,
      prompt: prompt,
      negativePrompt: negativePrompt,
      providerId: providerId,
      model: model,
      mode: mode,
      seed: seed,
      refAssetIds: refAssetIds,
      tags: tags,
      updatedAt: now,
    );
    try {
      dao.insert(asset);
    } catch (e) {
      discardStaged(staged);
      if (e is AppException) rethrow;
      throw AppException(FailureKind.storage, '图片入库失败：$e');
    }
    return asset;
  }

  /// Writes bytes to a temp file and validates them, without touching the index.
  ///
  /// The image task service uses this so the file write and the message/asset
  /// rows can be committed in one logical unit, with the staged file deleted if
  /// the database step fails.
  Future<StagedArt> stageBytes({
    required List<int> bytes,
    required String targetDir,
    String? preferredId,
  }) async {
    final ImageProbe probe = probeImage(bytes);
    if (!probe.ok) {
      throw AppException(FailureKind.malformed, '图片数据无效：${probe.reason}');
    }
    if (bytes.length > maxBytes) {
      throw AppException(FailureKind.storage, '图片超过 40MB 上限');
    }
    final String id = preferredId ?? runtime.newId();
    final Directory dir = Directory(targetDir);
    if (!dir.existsSync()) dir.createSync(recursive: true);
    final String finalPath = p.join(dir.path, '$id.${probe.extension}');
    final File tmp = File('$finalPath.tmp');
    try {
      await tmp.writeAsBytes(bytes, flush: true);
      if (!tmp.existsSync() || tmp.lengthSync() != bytes.length) {
        throw AppException(FailureKind.storage, '图片写入不完整');
      }
      await tmp.rename(finalPath);
      if (!File(finalPath).existsSync()) {
        throw AppException(FailureKind.storage, '图片文件保存失败');
      }
    } on AppException {
      if (tmp.existsSync()) tmp.deleteSync();
      rethrow;
    } on FileSystemException catch (e) {
      if (tmp.existsSync()) tmp.deleteSync();
      throw AppException(FailureKind.storage, '图片保存失败：${e.message}');
    }
    return StagedArt(
      id: id,
      path: finalPath,
      probe: probe,
      hash: sha256.convert(bytes).toString(),
      byteSize: bytes.length,
    );
  }

  void discardStaged(StagedArt staged) {
    final File file = File(staged.path);
    if (file.existsSync()) {
      try {
        file.deleteSync();
      } on FileSystemException {
        // cleanup pass will get it
      }
    }
  }

  /// Files an already-existing picture (album import). The original file is
  /// copied, never moved, so the user's gallery keeps working.
  Future<ArtAsset> importFile({
    required String sourcePath,
    required String targetDir,
    String? worldId,
    String? storyId,
    ArtSource source = ArtSource.imported,
    List<String> tags = const <String>[],
  }) async {
    final File src = File(sourcePath);
    if (!src.existsSync()) {
      throw AppException(FailureKind.storage, '找不到要导入的图片：$sourcePath');
    }
    final Uint8List bytes = await src.readAsBytes();
    return save(
      bytes: bytes,
      targetDir: targetDir,
      source: source,
      worldId: worldId,
      storyId: storyId,
      tags: tags,
    );
  }

  /// Re-checks every indexed path, marking missing files instead of letting the
  /// UI throw when it tries to decode them.
  int verifyFiles() {
    int missing = 0;
    int offset = 0;
    while (true) {
      final List<ArtAsset> page = dao.page(ArtFilter(limit: 200, offset: offset));
      if (page.isEmpty) break;
      for (final ArtAsset asset in page) {
        final bool exists = File(asset.localPath).existsSync();
        if (exists == asset.missing) {
          dao.setMissing(asset.id, !exists);
        }
        if (!exists) missing += 1;
      }
      offset += page.length;
    }
    return missing;
  }

  /// Records a use of [assetId] (cover, avatar, background, reference).
  ///
  /// Only the reference row changes; the file is never copied.
  void setReference({
    required String assetId,
    required ArtRefKind kind,
    required String ownerId,
  }) {
    dao.setRef(
      id: runtime.newId(),
      assetId: assetId,
      kind: kind,
      ownerId: ownerId,
      at: runtime.clock.nowUtc(),
    );
  }

  void clearReference(ArtRefKind kind, String ownerId) => dao.clearRef(kind, ownerId);

  /// Moves an asset to another world/character without touching its history.
  void reclassify(String assetId, {String? worldId, String? characterId, bool clearWorld = false, bool clearCharacter = false}) {
    dao.setClassification(
      assetId,
      worldId: worldId,
      characterId: characterId,
      clearWorld: clearWorld,
      clearCharacter: clearCharacter,
    );
  }

  /// Delete preview: which references would break if this asset disappeared.
  List<ArtRef> referencesOf(String assetId) => dao.refsForAsset(assetId);

  /// Deletes the row and (optionally) the file after the caller resolved its
  /// references. Refuses while references remain unless [force] is set.
  Future<bool> deleteAsset(String assetId, {bool deleteFile = true, bool force = false}) async {
    final List<ArtRef> refs = dao.refsForAsset(assetId);
    final ArtAsset? asset = dao.byId(assetId);
    if (asset == null) return false;
    final int messageRefs = dao.messageRefCount(asset.localPath);
    if ((refs.isNotEmpty || messageRefs > 0) && !force) {
      throw AppException(
        FailureKind.badRequest,
        '这张图片仍被 ${refs.length} 处封面/头像/背景引用、'
        '$messageRefs 条消息使用，请先解除引用',
      );
    }
    dao.deleteRow(assetId);
    if (deleteFile) {
      final File file = File(asset.localPath);
      if (file.existsSync()) {
        try {
          file.deleteSync();
        } on FileSystemException {
          // The index is gone; a leftover file is recoverable by a cleanup pass
          // and is not a reason to fail the user-visible delete.
        }
      }
    }
    return true;
  }

  Future<List<int>> readBytes(ArtAsset asset) async {
    final File file = File(asset.localPath);
    if (!file.existsSync()) {
      dao.setMissing(asset.id, true);
      throw AppException(FailureKind.storage, '原图文件已丢失：${asset.localPath}');
    }
    return file.readAsBytes();
  }

  /// Re-reads a stored reference for generation. Bytes are only loaded when a
  /// task is actually confirmed, never when a preview is opened.
  Future<List<ArtAsset>> loadReferences(List<String> ids) async {
    final List<ArtAsset> out = <ArtAsset>[];
    for (final String id in ids) {
      final ArtAsset? asset = dao.byId(id);
      if (asset == null) {
        throw AppException(FailureKind.storage, '参考图不存在：$id');
      }
      if (!File(asset.localPath).existsSync()) {
        dao.setMissing(asset.id, true);
        throw AppException(FailureKind.storage, '参考图文件已丢失：${asset.localPath}');
      }
      out.add(asset);
    }
    return out;
  }

  /// Removes stale temp files left by a crash during a save.
  int cleanTempFiles(String dir) {
    final Directory directory = Directory(dir);
    if (!directory.existsSync()) return 0;
    int removed = 0;
    for (final FileSystemEntity entity in directory.listSync()) {
      if (entity is File && entity.path.endsWith('.tmp')) {
        try {
          entity.deleteSync();
          removed += 1;
        } on FileSystemException {
          // ignore
        }
      }
    }
    return removed;
  }

  /// World buckets for the filter row, including unclassified.
  Map<String, int> worldCounts() => dao.worldCounts();
}

/// Bytes written to disk but not yet indexed.
class StagedArt {
  const StagedArt({
    required this.id,
    required this.path,
    required this.probe,
    required this.hash,
    required this.byteSize,
  });

  final String id;
  final String path;
  final ImageProbe probe;
  final String hash;
  final int byteSize;
}

/// Result of sniffing an image header.
class ImageProbe {
  const ImageProbe({
    required this.ok,
    required this.reason,
    this.mime = '',
    this.extension = 'png',
    this.width = 0,
    this.height = 0,
  });

  final bool ok;
  final String reason;
  final String mime;
  final String extension;
  final int width;
  final int height;
}

/// Sniffs PNG / JPEG / WebP magic and dimensions without decoding the pixels.
ImageProbe probeImage(List<int> bytes) {
  if (bytes.isEmpty) {
    return const ImageProbe(ok: false, reason: '空文件');
  }
  if (bytes.length < 12) {
    return const ImageProbe(ok: false, reason: '文件过短');
  }
  // PNG
  const List<int> pngMagic = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  if (_startsWith(bytes, pngMagic)) {
    if (bytes.length < 24) {
      return const ImageProbe(ok: false, reason: 'PNG 头不完整');
    }
    final ByteData data = ByteData.sublistView(Uint8List.fromList(bytes));
    final int w = data.getUint32(16, Endian.big);
    final int h = data.getUint32(20, Endian.big);
    if (w <= 0 || h <= 0 || w > 20000 || h > 20000) {
      return const ImageProbe(ok: false, reason: 'PNG 尺寸异常');
    }
    return ImageProbe(ok: true, reason: '', mime: 'image/png', extension: 'png', width: w, height: h);
  }
  // JPEG
  if (bytes[0] == 0xFF && bytes[1] == 0xD8) {
    final ({int width, int height}) size = _jpegSize(bytes);
    if (size.width <= 0 || size.height <= 0) {
      return const ImageProbe(ok: false, reason: 'JPEG 尺寸读取失败');
    }
    return ImageProbe(
      ok: true,
      reason: '',
      mime: 'image/jpeg',
      extension: 'jpg',
      width: size.width,
      height: size.height,
    );
  }
  // WebP
  if (bytes.length > 30 &&
      bytes[0] == 0x52 &&
      bytes[1] == 0x49 &&
      bytes[2] == 0x46 &&
      bytes[3] == 0x46 &&
      bytes[8] == 0x57 &&
      bytes[9] == 0x45 &&
      bytes[10] == 0x42 &&
      bytes[11] == 0x50) {
    final ByteData d = ByteData.sublistView(Uint8List.fromList(bytes));
    int w = 0;
    int h = 0;
    if (bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38 && bytes[15] == 0x58) {
      w = 1 + d.getUint32(24, Endian.little) % 16384;
      h = 1 + d.getUint32(27, Endian.little) % 16384;
    } else if (bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38 && bytes[15] == 0x20) {
      w = d.getUint16(26, Endian.little) & 0x3FFF;
      h = d.getUint16(28, Endian.little) & 0x3FFF;
    } else if (bytes[12] == 0x56 && bytes[13] == 0x50 && bytes[14] == 0x38 && bytes[15] == 0x4C) {
      final int bits = d.getUint32(21, Endian.little);
      w = (bits & 0x3FFF) + 1;
      h = ((bits >> 14) & 0x3FFF) + 1;
    }
    if (w <= 0 || h <= 0) {
      return const ImageProbe(ok: false, reason: 'WebP 尺寸读取失败');
    }
    return ImageProbe(ok: true, reason: '', mime: 'image/webp', extension: 'webp', width: w, height: h);
  }
  return const ImageProbe(ok: false, reason: '只支持 PNG / JPEG / WebP');
}

bool _startsWith(List<int> bytes, List<int> prefix) {
  if (bytes.length < prefix.length) return false;
  for (int i = 0; i < prefix.length; i += 1) {
    if (bytes[i] != prefix[i]) return false;
  }
  return true;
}

({int width, int height}) _jpegSize(List<int> bytes) {
  int i = 2;
  while (i + 9 < bytes.length) {
    if (bytes[i] != 0xFF) {
      i += 1;
      continue;
    }
    final int marker = bytes[i + 1];
    if (marker == 0xD8 || marker == 0xD9 || (marker >= 0xD0 && marker <= 0xD7)) {
      i += 2;
      continue;
    }
    final int length = (bytes[i + 2] << 8) | bytes[i + 3];
    if (length < 2) return (width: 0, height: 0);
    final bool isSof = marker >= 0xC0 && marker <= 0xCF && marker != 0xC4 && marker != 0xC8 && marker != 0xCC;
    if (isSof) {
      final int h = (bytes[i + 5] << 8) | bytes[i + 6];
      final int w = (bytes[i + 7] << 8) | bytes[i + 8];
      return (width: w, height: h);
    }
    i += 2 + length;
  }
  return (width: 0, height: 0);
}
