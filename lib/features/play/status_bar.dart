// Optional in-chat status bar.
//
// The bar is a view over StoryState: every field points at a canonical state
// path, so model patches and user edits both show up here immediately. Fields
// are chosen and renamed by the reader, and the whole bar can be switched off
// per story from the play menu or story settings.
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/character_state.dart';
import '../../core/context/state_view.dart' show StateGroup, StateLeaf, formatStateValue, groupState;
import '../../core/domain/story.dart';
import '../../core/domain/story_state.dart';
import '../../core/domain/world.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/story_session.dart';
import '../../l10n/strings.dart';
import '../art/art.dart';

/// One rendered bar chip with its resolved path/value and optional character.
class _BarEntry {
  const _BarEntry({
    required this.item,
    required this.path,
    required this.value,
    this.character,
    this.isSpeaker = false,
    this.isAway = false,
  });

  final StatusBarItem item;
  final String path;
  final Object? value;
  final Character? character;
  final bool isSpeaker;
  final bool isAway;
}

/// Compact, horizontally scrollable status bar shown above the transcript.
class StatusBarView extends ConsumerStatefulWidget {
  const StatusBarView({
    super.key,
    required this.storyId,
    required this.state,
    required this.strings,
    required this.onEditValue,
    required this.onManage,
    this.speakerId,
  });

  final String storyId;
  final StoryState state;
  final AppStrings strings;
  final void Function(String path, Object? value) onEditValue;
  final VoidCallback onManage;

  /// Active speaker for character-bound fields. Null during narration/solo
  /// turns; other present characters with bound fields still show (dimmed /
  /// after the speaker) instead of disappearing silently.
  final String? speakerId;

  static String _displayValue(Object? value, AppStrings strings) {
    if (value == null) return '—';
    if (value is String) return value.trim().isEmpty ? '—' : value.trim();
    if (value is bool) return value ? strings['common.yes'] : strings['common.no'];
    if (value is num) return formatStateValue(value);
    if (value is List || value is Map) return formatStateValue(value);
    return value.toString();
  }

  static String _editableText(Object? value) {
    if (value == null) return '';
    if (value is String) return value;
    if (value is bool) return value ? 'true' : 'false';
    if (value is num) return formatStateValue(value);
    if (value is List || value is Map) {
      try {
        return const JsonEncoder.withIndent('  ').convert(value);
      } on Object {
        return formatStateValue(value);
      }
    }
    return value.toString();
  }

  @override
  ConsumerState<StatusBarView> createState() => _StatusBarViewState();
}

class _StatusBarViewState extends ConsumerState<StatusBarView> {
  final Map<String, String> _previousText = <String, String>{};
  Set<String> _changed = <String>{};
  StoryState? _lastState;
  String? _lastStoryId;

  void _detectChanges(StoryState state) {
    if (identical(state, _lastState) && widget.storyId == _lastStoryId) return;
    final bool sameStory = widget.storyId == _lastStoryId;
    final Set<String> changed = <String>{};
    if (sameStory && _lastState != null) {
      final Map<String, String> current = <String, String>{};
      for (final String path in state.leafPaths()) {
        final String text = formatStateValue(state.read(path));
        current[path] = text;
        if (_previousText.containsKey(path) && _previousText[path] != text) {
          changed.add(path);
        }
      }
      for (final String path in _previousText.keys) {
        if (!current.containsKey(path)) changed.add(path);
      }
      _previousText
        ..clear()
        ..addAll(current);
    } else {
      _previousText.clear();
      for (final String path in state.leafPaths()) {
        _previousText[path] = formatStateValue(state.read(path));
      }
    }
    _changed = changed;
    _lastState = state;
    _lastStoryId = widget.storyId;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings strings = widget.strings;
    final StoryState state = widget.state;
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    final StorySettings settings = story?.settings ?? StorySettings.defaults;
    final List<StatusBarItem> allItems = settings.effectiveStatusBarItems;
    final List<Character> cast = story == null
        ? const <Character>[]
        : runtime.worlds.characters(story.worldId);
    final Set<String> away = settings.awayCharacterIds.toSet();
    _detectChanges(state);
    final bool reduceMotion = MediaQuery.of(context).disableAnimations;

    final List<_BarEntry> storyEntries = <_BarEntry>[];
    final List<StatusBarItem> storyItems =
        allItems.where((StatusBarItem e) => !e.isCharacterBound).toList(growable: false);
    for (final StatusBarItem item in storyItems) {
      final String path = item.resolvePath();
      if (validatePath(path) != null) continue;
      storyEntries.add(_BarEntry(item: item, path: path, value: state.read(path)));
    }

    // Character-bound fields: group by character, current speaker first, then
    // present cast, then away cast (dimmed but still reachable).
    final List<_BarEntry> characterEntries = <_BarEntry>[];
    final List<Character> orderedCast = List<Character>.of(cast.where((Character c) => !c.isNarrator))
      ..sort((Character a, Character b) {
        final int aRank = a.id == widget.speakerId ? 0 : (away.contains(a.id) ? 2 : 1);
        final int bRank = b.id == widget.speakerId ? 0 : (away.contains(b.id) ? 2 : 1);
        if (aRank != bRank) return aRank.compareTo(bRank);
        final int byImportance = b.importance.compareTo(a.importance);
        return byImportance != 0 ? byImportance : a.sortOrder.compareTo(b.sortOrder);
      });
    for (final Character c in orderedCast) {
      final List<StatusBarItem> bound = allItems
          .where((StatusBarItem item) =>
              item.isCharacterBound &&
              (item.characterId == c.id ||
                  item.characterId == c.name ||
                  c.aliases.contains(item.characterId) ||
                  item.characterId == null))
          .toList(growable: false);
      for (final StatusBarItem item in bound) {
        final String path = CharacterStateResolver.resolveTemplatePath(state, item.path, c);
        if (validatePath(path) != null) continue;
        characterEntries.add(_BarEntry(
          item: item,
          path: path,
          value: state.read(path),
          character: c,
          isSpeaker: c.id == widget.speakerId,
          isAway: away.contains(c.id),
        ));
      }
    }

    final List<_BarEntry> ordered = <_BarEntry>[
      ...storyEntries.where((_BarEntry e) => e.item.pinned),
      ...characterEntries.where((_BarEntry e) => e.item.pinned),
      ...storyEntries.where((_BarEntry e) => !e.item.pinned),
      ...characterEntries.where((_BarEntry e) => !e.item.pinned),
    ];
    // Simple mode shows the first 5 fields; the rest are one tap away.
    final List<_BarEntry> visible = ordered.take(5).toList(growable: false);
    final int hiddenCount = ordered.length - visible.length;

    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool hasCharacterSection = visible.any((_BarEntry e) => e.character != null);

    return Container(
      decoration: BoxDecoration(
        color: scheme.surfaceContainerLow,
        border: Border(bottom: BorderSide(color: scheme.outlineVariant)),
      ),
      child: Row(
        children: <Widget>[
          const SizedBox(width: 12),
          Icon(
            hasCharacterSection ? Icons.badge_outlined : Icons.dashboard_customize_outlined,
            size: 16,
            color: scheme.primary,
          ),
          const SizedBox(width: 6),
          Expanded(
            child: SizedBox(
              height: 48,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemCount: visible.length,
                separatorBuilder: (_, __) => const SizedBox(width: 6),
                itemBuilder: (BuildContext context, int index) {
                  final _BarEntry entry = visible[index];
                  final String value = StatusBarView._displayValue(entry.value, strings);
                  final bool showSectionDivider = entry.character != null &&
                      visible.take(index).any((_BarEntry e) => e.character == null);
                  Widget withDivider(Widget chip) {
                    if (!showSectionDivider) return chip;
                    return Row(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        Container(
                          width: 1,
                          height: 24,
                          margin: const EdgeInsets.only(right: 6),
                          color: scheme.outlineVariant,
                        ),
                        chip,
                      ],
                    );
                  }

                  Widget buildChip(double flash) => _StatusChip(
                        label: entry.item.label,
                        value: value,
                        character: entry.character,
                        highlighted: entry.isSpeaker,
                        dimmed: entry.isAway,
                        flash: flash,
                        onTap: () => _editValue(context, entry),
                        onLongPress: widget.onManage,
                      );
                  final Widget chip = withDivider(buildChip(0));
                  if (!_changed.contains(entry.path) || reduceMotion) return chip;
                  // Committed state changed: a short one-shot highlight; no
                  // timers and no prediction of unconfirmed pending patches.
                  return TweenAnimationBuilder<double>(
                    key: ValueKey<String>('${entry.path}=$value'),
                    tween: Tween<double>(begin: 1, end: 0),
                    duration: const Duration(milliseconds: 700),
                    builder: (BuildContext context, double t, Widget? child) =>
                        withDivider(buildChip(t)),
                  );
                },
              ),
            ),
          ),
          if (hiddenCount > 0)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                minimumSize: const Size(44, 44),
              ),
              onPressed: widget.onManage,
              child: Text('+$hiddenCount'),
            ),
          IconButton(
            tooltip: strings['statusBar.manage'],
            icon: const Icon(Icons.tune, size: 18),
            constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
            onPressed: widget.onManage,
          ),
        ],
      ),
    );
  }

  Future<void> _editValue(BuildContext context, _BarEntry entry) async {
    final StatusValueEditResult outcome = await showStatusValueEditor(
      context,
      item: entry.item,
      path: entry.path,
      existing: entry.value,
      strings: widget.strings,
      characterName: entry.character?.name,
    );
    if (outcome.cancelled || !context.mounted) return;
    try {
      widget.onEditValue(entry.path, outcome.value);
    } on AppException catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message)),
      );
    }
  }

}

