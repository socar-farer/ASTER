// 对话页的大纲进度面板：进度、推进速度、节点手动干预、续纲入口。
//
// 面板只读进度 + 少量即时操作（勾选完成/跳过/恢复），完整编辑走大纲编辑页。
// 全部节点处理完后出现不显眼的「生成续纲」入口：先预览、确认后才追加。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../app/providers.dart';
import '../../core/domain/outline.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/outline_service.dart';
import '../../l10n/strings.dart';
import 'widgets/outline_metrics_panel.dart';

Future<void> showOutlineSheet(BuildContext context, {required String storyId}) async {
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (BuildContext context) => _OutlineSheet(storyId: storyId),
  );
}

class _OutlineSheet extends ConsumerStatefulWidget {
  const _OutlineSheet({required this.storyId});

  final String storyId;

  @override
  ConsumerState<_OutlineSheet> createState() => _OutlineSheetState();
}

class _OutlineSheetState extends ConsumerState<_OutlineSheet> {
  bool _busy = false;

  AppRuntime get _runtime => ref.read(runtimeProvider);
  OutlineService get _service => _runtime.outlineService;
  Story? get _story => _runtime.stories.byId(widget.storyId);

  int _headSeq() {
    final Story? story = _story;
    if (story == null) return 0;
    final Branch? branch = (story.activeBranchId == null
            ? null
            : _runtime.stories.branchById(story.activeBranchId!)) ??
        _runtime.stories.mainBranch(story.id);
    if (branch == null) return 0;
    final int next = _runtime.messages.nextSeq(branch.id);
    return next <= 1 ? 0 : next - 1;
  }

  void _reload() {
    setState(() {});
    invalidateData(ref);
  }

