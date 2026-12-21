import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/world.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';

/// Edits the representative lines a character says, so dialogue generation can
/// imitate their register instead of only their description.
///
/// Saves through [WorldDao.upsertCharacter] and invalidates the data revision;
/// callers may reload their local character list after the future completes.
Future<void> showSpeechExamplesSheet(
  BuildContext context, {
  required String worldId,
  required Character character,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext context) => FractionallySizedBox(
      heightFactor: 0.94,
      child: _SpeechExamplesSheet(worldId: worldId, character: character),
    ),
  );
}

class _SpeechExamplesSheet extends ConsumerStatefulWidget {
  const _SpeechExamplesSheet({required this.worldId, required this.character});

  final String worldId;
  final Character character;

  @override
  ConsumerState<_SpeechExamplesSheet> createState() => _SpeechExamplesSheetState();
}

class _SpeechExamplesSheetState extends ConsumerState<_SpeechExamplesSheet> {
  static const int _maxChars = 400;

  late final List<_SpeechDraft> _drafts;

  @override
  void initState() {
    super.initState();
    _drafts = widget.character.speechExamples
        .map((String line) => _SpeechDraft(line))
        .toList(growable: true);
    if (_drafts.isEmpty) _drafts.add(_SpeechDraft(''));
  }

  @override
  void dispose() {
    for (final _SpeechDraft draft in _drafts) {
      draft.dispose();
    }
    super.dispose();
  }

  void _add() {
    setState(() => _drafts.add(_SpeechDraft('')));
  }

  void _remove(int index) {
    final _SpeechDraft draft = _drafts[index];
    setState(() => _drafts.removeAt(index));
    draft.dispose();
  }

  void _save() {
    final AppStrings s = ref.read(stringsProvider);
    final List<String> lines = _drafts
        .map((_SpeechDraft draft) => draft.text.text.trim())
        .where((String line) => line.isNotEmpty)
        .toList(growable: false);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Character latest = runtime.worlds.characterById(widget.character.id) ??
        widget.character;
    final Character target =
        latest.worldId == widget.worldId ? latest : widget.character;
    runtime.worlds.upsertCharacter(target.copyWith(speechExamples: lines));
    invalidateData(ref);
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(s['char.speech.saved']),
          duration: const Duration(milliseconds: 1400),
        ),
      );
      Navigator.of(context).pop();
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 8, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(s['char.speech.title'], style: theme.textTheme.titleLarge),
                      const SizedBox(height: 2),
                      Text(
                        widget.character.name,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: scheme.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  tooltip: s['common.close'],
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              children: <Widget>[
                Text(
                  s['char.speech.hint'],
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                if (_drafts.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Text(
                      s['char.speech.empty'],
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  for (int i = 0; i < _drafts.length; i++) _draftCard(s, i, theme, scheme),
              ],
            ),
          ),
          SafeArea(
            top: false,
            child: Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 12),
              child: Row(
                children: <Widget>[
                  Expanded(
                    child: OutlinedButton.icon(
                      onPressed: _add,
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(s['char.speech.add']),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton(
                      onPressed: _save,
                      child: Text(s['common.save']),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _draftCard(
    AppStrings s,
    int index,
    ThemeData theme,
    ColorScheme scheme,
  ) {
    final _SpeechDraft draft = _drafts[index];
    return Card(
      key: ValueKey<_SpeechDraft>(draft),
      margin: const EdgeInsets.only(bottom: 10),
      color: scheme.surfaceContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 6, 12, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Text(
                  s.t('char.speech.item', <String, Object?>{'n': index + 1}),
                  style: theme.textTheme.labelLarge,
                ),
                const Spacer(),
                IconButton(
                  tooltip: s['common.delete'],
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => _remove(index),
                ),
              ],
            ),
            TextField(
              controller: draft.text,
              minLines: 2,
              maxLines: 5,
              maxLength: _maxChars,
              decoration: InputDecoration(
                hintText: s['char.speech.placeholder'],
                alignLabelWithHint: true,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SpeechDraft {
  _SpeechDraft(String value) : text = TextEditingController(text: value);

  final TextEditingController text;

  void dispose() {
    text.dispose();
  }
}
