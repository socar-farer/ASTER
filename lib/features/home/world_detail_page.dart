// World hub: the world is a navigation centre, not just an editor entry.
//
// Four areas — overview, stories, cast and art — all read the real tables:
// `StoryDao.forWorld`, `WorldDao.characters` and `ArtAssetDao.forWorld`. Story
// cards show a real message count (one aggregate query) and the current branch,
// and every action that used to need a long press is a visible button.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';

import '../../app/providers.dart';
import '../../core/domain/asset.dart';
import '../../core/domain/common.dart' show EntityStatus;
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import '../art/art.dart' show ArtBox, ArtScrim;
import '../art/art_gallery_page.dart';
import '../import/import_wizard_page.dart';
import '../play/lore_editor.dart';
import 'character_card_page.dart';
import 'home_page.dart' show showCreateStoryDialog;
import 'world_editor_page.dart';

Future<void> openWorldDetail(BuildContext context, String worldId) {
  return Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => WorldDetailPage(worldId: worldId),
    ),
  );
}

class WorldDetailPage extends ConsumerStatefulWidget {
  const WorldDetailPage({super.key, required this.worldId});

  final String worldId;

  @override
  ConsumerState<WorldDetailPage> createState() => _WorldDetailPageState();
}

class _WorldDetailPageState extends ConsumerState<WorldDetailPage> with SingleTickerProviderStateMixin {
  late final TabController _tabs = TabController(length: 4, vsync: this);
  String _storyQuery = '';
  bool _showArchived = false;
  int _storyLimit = 40;
  final List<String> _visibleStoryIds = <String>[];

