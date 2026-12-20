// Illustration studio: structured scene input, a local-only final-prompt
// preview, capability-aware parameters and a durable, cancellable task.
//
// The old sheet composed the prompt only after the user pressed "generate" and
// wrote the file before it knew the session was usable. This page makes the
// exact bytes-to-be-sent visible first, and delegates the job to
// [ImageTaskService], which owns the transaction, cancellation and recovery.
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';

import '../../app/providers.dart';
import '../../core/domain/asset.dart';
import '../../core/domain/image_task.dart';
import '../../core/domain/provider.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/art_direction.dart';
import '../../core/services/auto_image_prompt_service.dart';
import '../../core/services/story_session.dart';
import '../../data/adapters/text_generation.dart';
import '../../l10n/strings.dart';
import '../art/art.dart' show ArtBox;
import '../art/art_gallery_page.dart' show showAssetPicker;
import 'play_controller.dart';

Future<void> showImageGenerationSheet(
  BuildContext context, {
  required String storyId,
  required String branchId,
  String? initialPrompt,
}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => ImageStudioPage(
        storyId: storyId,
        branchId: branchId,
        initialPrompt: initialPrompt,
      ),
    ),
  );
}

class ImageStudioPage extends ConsumerStatefulWidget {
  const ImageStudioPage({
    super.key,
    required this.storyId,
    required this.branchId,
    this.initialPrompt,
  });

  final String storyId;
  final String branchId;
  final String? initialPrompt;

  @override
  ConsumerState<ImageStudioPage> createState() => _ImageStudioPageState();
}

class _ImageStudioPageState extends ConsumerState<ImageStudioPage> {
  final TextEditingController _scene = TextEditingController();
  final TextEditingController _subject = TextEditingController();
  final TextEditingController _mood = TextEditingController();
  final TextEditingController _prompt = TextEditingController();
  final TextEditingController _negative = TextEditingController();
  final TextEditingController _seed = TextEditingController();

  ImageMode _mode = ImageMode.text2img;
  ArtFrame _frame = ArtFrame.banner;
  ProviderProfile? _provider;
  List<ProviderProfile> _imageProviders = const <ProviderProfile>[];
  final List<ArtAsset> _references = <ArtAsset>[];
  String? _characterId;
  double _strength = 0.65;

  bool _promptEdited = false;
  bool _autoStale = false;
  bool _busy = false;
  bool _drafting = false;
  bool _checkingAuth = false;
  double _progress = 0;
  String? _error;
  ImageTask? _task;
  List<ImageTask> _history = const <ImageTask>[];
  String? _resultPath;

  AppRuntime get _runtime => ref.read(runtimeProvider);

  @override
  void initState() {
    super.initState();
    _scene.text = widget.initialPrompt ?? '';
    final List<ProviderProfile> all = _runtime.providers.all(enabledOnly: true);
    _imageProviders = all
        .where((ProviderProfile p) => p.kind.isImageKind && p.capabilities.imageGeneration)
        .toList(growable: false);
    final String? remembered = _runtime.settings.get('image.provider.${widget.storyId}') ??
        _runtime.settings.get('image.providerId');
    _provider = _imageProviders
            .where((ProviderProfile p) => p.id == remembered)
            .firstOrNull ??
        _imageProviders.firstOrNull;
    final String frame = _runtime.settings.get('image.frame') ?? '';
    _frame = ArtFrame.values.where((ArtFrame f) => f.name == frame).firstOrNull ?? ArtFrame.banner;
    final String mode = _runtime.settings.get('image.mode') ?? '';
    _mode = ImageMode.values.where((ImageMode m) => m.name == mode).firstOrNull ?? ImageMode.text2img;
    if (!_modeSupported(_mode)) _mode = ImageMode.text2img;
    _strength = double.tryParse(_runtime.settings.get('image.strength') ?? '')?.clamp(0.1, 0.95) ??
        0.65;
    _seed.text = _runtime.settings.get('image.seed') ?? '';
    _negative.text = kArtNegative;
    _refreshAutoPrompt(force: true);
    _loadHistory();
  }

  @override
  void dispose() {
    _scene.dispose();
    _subject.dispose();
    _mood.dispose();
    _prompt.dispose();
    _negative.dispose();
    _seed.dispose();
    super.dispose();
  }