class _EditOutcome {
  const _EditOutcome.cancelled() : cancelled = true, value = null;
  const _EditOutcome.value(this.value) : cancelled = false;

  final bool cancelled;
  final Object? value;
}

/// Result of [showStatusValueEditor]: distinguishes cancel from clearing a
/// value (which is a successful edit with `value == null`).
class StatusValueEditResult {
  const StatusValueEditResult.cancelled()
      : cancelled = true,
        value = null;
  const StatusValueEditResult.value(this.value) : cancelled = false;

  final bool cancelled;
  final Object? value;
}

/// Opens the typed value editor for any state path, including paths outside
/// the configured status bar (used by the state browser).
Future<StatusValueEditResult> showStatusValueEditor(
  BuildContext context, {
  required StatusBarItem item,
  required String path,
  required Object? existing,
  required AppStrings strings,
  String? characterName,
}) async {
  final _EditOutcome? outcome = await showDialog<_EditOutcome>(
    context: context,
    builder: (BuildContext context) => _StatusValueDialog(
      item: item,
      path: path,
      existing: existing,
      strings: strings,
      characterName: characterName,
    ),
  );
  if (outcome == null || outcome.cancelled) {
    return const StatusValueEditResult.cancelled();
  }
  return StatusValueEditResult.value(outcome.value);
}

class _StatusValueDialog extends StatefulWidget {
  const _StatusValueDialog({
    required this.item,
    required this.path,
    required this.existing,
    required this.strings,
    this.characterName,
  });

  final StatusBarItem item;
  final String path;
  final Object? existing;
  final AppStrings strings;
  final String? characterName;

  @override
  State<_StatusValueDialog> createState() => _StatusValueDialogState();
}

class _StatusValueDialogState extends State<_StatusValueDialog> {
  late final TextEditingController _controller =
      TextEditingController(text: StatusBarView._editableText(widget.existing));
  late bool _boolValue;
  late String _choiceValue;
  late double _sliderValue;
  late List<String> _listItems;
  final TextEditingController _newItem = TextEditingController();
  bool _showPath = false;
  String? _error;

  StatusBarDisplay get _effective {
    final StatusBarDisplay declared = widget.item.display;
    if (declared != StatusBarDisplay.auto) return declared;
    final Object? existing = widget.existing;
    if (widget.item.options.isNotEmpty) return StatusBarDisplay.choice;
    if (existing is bool) return StatusBarDisplay.boolean;
    if (existing is num && widget.item.min != null && widget.item.max != null) {
      return StatusBarDisplay.progress;
    }
    if (existing is num) return StatusBarDisplay.number;
    if (existing is List) return StatusBarDisplay.list;
    return StatusBarDisplay.text;
  }

  @override
  void initState() {
    super.initState();
    final Object? existing = widget.existing;
    _boolValue = existing is bool ? existing : (existing?.toString().toLowerCase() == 'true');
    _choiceValue = existing?.toString() ?? (widget.item.options.isNotEmpty ? widget.item.options.first : '');
    final double raw = existing is num ? existing.toDouble() : (widget.item.min ?? 0);
    final double min = widget.item.min ?? 0;
    final double max = widget.item.max ?? 100;
    _sliderValue = raw.clamp(min, max <= min ? min + 1 : max).toDouble();
    _listItems = existing is List
        ? existing.map((Object? e) => e?.toString() ?? '').where((String e) => e.isNotEmpty).toList()
        : <String>[];
  }

