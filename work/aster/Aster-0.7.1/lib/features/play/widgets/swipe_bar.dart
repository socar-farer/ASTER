// The swipe strip under the newest assistant message: alternate candidate
// versions of the same beat, each backed by its own world-state snapshot.
import 'package:flutter/material.dart';

import '../../../l10n/strings.dart';

class SwipeBar extends StatelessWidget {
  const SwipeBar({
    super.key,
    required this.index,
    required this.count,
    required this.strings,
    required this.onPrevious,
    required this.onNext,
    required this.onRegenerate,
    this.regenerating = false,
  });

  /// 0-based active slot.
  final int index;
  final int count;
  final AppStrings strings;
  final VoidCallback onPrevious;
  final VoidCallback onNext;

  /// Asks the session for one more candidate. The new slot is appended but not
  /// activated, so the reader keeps the version they were looking at.
  final VoidCallback onRegenerate;
  final bool regenerating;

  @override
  Widget build(BuildContext context) {
    // No candidate at all means there is nothing to swipe or regenerate from.
    if (count < 1) return const SizedBox.shrink();
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final bool canPrev = count > 1 && index > 0;
    final bool canNext = count > 1 && index < count - 1;
    return Padding(
      padding: const EdgeInsets.only(top: 2, bottom: 6),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.center,
        children: <Widget>[
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: strings['play.swipe.prev'],
            onPressed: canPrev ? onPrevious : null,
            icon: const Icon(Icons.chevron_left, size: 20),
          ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 3),
            decoration: BoxDecoration(
              color: scheme.surfaceContainerHighest,
              borderRadius: BorderRadius.circular(999),
            ),
            child: Text(
              count <= 1
                  ? strings['play.swipe.single']
                  : strings.t('play.swipe.counter', <String, Object?>{'i': index + 1, 'n': count}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: strings['play.swipe.next'],
            onPressed: canNext ? onNext : null,
            icon: const Icon(Icons.chevron_right, size: 20),
          ),
          IconButton(
            visualDensity: VisualDensity.compact,
            tooltip: strings['play.swipe.regenerate'],
            onPressed: regenerating ? null : onRegenerate,
            icon: regenerating
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.autorenew, size: 20),
          ),
        ],
      ),
    );
  }
}
