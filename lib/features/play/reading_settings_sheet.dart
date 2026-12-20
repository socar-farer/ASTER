// Reader-facing appearance controls: reading mode, colour theme and the
// typography knobs that [AvgMessageView] actually reads.
//
// Every control writes through `StoryDao.updateSettings`, so the preference
// follows the story across restarts and the play screen behind the sheet
// repaints on the next frame. Sliders only persist on drag end; dragging never
// runs a burst of SQLite transactions.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'widgets/avg_reader.dart';

Future<void> showReadingSettingsSheet(
  BuildContext context, {
  required String storyId,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _ReadingSettingsSheet(storyId: storyId),
  );
}

class _ReadingSettingsSheet extends ConsumerStatefulWidget {
  const _ReadingSettingsSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_ReadingSettingsSheet> createState() => _ReadingSettingsSheetState();
}

class _ReadingSettingsSheetState extends ConsumerState<_ReadingSettingsSheet> {
  late StorySettings _settings;

  @override
  void initState() {
    super.initState();
    _settings = ref.read(runtimeProvider).stories.byId(widget.storyId)?.settings ??
        StorySettings.defaults;
  }

  void _preview(StorySettings next) => setState(() => _settings = next);

  void _commit(StorySettings next) {
    final AppRuntime runtime = ref.read(runtimeProvider);
    setState(() => _settings = next);
    if (runtime.stories.byId(widget.storyId) == null) return;
    runtime.stories.updateSettings(widget.storyId, next);
    ref.read(dataRevisionProvider.notifier).state++;
  }

  void _reset() {
    _commit(_settings.copyWith(
      scrollAvg: true,
      narrationFontScale: 1.0,
      narrationLineHeight: 1.9,
      narrationParagraphSpacing: 1.0,
      readingTheme: ReadingPalette.defaultTheme,
    ));
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData outer = Theme.of(context);
    final ReadingPalette? palette =
        ReadingPalette.forTheme(_settings.readingTheme, outer.colorScheme);
    final ThemeData previewTheme = palette == null
        ? outer
        : outer.copyWith(colorScheme: palette.scheme);
    final ReadingStyle style = ReadingStyle.fromSettings(_settings);
    final double maxHeight = MediaQuery.of(context).size.height * 0.9;

    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      s['reading.title'],
                      style: outer.textTheme.titleLarge,
                    ),
                  ),
                  TextButton(
                    onPressed: _reset,
                    child: Text(s['reading.reset']),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                s['reading.hint'],
                style: outer.textTheme.bodySmall?.copyWith(
                  color: outer.colorScheme.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 14),
              _PreviewCard(
                theme: previewTheme,
                style: style,
                narration: s['reading.previewNarration'],
                dialogue: s['reading.previewDialogue'],
              ),
              const SizedBox(height: 16),
              Text(s['reading.mode'], style: outer.textTheme.labelLarge),
              const SizedBox(height: 6),
              SegmentedButton<bool>(
                segments: <ButtonSegment<bool>>[
                  ButtonSegment<bool>(
                    value: true,
                    icon: const Icon(Icons.menu_book_outlined, size: 18),
                    label: Text(s['play.avg.scroll']),
                  ),
                  ButtonSegment<bool>(
                    value: false,
                    icon: const Icon(Icons.chat_bubble_outline, size: 18),
                    label: Text(s['play.avg.bubble']),
                  ),
                ],
                selected: <bool>{_settings.scrollAvg},
                onSelectionChanged: (Set<bool> value) =>
                    _commit(_settings.copyWith(scrollAvg: value.first)),
              ),
              const SizedBox(height: 16),
              Text(s['reading.theme'], style: outer.textTheme.labelLarge),
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  for (final int theme in ReadingPalette.allThemes)
                    ChoiceChip(
                      label: Text(s['reading.theme.$theme']),
                      selected: _settings.readingTheme == theme,
                      onSelected: (_) =>
                          _commit(_settings.copyWith(readingTheme: theme)),
                    ),
                ],
              ),
              const SizedBox(height: 16),
              _SliderRow(
                label: s['reading.fontSize'],
                valueLabel: '${(_settings.narrationFontScale * 100).round()}%',
                value: _settings.narrationFontScale.clamp(0.8, 1.6).toDouble(),
                min: 0.8,
                max: 1.6,
                divisions: 16,
                onChanged: (double value) => _preview(
                  _settings.copyWith(narrationFontScale: value),
                ),
                onChangeEnd: (_) => _commit(_settings),
              ),
              _SliderRow(
                label: s['reading.lineHeight'],
                valueLabel: _settings.narrationLineHeight.toStringAsFixed(2),
                value: _settings.narrationLineHeight.clamp(1.4, 2.6).toDouble(),
                min: 1.4,
                max: 2.6,
                divisions: 24,
                onChanged: (double value) => _preview(
                  _settings.copyWith(narrationLineHeight: value),
                ),
                onChangeEnd: (_) => _commit(_settings),
              ),
              _SliderRow(
                label: s['reading.paragraphSpacing'],
                valueLabel: _settings.narrationParagraphSpacing.toStringAsFixed(1),
                value: _settings.narrationParagraphSpacing.clamp(0.0, 2.0).toDouble(),
                min: 0.0,
                max: 2.0,
                divisions: 20,
                onChanged: (double value) => _preview(
                  _settings.copyWith(narrationParagraphSpacing: value),
                ),
                onChangeEnd: (_) => _commit(_settings),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SliderRow extends StatelessWidget {
  const _SliderRow({
    required this.label,
    required this.valueLabel,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.onChanged,
    required this.onChangeEnd,
  });

  final String label;
  final String valueLabel;
  final double value;
  final double min;
  final double max;
  final int divisions;
  final ValueChanged<double> onChanged;
  final ValueChanged<double> onChangeEnd;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: <Widget>[
        Row(
          children: <Widget>[
            Expanded(child: Text(label, style: Theme.of(context).textTheme.bodyMedium)),
            Text(valueLabel, style: Theme.of(context).textTheme.labelMedium),
          ],
        ),
        Slider(
          value: value.clamp(min, max).toDouble(),
          min: min,
          max: max,
          divisions: divisions,
          onChanged: onChanged,
          onChangeEnd: onChangeEnd,
        ),
      ],
    );
  }
}

class _PreviewCard extends StatelessWidget {
  const _PreviewCard({
    required this.theme,
    required this.style,
    required this.narration,
    required this.dialogue,
  });

  final ThemeData theme;
  final ReadingStyle style;
  final String narration;
  final String dialogue;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: scheme.surface,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: scheme.outlineVariant),
      ),
      child: Theme(
        data: theme,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Text(narration, style: style.narrationStyle(theme)),
            SizedBox(height: style.blockGap),
            Container(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
              decoration: BoxDecoration(
                color: scheme.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
                border: Border(left: BorderSide(color: scheme.primary, width: 2)),
              ),
              child: Text(
                dialogue,
                style: theme.textTheme.bodyLarge?.copyWith(
                  height: style.lineHeight,
                  color: scheme.onSurface,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
