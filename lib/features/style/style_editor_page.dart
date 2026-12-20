import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/domain/style.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/style_extractor.dart';
import '../../l10n/strings.dart';
import 'style_edit_sheet.dart';
import 'style_error_message.dart';
import 'style_preview_sheet.dart';

/// Entry point used by the play/settings menus. The caller owns navigation.
Future<void> openStyleEditor(BuildContext context, {required String storyId}) async {
  await Navigator.of(context).push<void>(
    MaterialPageRoute<void>(
      builder: (BuildContext context) => StyleEditorPage(storyId: storyId),
    ),
  );
}

/// Lists every style visible to [storyId] (global plus story-scoped), lets the
/// user bind one to the story, and edits them in [showStyleEditSheet].
class StyleEditorPage extends ConsumerStatefulWidget {
  const StyleEditorPage({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<StyleEditorPage> createState() => _StyleEditorPageState();
}

class _StyleEditorPageState extends ConsumerState<StyleEditorPage> {
  List<StyleProfile> _styles = const <StyleProfile>[];
  Map<String, int> _boundCounts = const <String, int>{};
  StyleProfile? _current;
  bool _missingStory = false;
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _loadData();
  }

  void _loadData() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) {
      _missingStory = true;
      _styles = const <StyleProfile>[];
      _boundCounts = const <String, int>{};
      _current = null;
      return;
    }
    _missingStory = false;
    final String? boundId = story.settings.styleProfileId;
    _current = boundId == null ? null : runtime.styles.byId(boundId);
    _styles = runtime.styles.all(storyId: widget.storyId);
    final Map<String, int> counts = <String, int>{};
    for (final Story candidate in runtime.stories.recent(limit: 200)) {
      final String? id = candidate.settings.styleProfileId;
      if (id != null) counts[id] = (counts[id] ?? 0) + 1;
    }
    _boundCounts = counts;
  }

  void _reload() {
    setState(_loadData);
  }

  void _snack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(milliseconds: 1400)),
    );
  }

  void _setCurrent(AppStrings s, StyleProfile profile) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    runtime.stories.updateSettings(
      widget.storyId,
      story.settings.copyWith(styleProfileId: profile.id),
    );
    invalidateData(ref);
    _reload();
    _snack(s.t('style.setCurrentDone', <String, Object?>{'name': profile.name}));
  }

  void _setDefault(AppStrings s, StyleProfile profile) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final DateTime at = runtime.clock.nowUtc();
    for (final StyleProfile other in runtime.styles.all()) {
      if (other.id == profile.id || !other.isDefault) continue;
      runtime.styles.upsert(other.copyWith(isDefault: false), at: at);
    }
    runtime.styles.upsert(profile.copyWith(isDefault: true), at: at);
    invalidateData(ref);
    _reload();
    _snack(s.t('style.defaultDone', <String, Object?>{'name': profile.name}));
  }

  void _duplicate(AppStrings s, StyleProfile profile) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final StyleProfile copy = StyleProfile(
      id: runtime.newId(),
      name: s.t('style.duplicateName', <String, Object?>{'name': profile.name}),
      narrativeStyle: profile.narrativeStyle,
      dialogueStyle: profile.dialogueStyle,
      sceneStyle: profile.sceneStyle,
      pov: profile.pov,
      tense: profile.tense,
      sentenceRhythm: profile.sentenceRhythm,
      bannedPhrases: profile.bannedPhrases,
      samples: profile.samples,
      storyId: profile.storyId,
      isDefault: false,
    );
    runtime.styles.upsert(copy, at: runtime.clock.nowUtc());
    invalidateData(ref);
    _reload();
    _snack(s.t('style.duplicated', <String, Object?>{'name': copy.name}));
  }

  Future<void> _delete(AppStrings s, StyleProfile profile) async {
    final bool bound = _current?.id == profile.id;
    final String confirm = s.t('style.deleteConfirm', <String, Object?>{'name': profile.name});
    final int boundCount = _boundCounts[profile.id] ?? 0;
    final String hint = boundCount > 0
        ? s.t('style.deleteFallback', <String, Object?>{'n': boundCount})
        : (bound ? s['style.deleteBoundHint'] : '');
    final String content = hint.isEmpty ? confirm : '$confirm\n\n$hint';
    final bool? confirmed = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['style.deleteTitle']),
        content: Text(content),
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
    if (confirmed != true || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    runtime.styles.delete(profile.id);
    if (bound) {
      final Story? story = runtime.stories.byId(widget.storyId);
      if (story != null) {
        // StorySettings.copyWith cannot clear a nullable field, so round-trip
        // through JSON and null the key explicitly.
        final Map<String, Object?> json = story.settings.toJson();
        json['styleProfileId'] = null;
        runtime.stories.updateSettings(widget.storyId, StorySettings.fromJson(json));
      }
    }
    invalidateData(ref);
    _reload();
  }

  Future<void> _openEdit(StyleProfile? initial) async {
    await showStyleEditSheet(context, storyId: widget.storyId, initial: initial);
    if (!mounted) return;
    _reload();
  }

  Future<void> _openNewMenu() async {
    final AppStrings s = ref.read(stringsProvider);
    final _NewMode? mode = await showModalBottomSheet<_NewMode>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext context) => SafeArea(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            ListTile(
              leading: const Icon(Icons.edit_outlined),
              title: Text(s['style.newBlank']),
              subtitle: Text(s['style.newBlankHint']),
              onTap: () => Navigator.of(context).pop(_NewMode.blank),
            ),
            ListTile(
              leading: const Icon(Icons.content_copy_outlined),
              title: Text(s['style.newCopy']),
              subtitle: Text(s['style.newCopyHint']),
              onTap: () => Navigator.of(context).pop(_NewMode.copy),
            ),
            ListTile(
              leading: const Icon(Icons.auto_awesome_outlined),
              title: Text(s['style.extract']),
              subtitle: Text(s['style.extractHint']),
              onTap: () => Navigator.of(context).pop(_NewMode.extract),
            ),
            const SizedBox(height: 8),
          ],
        ),
      ),
    );
    if (!mounted || mode == null) return;
    if (mode == _NewMode.blank) {
      await _openEdit(null);
    } else if (mode == _NewMode.copy) {
      final StyleProfile? source = await _pickSource(s);
      if (!mounted || source == null) return;
      await _openEdit(_copyDraft(s, source));
    } else {
      await _extract();
    }
  }

  /// Builds an unsaved copy so the user can adjust it before the first save.
  StyleProfile _copyDraft(AppStrings s, StyleProfile source) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    return StyleProfile(
      id: runtime.newId(),
      name: s.t('style.duplicateName', <String, Object?>{'name': source.name}),
      narrativeStyle: source.narrativeStyle,
      dialogueStyle: source.dialogueStyle,
      sceneStyle: source.sceneStyle,
      pov: source.pov,
      tense: source.tense,
      sentenceRhythm: source.sentenceRhythm,
      bannedPhrases: source.bannedPhrases,
      samples: source.samples,
      storyId: source.storyId,
      isDefault: false,
    );
  }

  Future<StyleProfile?> _pickSource(AppStrings s) async {
    final List<StyleProfile> sources = _styles;
    return showModalBottomSheet<StyleProfile>(
      context: context,
      showDragHandle: true,
      builder: (BuildContext context) => SafeArea(
        child: sources.isEmpty
            ? Padding(
                padding: const EdgeInsets.all(24),
                child: Text(s['style.empty']),
              )
            : ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.only(bottom: 8),
                children: <Widget>[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        Text(s['style.copyFromTitle'], style: Theme.of(context).textTheme.titleMedium),
                        const SizedBox(height: 2),
                        Text(
                          s['style.copyFromHint'],
                          style: Theme.of(context).textTheme.bodySmall?.copyWith(
                                color: Theme.of(context).colorScheme.onSurfaceVariant,
                              ),
                        ),
                      ],
                    ),
                  ),
                  for (final StyleProfile profile in sources)
                    ListTile(
                      title: Text(profile.name),
                      subtitle: Text(_meta(s, profile)),
                      onTap: () => Navigator.of(context).pop(profile),
                    ),
                ],
              ),
      ),
    );
  }

  Future<void> _extract() async {
    final _ExtractInput? input = await showDialog<_ExtractInput>(
      context: context,
      builder: (BuildContext context) => const _ExtractDialog(),
    );
    if (!mounted || input == null) return;
    setState(() => _busy = true);
    try {
      final StyleProfile draft = await StyleExtractor(ref.read(runtimeProvider)).extract(
        storyId: widget.storyId,
        sampleText: input.sample,
        name: input.name,
      );
      if (!mounted) return;
      await showStyleEditSheet(context, storyId: widget.storyId, initial: draft);
      if (!mounted) return;
      _reload();
    } on AppException catch (error) {
      if (!mounted) return;
      _showError(error);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  void _showError(AppException error) {
    final AppStrings s = ref.read(stringsProvider);
    _snack(styleErrorMessage(s, error));
  }

  Future<void> _preview(StyleProfile profile) => showStylePreview(context, style: profile);

  String _meta(AppStrings s, StyleProfile profile) {
    final String scope =
        profile.storyId == null ? s['style.globalScope'] : s['style.storyScope'];
    return s.t('style.meta', <String, Object?>{
      'scope': scope,
      'pov': s[_povKey(profile.pov)],
      'tense': s[_tenseKey(profile.tense)],
      'samples': profile.samples.length,
      'banned': profile.bannedPhrases.length,
    });
  }

  static String _povKey(StylePov pov) => switch (pov) {
        StylePov.firstPerson => 'style.pov.first',
        StylePov.secondPerson => 'style.pov.second',
        StylePov.thirdPerson => 'style.pov.third',
      };

  static String _tenseKey(StyleTense tense) => switch (tense) {
        StyleTense.past => 'style.tense.past',
        StyleTense.present => 'style.tense.present',
      };

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;

    return Scaffold(
      appBar: AppBar(
        title: Text(s['style.title']),
        actions: <Widget>[
          IconButton(
            tooltip: s['style.new'],
            icon: const Icon(Icons.add),
            onPressed: _missingStory || _busy ? null : _openNewMenu,
          ),
        ],
      ),
      body: _missingStory
          ? Center(child: Text(s['common.error']))
          : ListView(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 96),
              children: <Widget>[
                if (_busy)
                  const Padding(
                    padding: EdgeInsets.only(bottom: 10),
                    child: LinearProgressIndicator(minHeight: 2),
                  ),
                _currentCard(s, theme, scheme),
                const SizedBox(height: 20),
                Row(
                  children: <Widget>[
                    Expanded(
                      child: Text(s['style.listTitle'], style: theme.textTheme.titleMedium),
                    ),
                    TextButton.icon(
                      onPressed: _busy ? null : _openNewMenu,
                      icon: const Icon(Icons.add, size: 18),
                      label: Text(s['style.new']),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                if (_styles.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 20),
                    child: Text(
                      s['style.empty'],
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                  )
                else
                  for (final StyleProfile profile in _styles) _styleCard(s, theme, scheme, profile),
              ],
            ),
    );
  }

  Widget _currentCard(AppStrings s, ThemeData theme, ColorScheme scheme) {
    final StyleProfile? current = _current;
    return Card(
      color: scheme.surfaceContainer,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 10, 8, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s['style.current'],
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: scheme.onSurfaceVariant,
                    ),
                  ),
                ),
                TextButton.icon(
                  onPressed: current == null ? null : () => _preview(current),
                  icon: const Icon(Icons.visibility_outlined, size: 18),
                  label: Text(s['style.preview']),
                ),
              ],
            ),
            Row(
              children: <Widget>[
                Flexible(
                  child: Text(
                    current?.name ?? s['style.unbound'],
                    style: theme.textTheme.titleLarge,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (current != null) ...<Widget>[
                  const SizedBox(width: 8),
                  Container(
                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                    decoration: BoxDecoration(
                      color: scheme.primaryContainer,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Text(
                      s['style.inUseBadge'],
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onPrimaryContainer,
                      ),
                    ),
                  ),
                ],
              ],
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                current == null ? s['style.unboundHint'] : _meta(s, current),
                style: theme.textTheme.bodySmall?.copyWith(
                  color: scheme.onSurfaceVariant,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _styleCard(
    AppStrings s,
    ThemeData theme,
    ColorScheme scheme,
    StyleProfile profile,
  ) {
    final bool bound = _current?.id == profile.id;
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: scheme.surfaceContainerHigh,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: InkWell(
        onTap: _busy ? null : () => _openEdit(profile),
        child: Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 4, 10),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Flexible(
                          child: Text(
                            profile.name,
                            style: theme.textTheme.titleMedium,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (bound) ...<Widget>[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: scheme.primaryContainer,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              s['style.currentBadge'],
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onPrimaryContainer,
                              ),
                            ),
                          ),
                        ],
                        if (profile.isDefault) ...<Widget>[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                            decoration: BoxDecoration(
                              color: scheme.tertiaryContainer,
                              borderRadius: BorderRadius.circular(999),
                            ),
                            child: Text(
                              s['style.defaultBadge'],
                              style: theme.textTheme.labelSmall?.copyWith(
                                color: scheme.onTertiaryContainer,
                              ),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 3),
                    Text(
                      _meta(s, profile),
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      s.t('style.boundCount', <String, Object?>{
                        'n': _boundCounts[profile.id] ?? 0,
                      }),
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: scheme.onSurfaceVariant,
                      ),
                    ),
                    if (!bound) ...<Widget>[
                      const SizedBox(height: 4),
                      OutlinedButton.icon(
                        onPressed: _busy ? null : () => _setCurrent(s, profile),
                        icon: const Icon(Icons.push_pin_outlined, size: 16),
                        label: Text(s['style.bindStory']),
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.compact,
                          padding: const EdgeInsets.symmetric(horizontal: 10),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              PopupMenuButton<_RowAction>(
                tooltip: s['style.actions'],
                icon: const Icon(Icons.more_vert),
                onSelected: (_RowAction action) {
                  switch (action) {
                    case _RowAction.setCurrent:
                      _setCurrent(s, profile);
                      break;
                    case _RowAction.setDefault:
                      _setDefault(s, profile);
                      break;
                    case _RowAction.duplicate:
                      _duplicate(s, profile);
                      break;
                    case _RowAction.delete:
                      _delete(s, profile);
                      break;
                  }
                },
                itemBuilder: (BuildContext context) => <PopupMenuEntry<_RowAction>>[
                  PopupMenuItem<_RowAction>(
                    value: _RowAction.setCurrent,
                    enabled: !bound,
                    child: Text(s['style.setCurrent']),
                  ),
                  PopupMenuItem<_RowAction>(
                    value: _RowAction.setDefault,
                    enabled: profile.storyId == null && !profile.isDefault,
                    child: Text(s['style.setDefault']),
                  ),
                  PopupMenuItem<_RowAction>(
                    value: _RowAction.duplicate,
                    child: Text(s['style.duplicate']),
                  ),
                  PopupMenuItem<_RowAction>(
                    value: _RowAction.delete,
                    child: Text(s['common.delete']),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

enum _NewMode { blank, copy, extract }

enum _RowAction { setCurrent, setDefault, duplicate, delete }

class _ExtractInput {
  const _ExtractInput({required this.sample, required this.name});

  final String sample;
  final String name;
}

class _ExtractDialog extends ConsumerStatefulWidget {
  const _ExtractDialog();

  @override
  ConsumerState<_ExtractDialog> createState() => _ExtractDialogState();
}

class _ExtractDialogState extends ConsumerState<_ExtractDialog> {
  final TextEditingController _sample = TextEditingController();
  final TextEditingController _name = TextEditingController();
  String? _error;

  @override
  void dispose() {
    _sample.dispose();
    _name.dispose();
    super.dispose();
  }

  void _submit(AppStrings s) {
    final String sample = _sample.text.trim();
    if (sample.isEmpty) {
      setState(() => _error = s['style.extractEmpty']);
      return;
    }
    Navigator.of(context).pop(_ExtractInput(sample: sample, name: _name.text.trim()));
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    return AlertDialog(
      title: Text(s['style.extractTitle']),
      content: SizedBox(
        width: 520,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Text(
                s['style.extractHint'],
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _sample,
                minLines: 6,
                maxLines: 10,
                autofocus: true,
                onChanged: (String _) {
                  if (_error != null) setState(() => _error = null);
                },
                decoration: InputDecoration(
                  labelText: s['style.extractSampleLabel'],
                  hintText: s['style.extractSampleHint'],
                  alignLabelWithHint: true,
                  errorText: _error,
                ),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _name,
                decoration: InputDecoration(labelText: s['style.extractNameLabel']),
              ),
            ],
          ),
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () => _submit(s),
          child: Text(s['style.extractStart']),
        ),
      ],
    );
  }
}