  void _loadHistory() {
    setState(() {
      _history = _runtime.imageTasks.forStory(widget.storyId, limit: 12);
    });
  }

  Future<Directory> _docs() => getApplicationDocumentsDirectory();

  // ------------------------------------------------------------- prompt state

  String _autoPrompt() {
    final String scene = _scene.text.trim();
    final String subject = _subject.text.trim();
    final String mood = _mood.text.trim();
    if (_mode == ImageMode.characterRef && _characterId != null) {
      final Character? character = _runtime.worlds.characterById(_characterId!);
      if (character != null) {
        final StringBuffer merged = StringBuffer();
        merged.write(character.name);
        if (character.appearance.trim().isNotEmpty) merged.write(', ${character.appearance.trim()}');
        if (scene.isNotEmpty) merged.write(', $scene');
        return buildIllustrationPrompt(
          scene: merged.toString(),
          frame: _frame,
          subject: character.name,
          mood: mood.isEmpty ? null : mood,
        );
      }
    }
    return buildIllustrationPrompt(
      scene: scene,
      frame: _frame,
      subject: subject.isEmpty ? null : subject,
      mood: mood.isEmpty ? null : mood,
    );
  }

  void _refreshAutoPrompt({bool force = false}) {
    if (_promptEdited && !force) {
      if (!_autoStale) setState(() => _autoStale = true);
      return;
    }
    _prompt.text = _autoPrompt();
    _promptEdited = false;
    _autoStale = false;
  }

  void _onStructuredChanged() {
    setState(() {});
    _refreshAutoPrompt();
  }

  void _useAutoPrompt() {
    setState(() {
      _promptEdited = false;
      _autoStale = false;
      _prompt.text = _autoPrompt();
    });
  }

  // ------------------------------------------------------------- AI drafting

  /// Asks the text model to describe the scene that was just narrated, then
  /// fills the structured fields with the result.
  ///
  /// The draft is only ever a starting point: it lands in the same inputs the
  /// reader types into, so it can be corrected before anything is sent. The
  /// image request itself still goes through the normal confirm-and-generate
  /// path, which re-checks the grant.
  Future<void> _draftWithModel() async {
    final AppStrings s = ref.read(stringsProvider);
    final Story? story = _runtime.stories.byId(widget.storyId);
    final StorySession? session = ref.read(playControllerProvider(widget.storyId)).session;
    if (story == null || session == null || _busy || _drafting) return;
    setState(() {
      _drafting = true;
      _error = null;
    });
    try {
      final AutoImageDraft draft = await _runtime.autoImagePromptService.draft(
        session: session,
        frame: _frame,
        focusCharacterId: _characterId,
      );
      if (!mounted) return;
      setState(() {
        _scene.text = draft.scene;
        _subject.text = draft.subject;
        _mood.text = draft.mood;
        _frame = draft.frame;
        // The assembled prompt is replaced wholesale so the reader sees exactly
        // what the draft produced, rather than a stale hand-edited version.
        _promptEdited = false;
        _autoStale = false;
        _prompt.text = draft.prompt;
        _negative.text = draft.negativePrompt;
      });
      _snack(s['image.autoDrafted']);
    } on AppException catch (e) {
      if (!mounted) return;
      setState(() => _error = s.t('image.autoDraftFailed', <String, Object?>{'error': e.message}));
    } on Object catch (e) {
      if (!mounted) return;
      setState(() => _error = s.t('image.autoDraftFailed', <String, Object?>{'error': '$e'}));
    } finally {
      if (mounted) setState(() => _drafting = false);
    }
  }

  // ---------------------------------------------------------------- reference

