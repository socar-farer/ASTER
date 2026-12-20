// Narrative thread editor: what the story has promised, and what still pays off.
//
// Threads drive the compiler's "open loops" block, so a dangling thread is not
// just cosmetic: it either keeps resurfacing in the prose or silently vanishes.
// The editor therefore exposes status and the beat log side by side - a thread
// marked `resolved` without a payoff beat is the exact bug this page is for.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/narrative.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/logger.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/story_session.dart';
import '../../l10n/strings.dart';

/// Opens the narrative thread editor for [storyId].
Future<void> openThreadsEditor(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(MaterialPageRoute<void>(
    builder: (BuildContext context) => ThreadsEditorPage(storyId: storyId),
  ));
}

const List<ThreadStatus> _statusOrder = <ThreadStatus>[
  ThreadStatus.active,
  ThreadStatus.simmering,
  ThreadStatus.resolved,
  ThreadStatus.abandoned,
];

const List<BeatKind> _beatOrder = <BeatKind>[
  BeatKind.setup,
  BeatKind.pressure,
  BeatKind.twist,
  BeatKind.payoff,
  BeatKind.breather,
  BeatKind.consequence,
];

class ThreadsEditorPage extends ConsumerStatefulWidget {
  const ThreadsEditorPage({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<ThreadsEditorPage> createState() => _ThreadsEditorPageState();
}

class _ThreadsEditorPageState extends ConsumerState<ThreadsEditorPage> {
  Story? _story;
  StorySession? _session;
  List<NarrativeThread> _threads = const <NarrativeThread>[];

  @override
  void initState() {
    super.initState();
    _load(notify: false);
  }

  void _load({bool notify = true}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final StorySession? session =
        story == null ? null : (StorySession(runtime, story: story)..load());
    final List<NarrativeThread> threads = story == null
        ? const <NarrativeThread>[]
        : runtime.narrative.threads(
            story.id,
            statuses: ThreadStatus.values.toSet(),
            limit: 200,
          );
    if (!mounted) return;
    if (notify) {
      setState(() {
        _story = story;
        _session = session;
        _threads = threads;
      });
    } else {
      _story = story;
      _session = session;
      _threads = threads;
    }
  }

  void _snack(String message) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      duration: const Duration(milliseconds: 1800),
    ));
  }

  String _errorText(Object error) =>
      error is AppException ? redact(error.message) : redact('$error');

  int _currentSeq() {
    final StorySession? session = _session;
    if (session == null) return 0;
    try {
      return session.nextSeq;
    } on Object {
      return 0;
    }
  }

  String? _branchId() {
    final StorySession? session = _session;
    if (session == null) return null;
    try {
      return session.branch.id;
    } on Object {
      return null;
    }
  }

  String _statusLabel(AppStrings s, ThreadStatus status) => switch (status) {
        ThreadStatus.active => s['experts.thread.status.active'],
        ThreadStatus.simmering => s['experts.thread.status.simmering'],
        ThreadStatus.resolved => s['experts.thread.status.resolved'],
        ThreadStatus.abandoned => s['experts.thread.status.abandoned'],
      };

  // ------------------------------------------------------------------ actions

  Future<void> _editThread({NarrativeThread? existing}) async {
    final Story? story = _story;
    if (story == null) return;
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController title = TextEditingController(text: existing?.title ?? '');
    final TextEditingController summary =
        TextEditingController(text: existing?.summary ?? '');
    final TextEditingController stakes = TextEditingController(text: existing?.stakes ?? '');
    final TextEditingController hint =
        TextEditingController(text: existing?.nextBeatHint ?? '');
    int priority = existing?.priority ?? 3;
    ThreadStatus status = existing?.status ?? ThreadStatus.active;

    final bool? saved = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => StatefulBuilder(
        builder: (BuildContext context, StateSetter setLocal) => AlertDialog(
          title: Text(existing == null
              ? s['experts.thread.add']
              : s['experts.thread.edit']),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                TextField(
                  controller: title,
                  decoration: InputDecoration(labelText: s['experts.thread.titleLabel']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: summary,
                  minLines: 2,
                  maxLines: 5,
                  decoration: InputDecoration(labelText: s['experts.thread.summary']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: stakes,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(labelText: s['experts.thread.stakes']),
                ),
                const SizedBox(height: 10),
                TextField(
                  controller: hint,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(labelText: s['experts.thread.nextBeat']),
                ),
                const SizedBox(height: 12),
                Text(s.t('experts.thread.priority', <String, Object?>{'n': priority})),
                Slider(
                  min: 1,
                  max: 5,
                  divisions: 4,
                  value: priority.toDouble(),
                  label: '$priority',
                  onChanged: (double value) => setLocal(() => priority = value.round()),
                ),
                DropdownButtonFormField<ThreadStatus>(
                  initialValue: status,
                  decoration: InputDecoration(labelText: s['experts.thread.status']),
                  items: <DropdownMenuItem<ThreadStatus>>[
                    for (final ThreadStatus value in _statusOrder)
                      DropdownMenuItem<ThreadStatus>(
                        value: value,
                        child: Text(_statusLabel(s, value)),
                      ),
                  ],
                  onChanged: (ThreadStatus? value) =>
                      setLocal(() => status = value ?? status),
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
    if (saved != true || !mounted) return;
    if (title.text.trim().isEmpty) {
      _snack(s['experts.thread.titleEmpty']);
      return;
    }
    final AppRuntime runtime = ref.read(runtimeProvider);
    final int seq = _currentSeq();
    final bool closing = status == ThreadStatus.resolved || status == ThreadStatus.abandoned;
    final NarrativeThread thread = NarrativeThread(
      id: existing?.id ?? runtime.newId(),
      storyId: story.id,
      branchId: existing?.branchId ?? _branchId(),
      title: title.text.trim(),
      summary: summary.text.trim(),
      status: status,
      priority: priority,
      openedSeq: existing?.openedSeq ?? seq,
      closedSeq: closing ? (existing?.closedSeq ?? seq) : null,
      stakes: stakes.text.trim(),
      nextBeatHint: hint.text.trim(),
      tags: existing?.tags ?? const <String>[],
      createdAt: existing?.createdAt ?? runtime.clock.nowUtc(),
    );
    try {
      runtime.narrative.upsertThread(thread);
    } on Object catch (error) {
      _snack(s.t('experts.error', <String, Object?>{'error': _errorText(error)}));
      return;
    }
    _load();
    _snack(existing == null ? s['experts.added'] : s['experts.saved']);
  }

  Future<void> _markResolved(NarrativeThread thread) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s['experts.thread.resolveConfirm']),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['experts.thread.resolve']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final int seq = _currentSeq();
    ref.read(runtimeProvider).narrative.upsertThread(thread.copyWith(
          status: ThreadStatus.resolved,
          closedSeq: thread.closedSeq ?? seq,
        ));
    _load();
    _snack(s['experts.saved']);
  }

  Future<void> _deleteThread(NarrativeThread thread) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(s['experts.thread.deleteConfirm']),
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
    if (ok != true || !mounted) return;
    ref.read(runtimeProvider).narrative.deleteThread(thread.id);
    _load();
    _snack(s['experts.deleted']);
  }

  Future<void> _openBeats(NarrativeThread thread) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (BuildContext context) => _BeatsSheet(
        thread: thread,
        seq: _currentSeq(),
        onChanged: () => _load(),
      ),
    );
  }

  // -------------------------------------------------------------------- build

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(s['experts.thread.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['experts.thread.add'],
            icon: const Icon(Icons.add),
            onPressed: _story == null ? null : () => _editThread(),
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: _story == null ? null : () => _editThread(),
        icon: const Icon(Icons.add),
        label: Text(s['experts.thread.add']),
      ),
      body: ListView(
        padding: const EdgeInsets.only(bottom: 96),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
            child: Text(
              s['experts.thread.hint'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          if (_threads.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
              child: Text(s['experts.thread.empty'], style: theme.textTheme.bodyMedium),
            ),
          for (final ThreadStatus status in _statusOrder)
            ..._buildGroup(s, theme, scheme, status),
        ],
      ),
    );
  }

  List<Widget> _buildGroup(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    ThreadStatus status,
  ) {
    final List<NarrativeThread> inGroup = _threads
        .where((NarrativeThread t) => t.status == status)
        .toList(growable: false);
    if (inGroup.isEmpty) return const <Widget>[];
    return <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 18, 16, 2),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                _statusLabel(s, status),
                style: theme.textTheme.titleSmall?.copyWith(fontWeight: FontWeight.w700),
              ),
            ),
            Text(
              s.t('experts.thread.count', <String, Object?>{'n': inGroup.length}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
            ),
          ],
        ),
      ),
      for (final NarrativeThread thread in inGroup) _buildCard(s, theme, scheme, thread),
    ];
  }

  Widget _buildCard(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    NarrativeThread thread,
  ) {
    final String seqText = thread.openedSeq == null && thread.closedSeq == null
        ? '—'
        : s.t('experts.thread.range', <String, Object?>{
            'from': thread.openedSeq ?? '?',
            'to': thread.closedSeq ?? s['experts.thread.open'],
          });
    return Card(
      child: InkWell(
        borderRadius: BorderRadius.circular(16),
        onTap: () => _openBeats(thread),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(14, 10, 6, 12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      thread.title.isEmpty ? '—' : thread.title,
                      style: theme.textTheme.titleSmall,
                    ),
                  ),
                  _ThreadBadge(
                    label: s.t('experts.thread.priority', <String, Object?>{'n': thread.priority}),
                    color: scheme.secondary,
                  ),
                  PopupMenuButton<String>(
                    onSelected: (String value) {
                      switch (value) {
                        case 'edit':
                          _editThread(existing: thread);
                        case 'resolve':
                          _markResolved(thread);
                        case 'delete':
                          _deleteThread(thread);
                      }
                    },
                    itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                      PopupMenuItem<String>(
                        value: 'edit',
                        child: Text(s['experts.thread.edit']),
                      ),
                      PopupMenuItem<String>(
                        value: 'resolve',
                        child: Text(s['experts.thread.resolve']),
                      ),
                      PopupMenuItem<String>(
                        value: 'delete',
                        child: Text(s['common.delete']),
                      ),
                    ],
                  ),
                ],
              ),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  thread.summary.isEmpty ? '—' : thread.summary,
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
              ),
              if (thread.stakes.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 8, top: 4),
                  child: Text(
                    '${s['experts.thread.stakes']}: ${thread.stakes}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.tertiary),
                  ),
                ),
              if (thread.nextBeatHint.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(right: 8, top: 4),
                  child: Text(
                    '${s['experts.thread.nextBeat']}: ${thread.nextBeatHint}',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
                  ),
                ),
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(right: 8),
                child: Text(
                  seqText,
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.outline),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BeatsSheet extends ConsumerStatefulWidget {
  const _BeatsSheet({required this.thread, required this.seq, required this.onChanged});

  final NarrativeThread thread;
  final int seq;
  final VoidCallback onChanged;

  @override
  ConsumerState<_BeatsSheet> createState() => _BeatsSheetState();
}

