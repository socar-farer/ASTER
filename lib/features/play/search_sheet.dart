// Full-text search over one story's transcript.
//
// A long branch is impossible to scan by scrolling, so this sheet queries the
// FTS index, shows a highlighted snippet per hit, and jumps the play page to
// the surrounding window. Hits from another branch can only be previewed: the
// play session is pinned to the active branch.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/message.dart';
import '../../core/domain/story.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'play_controller.dart';

/// Opens the search sheet for [storyId].
Future<void> openMessageSearch(BuildContext context, {required String storyId}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _MessageSearchSheet(storyId: storyId),
  );
}

class _MessageSearchSheet extends ConsumerStatefulWidget {
  const _MessageSearchSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_MessageSearchSheet> createState() => _MessageSearchSheetState();
}

class _MessageSearchSheetState extends ConsumerState<_MessageSearchSheet> {
  final TextEditingController _input = TextEditingController();
  Timer? _debounce;
  List<Map<String, Object?>> _results = const <Map<String, Object?>>[];
  String _query = '';
  bool _searched = false;

  @override
  void dispose() {
    _debounce?.cancel();
    _input.dispose();
    super.dispose();
  }

  void _onChanged(String value) {
    _debounce?.cancel();
    _debounce = Timer(const Duration(milliseconds: 250), () => _search(value));
  }

  void _search(String value) {
    final String text = value.trim();
    if (text.isEmpty) {
      if (!mounted) return;
      setState(() {
        _query = '';
        _results = const <Map<String, Object?>>[];
        _searched = false;
      });
      return;
    }
    final List<Map<String, Object?>> rows =
        ref.read(runtimeProvider).messages.search(widget.storyId, text, limit: 60);
    if (!mounted) return;
    setState(() {
      _query = text;
      _results = rows;
      _searched = true;
    });
  }

  String _speaker(AppStrings s, Map<String, Object?> row, Map<String, String> names) {
    switch ('${row['role']}') {
      case 'user':
        return s['search.you'];
      case 'narrator':
        return s['search.narrator'];
      case 'system':
        return s['search.system'];
      default:
        final String? id = row['character_id'] as String?;
        return id == null ? s['search.character'] : (names[id] ?? s['search.character']);
    }
  }