  Future<void> _pickReferences() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<ArtAsset>? picked = await showAssetPicker(
      context,
      storyId: widget.storyId,
      multiple: true,
      maxCount: 4,
    );
    if (picked == null) return;
    if (picked.isEmpty) {
      _snack(s['image.refEmpty']);
      return;
    }
    setState(() {
      for (final ArtAsset asset in picked) {
        if (_references.length >= 4) break;
        if (_references.any((ArtAsset e) => e.id == asset.id)) continue;
        _references.add(asset);
      }
    });
  }

  Future<void> _pickCharacter() async {
    final Story? story = _runtime.stories.byId(widget.storyId);
    if (story == null) return;
    final List<Character> cast = _runtime.worlds.characters(story.worldId);
    if (cast.isEmpty) return;
    final Character? chosen = await showDialog<Character>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(ref.read(stringsProvider)['image.pickCharacter']),
        children: <Widget>[
          for (final Character c in cast)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(c),
              child: Row(
                children: <Widget>[
                  ClipOval(
                    child: SizedBox(
                      width: 36,
                      height: 36,
                      child: ArtBox(path: c.avatarPath, seed: c.id, label: c.name),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Text(c.name)),
                ],
              ),
            ),
        ],
      ),
    );
    if (chosen == null) return;
    final ArtAsset? asset = _assetForPath(chosen.avatarPath);
    setState(() {
      _characterId = chosen.id;
      _references.clear();
      if (asset != null) _references.add(asset);
    });
    if (asset == null) {
      _snack(ref.read(stringsProvider)['image.noPortrait']);
    }
    _refreshAutoPrompt();
  }

  ArtAsset? _assetForPath(String? path) {
    if (path == null || path.isEmpty) return null;
    final List<ArtAsset> all = _runtime.art.page(const ArtFilter(limit: 500));
    for (final ArtAsset asset in all) {
      if (asset.localPath == path) return asset;
    }
    return null;
  }

  // ------------------------------------------------------------------- generate

  bool _modeSupported(ImageMode mode) {
    final ProviderProfile? provider = _provider;
    if (provider == null) return false;
    if (mode == ImageMode.text2img) return true;
    if (!provider.capabilities.imageToImage) return false;
    if (mode == ImageMode.characterRef && !provider.capabilities.characterReference) {
      return false;
    }
    return provider.capabilities.maxReferenceImages > 0;
  }

  Future<bool> _ensureGrant(DataCategory category) async {
    final ProviderProfile? provider = _provider;
    if (provider == null) return false;
    if (_runtime.auth.isAllowed(widget.storyId, provider.id, category)) return true;
    setState(() => _checkingAuth = true);
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['image.authTitle']),
        content: Text(
          category == DataCategory.imageInput
              ? s['image.authImageInput']
              : s['image.authImagePrompt'],
        ),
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
    setState(() => _checkingAuth = false);
    if (ok != true) return false;
    _runtime.auth.setGrant(
      storyId: widget.storyId,
      providerId: provider.id,
      category: category,
      allowed: true,
      at: _runtime.clock.nowUtc(),
    );
    return true;
  }

  Future<void> _generate() async {
    final AppStrings s = ref.read(stringsProvider);
    final ProviderProfile? provider = _provider;
    if (provider == null || _busy) return;
    if (_scene.text.trim().isEmpty && _mode != ImageMode.characterRef) {
      setState(() => _error = s['image.needPrompt']);
      return;
    }
    if (_prompt.text.trim().isEmpty) {
      setState(() => _error = s['image.needPrompt']);
      return;
    }
    if (_mode != ImageMode.text2img && _references.isEmpty) {
      setState(() => _error = s['image.needReference']);
      return;
    }
    if (_mode != ImageMode.text2img && !_modeSupported(_mode)) {
      setState(() => _error = s['image.modeUnsupported']);
      return;
    }

    setState(() {
      _busy = true;
      _error = null;
      _progress = 0;
      _resultPath = null;
    });

    try {
      final int? seed = int.tryParse(_seed.text.trim());
      final ImageRequest request = ImageRequest(
        mode: _mode,
        prompt: _prompt.text.trim(),
        negativePrompt: _negative.text.trim(),
        width: _frame.width,
        height: _frame.height,
        seed: seed,
        strength: _strength,
        refAssetIds: <String>[for (final ArtAsset a in _references) a.id],
      );

      // Authorization is re-checked here, after the preview was confirmed.
      if (!await _ensureGrant(DataCategory.imagePrompt)) return;
      if (_references.isNotEmpty && !await _ensureGrant(DataCategory.imageInput)) {
        return;
      }

      final List<ImageReference> refs = <ImageReference>[];
      for (final ArtAsset asset in _references) {
        if (!mounted) return;
        final List<int> bytes = await _runtime.artService.readBytes(asset);
        refs.add(ImageReference(
          assetId: asset.id,
          path: asset.localPath,
          bytes: bytes,
          mime: asset.mime.isEmpty ? 'image/png' : asset.mime,
          width: asset.width,
          height: asset.height,
        ));
      }
      final ImageRequest withRefs = ImageRequest(
        mode: request.mode,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        width: request.width,
        height: request.height,
        seed: request.seed,
        strength: request.strength,
        references: refs,
        refAssetIds: request.refAssetIds,
      );

      final Story? story = _runtime.stories.byId(widget.storyId);
      if (story == null) {
        throw AppException(FailureKind.storage, s['error.notConfigured']);
      }
      final ImageTask task = _runtime.imageTaskService.createDraft(
        mode: _mode,
        prompt: withRefs.prompt,
        negativePrompt: withRefs.negativePrompt,
        storyId: widget.storyId,
        branchId: widget.branchId,
        providerId: provider.id,
        request: withRefs,
      );
      _runtime.imageTaskService.persistDraft(task);
      _runtime.settings.set('image.providerId', provider.id);
      _runtime.settings.set('image.provider.${widget.storyId}', provider.id);
      _runtime.settings.set('image.frame', _frame.name);
      _runtime.settings.set('image.mode', _mode.name);
      _runtime.settings.set('image.strength', '$_strength');
      _runtime.settings.set('image.seed', _seed.text.trim());
      setState(() => _task = task);

      final Directory docs = await _docs();
      final String dir = _runtime.imageDir(docs.path);
      final ImageTask result = await _runtime.imageTaskService.run(
        task: task,
        request: withRefs,
        provider: provider,
        imageDir: dir,
        worldId: story.worldId,
        characterId: _mode == ImageMode.characterRef ? _characterId : null,
        onProgress: (ImageTaskState state, double progress, ImageTask current) {
          if (!mounted) return;
          setState(() {
            _progress = progress;
            _task = current;
            if (state == ImageTaskState.success) _busy = false;
          });
        },
      );

      if (!mounted) return;
      setState(() {
        _busy = false;
        _progress = result.state == ImageTaskState.success ? 1 : 0;
        _task = result;
        _error = result.state == ImageTaskState.failed
            ? s.t('image.failed', <String, Object?>{'error': result.errorMessage ?? ''})
            : null;
        _resultPath = result.assetId == null ? null : _runtime.art.byId(result.assetId!)?.localPath;
      });
      _loadHistory();
      if (result.state == ImageTaskState.success) {
        ref.read(playControllerProvider(widget.storyId).notifier).reloadTranscript();
        ref.read(dataRevisionProvider.notifier).state++;
        _snack(s['image.done']);
      } else if (result.state == ImageTaskState.cancelled) {
        _snack(s['image.cancelled']);
      }
    } on Object catch (e) {
      if (!mounted) return;
      setState(() {
        _busy = false;
        _error = e is AppException ? e.message : '$e';
      });
    }
  }

  void _cancel() {
    final ImageTask? task = _task;
    if (task == null) return;
    _runtime.imageTaskService.cancel(task.id);
    setState(() => _progress = 0);
  }

  /// Never automatic: the existing avatar is only replaced after the user picks
  /// this action, and the previous portrait stays in the library.
  void _applyAsAvatar(ArtAsset? asset) {
    final String? characterId = _characterId;
    if (asset == null || characterId == null) return;
    final Character? character = _runtime.worlds.characterById(characterId);
    if (character == null) return;
    _runtime.worlds.upsertCharacter(character.copyWith(avatarPath: asset.localPath));
    _runtime.artService.setReference(
      assetId: asset.id,
      kind: ArtRefKind.characterAvatar,
      ownerId: characterId,
    );
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(ref.read(stringsProvider)['image.avatarUpdated']);
  }

  void _addAsAlternatePortrait(ArtAsset? asset) {
    final String? characterId = _characterId;
    if (asset == null || characterId == null) return;
    final Character? character = _runtime.worlds.characterById(characterId);
    if (character == null) return;
    final List<String> portraits = <String>[
      for (final Object? e in (character.extra['alternatePortraits'] as List<Object?>? ?? const <Object?>[]))
        e.toString(),
    ];
    if (!portraits.contains(asset.localPath)) portraits.add(asset.localPath);
    _runtime.worlds.upsertCharacter(character.copyWith(
      extra: <String, Object?>{...character.extra, 'alternatePortraits': portraits},
    ));
    _runtime.art.updateAsset(asset.copyWith(
      characterId: characterId,
      tags: <String>{...asset.tags, 'alternate-portrait'}.toList(growable: false),
    ));
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(ref.read(stringsProvider)['image.portraitAdded']);
  }

  Future<void> _retry(ImageTask task) async {
    final AppStrings s = ref.read(stringsProvider);
    final ProviderProfile? provider = task.providerId == null
        ? _provider
        : _runtime.providers.byId(task.providerId!);
    if (provider == null) {
      _snack(s['image.noProvider']);
      return;
    }
    final Map<String, Object?> map = task.requestMap();
    final List<String> refIds = (map['refAssetIds'] as List<Object?>? ?? const <Object?>[])
        .map((Object? e) => e.toString())
        .toList(growable: false);
    final Story? story = _runtime.stories.byId(widget.storyId);
    if (story == null) return;
    final List<ImageReference> refs = <ImageReference>[];
    for (final String id in refIds) {
      final ArtAsset? asset = _runtime.art.byId(id);
      if (asset == null) continue;
      refs.add(ImageReference(
        assetId: asset.id,
        path: asset.localPath,
        bytes: await _runtime.artService.readBytes(asset),
        mime: asset.mime.isEmpty ? 'image/png' : asset.mime,
      ));
    }
    final ImageRequest request = ImageRequest(
      mode: task.mode,
      prompt: task.prompt,
      negativePrompt: task.negativePrompt,
      width: (map['width'] as num?)?.toInt() ?? _frame.width,
      height: (map['height'] as num?)?.toInt() ?? _frame.height,
      seed: (map['seed'] as num?)?.toInt(),
      strength: (map['strength'] as num?)?.toDouble() ?? _strength,
      references: refs,
      refAssetIds: refIds,
    );
    if (!await _ensureGrant(DataCategory.imagePrompt)) return;
    if (refs.isNotEmpty && !await _ensureGrant(DataCategory.imageInput)) return;
    setState(() {
      _busy = true;
      _error = null;
      _task = task;
    });
    final Directory docs = await _docs();
    final ImageTask result = await _runtime.imageTaskService.run(
      task: task,
      request: request,
      provider: provider,
      imageDir: _runtime.imageDir(docs.path),
      worldId: story.worldId,
      characterId: task.mode == ImageMode.characterRef ? _characterId : null,
      onProgress: (ImageTaskState state, double progress, ImageTask current) {
        if (!mounted) return;
        setState(() {
          _progress = progress;
          _task = current;
        });
      },
    );
    if (!mounted) return;
    setState(() {
      _busy = false;
      _task = result;
      _error = result.state == ImageTaskState.failed ? result.errorMessage : null;
      _resultPath = result.assetId == null ? null : _runtime.art.byId(result.assetId!)?.localPath;
    });
    _loadHistory();
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  // ---------------------------------------------------------------------- UI

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final ProviderCapabilities caps =
        _provider?.capabilities ?? const ProviderCapabilities(imageGeneration: false);
    final bool workflowMissing = _provider != null &&
        _provider!.kind == ProviderKind.comfyUi &&
        _provider!.comfy.workflowJson.trim().isEmpty;
    final String? blocked = _provider == null
        ? (_imageProviders.isEmpty ? s['image.noProvider'] : s['image.noGrant'])
        : (workflowMissing ? s['image.noWorkflow'] : null);
    final bool canGenerate = _provider != null && !workflowMissing && !_busy && !_checkingAuth;

    return Scaffold(
      appBar: AppBar(title: Text(s['image.title'])),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (BuildContext context, BoxConstraints constraints) {
            final bool wide = constraints.maxWidth >= 900;
            final Widget form = _buildForm(context, s, theme, scheme, caps, blocked);
            final Widget side = _buildPreview(context, s, theme, scheme, caps, canGenerate);
            return SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              child: wide
                  ? Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Expanded(flex: 5, child: form),
                        const SizedBox(width: 20),
                        Expanded(flex: 4, child: side),
                      ],
                    )
                  : Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[form, const SizedBox(height: 16), side],
                    ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildForm(
    BuildContext context,
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    ProviderCapabilities caps,
    String? blocked,
  ) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Text(s['image.mode'], style: theme.textTheme.labelLarge),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            for (final ImageMode mode in ImageMode.values)
              ChoiceChip(
                label: Text(switch (mode) {
                  ImageMode.text2img => s['image.mode.text2img'],
                  ImageMode.img2img => s['image.mode.img2img'],
                  ImageMode.characterRef => s['image.mode.characterRef'],
                }),
                selected: _mode == mode,
                onSelected: _busy
                    ? null
                    : (bool selected) {
                        if (!selected) return;
                        if (!_modeSupported(mode)) {
                          _snack(s['image.modeUnsupported']);
                          return;
                        }
                        setState(() {
                          _mode = mode;
                          if (mode == ImageMode.text2img) {
                            _references.clear();
                            _characterId = null;
                          }
                        });
                        _refreshAutoPrompt();
                      },
              ),
          ],
        ),
        const SizedBox(height: 14),
        DropdownButtonFormField<String>(
          initialValue: _provider?.id,
          decoration: InputDecoration(labelText: s['image.provider']),
          items: <DropdownMenuItem<String>>[
            for (final ProviderProfile p in _imageProviders)
              DropdownMenuItem<String>(
                value: p.id,
                child: Text('${p.name}${p.enabled ? '' : ' · ${s['image.disabled']}'}'),
              ),
          ],
          onChanged: _busy
              ? null
              : (String? id) {
                  setState(() {
                    _provider = _imageProviders.where((ProviderProfile p) => p.id == id).firstOrNull;
                    if (!_modeSupported(_mode)) _mode = ImageMode.text2img;
                  });
                  _refreshAutoPrompt();
                },
        ),
        if (blocked != null)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text(blocked, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
          ),
        const SizedBox(height: 14),
        Text(s['image.frame'], style: theme.textTheme.labelLarge),
        const SizedBox(height: 6),
        SegmentedButton<ArtFrame>(
          segments: <ButtonSegment<ArtFrame>>[
            ButtonSegment<ArtFrame>(value: ArtFrame.banner, label: Text('16:9')),
            ButtonSegment<ArtFrame>(value: ArtFrame.poster, label: Text('2:3')),
            ButtonSegment<ArtFrame>(value: ArtFrame.portrait, label: Text('1:1')),
          ],
          selected: <ArtFrame>{_frame},
          onSelectionChanged: _busy
              ? null
              : (Set<ArtFrame> value) {
                  setState(() => _frame = value.first);
                  _refreshAutoPrompt();
                },
        ),
        if (_mode == ImageMode.characterRef) ...<Widget>[
          const SizedBox(height: 14),
          Text(s['image.character'], style: theme.textTheme.labelLarge),
          const SizedBox(height: 6),
          OutlinedButton.icon(
            onPressed: _busy ? null : _pickCharacter,
            icon: const Icon(Icons.person_search_outlined, size: 18),
            label: Text(_characterId == null
                ? s['image.pickCharacter']
                : _runtime.worlds.characterById(_characterId!)?.name ?? s['image.pickCharacter']),
          ),
        ],
        const SizedBox(height: 14),
        Row(
          children: <Widget>[
            Text(s['image.prompt'], style: theme.textTheme.labelLarge),
            const Spacer(),
            TextButton.icon(
              onPressed: _busy || _drafting ? null : _draftWithModel,
              icon: _drafting
                  ? const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.auto_fix_high_outlined, size: 18),
              label: Text(_drafting ? s['image.autoDrafting'] : s['image.autoDraft']),
            ),
          ],
        ),
        const SizedBox(height: 6),
        TextField(
          controller: _scene,
          maxLines: 4,
          minLines: 2,
          enabled: !_busy,
          onChanged: (String _) => _onStructuredChanged(),
          decoration: InputDecoration(labelText: s['image.prompt']),
        ),
        const SizedBox(height: 10),
        Row(
          children: <Widget>[
            Expanded(
              child: TextField(
                controller: _subject,
                enabled: !_busy,
                onChanged: (String _) => _onStructuredChanged(),
                decoration: InputDecoration(labelText: s['image.subject']),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: TextField(
                controller: _mood,
                enabled: !_busy,
                onChanged: (String _) => _onStructuredChanged(),
                decoration: InputDecoration(labelText: s['image.mood']),
              ),
            ),
          ],
        ),
        if (_mode != ImageMode.text2img) ...<Widget>[
          const SizedBox(height: 16),
          Row(
            children: <Widget>[
              Text(s['image.references'], style: theme.textTheme.labelLarge),
              const Spacer(),
              TextButton.icon(
                onPressed: _busy || _references.length >= 4 ? null : _pickReferences,
                icon: const Icon(Icons.add_photo_alternate_outlined, size: 18),
                label: Text(s['image.addReference']),
              ),
            ],
          ),
          if (_references.isEmpty)
            Text(s['image.needReference'],
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.error))
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                for (final ArtAsset asset in _references)
                  InputChip(
                    avatar: ClipRRect(
                      borderRadius: BorderRadius.circular(6),
                      child: SizedBox(
                        width: 30,
                        height: 30,
                        child: ArtBox(path: asset.localPath, seed: asset.id, label: asset.label),
                      ),
                    ),
                    label: Text(
                      asset.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    onDeleted: _busy
                        ? null
                        : () => setState(() => _references.removeWhere((ArtAsset e) => e.id == asset.id)),
                  ),
              ],
            ),
          if (_mode != ImageMode.text2img) ...<Widget>[
            const SizedBox(height: 10),
            Row(
              children: <Widget>[
                Text('${s['image.strength']} ${(_strength * 100).round()}%'),
                Expanded(
                  child: Slider(
                    value: _strength,
                    min: 0.1,
                    max: 0.95,
                    onChanged: _busy ? null : (double v) => setState(() => _strength = v),
                  ),
                ),
              ],
            ),
            Text(s['image.strengthHint'], style: theme.textTheme.labelSmall),
          ],
        ],
      ],
    );
  }

  Widget _buildPreview(
    BuildContext context,
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    ProviderCapabilities caps,
    bool canGenerate,
  ) {
    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['image.finalPrompt'], style: theme.textTheme.titleSmall),
                ),
                TextButton(
                  onPressed: _busy ? null : _useAutoPrompt,
                  child: Text(s['image.restoreAuto']),
                ),
              ],
            ),
            if (_autoStale)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  s['image.autoStale'],
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.tertiary),
                ),
              ),
            TextField(
              controller: _prompt,
              minLines: 5,
              maxLines: 12,
              enabled: !_busy,
              onChanged: (String value) {
                setState(() {
                  _promptEdited = true;
                  _autoStale = false;
                });
              },
              decoration: InputDecoration(
                labelText: s['image.positivePrompt'],
                suffixIcon: IconButton(
                  tooltip: s['image.copy'],
                  icon: const Icon(Icons.copy_all_outlined, size: 18),
                  onPressed: () async {
                    await showDialog<void>(
                      context: context,
                      builder: (BuildContext context) => AlertDialog(
                        content: SelectableText(_prompt.text),
                        actions: <Widget>[
                          TextButton(
                            onPressed: () => Navigator.of(context).pop(),
                            child: Text(s['common.close']),
                          ),
                        ],
                      ),
                    );
                  },
                ),
              ),
            ),
            const SizedBox(height: 10),
            TextField(
              controller: _negative,
              minLines: 2,
              maxLines: 5,
              enabled: !_busy,
              decoration: InputDecoration(labelText: s['image.negativePrompt']),
            ),
            if (!caps.negativePrompt)
              _ParamNote(text: s['image.negativeIgnored']),
            const SizedBox(height: 10),
            TextField(
              controller: _seed,
              enabled: !_busy && caps.seedControl,
              keyboardType: TextInputType.number,
              decoration: InputDecoration(
                labelText: s['image.seed'],
                helperText: caps.seedControl ? s['image.seedHint'] : s['image.seedIgnored'],
              ),
            ),
            const SizedBox(height: 12),
            Text(
              s.t('image.params', <String, Object?>{
                'model': _provider?.defaultModel.trim().isNotEmpty == true
                    ? _provider!.defaultModel
                    : (s['image.modelDefault']),
                'w': '${_frame.width}',
                'h': '${_frame.height}',
              }),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (!caps.sizeControl)
              _ParamNote(text: s['image.sizeIgnored']),
            if (_mode != ImageMode.text2img)
              _ParamNote(
                text: s.t('image.refSummary', <String, Object?>{
                  'n': '${_references.length}',
                  'mode': _mode == ImageMode.characterRef
                      ? s['image.mode.characterRef']
                      : s['image.mode.img2img'],
                }),
              ),
            const SizedBox(height: 14),
            if (_busy) ...<Widget>[
              LinearProgressIndicator(
                value: _progress > 0 ? _progress.clamp(0.0, 1.0) : null,
              ),
              const SizedBox(height: 6),
              Text(
                _progress > 0
                    ? s.t('image.progress', <String, Object?>{'percent': (_progress * 100).round()})
                    : s['image.busy'],
                style: theme.textTheme.labelSmall,
              ),
              const SizedBox(height: 8),
              Align(
                alignment: Alignment.centerLeft,
                child: OutlinedButton.icon(
                  onPressed: _cancel,
                  icon: const Icon(Icons.stop_circle_outlined, size: 18),
                  label: Text(s['image.cancel']),
                ),
              ),
            ],
            if (_error != null)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: Text(_error!, style: theme.textTheme.bodySmall?.copyWith(color: scheme.error)),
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
              if (_mode == ImageMode.characterRef &&
                  _characterId != null &&
                  _task?.assetId != null) ...<Widget>[
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  children: <Widget>[
                    OutlinedButton.icon(
                      onPressed: () => _applyAsAvatar(_runtime.art.byId(_task!.assetId!)),
                      icon: const Icon(Icons.account_circle_outlined, size: 18),
                      label: Text(s['image.setAsAvatar']),
                    ),
                    OutlinedButton.icon(
                      onPressed: () => _addAsAlternatePortrait(_runtime.art.byId(_task!.assetId!)),
                      icon: const Icon(Icons.collections_outlined, size: 18),
                      label: Text(s['image.addAsPortrait']),
                    ),
                  ],
                ),
              ],
            ],
            const SizedBox(height: 14),
            FilledButton.icon(
              onPressed: canGenerate ? _generate : null,
              icon: const Icon(Icons.auto_awesome),
              label: Text(s['image.generate']),
            ),
            if (_task != null && _task!.canRetry)
              Padding(
                padding: const EdgeInsets.only(top: 8),
                child: OutlinedButton.icon(
                  onPressed: _busy ? null : () => _retry(_task!),
                  icon: const Icon(Icons.refresh, size: 18),
                  label: Text(s['image.retry']),
                ),
              ),
            if (_history.isNotEmpty) ...<Widget>[
              const SizedBox(height: 18),
              Text(s['image.history'], style: theme.textTheme.labelLarge),
              const SizedBox(height: 6),
              for (final ImageTask task in _history)
                ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(
                    switch (task.state) {
                      ImageTaskState.success => Icons.check_circle_outline,
                      ImageTaskState.failed => Icons.error_outline,
                      ImageTaskState.cancelled => Icons.block,
                      ImageTaskState.interrupted => Icons.pause_circle_outline,
                      _ => Icons.hourglass_empty,
                    },
                    size: 18,
                  ),
                  title: Text(
                    task.prompt,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                  subtitle: Text(
                    '${_stateLabel(s, task.state)} · ${task.attempts} ${s['image.attempts']}',
                    style: theme.textTheme.labelSmall,
                  ),
                  trailing: task.canRetry
                      ? IconButton(
                          tooltip: s['image.retry'],
                          icon: const Icon(Icons.refresh, size: 18),
                          onPressed: _busy ? null : () => _retry(task),
                        )
                      : null,
                ),
            ],
          ],
        ),
      ),
    );
  }

  String _stateLabel(AppStrings s, ImageTaskState state) => switch (state) {
        ImageTaskState.draft => s['image.state.draft'],
        ImageTaskState.pendingConfirm => s['image.state.pending'],
        ImageTaskState.queued => s['image.state.queued'],
        ImageTaskState.running => s['image.state.running'],
        ImageTaskState.success => s['image.state.success'],
        ImageTaskState.failed => s['image.state.failed'],
        ImageTaskState.cancelling => s['image.state.cancelling'],
        ImageTaskState.cancelled => s['image.state.cancelled'],
        ImageTaskState.interrupted => s['image.state.interrupted'],
      };
}

class _ParamNote extends StatelessWidget {
  const _ParamNote({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(top: 6),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
      ),
    );
  }
}