  @override
  void dispose() {
    _tabs.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final World? world = runtime.worlds.byId(widget.worldId);
    if (world == null) {
      return Scaffold(
        appBar: AppBar(),
        body: Center(child: Text(s['world.deleted'])),
      );
    }
    final List<Story> stories = runtime.stories
        .forWorld(widget.worldId, includeArchived: _showArchived, limit: _storyLimit)
        .where((Story e) =>
            _storyQuery.trim().isEmpty ||
            e.title.toLowerCase().contains(_storyQuery.trim().toLowerCase()) ||
            e.synopsis.toLowerCase().contains(_storyQuery.trim().toLowerCase()))
        .toList(growable: false);
    final List<Character> cast = runtime.worlds.characters(widget.worldId);
    final Map<String, int> counts =
        runtime.stories.messageCounts(stories.map((Story e) => e.id));
    final List<ArtAsset> art =
        runtime.art.forWorld(widget.worldId, limit: 12).where((ArtAsset e) => !e.missing).toList();
    _visibleStoryIds
      ..clear()
      ..addAll(stories.map((Story e) => e.id));

    return Scaffold(
      body: NestedScrollView(
        headerSliverBuilder: (BuildContext context, bool innerBoxIsScrolled) => <Widget>[
          SliverAppBar(
            pinned: true,
            expandedHeight: 190,
            actions: <Widget>[
              IconButton(
                tooltip: s['world.searchMessages'],
                icon: const Icon(Icons.search),
                onPressed: () => Navigator.of(context).push<void>(
                  MaterialPageRoute<void>(
                    builder: (BuildContext context) => WorldSearchPage(world: world),
                  ),
                ),
              ),
              IconButton(
                tooltip: s['world.edit'],
                icon: const Icon(Icons.edit_outlined),
                onPressed: () => _openEditor(context, world),
              ),
              PopupMenuButton<String>(
                tooltip: s['home.more'],
                onSelected: (String value) {
                  switch (value) {
                    case 'card':
                      unawaited(openImportWizard(context, worldId: world.id));
                    case 'lore':
                      unawaited(showLoreEditor(context, worldId: world.id));
                    case 'delete':
                      unawaited(_deleteWorld(context, world, s));
                  }
                },
                itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                  PopupMenuItem<String>(
                    value: 'lore',
                    child: Text(s['lore.open']),
                  ),
                  PopupMenuItem<String>(
                    value: 'card',
                    child: Text(s['play.importCard']),
                  ),
                  PopupMenuItem<String>(
                    value: 'delete',
                    child: Text(
                      s['world.delete'],
                      style: TextStyle(color: Theme.of(context).colorScheme.error),
                    ),
                  ),
                ],
              ),
            ],
            flexibleSpace: FlexibleSpaceBar(
              background: Stack(
                fit: StackFit.expand,
                children: <Widget>[
                  ArtBox(path: world.coverPath, seed: world.id, label: world.title),
                  const ArtScrim(top: 0.25, opacity: 0.8),
                  Positioned(
                    left: 16,
                    right: 16,
                    bottom: 16,
                    child: Text(
                      world.title,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: Theme.of(context).textTheme.headlineSmall?.copyWith(
                            color: Colors.white,
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ),
                ],
              ),
            ),
            bottom: TabBar(
              controller: _tabs,
              isScrollable: true,
              tabAlignment: TabAlignment.start,
              tabs: <Widget>[
                Tab(text: s['world.tab.overview']),
                Tab(text: s['world.tab.stories']),
                Tab(text: s['world.tab.cast']),
                Tab(text: s['world.tab.art']),
              ],
            ),
          ),
        ],
        body: TabBarView(
          controller: _tabs,
          children: <Widget>[
            _overview(context, s, world, stories, counts, cast, art),
            _stories(context, s, world, stories, counts),
            _cast(context, s, world, cast),
            _art(context, s, world, art),
          ],
        ),
      ),
    );
  }

  void _openEditor(BuildContext context, World world) {
    unawaited(Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (BuildContext context) => WorldEditorPage(worldId: world.id),
      ),
    ));
  }

  Widget _overview(
    BuildContext context,
    AppStrings s,
    World world,
    List<Story> stories,
    Map<String, int> counts,
    List<Character> cast,
    List<ArtAsset> art,
  ) {
    final ThemeData theme = Theme.of(context);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? recent = stories.isEmpty ? null : stories.first;
    return ListView(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 32),
      children: <Widget>[
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: <Widget>[
            _Stat(label: s['world.stat.stories'], value: '${runtime.worlds.storyCount(world.id)}'),
            _Stat(label: s['world.stat.cast'], value: '${cast.length}'),
            _Stat(label: s['world.stat.art'], value: '${runtime.art.count(ArtFilter(worldId: world.id))}'),
            _Stat(
              label: s['world.stat.messages'],
              value: '${counts.values.fold<int>(0, (int a, int b) => a + b)}',
            ),
          ],
        ),
        const SizedBox(height: 16),
        Row(
          children: <Widget>[
            Expanded(
              child: FilledButton.icon(
                onPressed: recent == null ? null : () => context.push<void>('/story/${recent.id}'),
                icon: const Icon(Icons.play_arrow),
                label: Text(s['world.continueRecent']),
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: OutlinedButton.icon(
                onPressed: () => _newStory(context, s, world),
                icon: const Icon(Icons.add),
                label: Text(s['world.newStoryHere']),
              ),
            ),
          ],
        ),
        const SizedBox(height: 20),
        if (world.premise.isNotEmpty)
          _Section(title: s['world.premise'], body: world.premise),
        if (world.setting.isNotEmpty)
          _Section(title: s['world.setting'], body: world.setting),
        if (world.rules.isNotEmpty)
          _Section(title: s['world.rules'], body: world.rules),
        if (world.tone.isNotEmpty)
          _Section(title: s['world.tone'], body: world.tone),
        if (world.outline.isNotEmpty)
          _Section(
            title: s['world.outline'],
            body: '${world.outline}\n\n${s['play.outlineWorldHint']}',
          ),
        if (runtime.worlds.worldview(world.id) case final worldview?)
          InkWell(
            borderRadius: BorderRadius.circular(8),
            onTap: () => unawaited(showLoreEditor(context, worldId: world.id)),
            child: _Section(
              title: s['world.worldview'],
              body: worldview.content.trim().isEmpty
                  ? s['world.worldviewEmpty']
                  : worldview.content,
            ),
          )
        else
          Align(
            alignment: Alignment.centerLeft,
            child: TextButton.icon(
              onPressed: () => unawaited(showLoreEditor(context, worldId: world.id)),
              icon: const Icon(Icons.auto_stories_outlined, size: 18),
              label: Text(s['world.worldviewEmpty']),
            ),
          ),
        if (world.premise.isEmpty &&
            world.setting.isEmpty &&
            world.rules.isEmpty &&
            world.outline.isEmpty &&
            runtime.worlds.worldview(world.id) == null)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 8),
            child: Text(
              s['world.emptyOverview'],
              style: theme.textTheme.bodySmall?.copyWith(color: theme.colorScheme.onSurfaceVariant),
            ),
          ),
      ],
    );
  }

  Widget _stories(
    BuildContext context,
    AppStrings s,
    World world,
    List<Story> stories,
    Map<String, int> counts,
  ) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    return Column(
      children: <Widget>[
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
          child: Row(
            children: <Widget>[
              Expanded(
                child: TextField(
                  decoration: InputDecoration(
                    prefixIcon: const Icon(Icons.search, size: 18),
                    hintText: s['world.searchStories'],
                  ),
                  onChanged: (String value) => setState(() => _storyQuery = value),
                ),
              ),
              IconButton(
                tooltip: s['home.archived'],
                isSelected: _showArchived,
                icon: const Icon(Icons.inventory_2_outlined, size: 20),
                selectedIcon: Icon(Icons.inventory_2, size: 20),
                onPressed: () => setState(() => _showArchived = !_showArchived),
              ),
            ],
          ),
        ),
        Expanded(
          child: stories.isEmpty
              ? Center(child: Text(s['world.noStories']))
              : ListView.builder(
                  padding: const EdgeInsets.only(bottom: 24),
                  itemCount: stories.length + (stories.length >= _storyLimit ? 1 : 0),
                  itemBuilder: (BuildContext context, int index) {
                    if (index == stories.length) {
                      return Padding(
                        padding: const EdgeInsets.all(16),
                        child: Center(
                          child: OutlinedButton(
                            onPressed: () => setState(() => _storyLimit += 40),
                            child: Text(s['home.loadMore']),
                          ),
                        ),
                      );
                    }
                    final Story story = stories[index];
                    final Story? current = runtime.stories.byId(story.id);
                    final bool archived = current?.status == EntityStatus.archived;
                    final String branch = current == null
                        ? ''
                        : (runtime.stories.activeBranch(current)?.name ?? '');
                    return Card(
                      child: ListTile(
                        leading: ClipRRect(
                          borderRadius: BorderRadius.circular(8),
                          child: SizedBox(
                            width: 56,
                            height: 56,
                            child: ArtBox(
                              path: story.coverPath ?? world.coverPath,
                              seed: story.id,
                              label: story.title,
                            ),
                          ),
                        ),
                        title: Row(
                          children: <Widget>[
                            Flexible(
                              child: Text(
                                story.title,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (archived) ...<Widget>[
                              const SizedBox(width: 6),
                              Chip(
                                label: Text(s['home.archivedBadge']),
                                visualDensity: VisualDensity.compact,
                              ),
                            ],
                          ],
                        ),
                        subtitle: Text(<String>[
                          story.synopsis.isEmpty ? s['world.noSynopsis'] : story.synopsis,
                          '${s.t('home.messages', <String, Object?>{'n': counts[story.id] ?? 0})}'
                              '${branch.isEmpty ? '' : ' · $branch'}',
                          story.lastPlayedAt == null
                              ? s['home.unplayed']
                              : DateFormat('MM-dd HH:mm').format(story.lastPlayedAt!.toLocal()),
                        ].join('\n'), maxLines: 3),
                        isThreeLine: true,
                        trailing: PopupMenuButton<String>(
                          tooltip: s['home.more'],
                          onSelected: (String value) {
                            switch (value) {
                              case 'archive':
                                runtime.stories.archive(story.id, archived: !archived);
                                ref.read(dataRevisionProvider.notifier).state++;
                              case 'delete':
                                unawaited(_deleteStory(context, story, s));
                            }
                          },
                          itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                            PopupMenuItem<String>(
                              value: 'archive',
                              child: Text(archived ? s['story.unarchive'] : s['story.archive']),
                            ),
                            PopupMenuItem<String>(
                              value: 'delete',
                              child: Text(s['story.delete']),
                            ),
                          ],
                        ),
                        onTap: () => context.push<void>('/story/${story.id}'),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _cast(BuildContext context, AppStrings s, World world, List<Character> cast) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                s.t('world.castCount', <String, Object?>{'n': cast.length}),
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
            TextButton.icon(
              onPressed: () => _openEditor(context, world),
              icon: const Icon(Icons.group_add_outlined, size: 18),
              label: Text(s['world.editCast']),
            ),
          ],
        ),
        for (final Character character in cast)
          Card(
            child: ListTile(
              leading: ClipOval(
                child: SizedBox(
                  width: 46,
                  height: 46,
                  child: ArtBox(path: character.avatarPath, seed: character.id, label: character.name),
                ),
              ),
              title: Text(character.name),
              subtitle: Text(<String>[
                character.role,
                s.t('world.importanceShort', <String, Object?>{'n': character.importance}),
                if (character.aliases.isNotEmpty) character.aliases.take(3).join(' / '),
                character.identityId == null ? '' : s['world.linkedIdentity'],
                s.t('world.sharedFacts', <String, Object?>{
                  'n': runtime.memory.sharedCount(character.memoryKey),
                }),
              ].where((String e) => e.isNotEmpty).join(' · ')),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (BuildContext context) => CharacterCardPage(
                    worldId: world.id,
                    characterId: character.id,
                  ),
                ),
              ),
            ),
          ),
        if (cast.isEmpty) Center(child: Text(s['world.noCharacters'])),
      ],
    );
  }

  Widget _art(BuildContext context, AppStrings s, World world, List<ArtAsset> art) {
    return ListView(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 32),
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(
              child: Text(
                s.t('world.artCount', <String, Object?>{'n': art.length}),
                style: Theme.of(context).textTheme.labelMedium,
              ),
            ),
            TextButton.icon(
              onPressed: () => openArtGallery(context, storyId: _visibleStoryIds.firstOrNull),
              icon: const Icon(Icons.open_in_new, size: 18),
              label: Text(s['art.gallery']),
            ),
          ],
        ),
        if (art.isEmpty)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 24),
            child: Center(child: Text(s['art.empty'])),
          )
        else
          GridView.builder(
            shrinkWrap: true,
            physics: const NeverScrollableScrollPhysics(),
            gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
              maxCrossAxisExtent: 160,
              mainAxisSpacing: 8,
              crossAxisSpacing: 8,
              childAspectRatio: 0.9,
            ),
            itemCount: art.length,
            itemBuilder: (BuildContext context, int index) => InkWell(
              onTap: () => openArtGallery(context, storyId: _visibleStoryIds.firstOrNull),
              borderRadius: BorderRadius.circular(10),
              child: ArtBox(
                path: art[index].localPath,
                seed: art[index].id,
                label: art[index].label,
                borderRadius: BorderRadius.circular(10),
              ),
            ),
          ),
      ],
    );
  }

  Future<void> _newStory(BuildContext context, AppStrings s, World world) async {
    final String? id = await showCreateStoryDialog(
      context,
      ref,
      worlds: <World>[world],
      initialWorldId: world.id,
    );
    if (id != null && context.mounted) {
      await context.push<void>('/story/$id');
    }
  }

  Future<void> _deleteStory(BuildContext context, Story story, AppStrings s) async {
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['story.delete']),
        content: Text(s.t('story.deleteConfirm', <String, Object?>{'name': story.title})),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.stories.deleteCascade(story.id);
    ref.read(dataRevisionProvider.notifier).state++;
    ref.invalidate(storiesProvider);
  }

  Future<void> _deleteWorld(BuildContext context, World world, AppStrings s) async {
    final int stories = ref.read(runtimeProvider).worlds.storyCount(world.id);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['world.delete']),
        content: Text(
          stories > 0
              ? s.t('world.deleteConfirmStories', <String, Object?>{'name': world.title, 'n': stories})
              : s.t('world.deleteConfirm', <String, Object?>{'name': world.title}),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true) return;
    ref.read(runtimeProvider).worlds.deleteCascade(world.id);
    ref.invalidate(worldsProvider);
    ref.invalidate(storiesProvider);
    ref.read(dataRevisionProvider.notifier).state++;
    if (context.mounted) Navigator.of(context).pop();
  }
}