  @override
  void dispose() {
    _controller.dispose();
    _newItem.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    final ThemeData theme = Theme.of(context);
    final StatusBarDisplay mode = _effective;
    return AlertDialog(
      title: Text(s.t('statusBar.valueTitle', <String, Object?>{'label': widget.item.label})),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            if (widget.characterName != null && widget.characterName!.trim().isNotEmpty) ...<Widget>[
              Text(
                widget.characterName!,
                style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
              ),
              const SizedBox(height: 6),
            ],
            if (widget.existing is Map &&
                (mode == StatusBarDisplay.auto || mode == StatusBarDisplay.text))
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  formatStateValue(widget.existing),
                  style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                ),
              ),
            const SizedBox(height: 4),
            switch (mode) {
              StatusBarDisplay.boolean => SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(_boolValue ? s['common.yes'] : s['common.no']),
                  value: _boolValue,
                  onChanged: (bool v) => setState(() => _boolValue = v),
                ),
              StatusBarDisplay.choice => Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: <Widget>[
                    for (final String option in widget.item.options)
                      ChoiceChip(
                        label: Text(option),
                        selected: _choiceValue == option,
                        onSelected: (_) => setState(() => _choiceValue = option),
                      ),
                  ],
                ),
              StatusBarDisplay.progress => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      widget.item.step != null && widget.item.step! >= 1
                          ? _sliderValue.round().toString()
                          : formatStateValue(_sliderValue),
                      style: theme.textTheme.titleMedium,
                    ),
                    Slider(
                      value: _sliderValue,
                      min: widget.item.min ?? 0,
                      max: (widget.item.max ?? 100) <= (widget.item.min ?? 0)
                          ? (widget.item.min ?? 0) + 1
                          : (widget.item.max ?? 100),
                      divisions: widget.item.step != null && widget.item.step! > 0
                          ? (((widget.item.max ?? 100) - (widget.item.min ?? 0)) /
                                  widget.item.step!)
                              .round()
                              .clamp(1, 100)
                          : null,
                      label: _sliderValue.round().toString(),
                      onChanged: (double v) => setState(() => _sliderValue = v),
                    ),
                  ],
                ),
              StatusBarDisplay.number => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    TextField(
                      controller: _controller,
                      autofocus: true,
                      keyboardType:
                          const TextInputType.numberWithOptions(decimal: true, signed: true),
                      decoration: InputDecoration(hintText: s['statusBar.valueHint']),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        IconButton(
                          tooltip: '-${_stepLabel()}',
                          icon: const Icon(Icons.remove_circle_outline),
                          onPressed: () => _bumpNumber(-1),
                        ),
                        Text(_stepLabel()),
                        IconButton(
                          tooltip: '+${_stepLabel()}',
                          icon: const Icon(Icons.add_circle_outline),
                          onPressed: () => _bumpNumber(1),
                        ),
                      ],
                    ),
                  ],
                ),
              StatusBarDisplay.list => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    if (_listItems.isEmpty)
                      Text(s['statusBar.empty'], style: theme.textTheme.bodySmall)
                    else
                      Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        children: <Widget>[
                          for (int i = 0; i < _listItems.length; i += 1)
                            InputChip(
                              label: Text(_listItems[i]),
                              onDeleted: () => setState(() => _listItems.removeAt(i)),
                            ),
                        ],
                      ),
                    const SizedBox(height: 8),
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: TextField(
                            controller: _newItem,
                            decoration: InputDecoration(hintText: s['statusBar.valueHint']),
                            onSubmitted: (String value) => _addListItem(value),
                          ),
                        ),
                        IconButton(
                          tooltip: s['statusBar.add'],
                          icon: const Icon(Icons.add_circle_outline),
                          onPressed: () => _addListItem(_newItem.text),
                        ),
                      ],
                    ),
                  ],
                ),
              StatusBarDisplay.auto || StatusBarDisplay.text => Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    TextField(
                      controller: _controller,
                      autofocus: true,
                      minLines: widget.existing is Map ? 4 : 1,
                      maxLines: widget.existing is Map ? 10 : 1,
                      style: widget.existing is Map
                          ? const TextStyle(fontFamily: 'monospace', fontSize: 12)
                          : null,
                      onChanged: (_) {
                        if (_error != null) setState(() => _error = null);
                      },
                      decoration: InputDecoration(
                        hintText: s['statusBar.valueHint'],
                        errorText: _error,
                      ),
                    ),
                  ],
                ),
            },
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton.icon(
                onPressed: () => setState(() => _showPath = !_showPath),
                icon: Icon(_showPath ? Icons.expand_less : Icons.expand_more, size: 16),
                label: Text(s['statusBar.advanced']),
              ),
            ),
            if (_showPath)
              SelectableText(
                widget.path,
                style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
              ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(const _EditOutcome.cancelled()),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () {
            final Object? value = _valueFor(mode);
            final String raw = _controller.text.trim();
            if (widget.existing is Map &&
                raw.isNotEmpty &&
                value is! Map) {
              setState(() => _error = s['statusBar.invalidJson']);
              return;
            }
            Navigator.of(context).pop(_EditOutcome.value(value));
          },
          child: Text(s['common.save']),
        ),
      ],
    );
  }

  String _stepLabel() {
    final double step = widget.item.step ?? 1;
    return step == step.roundToDouble() ? step.toInt().toString() : step.toString();
  }

  void _bumpNumber(int direction) {
    final double step = widget.item.step ?? 1;
    final double current = num.tryParse(_controller.text.trim())?.toDouble() ?? 0;
    double next = current + direction * step;
    if (widget.item.min != null && next < widget.item.min!) next = widget.item.min!;
    if (widget.item.max != null && next > widget.item.max!) next = widget.item.max!;
    final bool integral = step == step.roundToDouble() &&
        next == next.roundToDouble() &&
        (widget.item.min == null || widget.item.min == widget.item.min!.roundToDouble());
    setState(() {
      _controller.text = integral ? next.round().toString() : next.toString();
    });
  }

  void _addListItem(String raw) {
    final String text = raw.trim();
    if (text.isEmpty) return;
    setState(() {
      if (!_listItems.contains(text)) _listItems.add(text);
      _newItem.clear();
    });
  }

  Object? _valueFor(StatusBarDisplay mode) {
    switch (mode) {
      case StatusBarDisplay.boolean:
        return _boolValue;
      case StatusBarDisplay.choice:
        return _choiceValue;
      case StatusBarDisplay.list:
        return List<String>.of(_listItems);
      case StatusBarDisplay.progress:
        final double min = widget.item.min ?? 0;
        final bool integral = (widget.item.step ?? 1) >= 1 &&
            _sliderValue == _sliderValue.roundToDouble() &&
            min == min.roundToDouble();
        return integral ? _sliderValue.round() : _sliderValue;
      case StatusBarDisplay.number:
        final String text = _controller.text.trim();
        if (text.isEmpty) return null;
        final num? parsed = num.tryParse(text);
        if (parsed == null) return text;
        if (widget.existing is int) return parsed.round();
        return parsed;
      case StatusBarDisplay.auto:
      case StatusBarDisplay.text:
        return parseStatusBarValue(_controller.text, existing: widget.existing);
    }
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({
    required this.label,
    required this.value,
    required this.onTap,
    this.onLongPress,
    this.character,
    this.highlighted = false,
    this.dimmed = false,
    this.flash = 0,
  });

  final String label;
  final String value;
  final VoidCallback onTap;
  final VoidCallback? onLongPress;
  final Character? character;
  final bool highlighted;
  final bool dimmed;

  /// 0..1 one-shot highlight for a value that just changed in committed state.
  final double flash;

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Character? c = character;
    final Color accent = c == null
        ? scheme.primary
        : Color(c.themeColor ?? _derivedColor(c.name).toARGB32());
    final Widget content = Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        if (c != null) ...<Widget>[
          ClipOval(
            child: SizedBox(
              width: 20,
              height: 20,
              child: (c.avatarPath ?? '').trim().isNotEmpty
                  ? ArtBox(path: c.avatarPath, seed: c.id, label: c.name)
                  : CircleAvatar(
                      radius: 10,
                      backgroundColor: accent.withValues(alpha: 0.22),
                      child: Text(
                        c.name.isEmpty ? '?' : c.name.characters.first,
                        style: TextStyle(fontSize: 10, color: accent, fontWeight: FontWeight.w700),
                      ),
                    ),
            ),
          ),
          const SizedBox(width: 5),
          Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                c.name,
                style: theme.textTheme.labelSmall?.copyWith(
                  fontSize: 9,
                  color: scheme.onSurfaceVariant,
                  height: 1.0,
                ),
              ),
              Row(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Text(
                    label,
                    style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
                  ),
                  const SizedBox(width: 5),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 150),
                    child: Text(
                      value,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelMedium?.copyWith(
                        color: scheme.onSurface,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ] else ...<Widget>[
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
          const SizedBox(width: 6),
          ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 180),
            child: Text(
              value,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(
                color: scheme.onSurface,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
        ],
      ],
    );
    final Color baseColor = highlighted ? scheme.primaryContainer : scheme.surface;
    final Color chipColor = flash > 0
        ? (Color.lerp(baseColor, scheme.tertiaryContainer, flash.clamp(0.0, 1.0)) ?? baseColor)
        : baseColor;
    return Opacity(
      opacity: dimmed ? 0.55 : 1,
      child: Material(
        color: chipColor,
        shape: StadiumBorder(
          side: BorderSide(
            color: flash > 0.05
                ? Color.lerp(accent, scheme.tertiary, flash) ?? accent
                : (highlighted
                    ? accent
                    : (c == null ? scheme.outlineVariant : accent.withValues(alpha: 0.45))),
            width: highlighted || flash > 0.05 ? 1.4 : 1,
          ),
        ),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          onLongPress: onLongPress,
          child: ConstrainedBox(
            constraints: BoxConstraints(minHeight: c == null ? 44 : 48, minWidth: 44),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              child: Center(child: content),
            ),
          ),
        ),
      ),
    );
  }

  static Color _derivedColor(String name) {
    int hash = 0;
    for (final int unit in name.codeUnits) {
      hash = (hash * 31 + unit) & 0x7fffffff;
    }
    return HSLColor.fromAHSL(1, (hash % 360).toDouble(), 0.45, 0.55).toColor();
  }
}

