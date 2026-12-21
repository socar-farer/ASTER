// Resolves art references (bundled assets or files on disk) and paints a
// deterministic gradient stand-in when the image is missing.
//
// The brand art is generated asynchronously, so every lookup here fails soft:
// a missing file or asset must never surface a red error box in the reader.
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'art_gallery_page.dart';
import 'art_import.dart';

/// Folder that holds the generated brand art and its manifest.
const String kBrandDir = 'assets/brand';
const String kBrandManifest = '$kBrandDir/manifest.json';

/// One named piece of bundled art.
class ArtAsset {
  const ArtAsset({required this.file, this.kind = 'image', this.title = ''});

  final String file;

  /// Coarse bucket used for grouping: banner, portrait, scene, emblem.
  final String kind;
  final String title;

  String get id => file.split('/').last.split('.').first;
  String get label => title.isNotEmpty ? title : id;
}

/// The fixed set the artist is producing; used when `manifest.json` is absent.
const List<ArtAsset> kBrandAssets = <ArtAsset>[
  ArtAsset(file: '$kBrandDir/world_fog_harbor.webp', kind: 'banner'),
  ArtAsset(file: '$kBrandDir/story_third_rainy_night.webp', kind: 'banner'),
  ArtAsset(file: '$kBrandDir/keyvisual_aster.png', kind: 'keyvisual'),
  ArtAsset(file: '$kBrandDir/char_linhe.png', kind: 'portrait'),
  ArtAsset(file: '$kBrandDir/char_ayuan.webp', kind: 'portrait'),
  ArtAsset(file: '$kBrandDir/persona_shenmo.png', kind: 'portrait'),
  ArtAsset(file: '$kBrandDir/ambience_dock_rain.png', kind: 'scene'),
  ArtAsset(file: '$kBrandDir/emblem_aster.png', kind: 'emblem'),
];

/// Knows which bundled assets actually exist, so a path that points at art the
/// artist has not delivered yet resolves to `null` instead of a broken image.
class ArtAssets {
  ArtAssets._();

  static Set<String>? _known;

  static bool get isPrimed => _known != null;

  /// Reads the asset manifest once; safe to call from several pages.
  static Future<void> prime() async {
    if (_known != null) return;
    try {
      final AssetManifest manifest = await AssetManifest.loadFromAssetBundle(rootBundle);
      _known = manifest.listAssets().toSet();
    } catch (_) {
      // A broken manifest must not break the gallery; treat as "no assets".
      _known = <String>{};
    }
  }

  /// Optimistic while unprimed: the widget-level `errorBuilder` still falls back.
  static bool exists(String assetKey) => _known?.contains(assetKey) ?? true;

  static void reset() => _known = null;
}

/// Resolves [path] to an [ImageProvider], or `null` when there is nothing to
/// show. Accepts `asset:assets/...`, bare `assets/...` and on-disk paths.
ImageProvider? resolveArt(String? path) {
  final String raw = path?.trim() ?? '';
  if (raw.isEmpty) return null;

  String? assetKey;
  if (raw.startsWith('asset:')) {
    assetKey = raw.substring('asset:'.length);
  } else if (raw.startsWith('assets/')) {
    assetKey = raw;
  }
  if (assetKey != null) {
    if (!ArtAssets.exists(assetKey)) return null;
    return AssetImage(assetKey);
  }

  final File file = File(raw);
  if (!file.existsSync()) return null;
  return FileImage(file);
}

/// Darkens an image so text laid over it stays readable.
class ArtScrim extends StatelessWidget {
  const ArtScrim({super.key, this.top = 0.35, this.opacity = 0.78});

  /// Fraction of the height that stays clear before the scrim starts.
  final double top;
  final double opacity;

  @override
  Widget build(BuildContext context) {
    return DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: <Color>[
            Colors.black.withValues(alpha: 0),
            Colors.black.withValues(alpha: opacity),
          ],
          stops: <double>[top, 1],
        ),
      ),
    );
  }
}

/// Deterministic FNV-1a hash so the same story always gets the same placeholder.
int _seedOf(String? value) {
  if (value == null || value.isEmpty) return 0x9e3779b9;
  int hash = 0x811c9dc5;
  for (final int unit in value.codeUnits) {
    hash ^= unit;
    hash = (hash * 0x01000193) & 0x7fffffff;
  }
  return hash;
}

/// An image with a graceful, stable fallback.
///
/// [seed] (a world/story id) drives the placeholder palette, [label] is the
/// initial shown on it, and [blur] softens the art for use as a background.
class ArtBox extends StatelessWidget {
  const ArtBox({
    super.key,
    this.path,
    this.seed,
    this.label,
    this.fit = BoxFit.cover,
    this.blur,
    this.borderRadius,
    this.fallback,
    this.cacheWidth,
  });

  final String? path;
  final String? seed;
  final String? label;
  final BoxFit fit;
  final double? blur;
  final BorderRadius? borderRadius;
  final Widget? fallback;

  /// Decode budget for grid/list thumbnails. Large originals stay available in
  /// the detail dialog; a 1000-tile grid must not decode 1000 full-size images.
  final int? cacheWidth;