/// Search across every story in a world; tapping a hit opens that story at the
/// message and the reader can return to the live tail with one tap.
class WorldSearchPage extends ConsumerStatefulWidget {
  const WorldSearchPage({super.key, required this.world});

  final World world;

  @override
  ConsumerState<WorldSearchPage> createState() => _WorldSearchPageState();
}

class _WorldSearchPageState extends ConsumerState<WorldSearchPage> {
  String _query = '';
  List<WorldMessageHit> _hits = const <WorldMessageHit>[];

  void _search(String value) {
    setState(() {
      _query = value;
      _hits = ref
          .read(runtimeProvider)
          .worlds
          .searchMessages(widget.world.id, value, limit: 80);
    });
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<Character> cast = runtime.worlds.characters(widget.world.id);
    final Map<String, Character> byId = <String, Character>{
      for (final Character c in cast) c.id: c,
    };
    return Scaffold(
      appBar: AppBar(
        title: Text(s.t('world.searchIn', <String, Object?>{'name': widget.world.title})),
      ),
      body: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.all(12),
            child: TextField(
              autofocus: true,
              decoration: InputDecoration(
                prefixIcon: const Icon(Icons.search, size: 18),
                hintText: s['world.searchHint'],
              ),
              onChanged: _search,
            ),
          ),
          if (_query.trim().isEmpty)
            Expanded(child: Center(child: Text(s['world.searchHint'])))
          else if (_hits.isEmpty)
            Expanded(child: Center(child: Text(s['home.noResults'])))
          else
            Expanded(
              child: ListView.separated(
                itemCount: _hits.length,
                separatorBuilder: (BuildContext context, int index) => const Divider(height: 1),
                itemBuilder: (BuildContext context, int index) {
                  final WorldMessageHit hit = _hits[index];
                  final String speaker = hit.role == 'user'
                      ? s['world.you']
                      : (hit.characterId == null
                          ? s['world.narrator']
                          : byId[hit.characterId]?.name ?? s['world.narrator']);
                  return ListTile(
                    title: Text(
                      hit.content,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      '${hit.storyTitle} · ${hit.branchName} · $speaker · '
                      '${DateFormat('MM-dd HH:mm').format(hit.createdAt.toLocal())} · #${hit.seq}',
                    ),
                    onTap: () {
                      Navigator.of(context).pop();
                      context.push<void>('/story/${hit.storyId}?seq=${hit.seq}');
                    },
                  );
                },
              ),
            ),
        ],
      ),
    );
  }
}

class _Stat extends StatelessWidget {
  const _Stat({required this.label, required this.value});

  final String label;
  final String value;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: Theme.of(context).colorScheme.surfaceContainerHigh,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(value, style: Theme.of(context).textTheme.titleMedium),
          Text(label, style: Theme.of(context).textTheme.labelSmall),
        ],
      ),
    );
  }
}

class _Section extends StatelessWidget {
  const _Section({required this.title, required this.body});

  final String title;
  final String body;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(title, style: Theme.of(context).textTheme.labelLarge),
          const SizedBox(height: 4),
          Text(body, style: Theme.of(context).textTheme.bodyMedium),
        ],
      ),
    );
  }
}
