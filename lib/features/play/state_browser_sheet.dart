// Read-only browser for the story fact tree.
//
// Players need to see what the model believes without opening a database
// tool, so this sheet renders [StoryState.root] as a collapsible tree, marks
// paths that are locked against model edits, and lets any path be copied out.
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/state_patch.dart';
import '../../core/domain/story.dart';
import '../../core/domain/story_state.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/story_session.dart';
import '../../l10n/strings.dart';
import 'status_bar.dart' show StatusValueEditResult, showStatusValueEditor;

Future<void> showStateBrowser(
  BuildContext context, {
  required String storyId,
  void Function(String path, Object? value)? onEditValue,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _StateBrowserSheet(
      storyId: storyId,
      onEditValue: onEditValue,
    ),
  );
}

class _StateBrowserSheet extends ConsumerStatefulWidget {
  const _StateBrowserSheet({required this.storyId, this.onEditValue});

  final String storyId;
  final void Function(String path, Object? value)? onEditValue;

  @override
  ConsumerState<_StateBrowserSheet> createState() => _StateBrowserSheetState();
}

class _StateBrowserSheetState extends ConsumerState<_StateBrowserSheet> {
  final TextEditingController _query = TextEditingController();

  StoryState? _state;
  LockedFacts _locks = LockedFacts.none();
  String _branch = '';
  int _version = 0;
  String? _error;

  @override
  void initState() {
    super.initState();
    _query.addListener(_onQueryChanged);
    _load();
  }

  @override
  void dispose() {
    _query.removeListener(_onQueryChanged);
    _query.dispose();
    super.dispose();
  }

  void _onQueryChanged() => setState(() {});

