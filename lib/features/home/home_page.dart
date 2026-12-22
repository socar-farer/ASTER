import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../core/domain/common.dart' show EntityStatus;
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';
import '../art/art_gallery_page.dart';
import '../import/import_wizard_page.dart';
import '../import/world_info_import.dart';
import 'story_creation.dart';
import 'world_editor_page.dart';

export 'story_creation.dart' show createStory, createStoryWithRuntime, lastCreatedStoryProvider;

/// Story shelf: the only screen most sessions need.
class HomePage extends ConsumerStatefulWidget {
  const HomePage({super.key});

  @override
  ConsumerState<HomePage> createState() => _HomePageState();
}

class _HomePageState extends ConsumerState<HomePage> {
  static const int _pageSize = 30;

  int _limit = _pageSize;
  String? _worldFilter;
  bool _showArchived = false;

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final List<World> worlds = ref.watch(worldsProvider).valueOrNull ?? const <World>[];
    final Map<String, World> worldById = <String, World>{
      for (final World world in worlds) world.id: world,
    };
    final AppRuntime runtime = ref.watch(runtimeProvider);
    final List<Story> stories = _worldFilter == null
        ? runtime.stories.recent(limit: _limit, includeArchived: _showArchived)
        : runtime.stories.forWorld(_worldFilter!, includeArchived: _showArchived, limit: _limit);
    final Map<String, int> counts = runtime.stories.messageCounts(
      stories.map((Story story) => story.id),
    );