class _BeatsSheetState extends ConsumerState<_BeatsSheet> {
  final TextEditingController _note = TextEditingController();
  List<NarrativeBeat> _beats = const <NarrativeBeat>[];
  BeatKind _kind = BeatKind.setup;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _note.dispose();
    super.dispose();
  }

  void _load() {
    _beats = ref.read(runtimeProvider).narrative.beats(widget.thread.id);
  }

  void _add() {
    final AppStrings s = ref.read(stringsProvider);
    final String note = _note.text.trim();
    if (note.isEmpty) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    try {
      runtime.narrative.insertBeat(NarrativeBeat(
        id: runtime.newId(),
        storyId: widget.thread.storyId,
        threadId: widget.thread.id,
        kind: _kind,
        note: note,
        seq: widget.seq,
        createdAt: runtime.clock.nowUtc(),
      ));
    } on Object catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(s.t('experts.error', <String, Object?>{
          'error': error is AppException ? redact(error.message) : redact('$error'),
        })),
      ));
      return;
    }
    _note.clear();
    setState(_load);
    widget.onChanged();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.72,
        maxChildSize: 0.92,
        builder: (BuildContext context, ScrollController controller) => Column(
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      widget.thread.title,
                      style: theme.textTheme.titleMedium,
                    ),
                  ),
                  Text(
                    s.t('experts.thread.beatCount', <String, Object?>{'n': _beats.length}),
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.primary),
                  ),
                ],
              ),
            ),
            Expanded(
              child: _beats.isEmpty
                  ? Padding(
                      padding: const EdgeInsets.all(16),
                      child: Text(s['experts.thread.noBeats'],
                          style: theme.textTheme.bodySmall),
                    )
                  : ListView.builder(
                      controller: controller,
                      itemCount: _beats.length,
                      itemBuilder: (BuildContext context, int index) {
                        final NarrativeBeat beat = _beats[_beats.length - 1 - index];
                        return ListTile(
                          dense: true,
                          leading: _ThreadBadge(
                            label: _kindLabelOf(s, beat.kind),
                            color: scheme.secondary,
                          ),
                          title: Text(beat.note, style: theme.textTheme.bodySmall),
                          subtitle: Text(
                            s.t('experts.thread.beatSeq', <String, Object?>{'n': beat.seq}),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.outline,
                            ),
                          ),
                        );
                      },
                    ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
              child: Column(
                children: <Widget>[
                  DropdownButtonFormField<BeatKind>(
                    initialValue: _kind,
                    decoration: InputDecoration(
                      labelText: s['experts.thread.kind'],
                      isDense: true,
                    ),
                    items: <DropdownMenuItem<BeatKind>>[
                      for (final BeatKind kind in _beatOrder)
                        DropdownMenuItem<BeatKind>(
                          value: kind,
                          child: Text(_kindLabelOf(s, kind)),
                        ),
                    ],
                    onChanged: (BeatKind? value) =>
                        setState(() => _kind = value ?? _kind),
                  ),
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _note,
                          minLines: 1,
                          maxLines: 3,
                          decoration: InputDecoration(labelText: s['experts.thread.note']),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        onPressed: _add,
                        child: Text(s['experts.thread.addBeat']),
                      ),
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

String _kindLabelOf(AppStrings s, BeatKind kind) => switch (kind) {
      BeatKind.setup => s['experts.thread.kind.setup'],
      BeatKind.pressure => s['experts.thread.kind.pressure'],
      BeatKind.twist => s['experts.thread.kind.twist'],
      BeatKind.payoff => s['experts.thread.kind.payoff'],
      BeatKind.breather => s['experts.thread.kind.breather'],
      BeatKind.consequence => s['experts.thread.kind.consequence'],
    };

class _ThreadBadge extends StatelessWidget {
  const _ThreadBadge({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(right: 6),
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