/// Converts the text typed in the status bar dialog back to the type already
/// stored at that path, so editing `scene.weather` never turns a number into a
/// string or a boolean into `"true"`.
Object? parseStatusBarValue(String raw, {Object? existing}) {
  final String text = raw.trim();
  if (text.isEmpty) return null;
  if (existing is bool) {
    final String lower = text.toLowerCase();
    if (lower == 'true' || lower == '是' || lower == '1') return true;
    if (lower == 'false' || lower == '否' || lower == '0') return false;
    return text;
  }
  if (existing is num) {
    final num? parsed = num.tryParse(text);
    return parsed ?? text;
  }
  if (existing is List || existing is Map) {
    try {
      final Object? decoded = jsonDecode(text);
      if (decoded is List || decoded is Map) return decoded;
    } on FormatException {
      // Not JSON: fall through and keep the typed text.
    }
    return text;
  }
  if (existing == null) {
    final String lower = text.toLowerCase();
    if (lower == 'true') return true;
    if (lower == 'false') return false;
    final int? asInt = int.tryParse(text);
    if (asInt != null) return asInt;
    final double? asDouble = double.tryParse(text);
    if (asDouble != null) return asDouble;
  }
  return text;
}

/// Opens the field manager for the status bar.
Future<void> showStatusBarSheet(
  BuildContext context, {
  required String storyId,
  String? initialCharacterId,
  bool openAdd = false,
  void Function(String path, Object? value)? onEditValue,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => StatusBarSheet(
      storyId: storyId,
      initialCharacterId: initialCharacterId,
      openAdd: openAdd,
      onEditValue: onEditValue,
    ),
  );
}

class _FieldDraft {
  const _FieldDraft({
    required this.label,
    required this.path,
    this.characterId,
    this.display = StatusBarDisplay.auto,
    this.min,
    this.max,
    this.step,
    this.options = const <String>[],
    this.pinned = false,
  });

  final String label;
  final String path;
  final String? characterId;
  final StatusBarDisplay display;
  final double? min;
  final double? max;
  final double? step;
  final List<String> options;
  final bool pinned;
}

class _StatusFieldDialog extends StatefulWidget {
  const _StatusFieldDialog({
    required this.existing,
    required this.paths,
    required this.strings,
    this.cast = const <Character>[],
    this.state,
    this.defaultCharacterId,
    this.openAdvanced = false,
  });

  final StatusBarItem? existing;
  final List<String> paths;
  final AppStrings strings;
  final List<Character> cast;
  final StoryState? state;
  final String? defaultCharacterId;
  final bool openAdvanced;

  @override
  State<_StatusFieldDialog> createState() => _StatusFieldDialogState();
}

class _StatusFieldDialogState extends State<_StatusFieldDialog> {
  final ExpansibleController _advancedController = ExpansibleController();
  late bool _advancedOpen = widget.openAdvanced;
  late final TextEditingController _label =
      TextEditingController(text: widget.existing?.label ?? '');
  late final TextEditingController _path =
      TextEditingController(text: widget.existing?.path ?? '');
  late final TextEditingController _min = TextEditingController(
    text: widget.existing?.min == null ? '' : formatStateValue(widget.existing!.min),
  );
  late final TextEditingController _max = TextEditingController(
    text: widget.existing?.max == null ? '' : formatStateValue(widget.existing!.max),
  );
  late final TextEditingController _step = TextEditingController(
    text: widget.existing?.step == null ? '' : formatStateValue(widget.existing!.step),
  );
  late final TextEditingController _options =
      TextEditingController(text: widget.existing?.options.join(', ') ?? '');
  String? _characterId;
  late StatusBarDisplay _display;
  late bool _pinned;

