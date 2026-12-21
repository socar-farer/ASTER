// One-shot illustration for art that belongs to no story: a character portrait
// or a world/story cover.
//
// The studio page in `image_gen_sheet.dart` is built around a transcript, so it
// always needs a story and a branch. Portraits and covers are filed under a
// world instead, so they run through this sheet, which:
//
//  * builds the prompt with `buildCharacterPrompt` / `buildCoverPrompt` (the two
//    builders that previously had no caller),
//  * authorises the request under [kLibraryScope] rather than a story,
//  * never appends a message, and
//  * hands the finished asset straight back to the caller so it can be applied
//    as the avatar or cover in the same gesture.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../app/providers.dart';
import '../../core/domain/asset.dart';
import '../../core/domain/image_task.dart';
import '../../core/domain/provider.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/persistence/schema.dart' show kLibraryScope;
import '../../core/services/app_runtime.dart';
import '../../core/services/art_direction.dart';
import '../../data/adapters/text_generation.dart';
import '../../l10n/strings.dart';

/// Which kind of library art is being made. Drives the prompt builder, the
/// frame and what the caller is expected to do with the result.
enum LibraryArtKind { portrait, cover }

/// Generates one portrait or cover and returns the stored asset.
///
/// Returns null when the user backs out, the world has no usable image
/// provider, or generation failed — the reason is already shown in the sheet.
Future<ArtAsset?> showLibraryArtSheet(
  BuildContext context, {
  required String worldId,
  required LibraryArtKind kind,
  Character? character,
  String title = '',
  String premise = '',
  String setting = '',
  ArtFrame? frame,
}) {
  return Navigator.of(context).push<ArtAsset>(
    MaterialPageRoute<ArtAsset>(
      builder: (BuildContext context) => _LibraryArtPage(
        worldId: worldId,
        kind: kind,
        character: character,
        title: title,
        premise: premise,
        setting: setting,
        frame: frame,
      ),
    ),
  );
}

class _LibraryArtPage extends ConsumerStatefulWidget {
  const _LibraryArtPage({
    required this.worldId,
    required this.kind,
    this.character,
    this.title = '',
    this.premise = '',
    this.setting = '',
    this.frame,
  });

  final String worldId;
  final LibraryArtKind kind;
  final Character? character;
  final String title;
  final String premise;
  final String setting;
  final ArtFrame? frame;

  @override
  ConsumerState<_LibraryArtPage> createState() => _LibraryArtPageState();
}

class _LibraryArtPageState extends ConsumerState<_LibraryArtPage> {
  late final TextEditingController _prompt = TextEditingController(text: _autoPrompt());
  final TextEditingController _negative = TextEditingController(text: kArtNegative);

  late ArtFrame _frame = widget.frame ?? _defaultFrame;
  ProviderProfile? _provider;
  List<ProviderProfile> _providers = const <ProviderProfile>[];
  bool _busy = false;
  double _progress = 0;
  String? _error;
  String? _resultPath;
  String? _assetId;

  AppRuntime get _runtime => ref.read(runtimeProvider);

  ArtFrame get _defaultFrame =>
      widget.kind == LibraryArtKind.portrait ? ArtFrame.portrait : ArtFrame.banner;

  @override
  void initState() {
    super.initState();
    _providers = _runtime.providers
        .all(enabledOnly: true)
        .where((ProviderProfile p) => p.kind.isImageKind && p.capabilities.imageGeneration)
        .toList(growable: false);
    final String? remembered = _runtime.settings.get('image.providerId');
    _provider = _providers.where((ProviderProfile p) => p.id == remembered).firstOrNull ??
        _providers.firstOrNull;
  }

  @override
  void dispose() {
    _prompt.dispose();
    _negative.dispose();
    super.dispose();
  }