  @override
  Widget build(BuildContext context) {
    final ImageProvider? resolved = resolveArt(path);
    final ImageProvider? provider = resolved == null || cacheWidth == null
        ? resolved
        : ResizeImage(resolved, width: cacheWidth);

    Widget content;
    if (provider == null) {
      content = fallback ?? _placeholder();
    } else {
      Widget image = Image(
        image: provider,
        fit: fit,
        width: double.infinity,
        height: double.infinity,
        errorBuilder: (BuildContext context, Object error, StackTrace? stack) =>
            fallback ?? _placeholder(),
      );
      if (blur != null && blur! > 0) {
        image = ImageFiltered(
          imageFilter: ui.ImageFilter.blur(sigmaX: blur!, sigmaY: blur!),
          child: image,
        );
      }
      content = image;
    }

    if (borderRadius != null) {
      content = ClipRRect(borderRadius: borderRadius!, child: content);
    }
    return content;
  }

  Widget _placeholder() {
    final int seed = _seedOf(this.seed ?? path);
    final HSLColor base = HSLColor.fromAHSL(1, (seed % 360).toDouble(), 0.34, 0.26);
    final Color top = base.toColor();
    final Color bottom = base
        .withHue((base.hue + 26) % 360)
        .withLightness(0.12)
        .withSaturation(0.42)
        .toColor();
    final String? initial =
        (label == null || label!.trim().isEmpty) ? null : label!.trim().substring(0, 1);

    return LayoutBuilder(
      builder: (BuildContext context, BoxConstraints constraints) {
        final double side = constraints.hasBoundedWidth ? constraints.maxWidth : 96;
        final double fontSize = (side * 0.36).clamp(11.0, 64.0);
        return DecoratedBox(
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: <Color>[top, bottom],
            ),
          ),
          child: initial == null
              ? const SizedBox.expand()
              : Center(
                  child: Text(
                    initial,
                    style: TextStyle(
                      fontSize: fontSize,
                      fontWeight: FontWeight.w600,
                      color: Colors.white.withValues(alpha: 0.72),
                    ),
                  ),
                ),
        );
      },
    );
  }
}

/// One entry point for choosing art: bundled library, phone gallery, or the
/// illustrations generated for this story.
Future<List<String>> pickArtSource(
  BuildContext context, {
  required AppRuntime runtime,
  String? storyId,
  String title = '',
}) async {
  final AppStrings s =
      ProviderScope.containerOf(context, listen: false).read(stringsProvider);
  final String? choice = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (BuildContext sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListTile(
            dense: true,
            title: Text(title.isEmpty ? s['art.sourceTitle'] : title),
          ),
          ListTile(
            leading: const Icon(Icons.collections_outlined),
            title: Text(s['art.sourceBundled']),
            subtitle: Text(s['art.bundled']),
            onTap: () => Navigator.of(sheet).pop('bundled'),
          ),
          ListTile(
            leading: const Icon(Icons.photo_library_outlined),
            title: Text(s['art.sourceGallery']),
            subtitle: Text(s['art.sourceGalleryHint']),
            onTap: () => Navigator.of(sheet).pop('gallery'),
          ),
          ListTile(
            leading: const Icon(Icons.auto_awesome_outlined),
            title: Text(s['art.sourceGenerated']),
            subtitle: Text(s['art.sourceGeneratedHint']),
            onTap: () => Navigator.of(sheet).pop('generated'),
          ),
        ],
      ),
    ),
  );
  if (choice == null || !context.mounted) return const <String>[];
  switch (choice) {
    case 'bundled':
      final String? picked = await pickArt(context, storyId: storyId);
      return picked == null ? const <String>[] : <String>[picked];
    case 'gallery':
      return pickAndImportFromGallery(context, runtime: runtime, storyId: storyId);
    case 'generated':
      final String? picked =
          await _pickGeneratedArt(context, runtime: runtime, storyId: storyId);
      return picked == null ? const <String>[] : <String>[picked];
  }
  return const <String>[];
}

Future<String?> _pickGeneratedArt(
  BuildContext context, {
  required AppRuntime runtime,
  String? storyId,
}) async {
  final AppStrings s =
      ProviderScope.containerOf(context, listen: false).read(stringsProvider);
  final List<Map<String, Object?>> rows = storyId == null
      ? const <Map<String, Object?>>[]
      : runtime.images.forStory(storyId, limit: 120);
  final List<String> paths = <String>[
    for (final Map<String, Object?> row in rows)
      if ((row['local_path'] as String?)?.trim().isNotEmpty ?? false)
        row['local_path']! as String,
  ];
  if (paths.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(s['art.noGenerated'])),
    );
    return null;
  }
  return showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    // The grid is short; keep it scrollable for stories with many images.
    builder: (BuildContext sheet) => SafeArea(
      child: SizedBox(
        height: 320,
        child: GridView.builder(
          padding: const EdgeInsets.all(12),
          gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
            maxCrossAxisExtent: 160,
            mainAxisSpacing: 8,
            crossAxisSpacing: 8,
          ),
          itemCount: paths.length,
          itemBuilder: (BuildContext context, int index) => GestureDetector(
            onTap: () => Navigator.of(sheet).pop(paths[index]),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(10),
              child: ArtBox(path: paths[index], seed: paths[index]),
            ),
          ),
        ),
      ),
    ),
  );
}
