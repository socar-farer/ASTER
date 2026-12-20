// Hard progression indicators for one story outline: percentage, replies spent
// on the current node and the min/max turn gate. Shared by the in-play sheet
// and the full editor so both show identical numbers.
import 'package:flutter/material.dart';

import '../../../core/services/outline_service.dart';
import '../../../l10n/strings.dart';

class OutlineMetricsPanel extends StatelessWidget {
  const OutlineMetricsPanel({
    super.key,
    required this.strings,
    required this.metrics,
    required this.minTurns,
    required this.maxTurns,
    required this.onMinChanged,
    required this.onMaxChanged,
  });

  final AppStrings strings;
  final OutlineMetrics metrics;
  final int minTurns;
  final int maxTurns;
  final ValueChanged<int> onMinChanged;
  final ValueChanged<int> onMaxChanged;

  static const List<int> _minOptions = <int>[0, 1, 2, 3, 4, 5, 8, 10];
  static const List<int> _maxOptions = <int>[0, 3, 5, 8, 12, 16, 20, 30];

  List<int> _options(List<int> base, int current) {
    final List<int> out = <int>[...base];
    if (!out.contains(current)) out.add(current);
    out.sort();
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final int percent = (metrics.progress * 100).round();
    final String maxLabel = metrics.maxTurns == 0
        ? strings['outline.unlimited']
        : '${metrics.maxTurns}';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: <Widget>[
        Text(
          strings.t('outline.metrics.progress', <String, Object?>{
            'percent': percent,
            'done': metrics.done,
            'total': metrics.total,
          }),
          style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
        ),
        const SizedBox(height: 4),
        LinearProgressIndicator(
          value: metrics.progress.clamp(0.0, 1.0).toDouble(),
          minHeight: 6,
          borderRadius: BorderRadius.circular(3),
        ),
        if (metrics.currentIndex > 0) ...<Widget>[
          const SizedBox(height: 6),
          Text(
            strings.t('outline.metrics.current', <String, Object?>{
              'index': metrics.currentIndex,
              'turns': metrics.repliesOnCurrent,
              'min': metrics.minTurns,
              'max': maxLabel,
            }),
            style: theme.textTheme.labelMedium,
          ),
          if (!metrics.canReportCompletion)
            Text(
              strings.t('outline.metrics.gate', <String, Object?>{
                'remaining': metrics.minTurnsRemaining,
              }),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.tertiary),
            ),
          if (metrics.isOverdue)
            Text(
              strings.t('outline.metrics.overdue', <String, Object?>{
                'max': metrics.maxTurns,
                'turns': metrics.repliesOnCurrent,
              }),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.error),
            ),
        ],
        const SizedBox(height: 8),
        Row(
          children: <Widget>[
            Expanded(
              child: InputDecorator(
                decoration: InputDecoration(
                  labelText: strings['outline.minTurns'],
                  isDense: true,
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    isExpanded: true,
                    value: minTurns,
                    items: <DropdownMenuItem<int>>[
                      for (final int value in _options(_minOptions, minTurns))
                        DropdownMenuItem<int>(
                          value: value,
                          child: Text(value == 0 ? strings['outline.unlimited'] : '$value'),
                        ),
                    ],
                    onChanged: (int? value) {
                      if (value != null) onMinChanged(value);
                    },
                  ),
                ),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: InputDecorator(
                decoration: InputDecoration(
                  labelText: strings['outline.maxTurns'],
                  isDense: true,
                ),
                child: DropdownButtonHideUnderline(
                  child: DropdownButton<int>(
                    isExpanded: true,
                    value: maxTurns,
                    items: <DropdownMenuItem<int>>[
                      for (final int value in _options(_maxOptions, maxTurns))
                        DropdownMenuItem<int>(
                          value: value,
                          child: Text(value == 0 ? strings['outline.unlimited'] : '$value'),
                        ),
                    ],
                    onChanged: (int? value) {
                      if (value != null) onMaxChanged(value);
                    },
                  ),
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Text(
          strings['outline.hardHint'],
          style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ],
    );
  }
}