    return Scaffold(
      appBar: AppBar(
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Text(s['app.title']),
            Text(
              s['app.tagline'],
              style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: Theme.of(context).colorScheme.onSurfaceVariant,
                  ),
            ),
          ],
        ),
        actions: <Widget>[
          IconButton(
            tooltip: s['workshop.title'],
            icon: const Icon(Icons.auto_fix_high),
            onPressed: () => context.push('/workshop'),
          ),
          IconButton(
            tooltip: s['home.search'],
            icon: const Icon(Icons.search),
            onPressed: () => _openGlobalSearch(context, s),
          ),
          IconButton(
            tooltip: s['art.gallery'],
            icon: const Icon(Icons.palette_outlined),
            onPressed: () {
              final String? first = ref.read(lastCreatedStoryProvider) ??
                  stories.firstOrNull?.id;
              unawaited(openArtGallery(context, storyId: first));
            },
          ),
          IconButton(
            tooltip: s['nav.settings'],
            icon: const Icon(Icons.tune),
            onPressed: () => context.push('/settings'),
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          if (worlds.isNotEmpty)
            _WorldStrip(
              worlds: worlds,
              strings: s,
              selectedId: _worldFilter,
              onOpen: (World world) => _openWorld(context, world),
              onFilter: (World? world) => setState(() {
                _worldFilter = world?.id;
                _limit = _pageSize;
              }),
              onEdit: (World world) => _openWorldEditor(context, world),
              onMenu: (World world) => unawaited(_showWorldMenu(context, ref, world, s)),
            ),
          _ShelfHeader(
            strings: s,
            count: stories.length,
            showArchived: _showArchived,
            worldFilter: _worldFilter == null ? null : worldById[_worldFilter!]?.title,
            onClearFilter: _worldFilter == null
                ? null
                : () => setState(() {
                      _worldFilter = null;
                      _limit = _pageSize;
                    }),
            onToggleArchived: () => setState(() {
              _showArchived = !_showArchived;
              _limit = _pageSize;
            }),
          ),
          Expanded(
            child: stories.isEmpty
                ? _EmptyShelf(
                    strings: s,
                    onCreateWorld: () => _showWorldDialog(context, ref),
                    onCreateStory: () => _createStoryFlow(context, ref, worldId: _worldFilter),
                  )
                : RefreshIndicator(
                    onRefresh: () async {
                      ref.invalidate(storiesProvider);
                      ref.invalidate(worldsProvider);
                      ref.read(dataRevisionProvider.notifier).state++;
                    },
                    child: ListView.builder(
                      padding: const EdgeInsets.only(top: 4, bottom: 96),
                      itemCount: stories.length + 1,
                      itemBuilder: (BuildContext context, int index) {
                        if (index == stories.length) {
                          final bool hasMore = stories.length >= _limit;
                          if (!hasMore) return const SizedBox.shrink();
                          return Padding(
                            padding: const EdgeInsets.all(16),
                            child: Center(
                              child: OutlinedButton(
                                onPressed: () => setState(() => _limit += _pageSize),
                                child: Text(s['home.loadMore']),
                              ),
                            ),
                          );
                        }
                        final Story story = stories[index];
                        return _StoryCard(
                          story: story,
                          messageCount: counts[story.id] ?? 0,
                          branchName: runtime.stories.activeBranch(story)?.name ?? '',
                          coverPath: story.coverPath ?? worldById[story.worldId]?.coverPath,
                          strings: s,
                          onTap: () => context.push('/story/${story.id}'),
                          onMenu: () => unawaited(_showStoryMenu(context, ref, story, s)),
                        );
                      },
                    ),
                  ),
          ),
        ],
      ),
      floatingActionButton: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          FloatingActionButton.small(
            heroTag: 'new-world',
            tooltip: s['home.newWorld'],
            onPressed: () => _showWorldDialog(context, ref),
            child: const Icon(Icons.public),
          ),
          const SizedBox(height: 12),
          FloatingActionButton.extended(
            heroTag: 'new-story',
            onPressed: () => _createStoryFlow(context, ref, worldId: _worldFilter),
            icon: const Icon(Icons.auto_stories),
            label: Text(s['home.newStory']),
          ),
        ],
      ),
    );
  }

  void _openWorld(BuildContext context, World world) {
    unawaited(context.push<void>('/world/${world.id}'));
  }

  Future<void> _createStoryFlow(
    BuildContext context,
    WidgetRef ref, {
    String? worldId,
  }) async {
    final AppStrings s = ref.read(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<World> worlds = runtime.worlds.list(limit: 2000);
    if (worlds.isEmpty) {
      _snack(context, s['home.empty']);
      return;
    }
    final String? id = await showCreateStoryDialog(
      context,
      ref,
      worlds: worlds,
      initialWorldId: worldId ?? _worldFilter,
    );
    if (id == null || !context.mounted) return;
    await context.push<void>('/story/$id');
  }

  void _openGlobalSearch(BuildContext context, AppStrings s) {
    showSearch(
      context: context,
      delegate: _WorldSearchDelegate(ref, s),
    );
  }

  void _snack(BuildContext context, String message) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }
}

class _ShelfHeader extends StatelessWidget {
  const _ShelfHeader({
    required this.strings,
    required this.count,
    required this.showArchived,
    required this.onToggleArchived,
    this.worldFilter,
    this.onClearFilter,
  });

  final AppStrings strings;
  final int count;
  final bool showArchived;
  final VoidCallback onToggleArchived;
  final String? worldFilter;
  final VoidCallback? onClearFilter;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 10, 8, 4),
      child: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              worldFilter == null
                  ? strings.t('home.storyCount', <String, Object?>{'n': count})
                  : strings.t('home.worldStoryCount', <String, Object?>{'name': worldFilter!, 'n': count}),
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          if (onClearFilter != null)
            ActionChip(
              label: Text(strings['home.clearFilter']),
              onPressed: onClearFilter,
            ),
          IconButton(
            tooltip: strings['home.archived'],
            isSelected: showArchived,
            icon: const Icon(Icons.inventory_2_outlined, size: 20),
            selectedIcon: Icon(Icons.inventory_2, size: 20, color: theme.colorScheme.primary),
            onPressed: onToggleArchived,
          ),
        ],
      ),
    );
  }
}

class _StoryCard extends StatelessWidget {
  const _StoryCard({
    required this.story,
    required this.strings,
    required this.onTap,
    required this.onMenu,
    required this.messageCount,
    this.coverPath,
    this.branchName = '',
  });

