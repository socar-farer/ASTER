import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/style.dart';
import '../../core/failures.dart';
import '../../core/services/style_extractor.dart';
import '../../l10n/strings.dart';
import 'style_error_message.dart';

/// What the sample feeder hands back to the style editor.
///
/// [samples] are the user-authored excerpts (with kinds/weight/note). When the
/// AI ran, [extracted] carries the profile fields the model inferred; the
/// editor applies them to the open draft, never saving on the user's behalf.
class StyleSamplesResult {
  const StyleSamplesResult({this.samples = const <StyleSample>[], this.extracted});

  final List<StyleSample> samples;
  final StyleProfile? extracted;
}

/// Opens the sample feeder: paste or import prose, tag each excerpt, then either
/// attach the samples to the style being edited or let the model infer the
/// style fields from them.
Future<StyleSamplesResult?> showStyleSamplesSheet(
  BuildContext context, {
  required String storyId,
}) {
  return showModalBottomSheet<StyleSamplesResult>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext context) => FractionallySizedBox(
      heightFactor: 0.94,
      child: _StyleSamplesSheet(storyId: storyId),
    ),
  );
}

class _StyleSamplesSheet extends ConsumerStatefulWidget {
  const _StyleSamplesSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_StyleSamplesSheet> createState() => _StyleSamplesSheetState();
}

class _StyleSamplesSheetState extends ConsumerState<_StyleSamplesSheet> {
  final TextEditingController _paste = TextEditingController();
  final List<_SamplesDraft> _drafts = <_SamplesDraft>[];
  bool _busy = false;
  bool _importing = false;

  static const int _maxSegmentChars = 400;
  static const int _maxAiChars = 4000;
  static const int _maxAiSegments = 3;

