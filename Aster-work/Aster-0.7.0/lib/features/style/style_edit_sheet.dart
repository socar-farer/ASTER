import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/context_compiler.dart';
import '../../core/domain/style.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'style_samples_sheet.dart';

/// Opens the full style editor as a bottom sheet.
///
/// [initial] may be null (blank draft), an existing profile, or an unsaved
/// draft from `StyleExtractor`. The sheet saves through `StyleDao` itself and
/// stays open so the user can see the refreshed effect preview; callers should
/// reload after the returned future completes.
Future<void> showStyleEditSheet(
  BuildContext context, {
  required String storyId,
  StyleProfile? initial,
}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext context) => FractionallySizedBox(
      heightFactor: 0.94,
      child: _StyleEditSheet(storyId: storyId, initial: initial),
    ),
  );
}

class _StyleEditSheet extends ConsumerStatefulWidget {
  const _StyleEditSheet({required this.storyId, this.initial});

  final String storyId;
  final StyleProfile? initial;

  @override
  ConsumerState<_StyleEditSheet> createState() => _StyleEditSheetState();
}

class _StyleEditSheetState extends ConsumerState<_StyleEditSheet> {
  late final TextEditingController _name;
  late final TextEditingController _narrative;
  late final TextEditingController _dialogue;
  late final TextEditingController _scene;
  late final TextEditingController _rhythm;
  late final TextEditingController _bannedInput;
  late final List<_SampleDraft> _samples;
  late List<String> _banned;
  late StylePov _pov;
  late StyleTense _tense;
  late final String _id;
  late final String? _storyId;
  late final bool _isDefault;
  late bool _isNew;
  bool _previewOpen = false;

  @override
  void initState() {
    super.initState();
    final StyleProfile? initial = widget.initial;
    final AppRuntime runtime = ref.read(runtimeProvider);
    _id = initial?.id ?? runtime.newId();
    _storyId = initial != null ? initial.storyId : widget.storyId;
    _isDefault = initial?.isDefault ?? false;
    _isNew = initial == null;
    _name = TextEditingController(text: initial?.name ?? '');
    _narrative = TextEditingController(text: initial?.narrativeStyle ?? '');
    _dialogue = TextEditingController(text: initial?.dialogueStyle ?? '');
    _scene = TextEditingController(text: initial?.sceneStyle ?? '');
    _rhythm = TextEditingController(text: initial?.sentenceRhythm ?? '');
    _bannedInput = TextEditingController();
    _banned = <String>[...?initial?.bannedPhrases];
    _pov = initial?.pov ?? StylePov.secondPerson;
    _tense = initial?.tense ?? StyleTense.present;
    _samples = (initial?.samples ?? const <StyleSample>[])
        .map(_SampleDraft.fromSample)
        .toList(growable: true);
    for (final _SampleDraft draft in _samples) {
      draft.attach(_onEdited);
    }
    _name.addListener(_onEdited);
    _narrative.addListener(_onEdited);
    _dialogue.addListener(_onEdited);
    _scene.addListener(_onEdited);
    _rhythm.addListener(_onEdited);
  }

  @override
  void dispose() {
    _name.dispose();
    _narrative.dispose();
    _dialogue.dispose();
    _scene.dispose();
    _rhythm.dispose();
    _bannedInput.dispose();
    for (final _SampleDraft draft in _samples) {
      draft.dispose();
    }
    super.dispose();
  }

  /// Rebuilds only while the preview is expanded: collapsed fields do not need
  /// a rebuild on every keystroke, and the preview is recomputed from the
  /// controllers when it opens.
  void _onEdited() {
    if (_previewOpen && mounted) setState(() {});
  }