  final Story story;
  final AppStrings strings;
  final VoidCallback onTap;
  final VoidCallback onMenu;
  final int messageCount;
  final String? coverPath;
  final String branchName;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final String when = story.lastPlayedAt == null
        ? strings['home.unplayed']
        : DateFormat('MM-dd HH:mm').format(story.lastPlayedAt!.toLocal());
    final bool archived = story.status == EntityStatus.archived;
    return Card(
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            AspectRatio(
              aspectRatio: 16 / 9,
              child: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  ArtBox(path: coverPath, seed: story.id, label: story.title),
                  const ArtScrim(top: 0.45, opacity: 0.55),
                  if (archived)
                    Positioned(
                      left: 10,
                      top: 10,
                      child: Chip(
                        label: Text(strings['home.archivedBadge']),
                        visualDensity: VisualDensity.compact,
                      ),
                    ),
                  Positioned(
                    right: 4,
                    top: 4,
                    child: IconButton.filledTonal(
                      tooltip: strings['home.more'],
                      icon: const Icon(Icons.more_horiz, size: 20),
                      onPressed: onMenu,
                    ),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: Text(
                          story.title,
                          style: Theme.of(context).textTheme.titleMedium?.copyWith(
                                fontWeight: FontWeight.w600,
                              ),
                        ),
                      ),
                      Text(
                        when,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                    ],
                  ),
                  if (story.synopsis.isNotEmpty) ...<Widget>[
                    const SizedBox(height: 6),
                    Text(
                      story.synopsis,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.bodySmall?.copyWith(
                            color: scheme.onSurfaceVariant,
                          ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Row(
                    children: <Widget>[
                      Icon(Icons.forum_outlined, size: 14, color: scheme.primary),
                      const SizedBox(width: 4),
                      Text(
                        strings.t('home.messages', <String, Object?>{'n': messageCount}),
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                              color: scheme.onSurfaceVariant,
                            ),
                      ),
                      if (branchName.isNotEmpty) ...<Widget>[
                        const SizedBox(width: 10),
                        Icon(Icons.account_tree_outlined, size: 14, color: scheme.primary),
                        const SizedBox(width: 4),
                        Flexible(
                          child: Text(
                            branchName,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Horizontal shelf of worlds. Tapping opens the world hub; the trailing menu
/// holds edit/import/delete so those actions no longer require a long press.
class _WorldStrip extends StatelessWidget {
  const _WorldStrip({
    required this.worlds,
    required this.strings,
    required this.onOpen,
    required this.onFilter,
    required this.onEdit,
    required this.onMenu,
    this.selectedId,
  });

  final List<World> worlds;
  final AppStrings strings;
  final ValueChanged<World> onOpen;
  final ValueChanged<World?> onFilter;
  final ValueChanged<World> onEdit;
  final ValueChanged<World> onMenu;
  final String? selectedId;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.only(left: 4, bottom: 6),
            child: Row(
              children: <Widget>[
                Text(
                  strings['home.worlds'],
                  style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const Spacer(),
                if (selectedId != null)
                  TextButton(
                    onPressed: () => onFilter(null),
                    child: Text(strings['home.showAllWorlds']),
                  ),
              ],
            ),
          ),
          SizedBox(
            height: 108,
            child: ListView.separated(
              scrollDirection: Axis.horizontal,
              itemCount: worlds.length,
              separatorBuilder: (BuildContext context, int index) => const SizedBox(width: 10),
              itemBuilder: (BuildContext context, int index) => _WorldCoverCard(
                world: worlds[index],
                strings: strings,
                selected: worlds[index].id == selectedId,
                onOpen: () => onOpen(worlds[index]),
                onFilter: () => onFilter(worlds[index]),
                onEdit: () => onEdit(worlds[index]),
                onMenu: () => onMenu(worlds[index]),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _WorldCoverCard extends StatelessWidget {
  const _WorldCoverCard({
    required this.world,
    required this.strings,
    required this.onOpen,
    required this.onFilter,
    required this.onEdit,
    required this.onMenu,
    this.selected = false,
  });

  final World world;
  final AppStrings strings;
  final VoidCallback onOpen;
  final VoidCallback onFilter;
  final VoidCallback onEdit;
  final VoidCallback onMenu;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    return AspectRatio(
      aspectRatio: 16 / 9,
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Material(
          color: theme.colorScheme.surfaceContainerHigh,
          child: InkWell(
            onTap: onOpen,
            onLongPress: onMenu,
            child: Stack(
              fit: StackFit.expand,
              children: <Widget>[
                ArtBox(path: world.coverPath, seed: world.id, label: world.title),
                const ArtScrim(top: 0.4, opacity: 0.85),
                if (selected)
                  Container(
                    decoration: BoxDecoration(
                      border: Border.all(color: theme.colorScheme.primary, width: 2.5),
                      borderRadius: BorderRadius.circular(12),
                    ),
                  ),
                Positioned(
                  right: 0,
                  top: 0,
                  child: PopupMenuButton<String>(
                    tooltip: strings['world.edit'],
                    icon: const Icon(Icons.more_vert, size: 18, color: Colors.white),
                    onSelected: (String value) {
                      switch (value) {
                        case 'filter':
                          onFilter();
                        case 'edit':
                          onEdit();
                        case 'menu':
                          onMenu();
                      }
                    },
                    itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                      PopupMenuItem<String>(
                        value: 'filter',
                        child: Text(strings['home.filterWorld']),
                      ),
                      PopupMenuItem<String>(value: 'edit', child: Text(strings['world.edit'])),
                      PopupMenuItem<String>(value: 'menu', child: Text(strings['home.more'])),
                    ],
                  ),
                ),
                Positioned(
                  left: 10,
                  right: 10,
                  bottom: 8,
                  child: Text(
                    world.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: Colors.white,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

void _openWorldEditor(BuildContext context, World world) {
  unawaited(Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => WorldEditorPage(worldId: world.id),
    ),
  ));
}

Future<void> _showWorldMenu(
  BuildContext context,
  WidgetRef ref,
  World world,
  AppStrings s,
) async {
  final String? action = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (BuildContext sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListTile(
            leading: const Icon(Icons.public),
            title: Text(world.title),
            subtitle: Text(s['world.edit']),
            onTap: () => Navigator.of(sheet).pop('hub'),
          ),
          const Divider(height: 1),
          ListTile(
            leading: const Icon(Icons.edit_outlined),
            title: Text(s['world.edit']),
            onTap: () => Navigator.of(sheet).pop('edit'),
          ),
          ListTile(
            leading: const Icon(Icons.badge_outlined),
            title: Text(s['play.importCard']),
            onTap: () => Navigator.of(sheet).pop('card'),
          ),
          ListTile(
            leading: const Icon(Icons.menu_book_outlined),
            title: Text(s['play.importWorldInfo']),
            onTap: () => Navigator.of(sheet).pop('book'),
          ),
          ListTile(
            leading: Icon(world.status == EntityStatus.archived
                ? Icons.unarchive_outlined
                : Icons.archive_outlined),
            title: Text(world.status == EntityStatus.archived
                ? s['world.unarchive']
                : s['world.archive']),
            onTap: () => Navigator.of(sheet).pop('archive'),
          ),
          const Divider(height: 1),
          ListTile(
            leading: Icon(Icons.delete_outline, color: Theme.of(sheet).colorScheme.error),
            title: Text(
              s['world.delete'],
              style: TextStyle(color: Theme.of(sheet).colorScheme.error),
            ),
            onTap: () => Navigator.of(sheet).pop('delete'),
          ),
        ],
      ),
    ),
  );
  if (!context.mounted || action == null) return;
  switch (action) {
    case 'hub':
      unawaited(context.push<void>('/world/${world.id}'));
    case 'edit':
      _openWorldEditor(context, world);
    case 'card':
      await openImportWizard(context, worldId: world.id);
    case 'book':
      await importWorldInfo(context, worldId: world.id);
    case 'archive':
      ref.read(runtimeProvider).worlds.upsert(world.copyWith(
            status: world.status == EntityStatus.archived
                ? EntityStatus.active
                : EntityStatus.archived,
            updatedAt: ref.read(runtimeProvider).clock.nowUtc(),
          ));
      ref.invalidate(worldsProvider);
      ref.read(dataRevisionProvider.notifier).state++;
    case 'delete':
      await _deleteWorld(context, ref, world, s);
  }
}

Future<void> _showStoryMenu(
  BuildContext context,
  WidgetRef ref,
  Story story,
  AppStrings s,
) async {
  final Story? current = ref.read(runtimeProvider).stories.byId(story.id);
  if (current == null) return;
  final bool archived = current.status == EntityStatus.archived;
  final String? action = await showModalBottomSheet<String>(
    context: context,
    showDragHandle: true,
    builder: (BuildContext sheet) => SafeArea(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          ListTile(
            leading: const Icon(Icons.auto_stories),
            title: Text(story.title),
            subtitle: Text(s['story.menuHint']),
          ),
          const Divider(height: 1),
          ListTile(
            leading: Icon(archived ? Icons.unarchive_outlined : Icons.archive_outlined),
            title: Text(archived ? s['story.unarchive'] : s['story.archive']),
            onTap: () => Navigator.of(sheet).pop('archive'),
          ),
          ListTile(
            leading: Icon(Icons.delete_outline, color: Theme.of(sheet).colorScheme.error),
            title: Text(
              s['story.delete'],
              style: TextStyle(color: Theme.of(sheet).colorScheme.error),
            ),
            onTap: () => Navigator.of(sheet).pop('delete'),
          ),
        ],
      ),
    ),
  );
  if (!context.mounted || action == null) return;
  switch (action) {
    case 'archive':
      ref.read(runtimeProvider).stories.archive(story.id, archived: !archived);
      ref.invalidate(storiesProvider);
      ref.read(dataRevisionProvider.notifier).state++;
    case 'delete':
      await _deleteStory(context, ref, story, s);
  }
}

Future<void> _deleteWorld(
  BuildContext context,
  WidgetRef ref,
  World world,
  AppStrings s,
) async {
  final int stories = ref.read(runtimeProvider).worlds.storyCount(world.id);
  final bool ok = await _confirmDelete(
    context,
    s,
    title: s['world.delete'],
    message: stories > 0
        ? s.t('world.deleteConfirmStories', <String, Object?>{'name': world.title, 'n': stories})
        : s.t('world.deleteConfirm', <String, Object?>{'name': world.title}),
  );
  if (!ok || !context.mounted) return;
  ref.read(runtimeProvider).worlds.deleteCascade(world.id);
  ref.invalidate(worldsProvider);
  ref.invalidate(storiesProvider);
  ref.read(dataRevisionProvider.notifier).state++;
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s['world.deleted'])));
  }
}

Future<void> _deleteStory(
  BuildContext context,
  WidgetRef ref,
  Story story,
  AppStrings s,
) async {
  final bool ok = await _confirmDelete(
    context,
    s,
    title: s['story.delete'],
    message: s.t('story.deleteConfirm', <String, Object?>{'name': story.title}),
  );
  if (!ok || !context.mounted) return;
  ref.read(runtimeProvider).stories.deleteCascade(story.id);
  if (ref.read(lastCreatedStoryProvider) == story.id) {
    ref.read(lastCreatedStoryProvider.notifier).state = null;
  }
  ref.invalidate(storiesProvider);
  ref.invalidate(worldsProvider);
  ref.read(dataRevisionProvider.notifier).state++;
  if (context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s['story.deleted'])));
  }
}

Future<bool> _confirmDelete(
  BuildContext context,
  AppStrings s, {
  required String title,
  required String message,
}) async {
  final ColorScheme scheme = Theme.of(context).colorScheme;
  final bool? ok = await showDialog<bool>(
    context: context,
    builder: (BuildContext dialog) => AlertDialog(
      title: Text(title),
      content: Text(message),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(dialog).pop(false),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: scheme.error,
            foregroundColor: scheme.onError,
          ),
          onPressed: () => Navigator.of(dialog).pop(true),
          child: Text(s['common.delete']),
        ),
      ],
    ),
  );
  return ok == true;
}

/// Create-story dialog shared by the shelf and the world hub. Returns the new
/// story id only when the story really exists, so no caller can navigate to
/// `/story/null`.
Future<String?> showCreateStoryDialog(
  BuildContext context,
  WidgetRef ref, {
  required List<World> worlds,
  String? initialWorldId,
}) async {
  final AppStrings s = ref.read(stringsProvider);
  if (worlds.isEmpty) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s['home.empty'])));
    return null;
  }
  final TextEditingController title = TextEditingController(text: s['home.newStory']);
  final TextEditingController synopsis = TextEditingController();
  String worldId = initialWorldId ?? worlds.first.id;
  if (!worlds.any((World w) => w.id == worldId)) worldId = worlds.first.id;

  final bool? created = await showDialog<bool>(
    context: context,
    builder: (BuildContext context) => StatefulBuilder(
      builder: (BuildContext context, StateSetter setState) => AlertDialog(
        title: Text(s['home.newStory']),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: title,
                decoration: InputDecoration(labelText: s['story.title']),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: worldId,
                decoration: InputDecoration(labelText: s['story.world']),
                items: worlds
                    .map((World w) => DropdownMenuItem<String>(value: w.id, child: Text(w.title)))
                    .toList(growable: false),
                onChanged: (String? v) => setState(() => worldId = v ?? worldId),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: synopsis,
                maxLines: 2,
                decoration: InputDecoration(labelText: s['world.premise']),
              ),
              if (ref.read(runtimeProvider).worlds.byId(worldId)?.outline.isNotEmpty == true) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  s['story.outlineTemplateHint'],
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ],
              if (ref.read(runtimeProvider).worlds.personas(worldId).isEmpty) ...<Widget>[
                const SizedBox(height: 10),
                Text(
                  s['home.noPersonaHint'],
                  style: Theme.of(context).textTheme.labelSmall,
                ),
              ],
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['story.create']),
          ),
        ],
      ),
    ),
  );

  if (created != true) return null;
  final String? id = await createStory(
    ref,
    worldId: worldId,
    title: title.text.trim().isEmpty ? s['home.newStory'] : title.text.trim(),
    synopsis: synopsis.text.trim(),
  );
  if (id == null && context.mounted) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(s['error.notConfigured'])));
  }
  return id;
}