  void _toast(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message), duration: const Duration(seconds: 2)),
    );
  }

  void _setLimits({int? minTurns, int? maxTurns}) {
    _service.setHardLimits(widget.storyId, minTurns: minTurns, maxTurns: maxTurns);
    _reload();
  }

  void _setPacing(double value) {
    final Story? story = _story;
    if (story == null) return;
    _runtime.stories.updateSettings(
      widget.storyId,
      story.settings.copyWith(pacing: value.round()),
    );
    _reload();
  }

  void _toggleDone(OutlineNode node) {
    // Skipped nodes are an explicit user decision: neither the checkbox nor a
    // row tap may quietly turn them into completions. Use the menu to restore.
    if (node.status == OutlineNodeStatus.skipped) return;
    if (node.status == OutlineNodeStatus.done) {
      _service.setStatus(node.id, OutlineNodeStatus.pending);
    } else {
      _service.setStatus(node.id, OutlineNodeStatus.done, atSeq: _headSeq());
    }
    _reload();
  }

  void _nodeAction(OutlineNode node, String action) {
    switch (action) {
      case 'done':
        _service.setStatus(node.id, OutlineNodeStatus.done, atSeq: _headSeq());
      case 'pending':
        _service.setStatus(node.id, OutlineNodeStatus.pending);
      case 'skip':
        _service.setStatus(node.id, OutlineNodeStatus.skipped);
    }
    _reload();
  }

  Future<void> _sequel() async {
    final AppStrings s = ref.read(stringsProvider);
    final Story? story = _story;
    if (story == null || _busy) return;
    setState(() => _busy = true);
    final String text;
    try {
      text = await _service.generateSequel(story);
    } on AppException catch (e) {
      _toast(e.message);
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(s['outline.sequelTitle']),
        content: SizedBox(
          width: 480,
          child: SingleChildScrollView(child: Text(text)),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['outline.sequelConfirm']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final StoryOutline? outline = _service.outline(widget.storyId);
    final String merged = '${outline?.text.trim() ?? ''}\n\n$text'.trim();
    _service.setText(widget.storyId, merged);
    _service.appendNodes(widget.storyId, OutlineService.splitText(text));
    _reload();
    _toast(s['outline.sequelAdded']);
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final ColorScheme scheme = theme.colorScheme;
    final Story? story = _story;
    final List<OutlineNode> nodes = _service.nodes(widget.storyId);
    final StoryOutline? outline = _service.outline(widget.storyId);
    final int done = nodes.where((OutlineNode n) => n.status == OutlineNodeStatus.done).length;
    final OutlineNode? current =
        nodes.where((OutlineNode n) => n.status == OutlineNodeStatus.pending).firstOrNull;
    final bool allDone = nodes.isNotEmpty && current == null;
    final int pacing = story?.settings.pacing ?? 5;
    final OutlineMetrics metrics =
        _service.metrics(widget.storyId, headSeq: _headSeq());

    final List<Widget> children = <Widget>[
      Padding(
        padding: const EdgeInsets.fromLTRB(16, 0, 16, 4),
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(s['outline.title'], style: theme.textTheme.titleLarge),
            ),
            TextButton.icon(
              onPressed: () {
                // Resolve the router before popping: the sheet's context is
                // defunct once the route is gone.
                final GoRouter router = GoRouter.of(context);
                Navigator.of(context).pop();
                unawaited(router.push<void>('/story/${widget.storyId}/outline'));
              },
              icon: const Icon(Icons.edit_outlined, size: 18),
              label: Text(s['outline.edit']),
            ),
          ],
        ),
      ),
    ];

    if (nodes.isEmpty) {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 4),
        child: Text(s['outline.empty'], style: theme.textTheme.bodyMedium),
      ));
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Text(
          s['outline.emptyHint'],
          style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
        ),
      ));
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Container(
          padding: const EdgeInsets.all(12),
          decoration: BoxDecoration(
            color: scheme.secondaryContainer.withValues(alpha: 0.45),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Icon(Icons.explore_outlined, size: 18, color: scheme.primary),
                  const SizedBox(width: 6),
                  Text(
                    s['outline.freeModeTitle'],
                    style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(s['outline.freeModeHint'], style: theme.textTheme.bodySmall),
              const SizedBox(height: 4),
              Text(
                s['outline.freeModeSuggestion'],
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
            ],
          ),
        ),
      ));
    } else {
      children.add(Padding(
        padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: <Widget>[
            OutlineMetricsPanel(
              strings: s,
              metrics: metrics,
              minTurns: outline?.minTurns ?? 0,
              maxTurns: outline?.maxTurns ?? 0,
              onMinChanged: (int value) => _setLimits(minTurns: value),
              onMaxChanged: (int value) => _setLimits(maxTurns: value),
            ),
            const SizedBox(height: 6),
            Text(
              s.t('outline.progress', <String, Object?>{'done': done, 'total': nodes.length}),
              style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant),
            ),
            if (outline != null && !outline.enabled) ...<Widget>[
              const SizedBox(height: 6),
              Text(
                s['outline.disabledHint'],
                style: theme.textTheme.labelSmall?.copyWith(color: scheme.error),
              ),
            ],
          ],
        ),
      ));
      for (int i = 0; i < nodes.length; i += 1) {
        final OutlineNode node = nodes[i];
        final bool isCurrent = current?.id == node.id;
        children.add(ListTile(
          dense: true,
          leading: Checkbox(
            value: node.status == OutlineNodeStatus.done,
            onChanged: node.status == OutlineNodeStatus.skipped
                ? null
                : (bool? _) => _toggleDone(node),
          ),
          title: Text(
            '${i + 1}. ${node.title}',
            style: isCurrent
                ? TextStyle(color: scheme.tertiary, fontWeight: FontWeight.w600)
                : node.status == OutlineNodeStatus.done
                    ? TextStyle(
                        color: scheme.onSurfaceVariant,
                        decoration: TextDecoration.lineThrough,
                      )
                    : null,
          ),
          subtitle: node.status == OutlineNodeStatus.skipped
              ? Text(s['outline.status.skipped'],
                  style: theme.textTheme.labelSmall?.copyWith(color: scheme.onSurfaceVariant))
              : node.detail.isEmpty
                  ? null
                  : Text(node.detail, maxLines: 2, overflow: TextOverflow.ellipsis),
          trailing: PopupMenuButton<String>(
            onSelected: (String action) => _nodeAction(node, action),
            itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
              if (node.status != OutlineNodeStatus.done)
                PopupMenuItem<String>(value: 'done', child: Text(s['outline.markDone'])),
              if (node.status != OutlineNodeStatus.pending)
                PopupMenuItem<String>(value: 'pending', child: Text(s['outline.markPending'])),
              if (node.status != OutlineNodeStatus.skipped)
                PopupMenuItem<String>(value: 'skip', child: Text(s['outline.skip'])),
            ],
          ),
          onTap: () => _toggleDone(node),
        ));
      }
      if (allDone) {
        children.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 0),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: <Widget>[
              Text(
                s['outline.allDone'],
                style: theme.textTheme.bodyMedium?.copyWith(color: scheme.primary),
              ),
              const SizedBox(height: 2),
              Text(
                s['outline.allDoneHint'],
                style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
              ),
              Align(
                alignment: Alignment.centerLeft,
                child: TextButton.icon(
                  onPressed: _busy ? null : () => unawaited(_sequel()),
                  icon: _busy
                      ? const SizedBox(
                          width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.auto_awesome, size: 18),
                  label: Text(s['outline.sequel']),
                ),
              ),
            ],
          ),
        ));
      }
    }

    children.add(Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Text(
        s.t('outline.pacingValue', <String, Object?>{'n': pacing}),
        style: theme.textTheme.titleSmall?.copyWith(color: scheme.primary),
      ),
    ));
    children.add(Slider(
      value: pacing.toDouble(),
      min: 1,
      max: 10,
      divisions: 9,
      label: '$pacing',
      onChanged: _setPacing,
    ));
    children.add(Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
      child: Text(
        s['outline.pacingHint'],
        style: theme.textTheme.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
      ),
    ));

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.7,
      maxChildSize: 0.95,
      builder: (BuildContext context, ScrollController scroll) => ListView(
        controller: scroll,
        padding: const EdgeInsets.only(bottom: 32),
        children: children,
      ),
    );
  }
}