  @override
  void initState() {
    super.initState();
    _characterId = _resolveCharacterId(widget.existing?.characterId ?? widget.defaultCharacterId);
    _display = widget.existing?.display ?? StatusBarDisplay.auto;
    _pinned = widget.existing?.pinned ?? false;
  }

  String? _resolveCharacterId(String? raw) {
    if (raw == null || raw.trim().isEmpty) return null;
    final String needle = raw.trim();
    for (final Character c in widget.cast) {
      if (c.id == needle || c.name == needle || c.aliases.contains(needle)) {
        return c.id;
      }
    }
    return null;
  }

  @override
  void dispose() {
    _label.dispose();
    _path.dispose();
    _min.dispose();
    _max.dispose();
    _step.dispose();
    _options.dispose();
    super.dispose();
  }

  void _pickPath(String path, String friendly) {
    setState(() {
      _path.text = path;
      if (_label.text.trim().isEmpty) _label.text = friendly;
    });
  }

  void _applyItem(StatusBarItem item) {
    _label.text = item.label;
    _path.text = item.path;
    _characterId = _resolveCharacterId(item.characterId);
    _display = item.display;
    _min.text = item.min == null ? '' : formatStateValue(item.min);
    _max.text = item.max == null ? '' : formatStateValue(item.max);
    _step.text = item.step == null ? '' : formatStateValue(item.step);
    _options.text = item.options.join(', ');
    _pinned = item.pinned;
  }

  StatusBarItem _currentItem() => StatusBarItem(
        label: _label.text.trim(),
        path: normalizePath(_path.text),
        characterId: _characterId,
        display: _display,
        min: _numOrNull(_min),
        max: _numOrNull(_max),
        step: _numOrNull(_step),
        options: _options.text
            .split(RegExp(r'[,，]'))
            .map((String e) => e.trim())
            .where((String e) => e.isNotEmpty)
            .toList(growable: false),
        pinned: _pinned,
      );

  Future<void> _editJson() async {
    final StatusBarItem? edited = await showDialog<StatusBarItem>(
      context: context,
      builder: (BuildContext context) => _StatusItemJsonDialog(
        strings: widget.strings,
        initial: _currentItem(),
      ),
    );
    if (edited == null || !mounted) return;
    setState(() => _applyItem(edited));
  }

  List<Widget> _pickGroups() {
    final StoryState? st = widget.state;
    if (st == null || widget.paths.isEmpty) return const <Widget>[];
    final List<StateGroup> groups = groupState(st);
    final AppStrings s = widget.strings;
    final List<Widget> out = <Widget>[];
    for (final StateGroup group in groups) {
      if (group.leaves.isEmpty) continue;
      out.add(Padding(
        padding: const EdgeInsets.only(top: 8, bottom: 4),
        child: Text(group.label, style: Theme.of(context).textTheme.labelMedium),
      ));
      out.add(Wrap(
        spacing: 6,
        runSpacing: 6,
        children: <Widget>[
          for (final StateLeaf leaf in group.leaves.take(12))
            Tooltip(
              message: leaf.path,
              child: ActionChip(
                label: Text(
                  '${_friendlyLabel(leaf.path, s)} · ${formatStateValue(leaf.value)}',
                  style: const TextStyle(fontSize: 11),
                ),
                onPressed: () {
                  final String picked = _templatePathFor(leaf.path);
                  _pickPath(picked, _friendlyLabel(leaf.path, s));
                },
              ),
            ),
        ],
      ));
    }
    return out;
  }

  String _templatePathFor(String path) {
    final String? cid = _characterId;
    if (cid == null || cid.isEmpty) return path;
    if (path.startsWith('characters.')) {
      final List<String> parts = splitPath(path);
      if (parts.length >= 3) {
        return 'characters.{characterId}.${parts.sublist(2).join(kPathSeparator)}';
      }
    }
    return path;
  }

  String _friendlyLabel(String path, AppStrings s) {
    final List<String> parts = splitPath(path);
    final String leaf = parts.isEmpty ? path : parts.last;
    final String key = 'statusBar.field.$leaf';
    final String mapped = s[key];
    return mapped == key ? leaf : mapped;
  }