Future<void> _showWorldDialog(BuildContext context, WidgetRef ref) async {
  final AppStrings s = ref.read(stringsProvider);
  final TextEditingController title = TextEditingController(text: s['home.newWorld']);
  final TextEditingController premise = TextEditingController();
  final TextEditingController setting = TextEditingController();
  final TextEditingController rules = TextEditingController();
  final TextEditingController tone = TextEditingController();
  final TextEditingController personaName = TextEditingController(text: '我');

  final bool? created = await showDialog<bool>(
    context: context,
    builder: (BuildContext context) => AlertDialog(
      title: Text(s['home.newWorld']),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            TextField(controller: title, decoration: InputDecoration(labelText: s['world.title'])),
            const SizedBox(height: 10),
            TextField(controller: premise, maxLines: 2, decoration: InputDecoration(labelText: s['world.premise'])),
            const SizedBox(height: 10),
            TextField(controller: setting, maxLines: 2, decoration: InputDecoration(labelText: s['world.setting'])),
            const SizedBox(height: 10),
            TextField(controller: rules, maxLines: 2, decoration: InputDecoration(labelText: s['world.rules'])),
            const SizedBox(height: 10),
            TextField(controller: tone, decoration: InputDecoration(labelText: s['world.tone'])),
            const SizedBox(height: 10),
            TextField(controller: personaName, decoration: InputDecoration(labelText: s['world.persona'])),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: Text(s['world.save']),
        ),
      ],
    ),
  );

  if (created != true) return;
  final AppRuntime runtime = ref.read(runtimeProvider);
  final DateTime now = runtime.clock.nowUtc();
  final String worldId = runtime.newId();
  runtime.worlds.upsert(World(
    id: worldId,
    title: title.text.trim().isEmpty ? s['home.newWorld'] : title.text.trim(),
    premise: premise.text.trim(),
    setting: setting.text.trim(),
    rules: rules.text.trim(),
    tone: tone.text.trim(),
    createdAt: now,
    updatedAt: now,
  ));
  runtime.worlds.upsertPersona(Persona(
    id: runtime.newId(),
    worldId: worldId,
    name: personaName.text.trim().isEmpty ? '我' : personaName.text.trim(),
  ));
  ref.invalidate(worldsProvider);
  ref.read(dataRevisionProvider.notifier).state++;
}

