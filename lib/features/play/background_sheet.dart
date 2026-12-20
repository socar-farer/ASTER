// Chat background editor: previews the wash, sets its strength, and stores a
// bundled / imported / generated image as the story's reading backdrop.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';

/// Seed backdrop strength; kept in step with `lib/app/seed.dart`.
const double kDefaultBackgroundOpacity = 0.16;

/// Opens the background sheet for [storyId]. Edits are persisted through
/// `StoryDao.updateSettings` and announced with a data-revision bump.
Future<void> openBackgroundSheet(BuildContext context, {required String storyId}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _BackgroundSheet(storyId: storyId),
  );
}

class _BackgroundSheet extends ConsumerStatefulWidget {
  const _BackgroundSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_BackgroundSheet> createState() => _BackgroundSheetState();
}

class _BackgroundSheetState extends ConsumerState<_BackgroundSheet> {
  String? _path;
  double _opacity = kDefaultBackgroundOpacity;
  bool _loaded = false;
  bool _saving = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_loaded) return;
    _loaded = true;
    final Story? story = ref.read(runtimeProvider).stories.byId(widget.storyId);
    _path = story?.settings.chatBackgroundPath;
    _opacity = story?.settings.chatBackgroundOpacity ?? kDefaultBackgroundOpacity;
  }

  Future<void> _pick() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<String> picked = await pickArtSource(
      context,
      runtime: ref.read(runtimeProvider),
      storyId: widget.storyId,
      title: s['background.title'],
    );
    if (!mounted || picked.isEmpty) return;
    setState(() => _path = picked.first);
  }

  Future<void> _save() async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    setState(() => _saving = true);
    runtime.stories.updateSettings(
      story.id,
      story.settings.copyWith(
        chatBackgroundPath: _path,
        clearChatBackground: _path == null,
        chatBackgroundOpacity: _opacity,
      ),
    );
    ref.read(dataRevisionProvider.notifier).state++;
    if (!mounted) return;
    Navigator.of(context).pop();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final bool hasPath = _path != null && _path!.trim().isNotEmpty;
    // A path that does not resolve must preview exactly like "no background".
    final String? previewPath = hasPath && resolveArt(_path) != null ? _path : null;
    return SafeArea(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(20, 0, 20, 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s['background.title'], style: Theme.of(context).textTheme.titleLarge),
            const SizedBox(height: 12),
            ClipRRect(
              borderRadius: BorderRadius.circular(12),
              child: SizedBox(
                height: 120,
                width: double.infinity,
                child: Stack(
                  fit: StackFit.expand,
                  children: <Widget>[
                    if (previewPath != null)
                      ArtBox(path: previewPath, seed: widget.storyId, fit: BoxFit.cover)
                    else
                      ColoredBox(color: scheme.surfaceContainerHighest),
                    ColoredBox(color: scheme.surface.withValues(alpha: _opacity)),
                    Center(
                      child: Text(
                        s['background.preview'],
                        style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                              color: scheme.onSurface,
                            ),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            const SizedBox(height: 8),
            Row(
              children: <Widget>[
                Text(s['background.opacity'],
                    style: Theme.of(context).textTheme.labelLarge),
                const Spacer(),
                Text('${(_opacity * 100).round()}%',
                    style: Theme.of(context).textTheme.labelSmall),
              ],
            ),
            Slider(
              value: _opacity.clamp(0.10, 0.60),
              min: 0.10,
              max: 0.60,
              divisions: 25,
              label: '${(_opacity * 100).round()}%',
              onChanged: (double value) => setState(() => _opacity = value),
            ),
            Text(
              s['background.hint'],
              style: Theme.of(context)
                  .textTheme
                  .labelSmall
                  ?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              children: <Widget>[
                OutlinedButton.icon(
                  onPressed: _saving ? null : _pick,
                  icon: const Icon(Icons.image_outlined, size: 18),
                  label: Text(s['background.choose']),
                ),
                TextButton(
                  onPressed: (_saving || !hasPath)
                      ? null
                      : () => setState(() => _path = null),
                  child: Text(s['background.clear']),
                ),
                TextButton(
                  onPressed: _saving
                      ? null
                      : () => setState(() => _opacity = kDefaultBackgroundOpacity),
                  child: Text(s['background.reset']),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SizedBox(
              width: double.infinity,
              child: FilledButton(
                onPressed: _saving ? null : _save,
                child: Text(s['common.save']),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