  StyleProfile _buildProfile(AppStrings s, {bool forPreview = false}) {
    final String name = _name.text.trim();
    final List<String> banned = <String>[];
    for (final String raw in _banned) {
      final String phrase = raw.trim();
      if (phrase.isNotEmpty && !banned.contains(phrase)) banned.add(phrase);
    }
    final List<StyleSample> samples = <StyleSample>[];
    for (final _SampleDraft draft in _samples) {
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
    return StyleProfile(
      id: _id,
      name: name.isEmpty && forPreview ? s['style.untitled'] : name,
      narrativeStyle: _narrative.text.trim(),
      dialogueStyle: _dialogue.text.trim(),
      sceneStyle: _scene.text.trim(),
      pov: _pov,
      tense: _tense,
      sentenceRhythm: _rhythm.text.trim(),
      bannedPhrases: banned,
      samples: samples,
      storyId: _storyId,
      isDefault: _isDefault,
    );
  }

  void _save() {
    final AppStrings s = ref.read(stringsProvider);
    final StyleProfile profile = _buildProfile(s);
    if (profile.name.isEmpty) {
      _snack(s['style.nameRequired']);
      return;
    }
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.styles.upsert(profile, at: runtime.clock.nowUtc());
    invalidateData(ref);
    setState(() {
      _isNew = false;
      _previewOpen = true;
    });
    _snack(s['style.saved']);
  }

  Future<void> _copyPreview(AppStrings s) async {
    final String guide = buildStyleGuide(_buildProfile(s, forPreview: true));
    await Clipboard.setData(ClipboardData(text: guide));
    if (!mounted) return;
    _snack(s['style.copied']);
  }

  void _addBanned() {
    final String phrase = _bannedInput.text.trim();
    if (phrase.isEmpty) return;
    setState(() {
      if (!_banned.contains(phrase)) _banned.add(phrase);
      _bannedInput.clear();
    });
  }

  Future<void> _feedSamples(AppStrings s) async {
    final StyleSamplesResult? result = await showStyleSamplesSheet(
      context,
      storyId: widget.storyId,
    );
    if (!mounted || result == null) return;
    _applySamples(s, result);
  }

  /// Applies feeder output to the open draft. AI output fills the authored
  /// dimensions (the model inferred them from the same prose) while every fed
  /// excerpt is kept as a sample; duplicates by text are skipped.
  void _applySamples(AppStrings s, StyleSamplesResult result) {
    final StyleProfile? extracted = result.extracted;
    void append(List<StyleSample> incoming) {
      for (final StyleSample sample in incoming) {
        final String text = sample.text.trim();
        if (text.isEmpty) continue;
        if (_samples.any((_SampleDraft draft) => draft.text.text.trim() == text)) {
          continue;
        }
        final _SampleDraft draft = _SampleDraft.fromSample(sample);
        draft.attach(_onEdited);
        _samples.add(draft);
      }
    }

    setState(() {
      if (extracted != null) {
        if (_name.text.trim().isEmpty && extracted.name.trim().isNotEmpty) {
          _name.text = extracted.name.trim();
        }
        _narrative.text = extracted.narrativeStyle;
        _dialogue.text = extracted.dialogueStyle;
        _scene.text = extracted.sceneStyle;
        _rhythm.text = extracted.sentenceRhythm;
        _banned = List<String>.of(extracted.bannedPhrases);
        _pov = extracted.pov;
        _tense = extracted.tense;
        append(result.samples);
        append(extracted.samples);
      } else {
        append(result.samples);
      }
      _previewOpen = true;
    });
    _snack(s[extracted != null ? 'style.ai.filled' : 'style.samples.applied']);
  }

  void _addSample() {
    final _SampleDraft draft = _SampleDraft.blank();
    draft.attach(_onEdited);
    setState(() => _samples.add(draft));
  }

  void _removeSample(int index) {
    final _SampleDraft draft = _samples[index];
    setState(() => _samples.removeAt(index));
    draft.dispose();
  }

  void _toggleKind(_SampleDraft draft, SampleKind kind, bool selected) {
    setState(() {
      if (selected) {
        draft.kinds.add(kind);
      } else if (draft.kinds.length > 1) {
        // At least one kind keeps the sample from being unreachable; clearing
        // the last chip would silently drop it from every dimension.
        draft.kinds.remove(kind);
      }
    });
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(milliseconds: 1400)),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final StyleProfile preview = _buildProfile(s, forPreview: true);

    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    _isNew ? s['style.createTitle'] : s['style.editTitle'],
                    style: theme.textTheme.titleLarge,
                  ),
                ),
                IconButton(
                  tooltip: s['common.close'],
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
                const SizedBox(width: 4),
                FilledButton.icon(
                  onPressed: _save,
                  icon: const Icon(Icons.check, size: 18),
                  label: Text(s['common.save']),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 32),
              children: <Widget>[
                _previewCard(s, theme, scheme, preview),
                const SizedBox(height: 14),
                TextField(
                  controller: _name,
                  textInputAction: TextInputAction.next,
                  decoration: InputDecoration(
                    labelText: s['style.name'],
                    hintText: s['style.nameHint'],
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _narrative,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: s['style.narrative'],
                    hintText: s['style.narrativeHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _dialogue,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: s['style.dialogue'],
                    hintText: s['style.dialogueHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 12),
                TextField(
                  controller: _scene,
                  minLines: 2,
                  maxLines: 4,
                  decoration: InputDecoration(
                    labelText: s['style.scene'],
                    hintText: s['style.sceneHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 16),
                _label(s['style.pov'], theme, scheme),
                const SizedBox(height: 6),
                SegmentedButton<StylePov>(
                  showSelectedIcon: false,
                  segments: <ButtonSegment<StylePov>>[
                    ButtonSegment<StylePov>(
                      value: StylePov.firstPerson,
                      label: Text(s['style.pov.first']),
                    ),
                    ButtonSegment<StylePov>(
                      value: StylePov.secondPerson,
                      label: Text(s['style.pov.second']),
                    ),
                    ButtonSegment<StylePov>(
                      value: StylePov.thirdPerson,
                      label: Text(s['style.pov.third']),
                    ),
                  ],
                  selected: <StylePov>{_pov},
                  onSelectionChanged: (Set<StylePov> selected) =>
                      setState(() => _pov = selected.first),
                ),
                const SizedBox(height: 16),
                _label(s['style.tense'], theme, scheme),
                const SizedBox(height: 6),
                SegmentedButton<StyleTense>(
                  showSelectedIcon: false,
                  segments: <ButtonSegment<StyleTense>>[
                    ButtonSegment<StyleTense>(
                      value: StyleTense.past,
                      label: Text(s['style.tense.past']),
                    ),
                    ButtonSegment<StyleTense>(
                      value: StyleTense.present,
                      label: Text(s['style.tense.present']),
                    ),
                  ],
                  selected: <StyleTense>{_tense},
                  onSelectionChanged: (Set<StyleTense> selected) =>
                      setState(() => _tense = selected.first),
                ),
                const SizedBox(height: 16),
                TextField(
                  controller: _rhythm,
                  minLines: 1,
                  maxLines: 3,
                  decoration: InputDecoration(
                    labelText: s['style.rhythm'],
                    hintText: s['style.rhythmHint'],
                    alignLabelWithHint: true,
                  ),
                ),
                const SizedBox(height: 20),
                _bannedEditor(s, theme, scheme),
                const SizedBox(height: 20),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(s['style.samples'], style: theme.textTheme.titleMedium),
                    ),
                    TextButton.icon(
                      onPressed: _addSample,
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(s['style.addSample']),
                    ),
                  ],
                ),
                Text(
                  s['style.samplesHint'],
                  style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
                ),
                const SizedBox(height: 8),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton.icon(
                    onPressed: () => _feedSamples(s),
                    icon: const Icon(Icons.playlist_add, size: 18),
                    label: Text(s['style.samples.feed']),
                  ),
                ),
                const SizedBox(height: 8),
                if (_samples.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    child: Text(
                      s['style.samplesEmpty'],
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  for (int i = 0; i < _samples.length; i++) _sampleCard(s, i, theme, scheme),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _previewCard(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    StyleProfile preview,
  ) {
    final String guide = buildStyleGuide(preview);
    return Card(
      color: scheme.surfaceContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Column(
        children: <Widget>[
          ListTile(
            title: Text(s['style.effectPreview']),
            subtitle: Text(s['style.effectPreviewHint']),
            trailing: Icon(_previewOpen ? Icons.expand_less : Icons.expand_more),
            onTap: () => setState(() => _previewOpen = !_previewOpen),
          ),
          if (_previewOpen)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 8, 12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Align(
                    alignment: Alignment.centerRight,
                    child: TextButton.icon(
                      onPressed: () => _copyPreview(s),
                      icon: const Icon(Icons.content_copy, size: 16),
                      label: Text(s['common.copy']),
                    ),
                  ),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: scheme.surfaceContainerHigh,
                      borderRadius: BorderRadius.circular(16),
                    ),
                    child: SelectableText(
                      guide,
                      style: theme.textTheme.bodySmall?.copyWith(
                        fontFamily: 'monospace',
                        height: 1.5,
                      ),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  Widget _bannedEditor(AppStrings s, ThemeData theme, ColorScheme scheme) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(s['style.banned'], style: theme.textTheme.titleMedium),
        const SizedBox(height: 6),
        if (_banned.isEmpty)
          Text(
            s['style.bannedEmpty'],
            style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          )
        else
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: <Widget>[
              for (final String phrase in _banned)
                InputChip(
                  label: Text(phrase),
                  deleteIcon: const Icon(Icons.close, size: 16),
                  onDeleted: () => setState(() => _banned.remove(phrase)),
                ),
            ],
          ),
        const SizedBox(height: 6),
        TextField(
          controller: _bannedInput,
          textInputAction: TextInputAction.done,
          onSubmitted: (String _) => _addBanned(),
          decoration: InputDecoration(
            labelText: s['style.bannedAdd'],
            hintText: s['style.bannedHint'],
            suffixIcon: IconButton(
              tooltip: s['style.bannedAdd'],
              icon: const Icon(Icons.add),
              onPressed: _addBanned,
            ),
          ),
        ),
      ],
    );
  }

  Widget _sampleCard(AppStrings s, int index, ThemeData theme, ColorScheme scheme) {
    final _SampleDraft draft = _samples[index];
    return Card(
      key: ValueKey<_SampleDraft>(draft),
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
                  s.t('style.sampleIndex', <String, Object?>{'n': index + 1}),
                  style: theme.textTheme.labelLarge,
                ),
                if (draft.kinds.length > 1) ...<Widget>[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.tertiaryContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      s['style.composite'],
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onTertiaryContainer,
                      ),
                    ),
                  ),
                ],
                const Spacer(),
                IconButton(
                  tooltip: s['style.removeSample'],
                  icon: const Icon(Icons.delete_outline, size: 20),
                  onPressed: () => _removeSample(index),
                ),
              ],
            ),
            TextField(
              controller: draft.text,
              minLines: 3,
              maxLines: 6,
              decoration: InputDecoration(
                labelText: s['style.sampleText'],
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              children: <Widget>[
                for (final SampleKind kind in SampleKind.values)
                  FilterChip(
                    label: Text(s['style.kind.${kind.name}']),
                    selected: draft.kinds.contains(kind),
                    onSelected: (bool selected) => _toggleKind(draft, kind, selected),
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
                    onChanged: (double value) => setState(() => draft.weight = value),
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
            TextField(
              controller: draft.note,
              decoration: InputDecoration(labelText: s['style.sampleNote']),
            ),
          ],
        ),
      ),
    );
  }

  Widget _label(String text, ThemeData theme, ColorScheme scheme) {
    return Text(
      text,
      style: theme.textTheme.labelMedium?.copyWith(color: scheme.onSurfaceVariant),
    );
  }
}

class _SampleDraft {
  _SampleDraft({
    required this.text,
    required this.note,
    required this.kinds,
    required this.weight,
  });

  factory _SampleDraft.blank() => _SampleDraft(
        text: TextEditingController(),
        note: TextEditingController(),
        kinds: <SampleKind>{SampleKind.story},
        weight: 1,
      );

  factory _SampleDraft.fromSample(StyleSample sample) => _SampleDraft(
        text: TextEditingController(text: sample.text),
        note: TextEditingController(text: sample.note),
        kinds: sample.kinds.isEmpty ? <SampleKind>{SampleKind.story} : sample.kinds.toSet(),
        weight: sample.weight.clamp(0.0, 2.0).toDouble(),
      );

  final TextEditingController text;
  final TextEditingController note;
  final Set<SampleKind> kinds;
  double weight;

  void attach(VoidCallback listener) {
    text.addListener(listener);
    note.addListener(listener);
  }

  void dispose() {
    text.dispose();
    note.dispose();
  }
}
