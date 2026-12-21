// Unified art library: bundled brand art, album imports and every generated
// picture in one browsable, filterable index.
//
// The index lives in the existing `images` table (see ArtAssetDao), so a cover
// chosen here, an avatar used by a character and a reference passed to img2img
// are the same record. Files are never copied when an asset is re-filed; only
// the metadata row changes.
import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:share_plus/share_plus.dart';

import '../../app/providers.dart';
import '../../core/domain/asset.dart' as lib;
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'art.dart';
import 'art_import.dart';

/// Pushes the gallery as a standalone screen.
Future<void> openArtGallery(BuildContext context, {String? storyId}) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => ArtGalleryPage(storyId: storyId),
    ),
  );
}

/// Pushes the gallery as a path picker (legacy callers use the file path).
Future<String?> pickArt(BuildContext context, {String? storyId}) {
  return Navigator.of(context).push<String>(
    MaterialPageRoute<String>(
      builder: (BuildContext context) => ArtGalleryPage(storyId: storyId, pickMode: true),
    ),
  );
}

/// Pushes the gallery as a full asset picker, returning the index row.
Future<lib.ArtAsset?> pickArtAsset(BuildContext context, {String? storyId}) async {
  final List<lib.ArtAsset>? picked =
      await showAssetPicker(context, storyId: storyId, multiple: false);
  if (picked == null || picked.isEmpty) return null;
  return picked.first;
}

/// Modal multi-select used by the illustration studio and cover pickers.
Future<List<lib.ArtAsset>?> showAssetPicker(
  BuildContext context, {
  String? storyId,
  bool multiple = false,
  int maxCount = 1,
}) {
  return showModalBottomSheet<List<lib.ArtAsset>>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _AssetPickerSheet(
      storyId: storyId,
      multiple: multiple,
      maxCount: maxCount,
    ),
  );
}

class _AssetPickerSheet extends ConsumerStatefulWidget {
  const _AssetPickerSheet({
    this.storyId,
    this.multiple = false,
    this.maxCount = 1,
  });

  final String? storyId;
  final bool multiple;
  final int maxCount;

  @override
  ConsumerState<_AssetPickerSheet> createState() => _AssetPickerSheetState();
}

class _AssetPickerSheetState extends ConsumerState<_AssetPickerSheet> {
  final Set<String> _selected = <String>{};
  late List<lib.ArtAsset> _assets;
  String _query = '';

  @override
  void initState() {
    super.initState();
    _assets = ref.read(runtimeProvider).art.page(const lib.ArtFilter(limit: 120));
  }

  Future<void> _import() async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = widget.storyId == null ? null : runtime.stories.byId(widget.storyId!);
    try {
      final List<lib.ArtAsset> imported = await pickAndImportAssets(
        context,
        runtime: runtime,
        storyId: widget.storyId,
        worldId: story?.worldId,
      );
      if (!mounted || imported.isEmpty) return;
      setState(() {
        _assets = <lib.ArtAsset>[...imported, ..._assets];
        for (final lib.ArtAsset asset in imported) {
          if (_selected.length < widget.maxCount) _selected.add(asset.id);
        }
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('art.imported', <String, Object?>{'n': imported.length}))),
      );
    } on AppException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('art.importFailed', <String, Object?>{'error': e.message}))),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final List<lib.ArtAsset> visible = _assets
        .where((lib.ArtAsset a) => _query.isEmpty || a.label.toLowerCase().contains(_query.toLowerCase()))
        .toList(growable: false);    return SafeArea(
      child: SizedBox(
        height: MediaQuery.of(context).size.height * 0.75,
        child: Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Row(
                children: <Widget>[
                  Expanded(child: Text(s['art.pickAsset'], style: Theme.of(context).textTheme.titleMedium)),
                  IconButton(
                    tooltip: s['art.importFromGallery'],
                    icon: const Icon(Icons.add_photo_alternate_outlined),
                    onPressed: _import,
                  ),
                  FilledButton(
                    onPressed: _selected.isEmpty
                        ? null
                        : () => Navigator.of(context).pop(
                              _assets.where((lib.ArtAsset a) => _selected.contains(a.id)).toList(),
                            ),
                    child: Text(s.t('art.pickCount', <String, Object?>{'n': '${_selected.length}'})),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 16),
              child: TextField(
                decoration: InputDecoration(
                  prefixIcon: const Icon(Icons.search, size: 18),
                  hintText: s['art.search'],
                ),
                onChanged: (String value) => setState(() => _query = value),
              ),
            ),
            const SizedBox(height: 8),
            Expanded(
              child: visible.isEmpty
                  ? Center(child: Text(s['art.empty']))
                  : GridView.builder(
                      padding: const EdgeInsets.all(12),
                      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                        maxCrossAxisExtent: 150,
                        mainAxisSpacing: 8,
                        crossAxisSpacing: 8,
                        childAspectRatio: 0.86,
                      ),
                      itemCount: visible.length,
                      itemBuilder: (BuildContext context, int index) {
                        final lib.ArtAsset asset = visible[index];
                        final bool selected = _selected.contains(asset.id);
                        return InkWell(
                          onTap: () {
                            setState(() {
                              if (widget.multiple) {
                                if (selected) {
                                  _selected.remove(asset.id);
                                } else if (_selected.length < widget.maxCount) {
                                  _selected.add(asset.id);
                                }
                              } else {
                                Navigator.of(context).pop(<lib.ArtAsset>[asset]);
                              }
                            });
                          },
                          borderRadius: BorderRadius.circular(10),
                          child: Stack(
                            fit: StackFit.expand,
                            children: <Widget>[
                              ArtBox(
                                path: asset.localPath,
                                seed: asset.id,
                                label: asset.label,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              if (selected)
                                Container(
                                  decoration: BoxDecoration(
                                    borderRadius: BorderRadius.circular(10),
                                    border: Border.all(
                                      color: Theme.of(context).colorScheme.primary,
                                      width: 3,
                                    ),
                                  ),
                                ),
                              if (asset.missing)
                                const Center(
                                  child: Icon(Icons.broken_image_outlined, color: Colors.white70),
                                ),
                            ],
                          ),
                        );
                      },
                    ),
            ),
          ],
        ),
      ),
    );
  }
}