  void _load() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final AppStrings s = ref.read(stringsProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) {
      setState(() => _error = s['common.error']);
      return;
    }
    final Branch? branch = story.activeBranchId == null
        ? runtime.stories.mainBranch(widget.storyId)
        : runtime.stories.branchById(story.activeBranchId!);
    if (branch == null) {
      setState(() => _error = s['state.branchMissing']);
      return;
    }
    setState(() {
      _branch = branch.name;
      _version = branch.headVersion;
      _state = runtime.states.latest(branch.id);
      _locks = runtime.states.lockedFacts(widget.storyId);
    });
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final StoryState? state = _state;
    final String query = _query.text.trim().toLowerCase();
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    final List<Widget> body;
    if (_error != null) {
      body = <Widget>[_padded(Text(_error!))];
    } else if (state == null || state.root.isEmpty) {
      body = <Widget>[_padded(Text(s['state.empty']))];
    } else {
      body = <Widget>[];
      for (final MapEntry<String, Object?> entry in state.root.entries) {
        body.addAll(_nodes(entry.key, entry.value, 0, s, query));
      }
    }

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.85,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) {
        return ListView(
          controller: scroll,
          padding: const EdgeInsets.only(bottom: 32),
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Text(s['state.title'], style: theme.textTheme.titleLarge),
                  if (state != null)
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: Text(
                        s.t('state.subtitle', <String, Object?>{
                          'branch': _branch,
                          'version': _version,
                          'revision': state.revision,
                        }),
                        style: theme.textTheme.labelSmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ),
                  if (_locks.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Row(
                        children: <Widget>[
                          Icon(Icons.lock_outline, size: 14, color: scheme.tertiary),
                          const SizedBox(width: 4),
                          Text(
                            s.t('state.locks', <String, Object?>{'n': _locks.reasons.length}),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: scheme.tertiary,
                            ),
                          ),
                        ],
                      ),
                    ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _query,
                    decoration: InputDecoration(
                      isDense: true,
                      prefixIcon: const Icon(Icons.search, size: 18),
                      hintText: s['state.filter'],
                    ),
                  ),
                ],
              ),
            ),
            ...body,
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 8),
              child: Text(
                s['state.lockedHint'],
                style: theme.textTheme.labelSmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _padded(Widget child) => Padding(
        padding: const EdgeInsets.fromLTRB(16, 24, 16, 24),
        child: child,
      );

  /// Returns the widgets for one node, or nothing when the filter rejects it.
  List<Widget> _nodes(
    String path,
    Object? value,
    int depth,
    AppStrings s,
    String query,
  ) {
    if (!_matches(path, value, query)) return const <Widget>[];
    final bool locked = path.isNotEmpty && _locks.covers(path);

    if (value is Map && value.isNotEmpty) {
      final List<Widget> kids = <Widget>[];
      for (final MapEntry<Object?, Object?> entry in value.entries) {
        final String child = path.isEmpty ? '${entry.key}' : '$path/${entry.key}';
        kids.addAll(_nodes(child, entry.value, depth + 1, s, query));
      }
      return <Widget>[_expansion(path, value, kids, depth, locked, s, false, query)];
    }
    if (value is List && value.isNotEmpty) {
      final List<Widget> kids = <Widget>[];
      for (int i = 0; i < value.length; i++) {
        final String child = path.isEmpty ? '$i' : '$path/$i';
        kids.addAll(_nodes(child, value[i], depth + 1, s, query));
      }
      return <Widget>[_expansion(path, value, kids, depth, locked, s, true, query)];
    }
    return <Widget>[_leaf(path, value, depth, locked, s)];
  }

  Widget _expansion(
    String path,
    Object? value,
    List<Widget> children,
    int depth,
    bool locked,
    AppStrings s,
    bool isList,
    String query,
  ) {
    final int count = value is Map ? value.length : (value is List ? value.length : 0);
    return ExpansionTile(
      // Top-level groups and active filters should not require an extra tap.
      initiallyExpanded: depth == 0 || query.isNotEmpty,
      tilePadding: EdgeInsets.only(left: 12.0 + depth * 12, right: 12),
      childrenPadding: EdgeInsets.zero,
      title: Row(
        children: <Widget>[
          Expanded(
            child: Text(
              _segment(path),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
            ),
          ),
          if (locked) _lockIcon(path, s),
          const SizedBox(width: 6),
          Text(
            isList ? '[$count]' : '{$count}',
            style: Theme.of(context).textTheme.labelSmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
          ),
        ],
      ),
      children: children,
    );
  }

  Widget _leaf(String path, Object? value, int depth, bool locked, AppStrings s) {
    final ThemeData theme = Theme.of(context);
    return ListTile(
      dense: true,
      contentPadding: EdgeInsets.only(left: 20.0 + depth * 12, right: 4),
      onLongPress: () => _copy(path, s),
      title: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Text(
            _segment(path),
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (locked) ...<Widget>[
            const SizedBox(width: 4),
            _lockIcon(path, s),
          ],
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              _display(value),
              maxLines: 6,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodyMedium,
            ),
          ),
        ],
      ),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: <Widget>[
          if (_locks.reasons.containsKey(path))
            IconButton(
              tooltip: s['state.unlock'],
              icon: const Icon(Icons.lock_open, size: 15),
              onPressed: () => _unlock(path, s),
            ),
          IconButton(
            tooltip: s['common.edit'],
            icon: const Icon(Icons.edit_outlined, size: 15),
            onPressed: () => _editLeaf(path, value, s),
          ),
          IconButton(
            tooltip: s['state.copyPath'],
            icon: const Icon(Icons.content_copy, size: 15),
            onPressed: () => _copy(path, s),
          ),
        ],
      ),
    );
  }

  /// Removes the lock on exactly this path; locks inherited from a parent
  /// stay until that parent is unlocked.
  void _unlock(String path, AppStrings s) {
    ref.read(runtimeProvider).states.unlock(widget.storyId, path);
    setState(() {
      _locks = ref.read(runtimeProvider).states.lockedFacts(widget.storyId);
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(s.t('state.unlocked', <String, Object?>{'path': path})),
        duration: const Duration(milliseconds: 1400),
      ),
    );
  }

  Widget _lockIcon(String path, AppStrings s) {
    final String? reason = _locks.reasons[path];
    return Tooltip(
      message: reason == null || reason.isEmpty
          ? s['state.locked']
          : s.t('state.reason', <String, Object?>{'reason': reason}),
      child: Icon(
        Icons.lock,
        size: 13,
        color: Theme.of(context).colorScheme.tertiary,
      ),
    );
  }

  Future<void> _editLeaf(String path, Object? value, AppStrings s) async {
    final String normalized = normalizePath(path);
    final String? invalid = validatePath(normalized);
    if (invalid != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('statusBar.invalidPath', <String, Object?>{'error': invalid}))),
      );
      return;
    }
    final StatusValueEditResult result = await showStatusValueEditor(
      context,
      item: StatusBarItem(label: _segment(path), path: normalized),
      path: normalized,
      existing: value,
      strings: s,
    );
    if (result.cancelled || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    try {
      if (widget.onEditValue != null) {
        widget.onEditValue!(normalized, result.value);
      } else {
        final Story? story = runtime.stories.byId(widget.storyId);
        if (story == null) return;
        final StorySession session = StorySession(runtime, story: story)..load();
        session.setUserStateValue(normalized, result.value);
      }
      ref.read(dataRevisionProvider.notifier).state++;
      _load();
    } on AppException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  Future<void> _copy(String path, AppStrings s) async {
    await Clipboard.setData(ClipboardData(text: path));
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(s.t('state.copied', <String, Object?>{'path': path})),
        duration: const Duration(milliseconds: 1200),
      ),
    );
  }

  bool _matches(String path, Object? value, String query) {
    if (query.isEmpty) return true;
    if (path.toLowerCase().contains(query)) return true;
    if (value is Map) {
      for (final MapEntry<Object?, Object?> entry in value.entries) {
        final String child = path.isEmpty ? '${entry.key}' : '$path/${entry.key}';
        if (_matches(child, entry.value, query)) return true;
      }
      return false;
    }
    if (value is List) {
      for (int i = 0; i < value.length; i++) {
        final String child = path.isEmpty ? '$i' : '$path/$i';
        if (_matches(child, value[i], query)) return true;
      }
      return false;
    }
    return value != null && value.toString().toLowerCase().contains(query);
  }

  String _segment(String path) => path.isEmpty ? '/' : path.split('/').last;

  String _display(Object? value) {
    if (value == null) return 'null';
    if (value is String) return value.isEmpty ? '""' : value;
    if (value is Map || value is List) {
      return value is Map ? '{}' : '[]';
    }
    return '$value';
  }
}
