// Branch switcher for one story.
//
// Forking a branch used to be a one-way door: the new branch became active and
// the original timeline had no visible entry any more. This sheet lists every
// branch with its message count, lets the reader switch back, rename or delete
// a fork, and never touches the main branch.
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/story.dart';
import '../../core/services/app_runtime.dart';
import '../../l10n/strings.dart';
import 'play_controller.dart';

Future<void> showBranchesSheet(
  BuildContext context, {
  required String storyId,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _BranchesSheet(storyId: storyId),
  );
}

class _BranchesSheet extends ConsumerStatefulWidget {
  const _BranchesSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_BranchesSheet> createState() => _BranchesSheetState();
}

class _BranchesSheetState extends ConsumerState<_BranchesSheet> {
  Future<void> _switch(Branch branch) async {
    final PlayController controller =
        ref.read(playControllerProvider(widget.storyId).notifier);
    Navigator.of(context).pop();
    await controller.switchBranch(branch.id);
  }

  Future<void> _rename(Branch branch, AppStrings s) async {
    final AppRuntime runtime = ref.read(runtimeProvider);
    final TextEditingController name = TextEditingController(text: branch.name);
    final String? next = await showDialog<String>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['branch.rename']),
        content: TextField(
          controller: name,
          autofocus: true,
          decoration: InputDecoration(labelText: s['branch.renameHint']),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(name.text.trim()),
            child: Text(s['common.save']),
          ),
        ],
      ),
    );
    name.dispose();
    if (next == null || next.isEmpty || !mounted) return;
    runtime.stories.renameBranch(branch.id, next);
    ref.read(playControllerProvider(widget.storyId).notifier).refreshSession();
    ref.read(dataRevisionProvider.notifier).state++;
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['branch.renamed'])),
      );
    }
  }

  Future<void> _delete(Branch branch, Branch? main, AppStrings s) async {
    if (branch.isMain) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['branch.cannotDeleteMain'])),
      );
      return;
    }
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['branch.delete']),
        content: Text(s.t('branch.deleteConfirm', <String, Object?>{'name': branch.name})),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(context).colorScheme.error,
              foregroundColor: Theme.of(context).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.delete']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) return;
    final String? activeId = story.activeBranchId;
    if (activeId == branch.id && main != null) {
      runtime.stories.setActiveBranch(widget.storyId, main.id);
    }
    runtime.stories.deleteBranch(widget.storyId, branch.id);
    ref.read(playControllerProvider(widget.storyId).notifier).refreshSession();
    ref.read(dataRevisionProvider.notifier).state++;
    if (mounted) {
      setState(() {});
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(s['branch.deleted'])),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    ref.watch(dataRevisionProvider);
    final AppRuntime runtime = ref.read(runtimeProvider);
    final Story? story = runtime.stories.byId(widget.storyId);
    if (story == null) {
      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Text(s['world.deleted']),
        ),
      );
    }
    final List<Branch> branches = runtime.stories.branches(widget.storyId);
    final Branch? main = runtime.stories.mainBranch(widget.storyId);
    final String? activeId = story.activeBranchId ?? main?.id;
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
              child: Text(s['branch.title'], style: Theme.of(context).textTheme.titleLarge),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Text(
                s['branch.hint'],
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
              ),
            ),
            Flexible(
              child: ListView(
                shrinkWrap: true,
                padding: const EdgeInsets.only(bottom: 12),
                children: <Widget>[
                  for (final Branch branch in branches)
                    _BranchTile(
                      branch: branch,
                      active: branch.id == activeId,
                      parentName: branch.parentBranchId == null
                          ? null
                          : runtime.stories.branchById(branch.parentBranchId!)?.name,
                      messageCount: runtime.messages.visibleCountInBranch(branch.id),
                      strings: s,
                      onTap: branch.id == activeId ? null : () => _switch(branch),
                      onRename: () => _rename(branch, s),
                      onDelete: branch.isMain ? null : () => _delete(branch, main, s),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _BranchTile extends StatelessWidget {
  const _BranchTile({
    required this.branch,
    required this.active,
    required this.parentName,
    required this.messageCount,
    required this.strings,
    required this.onTap,
    required this.onRename,
    required this.onDelete,
  });

  final Branch branch;
  final bool active;
  final String? parentName;
  final int messageCount;
  final AppStrings strings;
  final VoidCallback? onTap;
  final VoidCallback onRename;
  final VoidCallback? onDelete;

  @override
  Widget build(BuildContext context) {
    final ColorScheme scheme = Theme.of(context).colorScheme;
    final List<String> meta = <String>[
      if (branch.isMain) strings['branch.main'],
      strings.t('branch.messages', <String, Object?>{'n': messageCount}),
      if (parentName != null && parentName!.isNotEmpty)
        strings.t('branch.forkFrom', <String, Object?>{'name': parentName}),
    ];
    return ListTile(
      selected: active,
      leading: Icon(
        branch.isMain ? Icons.account_tree : Icons.call_split,
        color: active ? scheme.primary : scheme.onSurfaceVariant,
      ),
      title: Row(
        children: <Widget>[
          Flexible(
            child: Text(
              branch.name.isEmpty ? '#' : branch.name,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          if (active) ...<Widget>[
            const SizedBox(width: 8),
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
              decoration: BoxDecoration(
                color: scheme.primary.withValues(alpha: 0.16),
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                strings['branch.current'],
                style: Theme.of(context).textTheme.labelSmall?.copyWith(color: scheme.primary),
              ),
            ),
          ],
        ],
      ),
      subtitle: Text(
        meta.join(' · '),
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
              color: scheme.onSurfaceVariant,
            ),
      ),
      trailing: PopupMenuButton<String>(
        tooltip: strings['home.more'],
        onSelected: (String value) {
          switch (value) {
            case 'switch':
              onTap?.call();
            case 'rename':
              onRename();
            case 'delete':
              onDelete?.call();
          }
        },
        itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
          if (onTap != null)
            PopupMenuItem<String>(value: 'switch', child: Text(strings['branch.switch'])),
          PopupMenuItem<String>(value: 'rename', child: Text(strings['branch.rename'])),
          if (onDelete != null)
            PopupMenuItem<String>(
              value: 'delete',
              child: Text(
                strings['branch.delete'],
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            ),
        ],
      ),
      onTap: onTap,
    );
  }
}