  @override
  void dispose() {
    _paste.dispose();
    for (final _SamplesDraft draft in _drafts) {
      draft.dispose();
    }
    super.dispose();
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(milliseconds: 1600)),
    );
  }

  /// Splits on blank lines, trims, clips over-long paragraphs, and appends only
  /// excerpts that are not already in the list.
  void _ingest(String raw) {
    final AppStrings s = ref.read(stringsProvider);
    final List<String> segments = raw
        .split(RegExp(r'\r?\n\s*\r?\n'))
        .map((String part) => part.trim())
        .where((String part) => part.isNotEmpty)
        .toList(growable: false);
    if (segments.isEmpty) {
      _snack(s['style.samples.pasteEmpty']);
      return;
    }
    final Set<String> known =
        _drafts.map((_SamplesDraft draft) => draft.text.text.trim()).toSet();
    int added = 0;
    int truncated = 0;
    for (final String segment in segments) {
      final bool over = segment.runes.length > _maxSegmentChars;
      final String text = over ? _clipRunes(segment, _maxSegmentChars) : segment;
      if (over) truncated++;
      if (text.isEmpty || known.contains(text)) continue;
      known.add(text);
      _drafts.add(_SamplesDraft.fromText(text));
      added++;
    }
    setState(() {});
    if (truncated > 0) {
      _snack(s.t('style.samples.truncated', <String, Object?>{'n': truncated}));
    } else if (added == 0) {
      _snack(s['style.samples.noNew']);
    }
    _paste.clear();
  }

  void _parsePasted() {
    final String raw = _paste.text.trim();
    if (raw.isEmpty) {
      _snack(ref.read(stringsProvider)['style.samples.pasteEmpty']);
      return;
    }
    _ingest(raw);
  }

  Future<void> _importTxt() async {
    if (_importing) return;
    final AppStrings s = ref.read(stringsProvider);
    setState(() => _importing = true);
    try {
      final FilePickerResult? result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: <String>['txt'],
        withData: true,
      );
      if (!mounted || result == null || result.files.isEmpty) return;
      final PlatformFile picked = result.files.first;
      List<int>? bytes = picked.bytes;
      if (bytes == null) {
        final String? path = picked.path;
        if (path == null || path.isEmpty) {
          _snack(s.t('style.samples.importFailed', <String, Object?>{'error': '-'}));
          return;
        }
        bytes = await File(path).readAsBytes();
      }
      if (!mounted) return;
      String text;
      try {
        text = utf8.decode(bytes);
      } on FormatException {
        _snack(s['style.samples.encodingError']);
        return;
      }
      if (text.startsWith('\uFEFF')) text = text.substring(1);
      _ingest(text);
    } on FileSystemException catch (error) {
      if (!mounted) return;
      _snack(s.t('style.samples.importFailed', <String, Object?>{'error': error.message}));
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  List<StyleSample> _buildSamples() {
    final List<StyleSample> samples = <StyleSample>[];
    for (final _SamplesDraft draft in _drafts) {
      final String text = draft.text.text.trim();
      if (text.isEmpty) continue;
      final List<SampleKind> kinds = SampleKind.values
          .where((SampleKind kind) => draft.kinds.contains(kind))
          .toList(growable: false);
      samples.add(StyleSample(
        text: text,
        kinds: kinds.isEmpty ? const <SampleKind>[SampleKind.story] : kinds,
        weight: (draft.weight.clamp(0.0, 2.0) * 10).roundToDouble() / 10,
        note: draft.note.text.trim(),
      ));
    }
    return samples;
  }

  void _apply() {
    final AppStrings s = ref.read(stringsProvider);
    final List<StyleSample> samples = _buildSamples();
    if (samples.isEmpty) {
      _snack(s['style.samples.empty']);
      return;
    }
    Navigator.of(context).pop(StyleSamplesResult(samples: samples));
  }

  Future<void> _aiExtract() async {
    final AppStrings s = ref.read(stringsProvider);
    final List<_SamplesDraft> active = _drafts
        .where((_SamplesDraft draft) => draft.text.text.trim().isNotEmpty)
        .take(_maxAiSegments)
        .toList(growable: false);
    if (active.isEmpty) {
      _snack(s['style.ai.empty']);
      return;
    }
    final String combined = _clipRunes(
      active.map((_SamplesDraft draft) => draft.text.text.trim()).join('\n\n'),
      _maxAiChars,
    );
    setState(() => _busy = true);
    bool popped = false;
    try {
      final StyleProfile extracted = await StyleExtractor(ref.read(runtimeProvider)).extract(
        storyId: widget.storyId,
        sampleText: combined,
      );
      if (!mounted) return;
      popped = true;
      Navigator.of(context).pop(
        StyleSamplesResult(samples: _buildSamples(), extracted: extracted),
      );
    } on AppException catch (error) {
      if (!mounted) return;
      _snack(styleErrorMessage(s, error));
    } finally {
      if (mounted && !popped) setState(() => _busy = false);
    }
  }

  void _addBlank() {
    setState(() => _drafts.add(_SamplesDraft.fromText('')));
  }

  void _remove(int index) {
    final _SamplesDraft draft = _drafts[index];
    setState(() => _drafts.removeAt(index));
    draft.dispose();
  }

  void _toggleKind(_SamplesDraft draft, SampleKind kind, bool selected) {
    setState(() {
      if (selected) {
        draft.kinds.add(kind);
      } else if (draft.kinds.length > 1) {
        draft.kinds.remove(kind);
      }
    });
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
                      Text(s['style.samples.feed'], style: theme.textTheme.titleLarge),
                      const SizedBox(height: 2),
                      Text(
                        s.t('style.samples.count', <String, Object?>{'n': _drafts.length}),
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
                  onPressed: _busy ? null : () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 4, 16, 16),
              children: <Widget>[
                Text(
                  s['style.samples.feedHint'],
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: scheme.onSurfaceVariant,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _paste,
                  minLines: 4,
                  maxLines: 8,
                  decoration: InputDecoration(
                    labelText: s['style.samples.pasteLabel'],
                    hintText: s['style.samples.pasteHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: <Widget>[
                    FilledButton.tonalIcon(
                      onPressed: _busy ? null : _parsePasted,
                      icon: const Icon(Icons.call_split, size: 18),
                      label: Text(s['style.samples.parse']),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy || _importing ? null : _importTxt,
                      icon: _importing
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.file_open_outlined, size: 18),
                      label: Text(s['style.samples.importTxt']),
                    ),
                    TextButton.icon(
                      onPressed: _busy ? null : _addBlank,
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(s['style.addSample']),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Card(
                  color: scheme.surfaceContainer,
                  shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Icon(Icons.auto_awesome_outlined, color: scheme.primary),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: <Widget>[
                              Text(s['style.ai.extract'], style: theme.textTheme.titleSmall),
                              const SizedBox(height: 4),
                              Text(
                                s.t('style.ai.hint', <String, Object?>{
                                  'segments': _maxAiSegments,
                                  'chars': _maxAiChars,
                                }),
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: scheme.onSurfaceVariant,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 12),
                if (_drafts.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Text(
                      s['style.samples.empty'],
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
                    child: OutlinedButton(
                      onPressed: _busy || _drafts.isEmpty ? null : _apply,
                      child: Text(s['style.samples.apply']),
                    ),
                  ),
                  const SizedBox(width: 10),
                  Expanded(
                    child: FilledButton.icon(
                      onPressed: _busy || _drafts.isEmpty ? null : _aiExtract,
                      icon: _busy
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Icon(Icons.auto_awesome, size: 18),
                      label: Text(_busy ? s['style.ai.busy'] : s['style.ai.extract']),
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
    final _SamplesDraft draft = _drafts[index];
    return Card(
      key: ValueKey<_SamplesDraft>(draft),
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
                  s.t('style.samples.item', <String, Object?>{'n': index + 1}),
                  style: theme.textTheme.labelLarge,
                ),
                const Spacer(),
                IconButton(
                  tooltip: s['style.removeSample'],
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: _busy ? null : () => _remove(index),
                ),
              ],
            ),
            TextField(
              controller: draft.text,
              minLines: 3,
              maxLines: 6,
              maxLength: _maxSegmentChars,
              decoration: InputDecoration(
                labelText: s['style.sampleText'],
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 4),
            Wrap(
              spacing: 6,
              children: <Widget>[
                for (final SampleKind kind in SampleKind.values)
                  FilterChip(
                    label: Text(s['style.kind.${kind.name}']),
                    selected: draft.kinds.contains(kind),
                    onSelected: _busy
                        ? null
                        : (bool selected) => _toggleKind(draft, kind, selected),
                  ),
              ],
            ),
            Row(
              children: <Widget>[
                Expanded(
                  child: Slider(
                    value: draft.weight.clamp(0.0, 2.0).toDouble(),
                    min: 0,
                    max: 2,
                    divisions: 20,
                    label: draft.weight.toStringAsFixed(1),
                    onChanged: _busy ? null : (double value) => setState(() => draft.weight = value),
                  ),
                ),
                SizedBox(
                  width: 72,
                  child: Text(
                    s.t('style.weight', <String, Object?>{
                      'value': draft.weight.toStringAsFixed(1),
                    }),
                    textAlign: TextAlign.end,
                    style: theme.textTheme.labelSmall,
                  ),
                ),
              ],
            ),
            if (draft.weight == 0)
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text(
                  s['style.samples.weightZero'],
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.error),
                ),
              ),
            TextField(
              controller: draft.note,
              decoration: InputDecoration(labelText: s['style.sampleNote']),
            ),
          ],
        ),
      ),
    );
  }
}

String _clipRunes(String text, int max) {
  if (text.runes.length <= max) return text;
  return String.fromCharCodes(text.runes.take(max));
}

class _SamplesDraft {
  _SamplesDraft({
    required this.text,
    required this.note,
    required this.kinds,
    required this.weight,
  });

  factory _SamplesDraft.fromText(String value) => _SamplesDraft(
        text: TextEditingController(text: value),
        note: TextEditingController(),
        kinds: <SampleKind>{SampleKind.story},
        weight: 1,
      );

  final TextEditingController text;
  final TextEditingController note;
  final Set<SampleKind> kinds;
  double weight;

  void dispose() {
    text.dispose();
    note.dispose();
  }
}