  /// The prompt this screen would send if the reader changed nothing.
  ///
  /// This is where the two previously unused builders are wired in.
  String _autoPrompt() {
    if (widget.kind == LibraryArtKind.portrait) {
      final Character? c = widget.character;
      return buildCharacterPrompt(
        name: c?.name ?? '',
        role: c?.role ?? '',
        appearance: c?.appearance,
      );
    }
    return buildCoverPrompt(
      title: widget.title,
      premise: widget.premise,
      frame: _frame,
      setting: widget.setting,
    );
  }

  void _resetPrompt() => setState(() => _prompt.text = _autoPrompt());

  Future<void> _generate() async {
    final AppStrings s = ref.read(stringsProvider);
    final ProviderProfile? provider = _provider;
    if (provider == null || _busy) return;
    if (_prompt.text.trim().isEmpty) {
      setState(() => _error = s['image.needPrompt']);
      return;
    }
    setState(() {
      _busy = true;
      _error = null;
      _progress = 0;
      _resultPath = null;
    });
    try {
      // Library art has no story, so it is authorised under the sentinel scope.
      // The grant is requested here rather than assumed: a portrait must not
      // leave the device just because an image provider happens to be enabled.
      if (!_runtime.auth.isAllowed(kLibraryScope, provider.id, DataCategory.imagePrompt)) {
        final bool? ok = await _askGrant(s);
        if (ok != true) {
          if (mounted) setState(() => _busy = false);
          return;
        }
        _runtime.auth.setGrant(
          storyId: kLibraryScope,
          providerId: provider.id,
          category: DataCategory.imagePrompt,
          allowed: true,
          at: _runtime.clock.nowUtc(),
        );
      }

      final ImageRequest request = ImageRequest(
        mode: ImageMode.text2img,
        prompt: _prompt.text.trim(),
        negativePrompt: _negative.text.trim(),
        width: _frame.width,
        height: _frame.height,
      );
      final ImageTask task = _runtime.imageTaskService.createDraft(
        mode: ImageMode.text2img,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        providerId: provider.id,
        request: request,
      );
      _runtime.imageTaskService.persistDraft(task);
      _runtime.settings.set('image.providerId', provider.id);

      final Directory docs = await getApplicationDocumentsDirectory();
      final ImageTask result = await _runtime.imageTaskService.run(
        task: task,
        request: request,
        provider: provider,
        imageDir: _runtime.imageDir(docs.path),
        worldId: widget.worldId,
        characterId: widget.kind == LibraryArtKind.portrait ? widget.character?.id : null,
        // No transcript to append to: this picture is filed in the library only.
        appendMessage: false,
        onProgress: (ImageTaskState state, double progress, ImageTask current) {
          if (!mounted) return;
          setState(() => _progress = progress);
        },
      );
      if (!mounted) return;
      final ArtAsset? asset =
          result.assetId == null ? null : _runtime.art.byId(result.assetId!);
      setState(() {
        _busy = false;
        _progress = result.state == ImageTaskState.success ? 1 : 0;
        _error = result.state == ImageTaskState.failed
            ? s.t('image.failed', <String, Object?>{'error': result.errorMessage ?? ''})
            : null;
        _assetId = asset?.id;
        _resultPath = asset?.localPath;
      });
      if (asset != null) {
        ref.read(dataRevisionProvider.notifier).state++;
      }
    } on AppException catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e.message;
      });
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = '$e';
      });
    }
  }

  Future<bool?> _askGrant(AppStrings s) => showDialog<bool>(
        context: context,
        builder: (BuildContext context) => AlertDialog(
          title: Text(s['image.authTitle']),
          content: Text(s['image.authImagePrompt']),
          actions: <Widget>[
            TextButton(
              onPressed: () => Navigator.of(context).pop(false),
              child: Text(s['common.cancel']),
            ),
            FilledButton(
              onPressed: () => Navigator.of(context).pop(true),
              child: Text(s['image.authAllow']),
            ),
          ],
        ),
      );

  void _useResult() {
    final String? id = _assetId;
    if (id == null) return;
    final ArtAsset? asset = _runtime.art.byId(id);
    if (asset == null) return;
    Navigator.of(context).pop(asset);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool workflowMissing = _provider?.kind == ProviderKind.comfyUi &&
        _provider!.comfy.workflowJson.trim().isEmpty;
    final String? blocked = _providers.isEmpty
        ? s['image.noProvider']
        : (workflowMissing ? s['image.noWorkflow'] : null);

    return Scaffold(
      appBar: AppBar(
        title: Text(widget.kind == LibraryArtKind.portrait
            ? s['image.generatePortrait']
            : s['image.generateCover']),
      ),
      body: SafeArea(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              if (_providers.isNotEmpty)
                DropdownButtonFormField<String>(
                  initialValue: _provider?.id,
                  decoration: InputDecoration(labelText: s['image.provider']),
                  items: <DropdownMenuItem<String>>[
                    for (final ProviderProfile p in _providers)
                      DropdownMenuItem<String>(value: p.id, child: Text(p.name)),
                  ],
                  onChanged: _busy
                      ? null
                      : (String? id) => setState(() =>
                          _provider = _providers.where((ProviderProfile p) => p.id == id).firstOrNull),
                ),
              if (blocked != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(blocked,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                ),
              const SizedBox(height: 14),
              if (widget.kind == LibraryArtKind.cover) ...<Widget>[
                Text(s['image.frame'], style: theme.textTheme.labelLarge),
                const SizedBox(height: 6),
                SegmentedButton<ArtFrame>(
                  segments: <ButtonSegment<ArtFrame>>[
                    ButtonSegment<ArtFrame>(value: ArtFrame.banner, label: Text('16:9')),
                    ButtonSegment<ArtFrame>(value: ArtFrame.poster, label: Text('2:3')),
                  ],
                  selected: <ArtFrame>{_frame},
                  onSelectionChanged: _busy
                      ? null
                      : (Set<ArtFrame> value) {
                          setState(() => _frame = value.first);
                          _resetPrompt();
                        },
                ),
                const SizedBox(height: 14),
              ],
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(s['image.finalPrompt'], style: theme.textTheme.titleSmall),
                  ),
                  TextButton(
                    onPressed: _busy ? null : _resetPrompt,
                    child: Text(s['image.restoreAuto']),
                  ),
                ],
              ),
              TextField(
                controller: _prompt,
                minLines: 5,
                maxLines: 12,
                enabled: !_busy,
                decoration: InputDecoration(labelText: s['image.positivePrompt']),
              ),
              const SizedBox(height: 10),
              TextField(
                controller: _negative,
                minLines: 2,
                maxLines: 5,
                enabled: !_busy,
                decoration: InputDecoration(labelText: s['image.negativePrompt']),
              ),
              const SizedBox(height: 8),
              Text(
                s['image.libraryScope'],
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 14),
              if (_busy) ...<Widget>[
                LinearProgressIndicator(value: _progress > 0 ? _progress.clamp(0.0, 1.0) : null),
                const SizedBox(height: 6),
                Text(
                  _progress > 0
                      ? s.t('image.progress', <String, Object?>{'percent': (_progress * 100).round()})
                      : s['image.busy'],
                  style: theme.textTheme.labelSmall,
                ),
              ],
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(_error!,
                      style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
                ),
              if (_resultPath != null) ...<Widget>[
                const SizedBox(height: 12),
                ClipRRect(
                  borderRadius: BorderRadius.circular(12),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 260),
                    child: Image.file(File(_resultPath!), fit: BoxFit.contain),
                  ),
                ),
              ],
              const SizedBox(height: 14),
              FilledButton.icon(
                onPressed: blocked != null || _busy ? null : _generate,
                icon: const Icon(Icons.auto_awesome),
                label: Text(s['image.generate']),
              ),
              if (_resultPath != null) ...<Widget>[
                const SizedBox(height: 8),
                OutlinedButton.icon(
                  onPressed: _useResult,
                  icon: const Icon(Icons.check, size: 18),
                  label: Text(widget.kind == LibraryArtKind.portrait
                      ? s['image.setAsAvatar']
                      : s['art.setCover']),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}
