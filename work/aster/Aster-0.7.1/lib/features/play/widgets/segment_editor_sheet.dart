// Per-block editor for the scroll reader: rewrite one narration paragraph or
// one line of dialogue, change who says it, or drop it, then write the result
// back through StorySession.updateActiveSwipe.
import 'package:flutter/material.dart';

import '../../../core/domain/narrative_segments.dart';
import '../../../core/domain/world.dart';
import '../../../l10n/strings.dart';

class SegmentEditResult {
  const SegmentEditResult.save(NarrativeSegment this.segment) : delete = false;

  const SegmentEditResult.remove()
      : segment = null,
        delete = true;

  final NarrativeSegment? segment;
  final bool delete;
}

/// Opens the editor for `segments[index]`. Returns null when dismissed.
Future<SegmentEditResult?> showSegmentEditor(
  BuildContext context, {
  required List<NarrativeSegment> segments,
  required int index,
  required List<Character> cast,
  required AppStrings strings,
}) {
  final NarrativeSegment original = segments[index];
  return showModalBottomSheet<SegmentEditResult>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext sheet) => _SegmentEditor(
      original: original,
      cast: cast,
      strings: strings,
      index: index,
      total: segments.length,
    ),
  );
}

class _SegmentEditor extends StatefulWidget {
  const _SegmentEditor({
    required this.original,
    required this.cast,
    required this.strings,
    required this.index,
    required this.total,
  });

  final NarrativeSegment original;
  final List<Character> cast;
  final AppStrings strings;
  final int index;
  final int total;

  @override
  State<_SegmentEditor> createState() => _SegmentEditorState();
}

class _SegmentEditorState extends State<_SegmentEditor> {
  late final TextEditingController _text =
      TextEditingController(text: widget.original.text);
  late bool _isDialogue = widget.original.isDialogue;
  late String? _speakerId = widget.original.speakerId;

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Character? get _speaker {
    if (_speakerId == null) return null;
    for (final Character c in widget.cast) {
      if (c.id == _speakerId) return c;
    }
    return null;
  }

  SegmentEditResult get _result {
    return SegmentEditResult.save(
      NarrativeSegment(
        kind: _isDialogue ? SegmentKind.dialogue : SegmentKind.narration,
        text: _text.text.trim(),
        speakerId: _isDialogue ? _speakerId : null,
        speakerName: _isDialogue ? _speaker?.name ?? widget.original.speakerName : null,
        emotion: _isDialogue ? widget.original.emotion : null,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    final ThemeData theme = Theme.of(context);
    return Padding(
      padding: EdgeInsets.only(
        left: 16,
        right: 16,
        bottom: MediaQuery.of(context).viewInsets.bottom + 16,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Row(
            children: <Widget>[
              Expanded(
                child: Text(
                  s.t('play.avg.editSegment', <String, Object?>{
                    'i': widget.index + 1,
                    'n': widget.total,
                  }),
                  style: theme.textTheme.titleSmall,
                ),
              ),
              SegmentedButton<bool>(
                segments: <ButtonSegment<bool>>[
                  ButtonSegment<bool>(value: false, label: Text(s['play.avg.narratorOption'])),
                  ButtonSegment<bool>(value: true, label: Text(s['play.avg.speaker'])),
                ],
                selected: <bool>{_isDialogue},
                onSelectionChanged: (Set<bool> values) =>
                    setState(() => _isDialogue = values.first),
              ),
            ],
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _text,
            minLines: 3,
            maxLines: 8,
            autofocus: true,
            decoration: InputDecoration(
              labelText: s['play.avg.segmentText'],
              border: const OutlineInputBorder(),
            ),
          ),
          if (_isDialogue && widget.cast.isNotEmpty) ...<Widget>[
            const SizedBox(height: 12),
            DropdownButtonFormField<String?>(
              initialValue: _speakerId,
              decoration: InputDecoration(
                labelText: s['play.avg.speaker'],
                border: const OutlineInputBorder(),
              ),
              items: <DropdownMenuItem<String?>>[
                DropdownMenuItem<String?>(
                  value: null,
                  child: Text(s['play.avg.narratorOption']),
                ),
                for (final Character c in widget.cast)
                  DropdownMenuItem<String?>(value: c.id, child: Text(c.name)),
              ],
              onChanged: (String? id) => setState(() => _speakerId = id),
            ),
          ],
          const SizedBox(height: 12),
          Row(
            children: <Widget>[
              TextButton.icon(
                onPressed: () =>
                    Navigator.of(context).pop(const SegmentEditResult.remove()),
                icon: Icon(Icons.delete_outline, color: theme.colorScheme.error),
                label: Text(
                  s['play.avg.deleteSegment'],
                  style: TextStyle(color: theme.colorScheme.error),
                ),
              ),
              const Spacer(),
              TextButton(
                onPressed: () => Navigator.of(context).pop(),
                child: Text(s['common.cancel']),
              ),
              const SizedBox(width: 8),
              FilledButton(
                onPressed: () => Navigator.of(context).pop(_result),
                child: Text(s['common.save']),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
