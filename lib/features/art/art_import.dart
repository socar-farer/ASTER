// Imports pictures from the phone gallery into the unified art library.
//
// The picker only hands back bytes; `ArtService` validates the header, writes
// the file atomically and indexes it. Nothing here keeps a second copy of the
// metadata logic.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:image_picker/image_picker.dart';
import 'package:path_provider/path_provider.dart';

import '../../core/domain/asset.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';

/// Stores one imported picture and returns its index row.
Future<ArtAsset> importImageAsset({
  required AppRuntime runtime,
  required List<int> bytes,
  required String fileNameHint,
  String? storyId,
  String? worldId,
}) async {
  if (bytes.isEmpty) {
    throw AppException(FailureKind.storage, '图片是空的，无法保存');
  }
  final Directory docs = await getApplicationDocumentsDirectory();
  final String target = runtime.imageDir(docs.path);
  String? resolvedWorld = worldId;
  if (resolvedWorld == null && storyId != null) {
    resolvedWorld = runtime.stories.byId(storyId)?.worldId;
  }
  return runtime.artService.save(
    bytes: bytes,
    targetDir: target,
    source: ArtSource.imported,
    storyId: storyId,
    worldId: resolvedWorld,
    prompt: fileNameHint,
    tags: const <String>['imported'],
  );
}

/// Imports [pngOrJpegBytes] and returns the stored paths (compatibility helper).
Future<List<String>> importImagesFromGallery({
  required AppRuntime runtime,
  required List<int> pngOrJpegBytes,
  required String fileNameHint,
  String? storyId,
  String? worldId,
}) async {
  final ArtAsset asset = await importImageAsset(
    runtime: runtime,
    bytes: pngOrJpegBytes,
    fileNameHint: fileNameHint,
    storyId: storyId,
    worldId: worldId,
  );
  return <String>[asset.localPath];
}

/// Opens the system gallery and imports every chosen picture.
///
/// Cancelling resolves to an empty list; a failed write throws [AppException].
Future<List<ArtAsset>> pickAndImportAssets(
  BuildContext context, {
  required AppRuntime runtime,
  String? storyId,
  String? worldId,
}) async {
  List<XFile> files;
  try {
    files = await ImagePicker().pickMultiImage(imageQuality: 92);
  } catch (e) {
    throw AppException(FailureKind.storage, '无法打开相册：$e', cause: e);
  }
  final List<ArtAsset> stored = <ArtAsset>[];
  for (final XFile file in files) {
    final List<int> bytes = await file.readAsBytes();
    stored.add(await importImageAsset(
      runtime: runtime,
      bytes: bytes,
      fileNameHint: file.name,
      storyId: storyId,
      worldId: worldId,
    ));
  }
  return stored;
}

/// Compatibility wrapper for callers that only need paths.
Future<List<String>> pickAndImportFromGallery(
  BuildContext context, {
  required AppRuntime runtime,
  String? storyId,
  String? worldId,
}) async {
  final List<ArtAsset> assets = await pickAndImportAssets(
    context,
    runtime: runtime,
    storyId: storyId,
    worldId: worldId,
  );
  return <String>[for (final ArtAsset a in assets) a.localPath];
}