class ArtGalleryPage extends ConsumerStatefulWidget {
  const ArtGalleryPage({super.key, this.storyId, this.pickMode = false});

  final String? storyId;

  /// When true, tapping a tile pops its path instead of opening the detail view.
  final bool pickMode;

  @override
  ConsumerState<ArtGalleryPage> createState() => _ArtGalleryPageState();
}

class _ArtGalleryPageState extends ConsumerState<ArtGalleryPage> {
  List<ArtAsset> _brand = const <ArtAsset>[];
  List<lib.ArtAsset> _assets = const <lib.ArtAsset>[];
  bool _loading = true;
  bool _loadingMore = false;
  bool _hasMore = true;
  bool _listMode = false;
  String _query = '';
  String? _worldFilter;
  String? _characterFilter;
  String? _storyFilterId;
  bool _unclassified = false;
  lib.ArtSource? _sourceFilter;
  lib.ImageMode? _modeFilter;
  String? _storyId;

  static const int _pageSize = 60;
  int _offset = 0;

  @override
  void initState() {
    super.initState();
    _storyId = widget.storyId;
    _bootstrap();
  }

  Future<void> _bootstrap() async {
    await ArtAssets.prime();
    List<ArtAsset> assets = kBrandAssets;
    try {
      final String raw = await rootBundle.loadString(kBrandManifest);
      final List<ArtAsset> parsed = _parseManifest(jsonDecode(raw));
      if (parsed.isNotEmpty) assets = parsed;
    } catch (_) {
      // Fall back to the fixed names.
    }
    if (!mounted) return;
    setState(() {
      _brand = assets.where((ArtAsset a) => ArtAssets.exists(a.file)).toList(growable: false);
      _loading = false;
    });
    _reloadAssets();
  }

  lib.ArtFilter get _filter => lib.ArtFilter(
        worldId: _worldFilter,
        onlyUnclassified: _unclassified,
        storyId: _storyFilterId,
        characterId: _characterFilter,
        source: _sourceFilter,
        mode: _modeFilter,
        query: _query,
        limit: _pageSize,
        offset: _offset,
      );