class _EmptyShelf extends StatelessWidget {
  const _EmptyShelf({
    required this.strings,
    required this.onCreateWorld,
    required this.onCreateStory,
  });

  final AppStrings strings;
  final VoidCallback onCreateWorld;
  final VoidCallback onCreateStory;

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 32),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: <Widget>[
            Icon(Icons.auto_stories_outlined,
                size: 56, color: Theme.of(context).colorScheme.primary),
            const SizedBox(height: 16),
            Text(
              strings['home.empty'],
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyMedium,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: onCreateWorld,
              icon: const Icon(Icons.public),
              label: Text(strings['home.newWorld']),
            ),
            const SizedBox(height: 8),
            TextButton.icon(
              onPressed: onCreateStory,
              icon: const Icon(Icons.auto_stories),
              label: Text(strings['home.newStory']),
            ),
          ],
        ),
      ),
    );
  }
}

class _WorldSearchDelegate extends SearchDelegate<String?> {
  _WorldSearchDelegate(this.ref, this.s) : super(searchFieldLabel: s['home.search']);

  final WidgetRef ref;
  final AppStrings s;

  @override
  List<Widget>? buildActions(BuildContext context) => <Widget>[
        if (query.isNotEmpty)
          IconButton(icon: const Icon(Icons.clear), onPressed: () => query = ''),
      ];

