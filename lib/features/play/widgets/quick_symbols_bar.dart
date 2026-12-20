// A row of typographic short cuts above the keyboard. Each button inserts a
// paired symbol around the selection and leaves the caret between the halves,
// which is the only way to make quotes/brackets usable on a phone.
import 'package:flutter/material.dart';

import '../../../l10n/strings.dart';

/// Insert [open] + selection + [close] and put the caret between the halves
/// when nothing was selected.
void insertAroundSelection(
  TextEditingController controller, {
  required String open,
  required String close,
}) {
  final TextEditingValue value = controller.value;
  final TextSelection selection = value.selection;
  final int start = selection.isValid ? selection.start : value.text.length;
  final int end = selection.isValid ? selection.end : value.text.length;
  final int safeStart = start.clamp(0, value.text.length);
  final int safeEnd = end.clamp(safeStart, value.text.length);
  final String selected = value.text.substring(safeStart, safeEnd);
  final String next = value.text.replaceRange(safeStart, safeEnd, '$open$selected$close');
  controller.value = TextEditingValue(
    text: next,
    selection: TextSelection.collapsed(offset: safeStart + open.length + selected.length),
  );
}

class QuickSymbolsBar extends StatelessWidget {
  const QuickSymbolsBar({
    super.key,
    required this.controller,
    required this.strings,
    this.enabled = true,
  });

  final TextEditingController controller;
  final AppStrings strings;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final List<_QuickPair> pairs = <_QuickPair>[
      _QuickPair(open: '“', close: '”', tooltip: strings['play.quick.quote']),
      _QuickPair(open: '*', close: '*', tooltip: strings['play.quick.emphasis']),
      _QuickPair(open: '（', close: '）', tooltip: strings['play.quick.parens']),
      _QuickPair(open: '…', close: '…', tooltip: strings['play.quick.ellipsis']),
    ];
    final ColorScheme scheme = Theme.of(context).colorScheme;
    return SizedBox(
      height: 34,
      child: ListView.separated(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12),
        itemCount: pairs.length,
        separatorBuilder: (BuildContext context, int index) => const SizedBox(width: 4),
        itemBuilder: (BuildContext context, int index) {
          final _QuickPair pair = pairs[index];
          return Tooltip(
            message: pair.tooltip,
            child: TextButton(
              style: TextButton.styleFrom(
                minimumSize: const Size(40, 30),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                foregroundColor: scheme.onSurfaceVariant,
                textStyle: const TextStyle(fontSize: 15),
              ),
              onPressed: enabled
                  ? () => insertAroundSelection(
                        controller,
                        open: pair.open,
                        close: pair.close,
                      )
                  : null,
              child: Text('${pair.open}${pair.close}'),
            ),
          );
        },
      ),
    );
  }
}

class _QuickPair {
  const _QuickPair({required this.open, required this.close, required this.tooltip});

  final String open;
  final String close;
  final String tooltip;
}