  void _reloadAssets() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.artService.verifyFiles();
    final List<lib.ArtAsset> page = runtime.art.page(_filter);
    setState(() {
      _assets = page;
      _offset = page.length;
      _hasMore = page.length == _pageSize;
    });
  }

  void _loadMore() {
    if (_loadingMore || !_hasMore) return;
    setState(() => _loadingMore = true);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<lib.ArtAsset> page = runtime.art.page(_filter.copyWith(offset: _offset));
    setState(() {
      _assets = <lib.ArtAsset>[..._assets, ...page];
      _offset += page.length;
      _hasMore = page.length == _pageSize;
      _loadingMore = false;
    });
  }

  Future<void> _importFromGallery() async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = _storyId == null ? null : runtime.stories.byId(_storyId!);
    try {
      final List<lib.ArtAsset> stored = await pickAndImportAssets(
        context,
        runtime: runtime,
        storyId: _storyId,
        worldId: _worldFilter ?? story?.worldId,
      );
      if (!mounted || stored.isEmpty) return;
      ref.read(dataRevisionProvider.notifier).state++;
      _snack(s.t('art.imported', <String, Object?>{'n': stored.length}));
      _reloadAssets();
    } on AppException catch (e) {
      if (!mounted) return;
      _snack(s.t('art.importFailed', <String, Object?>{'error': e.message}));
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<World> worlds = runtime.worlds.list(limit: 500);
    final List<Story> stories = runtime.stories.recent(limit: 1000, includeArchived: true);
    final List<Character> characters = _worldFilter == null
        ? const <Character>[]
        : runtime.worlds.characters(_worldFilter!);
    final Map<String, World> worldById = <String, World>{
      for (final World w in worlds) w.id: w,
    };
    final bool hasFilters =
        _worldFilter != null || _unclassified || _sourceFilter != null || _modeFilter != null || _query.isNotEmpty ||
        _storyFilterId != null || _characterFilter != null;

    return Scaffold(
      appBar: AppBar(
        title: Text(s[widget.pickMode ? 'art.pickTitle' : 'art.gallery']),
        actions: <Widget>[
          IconButton(
            tooltip: _listMode ? s['art.grid'] : s['art.list'],
            icon: Icon(_listMode ? Icons.grid_view : Icons.view_list_outlined),
            onPressed: () => setState(() => _listMode = !_listMode),
          ),
        ],
      ),
      floatingActionButton: _loading
          ? null
          : FloatingActionButton.extended(
              onPressed: _importFromGallery,
              icon: const Icon(Icons.add_photo_alternate_outlined),
              label: Text(s['art.importFromGallery']),
            ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : RefreshIndicator(
              onRefresh: () async {
                await _bootstrap();
              },
              child: ListView(
                padding: const EdgeInsets.only(bottom: 96),
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
                    child: TextField(
                      decoration: InputDecoration(
                        prefixIcon: const Icon(Icons.search, size: 18),
                        hintText: s['art.search'],
                        suffixIcon: _query.isEmpty
                            ? null
                            : IconButton(
                                icon: const Icon(Icons.close, size: 18),
                                onPressed: () {
                                  setState(() => _query = '');
                                  _offset = 0;
                                  _reloadAssets();
                                },
                              ),
                      ),
                      onChanged: (String value) {
                        setState(() => _query = value);
                        _offset = 0;
                        _reloadAssets();
                      },
                    ),
                  ),
                  SizedBox(
                    height: 46,
                    child: ListView(
                      scrollDirection: Axis.horizontal,
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                      children: <Widget>[
                        ChoiceChip(
                          label: Text(s['art.allWorlds']),
                          selected: _worldFilter == null && !_unclassified,
                          onSelected: (_) {
                            setState(() {
                              _worldFilter = null;
                              _unclassified = false;
                            });
                            _offset = 0;
                            _reloadAssets();
                          },
                        ),
                        const SizedBox(width: 6),
                        for (final World world in worlds) ...<Widget>[
                          ChoiceChip(
                            label: Text(world.title),
                            selected: _worldFilter == world.id,
                            onSelected: (_) {
                              setState(() {
                                _worldFilter = world.id;
                                _unclassified = false;
                              });
                              _offset = 0;
                              _reloadAssets();
                            },
                          ),
                          const SizedBox(width: 6),
                        ],
                        ChoiceChip(
                          label: Text(s['art.unclassified']),
                          selected: _unclassified,
                          onSelected: (_) {
                            setState(() {
                              _worldFilter = null;
                              _unclassified = true;
                            });
                            _offset = 0;
                            _reloadAssets();
                          },
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 0),
                    child: Wrap(
                      spacing: 8,
                      runSpacing: 4,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: <Widget>[
                        DropdownButton<lib.ArtSource>(
                          hint: Text(s['art.source']),
                          value: _sourceFilter,
                          underline: const SizedBox.shrink(),
                          items: <DropdownMenuItem<lib.ArtSource>>[
                            for (final lib.ArtSource source in lib.ArtSource.values)
                              DropdownMenuItem<lib.ArtSource>(
                                value: source,
                                child: Text(_sourceLabel(s, source)),
                              ),
                          ],
                          onChanged: (lib.ArtSource? value) {
                            setState(() => _sourceFilter = value);
                            _offset = 0;
                            _reloadAssets();
                          },
                        ),
                        DropdownButton<lib.ImageMode>(
                          hint: Text(s['art.mode']),
                          value: _modeFilter,
                          underline: const SizedBox.shrink(),
                          items: <DropdownMenuItem<lib.ImageMode>>[
                            for (final lib.ImageMode mode in lib.ImageMode.values)
                              DropdownMenuItem<lib.ImageMode>(
                                value: mode,
                                child: Text(_modeLabel(s, mode)),
                              ),
                          ],
                          onChanged: (lib.ImageMode? value) {
                            setState(() => _modeFilter = value);
                            _offset = 0;
                            _reloadAssets();
                          },
                        ),
                        DropdownButton<String>(
                          hint: Text(s['art.story']),
                          value: _storyFilterId,
                          underline: const SizedBox.shrink(),
                          items: <DropdownMenuItem<String>>[
                            for (final Story story in stories)
                              DropdownMenuItem<String>(value: story.id, child: Text(story.title)),
                          ],
                          onChanged: (String? value) {
                            setState(() => _storyFilterId = value);
                            _offset = 0;
                            _reloadAssets();
                          },
                        ),
                        if (characters.isNotEmpty)
                          DropdownButton<String>(
                            hint: Text(s['art.character']),
                            value: _characterFilter,
                            underline: const SizedBox.shrink(),
                            items: <DropdownMenuItem<String>>[
                              for (final Character c in characters)
                                DropdownMenuItem<String>(value: c.id, child: Text(c.name)),
                            ],
                            onChanged: (String? value) {
                              setState(() => _characterFilter = value);
                              _offset = 0;
                              _reloadAssets();
                            },
                          ),
                        if (hasFilters)
                          ActionChip(
                            avatar: const Icon(Icons.filter_alt_off_outlined, size: 16),
                            label: Text(s['art.clearFilters']),
                            onPressed: () {
                              setState(() {
                                _worldFilter = null;
                                _unclassified = false;
                                _sourceFilter = null;
                                _modeFilter = null;
                                _characterFilter = null;
                                _storyFilterId = null;
                                _query = '';
                              });
                              _offset = 0;
                              _reloadAssets();
                            },
                          ),
                      ],
                    ),
                  ),
                  if (_brand.isNotEmpty && _worldFilter == null && !_unclassified && _sourceFilter == null) ...<Widget>[
                    _SectionHeader(title: s['art.bundled']),
                    _buildBundledGrid(),
                  ],
                  _SectionHeader(
                    title: s.t('art.libraryCount', <String, Object?>{
                      'n': '${ref.read(runtimeProvider).art.count(_filter.copyWith(limit: 1, offset: 0))}',
                    }),
                  ),
                  if (_assets.isEmpty)
                    _Hint(text: s['art.empty'])
                  else
                    _listMode ? _buildList(worldById, s) : _buildGrid(),
                  if (_hasMore)
                    Padding(
                      padding: const EdgeInsets.all(16),
                      child: Center(
                        child: _loadingMore
                            ? const CircularProgressIndicator(strokeWidth: 2)
                            : OutlinedButton(
                                onPressed: _loadMore,
                                child: Text(s['art.loadMore']),
                              ),
                      ),
                    ),
                ],
              ),
            ),
    );
  }

  Widget _buildBundledGrid() {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 180,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 0.82,
      ),
      itemCount: _brand.length,
      itemBuilder: (BuildContext context, int index) {
        final ArtAsset item = _brand[index];
        return _Tile(
          path: item.file,
          label: item.label,
          onTap: () => _openBundled(item),
        );
      },
    );
  }

  Widget _buildGrid() {
    return GridView.builder(
      shrinkWrap: true,
      physics: const NeverScrollableScrollPhysics(),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
        maxCrossAxisExtent: 180,
        mainAxisSpacing: 8,
        crossAxisSpacing: 8,
        childAspectRatio: 0.82,
      ),
      itemCount: _assets.length,
      itemBuilder: (BuildContext context, int index) {
        final lib.ArtAsset asset = _assets[index];
        return _Tile(
          path: asset.localPath,
          label: asset.label,
          missing: asset.missing,
          subtitle: asset.mode.name,
          onTap: () => _openAsset(asset),
        );
      },
    );
  }

  Widget _buildList(Map<String, World> worlds, AppStrings s) {
    return Column(
      children: <Widget>[
        for (final lib.ArtAsset asset in _assets)
          ListTile(
            leading: ClipRRect(
              borderRadius: BorderRadius.circular(8),
              child: SizedBox(
                width: 56,
                height: 56,
                child: ArtBox(path: asset.localPath, seed: asset.id, label: asset.label),
              ),
            ),
            title: Text(asset.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: Text(
              <String>[
                _sourceLabel(s, asset.source),
                asset.worldId == null
                    ? s['art.unclassified']
                    : worldByIdName(worlds, asset.worldId!),
                '${asset.width}×${asset.height}',
              ].join(' · '),
              style: Theme.of(context).textTheme.labelSmall,
            ),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                IconButton(
                  tooltip: s['art.download'],
                  icon: const Icon(Icons.download_outlined, size: 18),
                  onPressed: asset.missing ? null : () => _download(asset),
                ),
                IconButton(
                  tooltip: s['art.detail'],
                  icon: const Icon(Icons.info_outline, size: 18),
                  onPressed: () => _openAsset(asset),
                ),
              ],
            ),
            onTap: () => _openAsset(asset),
          ),
      ],
    );
  }

  String worldByIdName(Map<String, World> worlds, String id) => worlds[id]?.title ?? id;

  // ------------------------------------------------------------------ detail

  Future<void> _openBundled(ArtAsset item) async {
    final AppStrings s = ref.read(stringsProvider);
    if (widget.pickMode) {
      Navigator.of(context).pop(item.file);
      return;
    }
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ConstrainedBox(
              constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.55),
              child: InteractiveViewer(child: ArtBox(path: item.file, fit: BoxFit.contain)),
            ),
            Padding(
              padding: const EdgeInsets.all(12),
              child: Wrap(
                alignment: WrapAlignment.center,
                spacing: 8,
                children: <Widget>[
                  TextButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      _setStoryCoverPath(item.file);
                    },
                    icon: const Icon(Icons.book_outlined, size: 18),
                    label: Text(s['art.setCover']),
                  ),
                  TextButton.icon(
                    onPressed: () {
                      Navigator.of(context).pop();
                      _setAvatarPath(item.file);
                    },
                    icon: const Icon(Icons.person_outline, size: 18),
                    label: Text(s['art.setAvatar']),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _openAsset(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    if (widget.pickMode) {
      Navigator.of(context).pop(asset.localPath);
      return;
    }
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<lib.ArtRef> refs = runtime.artService.referencesOf(asset.id);
    final int messageRefs = runtime.art.messageRefCount(asset.localPath);
    final World? world = asset.worldId == null ? null : runtime.worlds.byId(asset.worldId!);
    await showDialog<void>(
      context: context,
      builder: (BuildContext context) => Dialog(
        insetPadding: const EdgeInsets.all(16),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              ConstrainedBox(
                constraints: BoxConstraints(maxHeight: MediaQuery.of(context).size.height * 0.5),
                child: InteractiveViewer(
                  child: ArtBox(path: asset.localPath, fit: BoxFit.contain, label: asset.label),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 10, 16, 0),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    SelectableText(asset.label, maxLines: 2),
                    const SizedBox(height: 4),
                    Text(
                      <String>[
                        _sourceLabel(s, asset.source),
                        _modeLabel(s, asset.mode),
                        '${asset.width}×${asset.height}',
                        asset.byteSize > 0 ? '${(asset.byteSize / 1024).round()} KB' : '',
                      ].where((String e) => e.isNotEmpty).join(' · '),
                      style: Theme.of(context).textTheme.labelSmall,
                    ),
                    if (world != null) Text('${s['art.world']}: ${world.title}'),
                    if (asset.missing)
                      Text(s['art.missingFile'],
                          style: TextStyle(color: Theme.of(context).colorScheme.error)),
                    if (refs.isNotEmpty)
                      Text(s.t('art.refCount', <String, Object?>{'n': refs.length})),
                    if (messageRefs > 0)
                      Text(s.t('art.messageRefCount', <String, Object?>{'n': messageRefs})),
                  ],
                ),
              ),
              Padding(
                padding: const EdgeInsets.all(10),
                child: Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 6,
                  runSpacing: 4,
                  children: <Widget>[
                    TextButton.icon(
                      onPressed: asset.missing ? null : () => _download(asset),
                      icon: const Icon(Icons.download_outlined, size: 18),
                      label: Text(s['art.download']),
                    ),
                    TextButton.icon(
                      onPressed: asset.missing ? null : () => _share(asset),
                      icon: const Icon(Icons.ios_share, size: 18),
                      label: Text(s['art.share']),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        _setStoryCoverPath(asset.localPath);
                      },
                      icon: const Icon(Icons.book_outlined, size: 18),
                      label: Text(s['art.setCover']),
                    ),
                    TextButton.icon(
                      onPressed: () => _setWorldCover(asset),
                      icon: const Icon(Icons.public, size: 18),
                      label: Text(s['art.setWorldCover']),
                    ),
                    TextButton.icon(
                      onPressed: () {
                        Navigator.of(context).pop();
                        _setAvatarPath(asset.localPath);
                      },
                      icon: const Icon(Icons.person_outline, size: 18),
                      label: Text(s['art.setAvatar']),
                    ),
                    TextButton.icon(
                      onPressed: () => _setBackground(asset),
                      icon: const Icon(Icons.wallpaper_outlined, size: 18),
                      label: Text(s['art.setBackground']),
                    ),
                    TextButton.icon(
                      onPressed: () => _reclassify(asset),
                      icon: const Icon(Icons.public, size: 18),
                      label: Text(s['art.moveWorld']),
                    ),
                    TextButton.icon(
                      onPressed: () async {
                        await Clipboard.setData(ClipboardData(text: asset.localPath));
                        _snack(s['art.copied']);
                      },
                      icon: const Icon(Icons.copy_all_outlined, size: 18),
                      label: Text(s['art.copyPath']),
                    ),
                    TextButton.icon(
                      onPressed: () => _delete(asset),
                      icon: Icon(Icons.delete_outline,
                          size: 18, color: Theme.of(context).colorScheme.error),
                      label: Text(
                        s['art.delete'],
                        style: TextStyle(color: Theme.of(context).colorScheme.error),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  // ------------------------------------------------------------------ actions

  Future<Uint8List> _bytesFor(lib.ArtAsset asset) async {
    if (asset.localPath.startsWith('assets/')) {
      final ByteData data = await rootBundle.load(asset.localPath);
      return data.buffer.asUint8List();
    }
    final List<int> bytes = await ref.read(runtimeProvider).artService.readBytes(asset);
    return Uint8List.fromList(bytes);
  }

  String _downloadName(lib.ArtAsset asset) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final World? world = asset.worldId == null ? null : runtime.worlds.byId(asset.worldId!);
    final String base = (asset.label.trim().isEmpty ? 'aster-art' : asset.label.trim())
        .replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-');
    final String short = base.length > 40 ? base.substring(0, 40) : base;
    final String stamp = DateTime.now()
        .toUtc()
        .toIso8601String()
        .split('.')
        .first
        .replaceAll(':', '-');
    final String stem = <String>[
      if (world != null) world.title.replaceAll(RegExp(r'[\\/:*?"<>|\s]+'), '-'),
      short,
      stamp,
    ].join('_');
    return '$stem.${asset.extension}';
  }

  Future<void> _download(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    try {
      final Uint8List bytes = await _bytesFor(asset);
      final String name = _downloadName(asset);
      final String? path = await FilePicker.platform.saveFile(
        dialogTitle: s['art.download'],
        fileName: name,
        bytes: bytes,
      );
      if (path == null) return; // user cancelled: no success message
      final File file = File(path);
      if (!file.existsSync()) {
        await file.writeAsBytes(bytes, flush: true);
      }
      if (!mounted) return;
      _snack(s.t('art.savedTo', <String, Object?>{'path': path}));
    } on AppException catch (e) {
      if (!mounted) return;
      _snack(s.t('art.saveFailed', <String, Object?>{'error': e.message}));
    } on FileSystemException catch (e) {
      if (!mounted) return;
      _snack(s.t('art.saveFailed', <String, Object?>{'error': e.message}));
    }
  }

  Future<void> _share(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    try {
      final String path = asset.localPath;
      if (!File(path).existsSync() || path.startsWith('assets/')) {
        final Uint8List bytes = await _bytesFor(asset);
        final Directory temp = Directory.systemTemp.createTempSync('aster_share_');
        final String out = p.join(temp.path, _downloadName(asset));
        await File(out).writeAsBytes(bytes, flush: true);
        await Share.shareXFiles(<XFile>[XFile(out)], subject: asset.label);
      } else {
        await Share.shareXFiles(<XFile>[XFile(path)], subject: asset.label);
      }
    } on Object catch (e) {
      if (!mounted) return;
      _snack(s.t('art.shareFailed', <String, Object?>{'error': '$e'}));
    }
  }

  Future<void> _setWorldCover(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<World> worlds = runtime.worlds.list(limit: 500);
    if (worlds.isEmpty) {
      _snack(s['home.empty']);
      return;
    }
    final World? chosen = asset.worldId == null
        ? await showDialog<World>(
            context: context,
            builder: (BuildContext context) => SimpleDialog(
              title: Text(s['art.setWorldCover']),
              children: <Widget>[
                for (final World world in worlds)
                  SimpleDialogOption(
                    onPressed: () => Navigator.of(context).pop(world),
                    child: Text(world.title),
                  ),
              ],
            ),
          )
        : worlds.where((World w) => w.id == asset.worldId).firstOrNull;
    if (chosen == null) return;
    runtime.worlds.upsert(chosen.copyWith(coverPath: asset.localPath, updatedAt: runtime.clock.nowUtc()));
    runtime.artService.setReference(
      assetId: asset.id,
      kind: lib.ArtRefKind.worldCover,
      ownerId: chosen.id,
    );
    ref.invalidate(worldsProvider);
    ref.read(dataRevisionProvider.notifier).state++;
    if (mounted) Navigator.of(context).pop();
    _snack(s['art.worldCoverSet']);
  }

  Future<void> _setStoryCoverPath(String path) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = _selectedStory(runtime);
    if (story == null) {
      _snack(s['art.chooseStory']);
      return;
    }
    runtime.stories.update(story.copyWith(coverPath: path, updatedAt: runtime.clock.nowUtc()));
    final lib.ArtAsset? asset = _assetForPath(path);
    if (asset != null) {
      runtime.artService.setReference(
        assetId: asset.id,
        kind: lib.ArtRefKind.storyCover,
        ownerId: story.id,
      );
    }
    ref.invalidate(storiesProvider);
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(s['art.coverSet']);
  }

  Future<void> _setAvatarPath(String path) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = _selectedStory(runtime);
    if (story == null) {
      _snack(s['art.chooseStory']);
      return;
    }
    final List<Character> cast = runtime.worlds.characters(story.worldId);
    if (cast.isEmpty) {
      _snack(s['world.noCharacters']);
      return;
    }
    final Character? chosen = await showDialog<Character>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['art.chooseCharacter']),
        children: <Widget>[
          for (final Character c in cast)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(c),
              child: Row(
                children: <Widget>[
                  ClipOval(
                    child: SizedBox(
                      width: 32,
                      height: 32,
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
    runtime.worlds.upsertCharacter(chosen.copyWith(avatarPath: path));
    final lib.ArtAsset? asset = _assetForPath(path);
    if (asset != null) {
      runtime.artService.setReference(
        assetId: asset.id,
        kind: lib.ArtRefKind.characterAvatar,
        ownerId: chosen.id,
      );
    }
    ref.invalidate(worldsProvider);
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(s['art.avatarSet']);
  }

  Future<void> _setBackground(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<Story> stories = runtime.stories.recent(limit: 200);
    if (stories.isEmpty) {
      _snack(s['art.chooseStory']);
      return;
    }
    final Story? chosen = await showDialog<Story>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['art.chooseStory']),
        children: <Widget>[
          for (final Story story in stories)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(story),
              child: Text(story.title),
            ),
        ],
      ),
    );
    if (chosen == null) return;
    runtime.stories.updateSettings(
      chosen.id,
      chosen.settings.copyWith(chatBackgroundPath: asset.localPath),
    );
    runtime.artService.setReference(
      assetId: asset.id,
      kind: lib.ArtRefKind.chatBackground,
      ownerId: '${chosen.id}:background',
    );
    ref.invalidate(storiesProvider);
    ref.read(dataRevisionProvider.notifier).state++;
    _snack(s['art.backgroundSet']);
  }

  Future<void> _reclassify(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<World> worlds = runtime.worlds.list(limit: 200);
    final String? chosen = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => SimpleDialog(
        title: Text(s['art.moveWorld']),
        children: <Widget>[
          SimpleDialogOption(
            onPressed: () => Navigator.of(context).pop('__none__'),
            child: Text(s['art.unclassified']),
          ),
          for (final World world in worlds)
            SimpleDialogOption(
              onPressed: () => Navigator.of(context).pop(world.id),
              child: Text(world.title),
            ),
        ],
      ),
    );
    if (chosen == null) return;
    runtime.artService.reclassify(
      asset.id,
      worldId: chosen == '__none__' ? null : chosen,
      clearWorld: chosen == '__none__',
    );
    ref.read(dataRevisionProvider.notifier).state++;
    _reloadAssets();
  }

  Future<void> _delete(lib.ArtAsset asset) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<lib.ArtRef> refs = runtime.artService.referencesOf(asset.id);
    final int messageRefs = runtime.art.messageRefCount(asset.localPath);
    final bool referenced = refs.isNotEmpty || messageRefs > 0;
    final String? action = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['art.delete']),
        content: Text(
          referenced
              ? s.t('art.deleteRefs', <String, Object?>{'n': refs.length + messageRefs})
              : s['art.deleteConfirm'],
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop('cancel'),
            child: Text(s['common.cancel']),
          ),
          if (refs.isNotEmpty)
            TextButton(
              onPressed: () => Navigator.of(context).pop('detach'),
              child: Text(s['art.detachOnly']),
            ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(context).pop('delete'),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (action == null || action == 'cancel') return;
    if (action == 'detach') {
      for (final lib.ArtRef ref in refs) {
        runtime.artService.clearReference(ref.kind, ref.ownerId);
      }
      ref.read(dataRevisionProvider.notifier).state++;
      if (!mounted) return;
      Navigator.of(context).pop();
      _reloadAssets();
      _snack(s['art.detached']);
      return;
    }
    await runtime.artService.deleteAsset(asset.id, force: referenced);
    ref.read(dataRevisionProvider.notifier).state++;
    if (!mounted) return;
    Navigator.of(context).pop();
    _reloadAssets();
    _snack(s['art.deleted']);
  }

  lib.ArtAsset? _assetForPath(String path) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<lib.ArtAsset> page = runtime.art.page(const lib.ArtFilter(limit: 500));
    for (final lib.ArtAsset asset in page) {
      if (asset.localPath == path) return asset;
    }
    return null;
  }

  Story? _selectedStory(AppRuntime runtime) {
    final String? id = _storyId;
    if (id != null) return runtime.stories.byId(id);
    return runtime.stories.recent(limit: 1).firstOrNull;
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  String _sourceLabel(AppStrings s, lib.ArtSource source) => switch (source) {
        lib.ArtSource.bundled => s['art.sourceBundled'],
        lib.ArtSource.imported => s['art.sourceImported'],
        lib.ArtSource.generated => s['art.sourceGenerated'],
      };

  String _modeLabel(AppStrings s, lib.ImageMode mode) => switch (mode) {
        lib.ImageMode.text2img => s['image.mode.text2img'],
        lib.ImageMode.img2img => s['image.mode.img2img'],
        lib.ImageMode.characterRef => s['image.mode.characterRef'],
      };

  List<ArtAsset> _parseManifest(Object? decoded) {
    final List<Object?> rawItems;
    if (decoded is List) {
      rawItems = decoded;
    } else if (decoded is Map) {
      final Object? items =
          decoded['items'] ?? decoded['images'] ?? decoded['assets'] ?? decoded['art'];
      rawItems = items is List ? items : const <Object?>[];
    } else {
      return const <ArtAsset>[];
    }

    final List<ArtAsset> out = <ArtAsset>[];
    for (final Object? item in rawItems) {
      if (item is String) {
        if (item.trim().isNotEmpty) out.add(ArtAsset(file: _normalize(item)));
        continue;
      }
      if (item is! Map) continue;
      final Object? file = item['file'] ?? item['path'] ?? item['filename'] ?? item['file_name'];
      if (file is! String || file.trim().isEmpty) continue;
      final Object? title = item['title'] ?? item['name'] ?? item['label'] ?? item['caption'];
      final Object? kind = item['kind'] ?? item['category'] ?? item['type'];
      out.add(ArtAsset(
        file: _normalize(file),
        title: title is String ? title : '',
        kind: kind is String ? kind : 'image',
      ));
    }
    return out;
  }

  String _normalize(String file) {
    final String trimmed = file.trim();
    if (trimmed.startsWith('assets/')) return trimmed;
    return '$kBrandDir/${trimmed.split('/').last}';
  }
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.path,
    required this.label,
    required this.onTap,
    this.missing = false,
    this.subtitle = '',
  });

  final String path;
  final String label;
  final VoidCallback onTap;
  final bool missing;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Expanded(
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                ArtBox(
                  path: missing ? null : path,
                  seed: path,
                  label: label,
                  cacheWidth: 360,
                  borderRadius: BorderRadius.circular(12),
                ),
                if (missing)
                  const Center(
                    child: Icon(Icons.broken_image_outlined, color: Colors.white70),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 4),
          Text(
            label.isEmpty ? subtitle : label,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelSmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

class _SectionHeader extends StatelessWidget {
  const _SectionHeader({required this.title});

  final String title;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
      child: Text(
        title,
        style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: Theme.of(context).colorScheme.primary,
            ),
      ),
    );
  }
}

class _Hint extends StatelessWidget {
  const _Hint({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      child: Text(
        text,
        style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
      ),
    );
  }
}