  double? _numOrNull(TextEditingController c) {
    final String t = c.text.trim();
    if (t.isEmpty) return null;
    return double.tryParse(t);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    final ThemeData theme = Theme.of(context);
    final List<Widget> picks = _pickGroups();
    return AlertDialog(
      title: Text(widget.existing == null ? s['statusBar.add'] : s['statusBar.editField']),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              controller: _label,
              decoration: InputDecoration(labelText: s['statusBar.label']),
            ),
            if (picks.isNotEmpty) ...<Widget>[
              const SizedBox(height: 8),
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      s['statusBar.pickFromState'],
                      style: theme.textTheme.labelMedium,
                    ),
                  ),
                  TextButton(
                    onPressed: () => _advancedController.expand(),
                    child: Text(s['statusBar.manualEdit']),
                  ),
                ],
              ),
              ...picks,
            ] else ...<Widget>[
              const SizedBox(height: 4),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: () => _advancedController.expand(),
                  icon: const Icon(Icons.edit_outlined, size: 16),
                  label: Text(s['statusBar.manualEdit']),
                ),
              ),
            ],
            ExpansionTile(
              controller: _advancedController,
              initiallyExpanded: _advancedOpen,
              onExpansionChanged: (bool open) => _advancedOpen = open,
              tilePadding: EdgeInsets.zero,
              childrenPadding: const EdgeInsets.only(bottom: 8),
              title: Text(s['statusBar.advanced'], style: theme.textTheme.labelMedium),
              children: <Widget>[
                TextField(
                  controller: _path,
                  decoration: InputDecoration(
                    labelText: s['statusBar.path'],
                    helperText: s['statusBar.pathHint'],
                  ),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<String?>(
                  initialValue: _characterId,
                  isDense: true,
                  decoration: InputDecoration(
                    labelText: s['experts.memory.character'],
                    helperText: s['statusBar.characterHint'],
                  ),
                  items: <DropdownMenuItem<String?>>[
                    DropdownMenuItem<String?>(
                      value: null,
                      child: Text(s['statusBar.storyLevel']),
                    ),
                    for (final Character c in widget.cast)
                      DropdownMenuItem<String?>(
                        value: c.id,
                        child: Text(c.name),
                      ),
                  ],
                  onChanged: (String? value) => setState(() => _characterId = value),
                ),
                const SizedBox(height: 10),
                DropdownButtonFormField<StatusBarDisplay>(
                  initialValue: _display,
                  isDense: true,
                  decoration: InputDecoration(labelText: s['statusBar.display']),
                  items: <DropdownMenuItem<StatusBarDisplay>>[
                    for (final StatusBarDisplay d in StatusBarDisplay.values)
                      DropdownMenuItem<StatusBarDisplay>(
                        value: d,
                        child: Text(s['statusBar.display.${d.name}']),
                      ),
                  ],
                  onChanged: (StatusBarDisplay? value) =>
                      setState(() => _display = value ?? StatusBarDisplay.auto),
                ),
                if (_display == StatusBarDisplay.number ||
                    _display == StatusBarDisplay.progress) ...<Widget>[
                  const SizedBox(height: 8),
                  Row(
                    children: <Widget>[
                      Expanded(
                        child: TextField(
                          controller: _min,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: InputDecoration(labelText: s['statusBar.min']),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _max,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: InputDecoration(labelText: s['statusBar.max']),
                        ),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: TextField(
                          controller: _step,
                          keyboardType: const TextInputType.numberWithOptions(decimal: true),
                          decoration: InputDecoration(labelText: s['statusBar.step']),
                        ),
                      ),
                    ],
                  ),
                ],
                if (_display == StatusBarDisplay.choice) ...<Widget>[
                  const SizedBox(height: 8),
                  TextField(
                    controller: _options,
                    decoration: InputDecoration(
                      labelText: s['statusBar.options'],
                      helperText: s['statusBar.optionsHint'],
                    ),
                  ),
                ],
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(s['statusBar.pinned']),
                  value: _pinned,
                  onChanged: (bool v) => setState(() => _pinned = v),
                ),
                Align(
                  alignment: Alignment.centerLeft,
                  child: TextButton.icon(
                    onPressed: _editJson,
                    icon: const Icon(Icons.data_object, size: 16),
                    label: Text(s['statusBar.jsonEdit']),
                  ),
                ),
                if (widget.paths.isNotEmpty) ...<Widget>[
                  const SizedBox(height: 8),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: Text(
                      s['statusBar.paths'],
                      style: theme.textTheme.labelSmall,
                    ),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 6,
                    runSpacing: 6,
                    children: <Widget>[
                      for (final String p in widget.paths.take(40))
                        ActionChip(
                          label: Text(p, style: const TextStyle(fontSize: 11)),
                          onPressed: () => _pickPath(p, _friendlyLabel(p, s)),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_FieldDraft(
            label: _label.text,
            path: _path.text,
            characterId: _characterId,
            display: _display,
            min: _numOrNull(_min),
            max: _numOrNull(_max),
            step: _numOrNull(_step),
            options: _options.text
                .split(RegExp(r'[,，]'))
                .map((String e) => e.trim())
                .where((String e) => e.isNotEmpty)
                .toList(growable: false),
            pinned: _pinned,
          )),
          child: Text(s['common.save']),
        ),
      ],
    );
  }
}

/// Raw JSON editor for one [StatusBarItem] configuration. Validates through
/// [StatusBarItem.fromJson] so hand-edited JSON can never corrupt settings.
class _StatusItemJsonDialog extends StatefulWidget {
  const _StatusItemJsonDialog({required this.strings, required this.initial});

  final AppStrings strings;
  final StatusBarItem initial;

  @override
  State<_StatusItemJsonDialog> createState() => _StatusItemJsonDialogState();
}

class _StatusItemJsonDialogState extends State<_StatusItemJsonDialog> {
  late final TextEditingController _controller = TextEditingController(
    text: const JsonEncoder.withIndent('  ').convert(widget.initial.toJson()),
  );
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _save() {
    final AppStrings s = widget.strings;
    Object? decoded;
    try {
      decoded = jsonDecode(_controller.text);
    } on FormatException {
      setState(() => _error = s['statusBar.jsonInvalid']);
      return;
    }
    final StatusBarItem? item = StatusBarItem.fromJson(decoded);
    if (item == null) {
      setState(() => _error = s['statusBar.jsonInvalid']);
      return;
    }
    Navigator.of(context).pop(item);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = widget.strings;
    return AlertDialog(
      title: Text(s['statusBar.jsonEdit']),
      content: SizedBox(
        width: 480,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            TextField(
              controller: _controller,
              minLines: 8,
              maxLines: 14,
              style: const TextStyle(fontFamily: 'monospace', fontSize: 12),
              decoration: InputDecoration(
                helperText: s['statusBar.jsonHint'],
                errorText: _error,
              ),
            ),
          ],
        ),
      ),
      actions: <Widget>[
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: Text(s['common.cancel']),
        ),
        FilledButton(onPressed: _save, child: Text(s['common.save'])),
      ],
    );
  }
}

class StatusBarSheet extends ConsumerStatefulWidget {
  const StatusBarSheet({
    super.key,
    required this.storyId,
    this.initialCharacterId,
    this.openAdd = false,
    this.onEditValue,
  });

  final String storyId;
  final String? initialCharacterId;
  final bool openAdd;

  /// Optional value-write callback from the play controller. When absent the
  /// sheet writes through its own session so standalone entry points (e.g. the
  /// character card) still support direct value editing.
  final void Function(String path, Object? value)? onEditValue;

  @override
  ConsumerState<StatusBarSheet> createState() => _StatusBarSheetState();
}

class _StatusBarSheetState extends ConsumerState<StatusBarSheet> {
  Story? _story;
  List<StatusBarItem> _items = const <StatusBarItem>[];
  List<String> _paths = const <String>[];
  StoryState? _state;
  List<Character> _cast = const <Character>[];
  bool _enabled = true;

