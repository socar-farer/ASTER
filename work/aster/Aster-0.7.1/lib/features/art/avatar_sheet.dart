// Character portrait editor: pick art from any source and save it on the
// character row so the transcript and opening card already show the new face.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/asset.dart' as lib;
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'art.dart';
import 'library_art_sheet.dart';

/// Opens the portrait sheet for [character]. Any change is written straight
/// through `WorldDao`, so there is no separate "apply" step for the reader.
Future<void> openAvatarSheet(
  BuildContext context, {
  required String worldId,
  required Character character,
}) {
  return showDialog<void>(
    context: context,
    builder: (BuildContext context) =>
        _AvatarSheet(worldId: worldId, character: character),
  );
}

class _AvatarSheet extends ConsumerStatefulWidget {
  const _AvatarSheet({required this.worldId, required this.character});

  final String worldId;
  final Character character;

  @override
  ConsumerState<_AvatarSheet> createState() => _AvatarSheetState();
}

class _AvatarSheetState extends ConsumerState<_AvatarSheet> {
  late String? _path = widget.character.avatarPath;
  bool _saving = false;

  Future<void> _pick() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<String> picked = await pickArtSource(
      context,
      runtime: ref.read(runtimeProvider),
      title: s['avatar.title'],
    );
    if (!mounted || picked.isEmpty) return;
    setState(() => _path = picked.first);
  }

  /// Generates a portrait with the configured image provider and adopts it.
  ///
  /// The picture is filed under the world, not a story, so it goes through the
  /// library-scope sheet. The old avatar is left in the library: replacing a
  /// portrait must never destroy the previous one.
  Future<void> _generate() async {
    final AppStrings s = ref.read(stringsProvider);
    final lib.ArtAsset? asset = await showLibraryArtSheet(
      context,
      worldId: widget.worldId,
      kind: LibraryArtKind.portrait,
      character: widget.character,
    );
    if (!mounted || asset == null) return;
    setState(() => _path = asset.localPath);
    ref.read(runtimeProvider).artService.setReference(
          assetId: asset.id,
          kind: lib.ArtRefKind.characterAvatar,
          ownerId: widget.character.id,
        );
    _snack(s['image.avatarUpdated']);
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  Future<void> _save() async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final String? path = _path;
    final Character updated = path == null || path.trim().isEmpty
        ? widget.character.copyWith(clearAvatar: true)
        : widget.character.copyWith(avatarPath: path);
    setState(() => _saving = true);
    try {
      runtime.worlds.upsertCharacter(updated);
      ref.read(dataRevisionProvider.notifier).state++;
      if (!mounted) return;
      Navigator.of(context).pop();
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool hasPath = _path != null && _path!.trim().isNotEmpty;
    return AlertDialog(
      title: Text(s['avatar.title']),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          Text(
            widget.character.name,
            style: Theme.of(context).textTheme.titleMedium,
          ),
          const SizedBox(height: 12),
          SizedBox(
            width: 96,
            height: 96,
            child: ClipOval(
              child: hasPath
                  ? ArtBox(path: _path, seed: widget.character.id)
                  : ArtBox(
                      seed: widget.character.id,
                      label: widget.character.name,
                    ),
            ),
          ),
          const SizedBox(height: 12),
          Text(
            s['avatar.hint'],
            textAlign: TextAlign.center,
            style: Theme.of(context)
                .textTheme
                .labelSmall
                ?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
      ),
      actions: <Widget>[
        TextButton(
          onPressed: _saving ? null : () => setState(() => _path = null),
          child: Text(s['avatar.clear']),
        ),
        TextButton(
          onPressed: _saving ? null : _generate,
          child: Text(s['image.generatePortrait']),
        ),
        TextButton(
          onPressed: _saving ? null : _pick,
          child: Text(s['avatar.pick']),
        ),
        FilledButton(
          onPressed: _saving ? null : _save,
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}