  Future<void> _open(Map<String, Object?> row, AppStrings s) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final String branchId = '${row['branch_id']}';
    final int seq = (row['seq'] as num?)?.toInt() ?? 0;
    final String? current =
        ref.read(playControllerProvider(widget.storyId)).session?.branch.id;
    if (branchId != current) {
      final bool? switchTo = await _preview(runtime, s, row, branchId, seq);
      if (switchTo == true && mounted) {
        final PlayController controller =
            ref.read(playControllerProvider(widget.storyId).notifier);
        Navigator.of(context).pop();
        await controller.switchBranch(branchId);
        await controller.jumpToSeq(seq);
      }
      return;
    }
    Navigator.of(context).pop();
    await ref.read(playControllerProvider(widget.storyId).notifier).jumpToSeq(seq);
  }

  Future<bool?> _preview(
    AppRuntime runtime,
    AppStrings s,
    Map<String, Object?> row,
    String branchId,
    int seq,
  ) async {
    if (!mounted) return null;
    final List<Message> window = runtime.messages
        .around(branchId: branchId, seq: seq, radius: 8)
        .where((Message m) => !m.deleted)
        .toList(growable: false);
    if (window.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text(s['search.empty'])));
      return null;
    }
    return showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text('${row['branch_name'] ?? ''} · #$seq'),
        content: SizedBox(
          width: double.maxFinite,
          child: ListView.builder(
            shrinkWrap: true,
            itemCount: window.length,
            itemBuilder: (BuildContext context, int index) {
              final Message m = window[index];
              return Padding(
                padding: const EdgeInsets.symmetric(vertical: 4),
                child: Text(
                  '#${m.seq} ${m.content}',
                  maxLines: 4,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              );
            },
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.close']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['branch.switchAndJump']),
          ),
        ],
      ),
    );
  }

  InlineSpan _snippet(String content, String query, TextStyle? base, Color hit) {
    final List<String> terms = query
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((String t) => t.isNotEmpty)
        .toList(growable: false);
    final String lower = content.toLowerCase();
    int first = -1;
    int firstLength = 0;
    for (final String term in terms) {
      final int at = lower.indexOf(term);
      if (at >= 0 && (first < 0 || at < first)) {
        first = at;
        firstLength = term.length;
      }
    }
    final int anchor = first < 0 ? 0 : first;
    final int start = (anchor - 40).clamp(0, content.length).toInt();
    final int end = (anchor + firstLength + 40).clamp(0, content.length).toInt();
    final String piece = content.substring(start, end);
    final String pieceLower = piece.toLowerCase();
    final TextStyle hitStyle = (base ?? const TextStyle()).copyWith(
      fontWeight: FontWeight.w700,
      backgroundColor: hit,
    );

    final List<InlineSpan> spans = <InlineSpan>[
      if (start > 0) const TextSpan(text: '…'),
    ];
    int cursor = 0;
    while (cursor < piece.length) {
      int hitAt = -1;
      int hitLength = 0;
      for (final String term in terms) {
        final int at = pieceLower.indexOf(term, cursor);
        if (at >= 0 && (hitAt < 0 || at < hitAt)) {
          hitAt = at;
          hitLength = term.length;
        }
      }
      if (hitAt < 0) {
        spans.add(TextSpan(text: piece.substring(cursor), style: base));
        break;
      }
      if (hitAt > cursor) {
        spans.add(TextSpan(text: piece.substring(cursor, hitAt), style: base));
      }
      if (hitAt + hitLength > piece.length) {
        spans.add(TextSpan(text: piece.substring(hitAt), style: hitStyle));
        break;
      }
      spans.add(TextSpan(
        text: piece.substring(hitAt, hitAt + hitLength),
        style: hitStyle,
      ));
      cursor = hitAt + hitLength;
    }
    if (end < content.length) spans.add(const TextSpan(text: '…'));
    return TextSpan(children: spans);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final Map<String, String> names = story == null
        ? const <String, String>{}
        : <String, String>{
            for (final Character c in runtime.worlds.characters(story.worldId))
              c.id: c.name,
          };
    final ThemeData theme = Theme.of(context);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.92,
      maxChildSize: 0.98,
      builder: (BuildContext context, ScrollController scroll) => Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: TextField(
              controller: _input,
              autofocus: true,
              textInputAction: TextInputAction.search,
              onChanged: _onChanged,
              onSubmitted: _search,
              decoration: InputDecoration(
                labelText: s['search.hint'],
                prefixIcon: const Icon(Icons.search),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 6),
            child: Align(
              alignment: Alignment.centerLeft,
              child: Text(
                s['search.title'],
                style: theme.textTheme.labelSmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
              ),
            ),
          ),
          Expanded(
            child: _results.isEmpty
                ? Center(
                    child: Padding(
                      padding: const EdgeInsets.all(24),
                      child: Text(
                        _searched ? s['search.empty'] : s['search.hint'],
                        textAlign: TextAlign.center,
                        style: theme.textTheme.bodyMedium,
                      ),
                    ),
                  )
                : ListView.builder(
                    controller: scroll,
                    padding: const EdgeInsets.only(bottom: 32),
                    itemCount: _results.length,
                    itemBuilder: (BuildContext context, int index) {
                      final Map<String, Object?> row = _results[index];
                      return ListTile(
                        title: Text.rich(
                          _snippet(
                            '${row['content'] ?? ''}',
                            _query,
                            theme.textTheme.bodyMedium,
                            theme.colorScheme.primary.withValues(alpha: 0.22),
                          ),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                        subtitle: Text(
                          '#${row['seq']} · ${_speaker(s, row, names)}'
                          ' · ${row['branch_name'] ?? ''}',
                          style: theme.textTheme.labelSmall,
                        ),
                        onTap: () => unawaited(_open(row, s)),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