  @override
  void initState() {
    super.initState();
    _load();
    if (widget.openAdd) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _editItem(null);
      });
    }
  }

  void _load() {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    final StorySettings settings = story.settings;
    final List<String> paths = <String>[];
    StoryState? state;
    final Branch? branch = story.activeBranchId == null
        ? runtime.stories.mainBranch(story.id)
        : runtime.stories.branchById(story.activeBranchId!);
    if (branch != null) {
      state = runtime.states.latest(branch.id);
      if (state != null) paths.addAll(state.leafPaths());
    }
    setState(() {
      _story = story;
      _enabled = settings.statusBarEnabled;
      _items = List<StatusBarItem>.of(settings.effectiveStatusBarItems);
      _paths = paths;
      _state = state;
      _cast = runtime.worlds.characters(story.worldId);
    });
  }

  void _save(List<StatusBarItem> items, {bool? enabled}) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    // Keep the list free of duplicate bindings and respect the item cap.
    final List<StatusBarItem> cleaned = <StatusBarItem>[];
    for (final StatusBarItem item in items) {
      final int existing = cleaned.indexWhere((StatusBarItem e) =>
          e.path == item.path && e.characterId == item.characterId);
      if (existing >= 0) {
        cleaned[existing] = item;
      } else {
        cleaned.add(item);
      }
    }
    runtime.stories.updateSettings(
      widget.storyId,
      story.settings.copyWith(
        statusBarEnabled: enabled ?? _enabled,
        statusBarItems: cleaned.take(StorySettings.maxStatusBarItems).toList(growable: false),
        statusBarItemsCustomized: true,
      ),
    );
    ref.read(dataRevisionProvider.notifier).state++;
    _load();
  }

  Character? _characterFor(String? rawId) {
    if (rawId == null || rawId.trim().isEmpty) return null;
    final String needle = rawId.trim();
    for (final Character c in _cast) {
      if (c.id == needle || c.name == needle || c.aliases.contains(needle)) return c;
    }
    return null;
  }

  String _groupKey(String? rawId) {
    if (rawId == null || rawId.isEmpty) return '';
    return _characterFor(rawId)?.id ?? rawId;
  }

  String _resolvedPath(StatusBarItem item) => CharacterStateResolver.resolveTemplatePath(
        _state ?? StoryState.empty(),
        item.path,
        _characterFor(item.characterId),
      );

  Future<void> _editItem(StatusBarItem? existing, {bool openAdvanced = false}) async {
    final AppStrings s = ref.read(stringsProvider);
    final _FieldDraft? saved = await showDialog<_FieldDraft>(
      context: context,
      builder: (BuildContext context) => _StatusFieldDialog(
        existing: existing,
        paths: _paths,
        strings: s,
        cast: _cast,
        state: _state,
        defaultCharacterId: widget.initialCharacterId,
        openAdvanced: openAdvanced,
      ),
    );
    if (saved == null) return;
    final String labelText = saved.label.trim();
    final String rawPath = saved.path.trim();
    final String normalized = normalizePath(rawPath);
    // A template path is validated with a placeholder character id; the
    // concrete id is substituted at render/edit time.
    final String probe = normalizePath(normalized.replaceAll('{characterId}', 'placeholder'));
    final String? error = validatePath(probe);
    if (error != null) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('statusBar.invalidPath', <String, Object?>{'error': error}))),
      );
      return;
    }
    if (saved.min != null && saved.max != null && saved.max! <= saved.min!) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['statusBar.invalidRange'])),
      );
      return;
    }
    final String? characterId =
        saved.characterId == null || saved.characterId!.trim().isEmpty
            ? null
            : saved.characterId!.trim();
    final StatusBarItem next = StatusBarItem(
      label: labelText.isEmpty ? normalized : labelText,
      path: normalized,
      characterId: characterId,
      display: saved.display,
      min: saved.min,
      max: saved.max,
      step: saved.step,
      options: saved.options,
      pinned: saved.pinned,
    );
    final List<StatusBarItem> updated = List<StatusBarItem>.of(_items);
    bool sameBinding(StatusBarItem a, StatusBarItem b) =>
        a.path == b.path && a.characterId == b.characterId;
    if (existing != null) {
      final int oldIndex = updated.indexWhere((StatusBarItem e) => sameBinding(e, existing));
      if (oldIndex >= 0) updated.removeAt(oldIndex);
    }
    final int duplicate = updated.indexWhere((StatusBarItem e) => sameBinding(e, next));
    if (duplicate >= 0) {
      updated[duplicate] = next;
    } else {
      updated.add(next);
    }
    _save(updated);
  }

  Future<void> _editValue(StatusBarItem item) async {
    final AppStrings s = ref.read(stringsProvider);
    final Story? story = _story;
    if (story == null) return;
    final Character? character = _characterFor(item.characterId);
    final String path = _resolvedPath(item);
    if (validatePath(path) != null) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s.t('statusBar.invalidPath', <String, Object?>{'error': path}))),
      );
      return;
    }
    final StatusValueEditResult outcome = await showStatusValueEditor(
      context,
      item: item,
      path: path,
      existing: _state?.read(path),
      strings: s,
      characterName: character?.name,
    );
    if (outcome.cancelled || !mounted) return;
    try {
      if (widget.onEditValue != null) {
        widget.onEditValue!(path, outcome.value);
      } else {
        final StorySession session =
            StorySession(ref.read(runtimeProvider), story: story)..load();
        session.setUserStateValue(path, outcome.value);
      }
      ref.read(dataRevisionProvider.notifier).state++;
      _load();
    } on AppException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(e.message)));
    }
  }

  void _moveItem(StatusBarItem item, int delta) {
    final List<StatusBarItem> next = List<StatusBarItem>.of(_items);
    final int index = next.indexOf(item);
    if (index < 0) return;
    final int target = index + delta;
    if (target < 0 || target >= next.length) return;
    final StatusBarItem moved = next.removeAt(index);
    next.insert(target, moved);
    _save(next);
  }

  void _togglePin(StatusBarItem item) {
    final List<StatusBarItem> next = List<StatusBarItem>.of(_items);
    final int index = next.indexOf(item);
    if (index < 0) return;
    next[index] = item.copyWith(pinned: !item.pinned);
    _save(next);
  }

  void _remove(StatusBarItem item) {
    _save(_items.where((StatusBarItem e) => e != item).toList(growable: false));
  }

  void _reset() {
    _save(kDefaultStatusBarItems);
  }

  void _addPreset(String kind) {
    final AppStrings s = ref.read(stringsProvider);
    final List<StatusBarItem> added = <StatusBarItem>[];
    void add(String labelKey, String path, {String? characterId, StatusBarDisplay display = StatusBarDisplay.auto, double? min, double? max, double? step}) {
      added.add(StatusBarItem(
        label: s[labelKey],
        path: path,
        characterId: characterId,
        display: display,
        min: min,
        max: max,
        step: step,
      ));
    }

    switch (kind) {
      case 'scene':
        add('statusBar.field.location', 'scene.location');
        add('statusBar.field.time', 'scene.time');
        add('statusBar.field.weather', 'scene.weather');
      case 'relationship':
        final Character? c =
            _cast.where((Character e) => e.id == widget.initialCharacterId).firstOrNull ??
                _cast.where((Character e) => !e.isNarrator).firstOrNull;
        if (c == null) {
          ScaffoldMessenger.of(context).showSnackBar(
            SnackBar(content: Text(s['statusBar.preset.noCharacter'])),
          );
          return;
        }
        add('statusBar.field.affection', 'characters.{characterId}.affection',
            characterId: c.id, display: StatusBarDisplay.progress, min: 0, max: 100, step: 1);
        add('statusBar.field.trust', 'characters.{characterId}.trust',
            characterId: c.id, display: StatusBarDisplay.progress, min: 0, max: 100, step: 1);
        add('statusBar.field.relationship', 'characters.{characterId}.relationship',
            characterId: c.id);
        add('statusBar.field.mood', 'characters.{characterId}.mood', characterId: c.id);
        add('statusBar.field.status', 'characters.{characterId}.status', characterId: c.id);
      case 'survival':
        add('statusBar.field.hp', 'player.hp', display: StatusBarDisplay.progress, min: 0, max: 100, step: 1);
        add('statusBar.field.stamina', 'player.stamina', display: StatusBarDisplay.progress, min: 0, max: 100, step: 1);
        add('statusBar.field.sanity', 'player.sanity', display: StatusBarDisplay.progress, min: 0, max: 100, step: 1);
    }
    final List<StatusBarItem> merged = List<StatusBarItem>.of(_items);
    for (final StatusBarItem item in added) {
      final bool exists = merged.any((StatusBarItem e) =>
          e.path == item.path && e.characterId == item.characterId);
      if (!exists && merged.length < StorySettings.maxStatusBarItems) {
        merged.add(item);
      }
    }
    _save(merged);
  }

  String _characterName(String? id) {
    if (id == null || id.isEmpty) return '';
    for (final Character c in _cast) {
      if (c.id == id || c.name == id || c.aliases.contains(id)) return c.name;
    }
    return id;
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final List<StatusBarItem> storyItems =
        _items.where((StatusBarItem e) => !e.isCharacterBound).toList(growable: false);
    final Map<String, List<StatusBarItem>> byCharacter = <String, List<StatusBarItem>>{};
    for (final StatusBarItem item in _items.where((StatusBarItem e) => e.isCharacterBound)) {
      byCharacter.putIfAbsent(_groupKey(item.characterId), () => <StatusBarItem>[]).add(item);
    }

    Widget tile(StatusBarItem item) {
      final String? cid = item.characterId;
      final String name = _characterName(cid);
      final String path = _resolvedPath(item);
      final Object? value = _state?.read(path);
      final String valueText = StatusBarView._displayValue(value, s);
      final int index = _items.indexOf(item);
      final String subtitle = <String>[
        if (item.isCharacterBound && name.isNotEmpty) name,
        item.path,
        valueText,
      ].join(' · ');
      return ListTile(
        dense: true,
        title: Text(item.label),
        subtitle: Text(subtitle, maxLines: 2, overflow: TextOverflow.ellipsis),
        onTap: () => _editItem(item),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            IconButton(
              tooltip: s['statusBar.editValue'],
              icon: const Icon(Icons.edit_note, size: 20),
              onPressed: () => _editValue(item),
            ),
            IconButton(
              tooltip: s['statusBar.editField'],
              icon: const Icon(Icons.tune, size: 18),
              onPressed: () => _editItem(item),
            ),
            PopupMenuButton<String>(
              tooltip: s['statusBar.moreActions'],
              onSelected: (String action) {
                switch (action) {
                  case 'up':
                    _moveItem(item, -1);
                  case 'down':
                    _moveItem(item, 1);
                  case 'pin':
                    _togglePin(item);
                  case 'delete':
                    _remove(item);
                }
              },
              itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                PopupMenuItem<String>(
                  value: 'up',
                  enabled: index > 0,
                  child: Text(s['statusBar.moveUp']),
                ),
                PopupMenuItem<String>(
                  value: 'down',
                  enabled: index >= 0 && index < _items.length - 1,
                  child: Text(s['statusBar.moveDown']),
                ),
                PopupMenuItem<String>(
                  value: 'pin',
                  child: Text(item.pinned ? s['statusBar.unpin'] : s['statusBar.pin']),
                ),
                PopupMenuItem<String>(
                  value: 'delete',
                  child: Text(s['statusBar.remove']),
                ),
              ],
            ),
          ],
        ),
      );
    }

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.78,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.only(bottom: 32),
        children: <Widget>[
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['statusBar.title'], style: theme.textTheme.titleLarge),
                ),
                TextButton.icon(
                  onPressed: _reset,
                  icon: const Icon(Icons.restart_alt, size: 18),
                  label: Text(s['statusBar.reset']),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Text(
              s['statusBar.enabledHint'],
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          SwitchListTile(
            title: Text(s['statusBar.enabled']),
            value: _enabled,
            onChanged: (bool value) {
              setState(() => _enabled = value);
              _save(_items, enabled: value);
            },
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 0),
            child: Text(s['statusBar.presets'], style: theme.textTheme.labelMedium),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 6, 16, 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 6,
              children: <Widget>[
                ActionChip(
                  label: Text(s['statusBar.preset.scene']),
                  onPressed: () => _addPreset('scene'),
                ),
                ActionChip(
                  label: Text(s['statusBar.preset.relationship']),
                  onPressed: () => _addPreset('relationship'),
                ),
                ActionChip(
                  label: Text(s['statusBar.preset.survival']),
                  onPressed: () => _addPreset('survival'),
                ),
                ActionChip(
                  avatar: const Icon(Icons.edit_outlined, size: 16),
                  label: Text(s['statusBar.customField']),
                  onPressed: _items.length >= StorySettings.maxStatusBarItems
                      ? null
                      : () => _editItem(null, openAdvanced: true),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
            child: Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['statusBar.manage'], style: theme.textTheme.titleSmall),
                ),
                IconButton(
                  tooltip: s['statusBar.add'],
                  icon: const Icon(Icons.add),
                  onPressed: _items.length >= StorySettings.maxStatusBarItems
                      ? null
                      : () => _editItem(null),
                ),
              ],
            ),
          ),
          if (_items.isEmpty)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 12),
              child: Text(s['statusBar.empty'], style: theme.textTheme.bodySmall),
            ),
          if (storyItems.isNotEmpty) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(s['statusBar.storySection'],
                  style: theme.textTheme.labelMedium?.copyWith(color: scheme.primary)),
            ),
            for (final StatusBarItem item in storyItems) tile(item),
          ],
          for (final MapEntry<String, List<StatusBarItem>> group in byCharacter.entries) ...<Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
              child: Text(
                '${s['statusBar.characterSection']} · ${_characterName(group.key)}',
                style: theme.textTheme.labelMedium?.copyWith(color: scheme.primary),
              ),
            ),
            for (final StatusBarItem item in group.value) tile(item),
          ],
          if (_story == null)
            Padding(
              padding: const EdgeInsets.all(16),
              child: Text(s['common.error'], style: theme.textTheme.bodySmall),
            ),
        ],
      ),
    );
  }
}

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull {
    final Iterator<E> it = iterator;
    return it.moveNext() ? it.current : null;
  }
}
