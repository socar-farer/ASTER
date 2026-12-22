// Read-only browser for what the narrator remembers.
//
// Memory is written by the turn pipeline and is invisible during play, which
// makes "why did it forget that?" impossible to answer. This sheet groups the
// records into the four memory layers, flags pinned/stale rows, and lists the
// open narrative threads with their next-beat hint.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/memory.dart';
import '../../core/domain/narrative.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'knowledge_editor.dart';

Future<void> showMemoryBrowser(BuildContext context, {required String storyId}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _MemoryBrowserSheet(storyId: storyId),
  );
}

class _MemoryBrowserSheet extends ConsumerStatefulWidget {
  const _MemoryBrowserSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_MemoryBrowserSheet> createState() => _MemoryBrowserSheetState();
}

class _MemoryBrowserSheetState extends ConsumerState<_MemoryBrowserSheet> {
  String get storyId => widget.storyId;

  /// Pinning is a flag on the record, so the DAO's update() is enough; the
  /// rebuild re-reads the table in its pinned-first order.
  void _togglePin(MemoryRecord record) {
    ref.read(runtimeProvider).memory.update(record.copyWith(pinned: !record.pinned));
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    final List<MemoryRecord> memories = runtime.memory.all(storyId);
    final List<NarrativeThread> threads = runtime.narrative.threads(
      storyId,
      statuses: ThreadStatus.values.toSet(),
      limit: 100,
    );

    final List<Widget> children = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: Text(s['memory.title'], style: theme.textTheme.titleLarge),
      ),
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
        child: Text(
          s['memory.layers'],
          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ),
    ];

    if (memories.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
        child: Text(s['memory.empty'], style: theme.textTheme.bodyMedium),
      ));
    } else {
      for (final MemoryLayer layer in MemoryLayer.values) {
        final List<MemoryRecord> rows = memories
            .where((MemoryRecord m) => m.layer == layer)
            .toList(growable: false);
        if (rows.isEmpty) continue;
        children.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 14, 16, 4),
          child: Row(
            children: <Widget>[
              Text(
                s['memory.layer.${layer.name}'],
                style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
              ),
              const SizedBox(width: 6),
              Text(
                '${rows.length}',
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ));
        for (final MemoryRecord m in rows) {
          children.add(_MemoryTile(
            record: m,
            strings: s,
            onTogglePin: () => _togglePin(m),
          ));
        }
      }
    }

    children.add(Padding(
      padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
      child: Text(
        s['memory.threads'],
        style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
      ),
    ));
    if (threads.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 24),
        child: Text(s['memory.noThreads'], style: theme.textTheme.bodySmall),
      ));
    } else {
      for (final NarrativeThread t in threads) {
        children.add(_ThreadTile(thread: t, strings: s));
      }
    }

    final Story? story = runtime.stories.byId(storyId);
    final List<Character> cast = story == null
        ? const <Character>[]
        : runtime.worlds.characters(story.worldId);
    if (cast.isNotEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 20, 16, 4),
        child: Text(
          s['memory.characters'],
          style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
        ),
      ));
      for (final Character c in cast) {
        children.add(ListTile(
          dense: true,
          title: Text(c.name),
          subtitle: c.role.isEmpty ? null : Text(c.role),
          trailing: TextButton(
            onPressed: () => showKnowledgeEditor(
              context,
              storyId: storyId,
              characterId: c.id,
              characterName: c.name,
            ),
            child: Text(s['knowledge.open']),
          ),
        ));
      }
    }

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.only(bottom: 32),
        children: children,
      ),
    );
  }
}

class _MemoryTile extends StatelessWidget {
  const _MemoryTile({
    required this.record,
    required this.strings,
    required this.onTogglePin,
  });

  final MemoryRecord record;
  final AppStrings strings;
  final VoidCallback onTogglePin;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<Widget> badges = <Widget>[
      _Badge(
        label: strings.t('memory.importance', <String, Object?>{'n': record.importance}),
        color: scheme.secondary,
      ),
      if (record.pinned)
        _Badge(label: strings['memory.pinned'], color: scheme.tertiary),
      if (record.stale) _Badge(label: strings['memory.stale'], color: scheme.error),
      if (record.fromSeq != null || record.toSeq != null)
        _Badge(
          label: strings.t('memory.seq', <String, Object?>{
            'from': record.fromSeq ?? '—',
            'to': record.toSeq ?? '—',
          }),
          color: scheme.outline,
        ),
      if (record.characterId != null)
        _Badge(label: record.characterId!, color: scheme.outline),
    ];

    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(record.content, style: theme.textTheme.bodyMedium),
          const SizedBox(height: 4),
          Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: <Widget>[
              Expanded(
                child: Wrap(spacing: 6, runSpacing: 4, children: badges),
              ),
              IconButton(
                visualDensity: VisualDensity.compact,
                tooltip: record.pinned ? strings['memory.unpin'] : strings['memory.pin'],
                icon: Icon(
                  record.pinned ? Icons.push_pin : Icons.push_pin_outlined,
                  size: 16,
                  color: record.pinned ? scheme.tertiary : scheme.onSurfaceVariant,
                ),
                onPressed: onTogglePin,
              ),
            ],
          ),
        ],
      ),
    );
  }
}

class _ThreadTile extends StatelessWidget {
  const _ThreadTile({required this.thread, required this.strings});

  final NarrativeThread thread;
  final AppStrings strings;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 10),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  thread.title,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              _Badge(
                label: strings['memory.status.${thread.status.name}'],
                color: thread.isOpen ? scheme.primary : scheme.outline,
              ),
              const SizedBox(width: 4),
              _Badge(
                label: strings.t('memory.priority', <String, Object?>{'n': thread.priority}),
                color: scheme.secondary,
              ),
            ],
          ),
          if (thread.summary.isNotEmpty) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              thread.summary,
              maxLines: 3,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall,
            ),
          ],
          if (thread.nextBeatHint.isNotEmpty) ...<Widget>[
            const SizedBox(height: 2),
            Text(
              strings.t('memory.nextBeat', <String, Object?>{'hint': thread.nextBeatHint}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.tertiary),
            ),
          ],
        ],
      ),
    );
  }
}

class _Badge extends StatelessWidget {
  const _Badge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        border: Border.all(color: color.withValues(alpha: 0.6)),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(color: color),
      ),
    );
  }
}
