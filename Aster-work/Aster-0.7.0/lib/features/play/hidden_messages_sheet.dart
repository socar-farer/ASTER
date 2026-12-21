// Restore sheet for soft-deleted messages.
//
// Deleting a message only hides it; this list makes that reversible even after
// the undo snack bar is gone, so a mis-tap never loses prose permanently.
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/message.dart';
import '../../l10n/strings.dart';
import 'play_controller.dart';

Future<void> showHiddenMessagesSheet(
  BuildContext context, {
  required String storyId,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _HiddenMessagesSheet(storyId: storyId),
  );
}

class _HiddenMessagesSheet extends ConsumerStatefulWidget {
  const _HiddenMessagesSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_HiddenMessagesSheet> createState() => _HiddenMessagesSheetState();
}

class _HiddenMessagesSheetState extends ConsumerState<_HiddenMessagesSheet> {
  List<Message> get _hidden =>
      ref.read(playControllerProvider(widget.storyId).notifier).hiddenMessages();

  Future<void> _restore(Message message, AppStrings s) async {
    await ref
        .read(playControllerProvider(widget.storyId).notifier)
        .restoreMessage(message.id);
    if (!mounted) return;
    setState(() {});
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(s['play.restoredToast'])),
    );
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final List<Message> hidden = _hidden;
    final double maxHeight = MediaQuery.of(context).size.height * 0.85;
    return SafeArea(
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
              child: Text(
                s['play.hiddenTitle'],
                style: Theme.of(context).textTheme.titleLarge,
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                s['play.hiddenHint'],
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ),
            if (hidden.isEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 28),
                child: Text(
                  s['play.hiddenEmpty'],
                  textAlign: TextAlign.center,
                  style: Theme.of(context).textTheme.bodyMedium?.copyWith(
                        color: Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                ),
              )
            else
              Flexible(
                child: ListView.separated(
                  shrinkWrap: true,
                  padding: const EdgeInsets.only(bottom: 12),
                  itemCount: hidden.length,
                  separatorBuilder: (_, __) => const Divider(height: 1),
                  itemBuilder: (BuildContext context, int index) {
                    final Message m = hidden[index];
                    return ListTile(
                      title: Text(
                        '#${m.seq} ${m.content}',
                        maxLines: 3,
                        overflow: TextOverflow.ellipsis,
                      ),
                      trailing: TextButton(
                        onPressed: () => unawaited(_restore(m, s)),
                        child: Text(s['play.restore']),
                      ),
                    );
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }
}
