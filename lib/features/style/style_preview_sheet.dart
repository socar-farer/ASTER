import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/context/context_compiler.dart';
import '../../core/domain/style.dart';
import '../../l10n/strings.dart';

/// Shows the exact text [buildStyleGuide] would inject for [style].
///
/// The editor must never render its own summary: what the user copies here is
/// byte-for-byte what the model receives.
Future<void> showStylePreview(BuildContext context, {required StyleProfile style}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    useSafeArea: true,
    showDragHandle: true,
    builder: (BuildContext context) => _StylePreviewSheet(style: style),
  );
}

class _StylePreviewSheet extends ConsumerWidget {
  const _StylePreviewSheet({required this.style});

  final StyleProfile style;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final String guide = buildStyleGuide(style);

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.75,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) {
        return ListView(
          controller: scroll,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 32),
          children: <Widget>[
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(s['style.previewTitle'], style: theme.textTheme.titleLarge),
                ),
                IconButton(
                  tooltip: s['common.copy'],
                  icon: const Icon(Icons.content_copy, size: 20),
                  onPressed: () async {
                    await Clipboard.setData(ClipboardData(text: guide));
                    if (!context.mounted) return;
                    ScaffoldMessenger.of(context).showSnackBar(
                      SnackBar(
                        content: Text(s['style.copied']),
                        duration: const Duration(milliseconds: 1200),
                      ),
                    );
                  },
                ),
              ],
            ),
            Text(
              s.t('style.previewFor', <String, Object?>{'name': style.name}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            const SizedBox(height: 10),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: scheme.surfaceContainer,
                borderRadius: BorderRadius.circular(16),
              ),
              child: SelectableText(
                guide,
                style: theme.textTheme.bodySmall?.copyWith(
                  fontFamily: 'monospace',
                  height: 1.55,
                ),
              ),
            ),
            const SizedBox(height: 10),
            Text(
              s['style.previewHint'],
              style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
          ],
        );
      },
    );
  }
}
