// Per-character knowledge editor.
//
// The director keeps a private belief table per character (what they know,
// suspect or hide); the narrator reads it to keep voices consistent. This sheet
// makes that table editable without touching the database by hand.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/memory.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';

/// Opens the knowledge editor for one character of [storyId].
Future<void> showKnowledgeEditor(
  BuildContext context, {
  required String storyId,
  required String characterId,
  required String characterName,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => KnowledgeEditorSheet(
      storyId: storyId,
      characterId: characterId,
      characterName: characterName,
    ),
  );
}

/// Editable list of what one character believes.
class KnowledgeEditorSheet extends ConsumerStatefulWidget {
  const KnowledgeEditorSheet({
    super.key,
    required this.storyId,
    required this.characterId,
    required this.characterName,
  });

  final String storyId;
  final String characterId;
  final String characterName;

  @override
  ConsumerState<KnowledgeEditorSheet> createState() => _KnowledgeEditorSheetState();
}

class _KnowledgeEditorSheetState extends ConsumerState<KnowledgeEditorSheet> {
  List<KnowledgeEntry> _entries = const <KnowledgeEntry>[];

  @override
  void initState() {
    super.initState();
    _load(notify: false);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final List<KnowledgeEntry> entries = runtime.knowledge.forCharacter(
      widget.storyId,
      widget.characterId,
      includeSecrets: true,
    );
    if (!mounted) return;
    if (notify) {
      setState(() => _entries = entries);
    } else {
      _entries = entries;
    }
  }

  Future<void> _edit(KnowledgeEntry? existing) async {
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController subject =
        TextEditingController(text: existing?.subject ?? '');
    final TextEditingController statement =
        TextEditingController(text: existing?.statement ?? '');
    final TextEditingController since = TextEditingController(
      text: existing?.knownSinceSeq?.toString() ?? '',
    );
    double certainty = existing?.certainty ?? 1;
    bool secret = existing?.secret ?? false;

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(existing == null ? s['knowledge.add'] : s['knowledge.edit']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: <Widget>[
                TextField(
                  controller: subject,
                  decoration: InputDecoration(labelText: s['knowledge.subject']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: statement,
                  minLines: 2,
                  maxLines: 5,
                  decoration: InputDecoration(labelText: s['knowledge.statement']),
                ),
                const SizedBox(height: 8),
                Row(
                  children: <Widget>[
                    Text(s['knowledge.certainty']),
                    Expanded(
                      child: Slider(
                        min: 0,
                        max: 1,
                        divisions: 10,
                        value: certainty,
                        label: '${(certainty * 100).round()}%',
                        onChanged: (double value) =>
                            setLocal(() => certainty = value),
                      ),
                    ),
                    Text('${(certainty * 100).round()}%'),
                  ],
                ),
                TextField(
                  controller: since,
                  keyboardType: TextInputType.number,
                  decoration: InputDecoration(labelText: s['knowledge.knownSince']),
                ),
                SwitchListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['knowledge.secret']),
                  value: secret,
                  onChanged: (bool value) => setLocal(() => secret = value),
                ),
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
              child: Text(s['common.save']),
            ),
          ],
        ),
      ),
    );
    if (saved != true) return;

    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.knowledge.upsert(KnowledgeEntry(
      id: existing?.id ?? runtime.newId(),
      storyId: widget.storyId,
      characterId: widget.characterId,
      subject: subject.text.trim(),
      statement: statement.text.trim(),
      certainty: certainty,
      knownSinceSeq: int.tryParse(since.text.trim()),
      secret: secret,
      createdAt: existing?.createdAt ?? runtime.clock.nowUtc(),
    ));
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  Future<void> _delete(KnowledgeEntry entry) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s['knowledge.deleteConfirm']),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true) return;
    ref.read(runtimeProvider).knowledge.delete(entry.id);
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.only(bottom: 40),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 2),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.t('knowledge.character', <String, Object?>{
                      'name': widget.characterName,
                    }),
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: s['knowledge.add'],
                  icon: const Icon(Icons.add),
                  onPressed: () => _edit(null),
                ),
              ],
            ),
          ),
          if (_entries.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
              child: Text(s['knowledge.empty'], style: theme.textTheme.bodyMedium),
            ),
          for (final KnowledgeEntry entry in _entries)
            ListTile(
              title: Text(
                entry.subject.isEmpty ? s['knowledge.statement'] : entry.subject,
                style: theme.textTheme.bodyMedium?.copyWith(fontWeight: FontWeight.w600),
              ),
              subtitle: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  if (entry.statement.isNotEmpty)
                    Text(entry.statement, style: theme.textTheme.bodySmall),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 4,
                    children: <Widget>[
                      _KnowledgeBadge(
                        label: '${(entry.certainty * 100).round()}%',
                        color: entry.certainty >= 0.5 ? scheme.primary : scheme.secondary,
                      ),
                      if (entry.secret)
                        _KnowledgeBadge(label: s['knowledge.secret'], color: scheme.error),
                      if (entry.knownSinceSeq != null)
                        _KnowledgeBadge(label: '#${entry.knownSinceSeq}', color: scheme.outline),
                    ],
                  ),
                ],
              ),
              trailing: PopupMenuButton<String>(
                onSelected: (String value) {
                  if (value == 'edit') _edit(entry);
                  if (value == 'delete') _delete(entry);
                },
                itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                  PopupMenuItem<String>(value: 'edit', child: Text(s['knowledge.edit'])),
                  PopupMenuItem<String>(value: 'delete', child: Text(s['common.delete'])),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _KnowledgeBadge extends StatelessWidget {
  const _KnowledgeBadge({required this.label, required this.color});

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