  @override
  Widget? buildLeading(BuildContext context) => IconButton(
        icon: const Icon(Icons.arrow_back),
        onPressed: () => close(context, null),
      );

  @override
  Widget buildResults(BuildContext context) => _results(context);

  @override
  Widget buildSuggestions(BuildContext context) => _results(context);

  Widget _results(BuildContext context) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final String q = query.trim();
    if (q.isEmpty) {
      return Center(child: Text(s['home.searchHint']));
    }
    final List<World> worlds = runtime.worlds.list(limit: 2000);
    final List<Map<String, Object?>> hits = <Map<String, Object?>>[];
    for (final World world in worlds) {
      for (final WorldMessageHit hit in runtime.worlds.searchMessages(world.id, q, limit: 20)) {
        hits.add(<String, Object?>{
          'world': world,
          'hit': hit,
        });
      }
    }
    if (hits.isEmpty) return Center(child: Text(s['home.noResults']));
    return ListView.builder(
      itemCount: hits.length,
      itemBuilder: (BuildContext context, int index) {
        final World world = hits[index]['world']! as World;
        final WorldMessageHit hit = hits[index]['hit']! as WorldMessageHit;
        return ListTile(
          title: Text(hit.content, maxLines: 2, overflow: TextOverflow.ellipsis),
          subtitle: Text('${world.title} · ${hit.storyTitle} · ${hit.branchName} · #${hit.seq}'),
          onTap: () {
            close(context, null);
            context.push<void>('/story/${hit.storyId}?seq=${hit.seq}');
          },
        );
      },
    );
  }
}
