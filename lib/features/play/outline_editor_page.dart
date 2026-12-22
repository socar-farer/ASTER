// 故事大纲编辑页：自由文本 + 有序剧情节点。
//
// 文本是大纲的本体；「拆分为节点」按空行/序号规则拆，「AI 智能拆分」交给模型。
// 节点可拖动排序、编辑、手动标记完成/跳过/删除。AI 生成只替换文本，拆分与
// 保存始终由用户确认。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app/providers.dart';
import '../../core/domain/outline.dart';
import '../../core/domain/story.dart';
import '../../core/failures.dart';
import '../../core/services/app_runtime.dart';
import '../../core/services/outline_service.dart';
import '../../l10n/strings.dart';
import 'outline_sheet.dart'
    show
        WorldOutlinePreviewDialog,
        WorldPlanOutcome,
        outlineSourceLabel,
        showWorldOutlinePreview;
import 'widgets/outline_metrics_panel.dart';

class OutlineEditorPage extends ConsumerStatefulWidget {
  const OutlineEditorPage({super.key, required this.storyId});

  final String storyId;

  @override
  ConsumerState<OutlineEditorPage> createState() => _OutlineEditorPageState();
}

class _OutlineEditorPageState extends ConsumerState<OutlineEditorPage> {
  late final AppRuntime _runtime;
  late final OutlineService _service;
  final TextEditingController _text = TextEditingController();
  bool _busy = false;

  @override
  void initState() {
    super.initState();
    _runtime = ref.read(runtimeProvider);
    _service = _runtime.outlineService;
    _text.text = _service.outline(widget.storyId)?.text ?? '';
    // Rebuild on edits so the back-guard knows whether the text is unsaved.
    _text.addListener(() {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _text.dispose();
    super.dispose();
  }

  Story? get _story => _runtime.stories.byId(widget.storyId);

  String get _worldOutline {
    final Story? story = _story;
    if (story == null) return '';
    return _runtime.worlds.byId(story.worldId)?.outline.trim() ?? '';
  }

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

  Future<bool> _confirm(String message) async {
    final AppStrings s = ref.read(stringsProvider);
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        content: Text(message),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.confirm']),
          ),
        ],
      ),
    );
    return ok == true;
  }

  Future<void> _saveText() async {
    _service.setText(widget.storyId, _text.text);
    _reload();
    _toast(ref.read(stringsProvider)['outline.saved']);
  }

  Future<void> _split({required bool ai}) async {
    final AppStrings s = ref.read(stringsProvider);
    final String text = _text.text.trim();
    if (text.isEmpty) {
      _toast(s['outline.splitEmpty']);
      return;
    }
    if (_service.nodes(widget.storyId).isNotEmpty && !await _confirm(s['outline.splitConfirm'])) {
      return;
    }
    if (!mounted) return;
    final Story? story = _story;
    if (story == null) return;
    try {
      if (ai) {
        setState(() => _busy = true);
        final List<OutlinePlanNode> plan = await _service.aiSplitPlan(story, text);
        if (!mounted) return;
        _service.setText(widget.storyId, text);
        _service.replaceNodesFromPlan(
          widget.storyId,
          plan,
          source: kOutlineSourceAi,
        );
        _reload();
        _toast(s.t('outline.splitDone', <String, Object?>{'n': plan.length}));
      } else {
        final List<OutlineNodeDraft> drafts = OutlineService.splitText(text);
        if (!mounted) return;
        _service.setText(widget.storyId, text);
        _service.replaceNodes(widget.storyId, drafts);
        _reload();
        _toast(s.t('outline.splitDone', <String, Object?>{'n': drafts.length}));
      }
    } on AppException catch (e) {
      _toast(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _generate() async {
    final AppStrings s = ref.read(stringsProvider);
    final Story? story = _story;
    if (story == null || _busy) return;
    if (_text.text.trim().isNotEmpty && !await _confirm(s['outline.generateConfirm'])) {
      return;
    }
    if (!mounted) return;
    setState(() => _busy = true);
    try {
      final String text = await _service.generateOutline(story);
      if (!mounted) return;
      _text.text = text;
      _toast(s['outline.generated']);
    } on AppException catch (e) {
      _toast(e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _generateFromWorld() async {
    final AppStrings s = ref.read(stringsProvider);
    final Story? story = _story;
    if (story == null || _busy) return;
    setState(() => _busy = true);
    final List<OutlinePlanNode> plan;
    try {
      plan = await _service.generateFromWorld(story, includeExisting: true);
    } on AppException catch (e) {
      _toast(e.message);
      return;
    } finally {
      if (mounted) setState(() => _busy = false);
    }
    if (!mounted) return;
    final WorldPlanOutcome? outcome = await showDialog<WorldPlanOutcome>(
      context: context,
      builder: (BuildContext context) => WorldOutlinePreviewDialog(
        strings: s,
        plan: plan,
        hasExisting: _service.nodes(widget.storyId).isNotEmpty,
      ),
    );
    if (outcome == null || !mounted) return;
    if (outcome.replace) {
      if (!await _confirm(s['play.outlineConfirmReplace'])) return;
      _service.replaceNodesFromPlan(widget.storyId, outcome.nodes);
    } else {
      _service.appendNodesFromPlan(widget.storyId, outcome.nodes);
    }
    _reload();
    _toast(s.t('play.outlineGenerated', <String, Object?>{'n': outcome.nodes.length}));
  }

  Future<void> _editNode(OutlineNode? node) async {
    final AppStrings s = ref.read(stringsProvider);
    final TextEditingController title = TextEditingController(text: node?.title ?? '');
    final TextEditingController detail = TextEditingController(text: node?.detail ?? '');
    final TextEditingController worldRef = TextEditingController(text: node?.worldRef ?? '');
    final bool? ok = await showDialog<bool>(
      context: context,
      builder: (BuildContext context) => AlertDialog(
        title: Text(node == null ? s['outline.nodeAdd'] : s['outline.nodeEdit']),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: <Widget>[
              TextField(
                controller: title,
                autofocus: true,
                decoration: InputDecoration(labelText: s['outline.nodeTitle']),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: detail,
                minLines: 2,
                maxLines: 6,
                decoration: InputDecoration(labelText: s['outline.nodeDetail']),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: worldRef,
                decoration: InputDecoration(
                  labelText: s['play.outlineWorldCard'],
                  helperText: s['play.outlineWorldRefHint'],
                ),
              ),
            ],
          ),
        ),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: Text(s['common.cancel']),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: Text(s['common.save']),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) {
      title.dispose();
      detail.dispose();
      worldRef.dispose();
      return;
    }
    final String titleText = title.text.trim();
    final String detailText = detail.text.trim();
    final String worldRefText = worldRef.text.trim();
    title.dispose();
    detail.dispose();
    worldRef.dispose();
    if (node == null) {
      _service.addNode(
        widget.storyId,
        title: titleText,
        detail: detailText,
        worldRef: worldRefText,
      );
    } else {
      _service.updateNode(
        node.id,
        title: titleText,
        detail: detailText,
        worldRef: worldRefText,
      );
    }
    _reload();
  }

  void _nodeAction(OutlineNode node, String action) {
    switch (action) {
      case 'edit':
        unawaited(_editNode(node));
      case 'done':
        _service.setStatus(node.id, OutlineNodeStatus.done, atSeq: _headSeq());
        _reload();
      case 'pending':
        _service.setStatus(node.id, OutlineNodeStatus.pending);
        _reload();
      case 'skip':
        _service.setStatus(node.id, OutlineNodeStatus.skipped);
        _reload();
      case 'delete':
        _service.deleteNode(node.id);
        _reload();
    }
  }

  @override
  Widget build(BuildContext context) {
    final AppStrings s = ref.watch(stringsProvider);
    final ThemeData theme = Theme.of(context);
    final Story? story = _story;
    if (story == null) {
      return Scaffold(
        appBar: AppBar(title: Text(s['outline.title'])),
        body: Center(child: Text(s['outline.storyMissing'])),
      );
    }
    final StoryOutline? outline = _service.outline(widget.storyId);
    final List<OutlineNode> nodes = _service.nodes(widget.storyId);
    final OutlineNode? current =
        nodes.where((OutlineNode n) => n.status == OutlineNodeStatus.pending).firstOrNull;
    final OutlineMetrics metrics =
        _service.metrics(widget.storyId, headSeq: _headSeq());
    final bool unsavedText = _text.text.trim() != (outline?.text ?? '');
    return PopScope(
      canPop: !unsavedText,
      onPopInvokedWithResult: (bool didPop, Object? result) async {
        if (didPop || !mounted) return;
        final bool ok = await _confirm(ref.read(stringsProvider)['outline.unsavedConfirm']);
        if (ok && context.mounted) Navigator.of(context).pop();
      },
      child: Scaffold(
        appBar: AppBar(
          title: Text(s['outline.title']),
          actions: <Widget>[
            if (_busy)
              const Padding(
                padding: EdgeInsets.symmetric(horizontal: 16),
                child: SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
              ),
          ],
        ),
        body: ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: <Widget>[
            Text(story.title, style: theme.textTheme.titleMedium),
            const SizedBox(height: 8),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(s['outline.enabled']),
              subtitle: Text(s['outline.enabledHint']),
              value: outline?.enabled ?? true,
              onChanged: (bool value) {
                _service.setEnabled(widget.storyId, value);
                _reload();
              },
            ),
            if (_worldOutline.isNotEmpty) ...<Widget>[
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: theme.colorScheme.primaryContainer.withValues(alpha: 0.35),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Icon(Icons.public, size: 18, color: theme.colorScheme.primary),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            s['play.outlineWorldCard'],
                            style: theme.textTheme.titleSmall
                                ?.copyWith(color: theme.colorScheme.primary),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _worldOutline.length > 160
                          ? '${_worldOutline.substring(0, 160)}…'
                          : _worldOutline,
                      style: theme.textTheme.bodySmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      s['play.outlineWorldHint'],
                      style: theme.textTheme.labelSmall
                          ?.copyWith(color: theme.colorScheme.onSurfaceVariant),
                    ),
                    const SizedBox(height: 6),
                    Wrap(
                      spacing: 8,
                      runSpacing: 6,
                      children: <Widget>[
                        FilledButton.tonalIcon(
                          onPressed: _busy ? null : () => unawaited(_generateFromWorld()),
                          icon: const Icon(Icons.auto_awesome, size: 18),
                          label: Text(s['play.outlineGenerateFromWorld']),
                        ),
                        TextButton.icon(
                          onPressed: () => showWorldOutlinePreview(
                            context,
                            strings: s,
                            outline: _worldOutline,
                          ),
                          icon: const Icon(Icons.visibility_outlined, size: 18),
                          label: Text(s['play.outlineViewWorld']),
                        ),
                      ],
                    ),
                  ],
                ),
              ),
            ],
            if (nodes.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  _worldOutline.isEmpty ? s['outline.freeModeHint'] : s['play.outlineWorldHint'],
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
            if (nodes.isNotEmpty) ...<Widget>[
              OutlineMetricsPanel(
                strings: s,
                metrics: metrics,
                minTurns: outline?.minTurns ?? 0,
                maxTurns: outline?.maxTurns ?? 0,
                onMinChanged: (int value) {
                  _service.setHardLimits(widget.storyId, minTurns: value);
                  _reload();
                },
                onMaxChanged: (int value) {
                  _service.setHardLimits(widget.storyId, maxTurns: value);
                  _reload();
                },
              ),
              const SizedBox(height: 12),
            ],
            TextField(
              controller: _text,
              minLines: 4,
              maxLines: 12,
              decoration: InputDecoration(
                labelText: s['outline.text'],
                hintText: s['outline.textHint'],
                alignLabelWithHint: true,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: <Widget>[
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => unawaited(_saveText()),
                  icon: const Icon(Icons.save_outlined, size: 18),
                  label: Text(s['outline.saveText']),
                ),
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => unawaited(_split(ai: false)),
                  icon: const Icon(Icons.format_list_numbered, size: 18),
                  label: Text(s['outline.splitRules']),
                ),
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => unawaited(_split(ai: true)),
                  icon: const Icon(Icons.auto_fix_high, size: 18),
                  label: Text(s['outline.splitAi']),
                ),
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => unawaited(_generate()),
                  icon: const Icon(Icons.auto_awesome, size: 18),
                  label: Text(s['outline.generate']),
                ),
              ],
            ),
            const SizedBox(height: 16),
            Row(
              children: <Widget>[
                Expanded(
                  child: Text(
                    s.t('outline.nodesProgress', <String, Object?>{
                      'done':
                          nodes.where((OutlineNode n) => n.status == OutlineNodeStatus.done).length,
                      'total': nodes.length,
                    }),
                    style: theme.textTheme.titleMedium,
                  ),
                ),
                TextButton.icon(
                  onPressed: _busy ? null : () => unawaited(_editNode(null)),
                  icon: const Icon(Icons.add, size: 18),
                  label: Text(s['outline.nodeAdd']),
                ),
              ],
            ),
            if (nodes.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 12),
                child: Text(
                  s['outline.noNodes'],
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              )
            else
              ReorderableListView.builder(
                shrinkWrap: true,
                physics: const NeverScrollableScrollPhysics(),
                buildDefaultDragHandles: false,
                itemCount: nodes.length,
                onReorder: (int oldIndex, int newIndex) {
                  _service.moveNode(widget.storyId, oldIndex, newIndex);
                  _reload();
                },
                itemBuilder: (BuildContext context, int index) {
                  final OutlineNode node = nodes[index];
                  final bool isCurrent = current?.id == node.id;
                  return Card(
                    key: ValueKey<String>(node.id),
                    margin: const EdgeInsets.only(bottom: 8),
                    child: ListTile(
                      leading: ReorderableDragStartListener(
                        index: index,
                        child: Icon(
                          node.status == OutlineNodeStatus.done
                              ? Icons.check_circle
                              : node.status == OutlineNodeStatus.skipped
                                  ? Icons.skip_next
                                  : isCurrent
                                      ? Icons.play_circle_outline
                                      : Icons.radio_button_off,
                          color: node.status == OutlineNodeStatus.done
                              ? theme.colorScheme.primary
                              : isCurrent
                                  ? theme.colorScheme.tertiary
                                  : theme.colorScheme.onSurfaceVariant,
                        ),
                      ),
                      title: Text(
                        '${index + 1}. ${node.title}',
                        style: isCurrent ? TextStyle(color: theme.colorScheme.tertiary) : null,
                      ),
                      subtitle: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: <Widget>[
                          if (node.detail.isNotEmpty)
                            Text(node.detail, maxLines: 3, overflow: TextOverflow.ellipsis),
                          if (node.worldRef.isNotEmpty ||
                              (node.source != kOutlineSourceManual &&
                                  _worldOutline.isNotEmpty &&
                                  node.worldRef.isEmpty))
                            Padding(
                              padding: const EdgeInsets.only(top: 2),
                              child: Text(
                                node.worldRef.isEmpty
                                    ? s['play.outlineNoWorldRef']
                                    : '${s['play.outlineWorldCard']}: ${node.worldRef}',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: node.worldRef.isEmpty
                                      ? theme.colorScheme.error
                                      : theme.colorScheme.primary,
                                ),
                              ),
                            ),
                          if (node.source != kOutlineSourceManual)
                            Padding(
                              padding: const EdgeInsets.only(top: 1),
                              child: Text(
                                outlineSourceLabel(s, node.source),
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: theme.colorScheme.onSurfaceVariant,
                                ),
                              ),
                            ),
                        ],
                      ),
                      trailing: PopupMenuButton<String>(
                        onSelected: (String action) => _nodeAction(node, action),
                        itemBuilder: (BuildContext context) => <PopupMenuEntry<String>>[
                          PopupMenuItem<String>(value: 'edit', child: Text(s['common.edit'])),
                          if (node.status != OutlineNodeStatus.done)
                            PopupMenuItem<String>(
                                value: 'done', child: Text(s['outline.markDone'])),
                          if (node.status != OutlineNodeStatus.pending)
                            PopupMenuItem<String>(
                                value: 'pending', child: Text(s['outline.markPending'])),
                          if (node.status != OutlineNodeStatus.skipped)
                            PopupMenuItem<String>(value: 'skip', child: Text(s['outline.skip'])),
                          PopupMenuItem<String>(value: 'delete', child: Text(s['common.delete'])),
                        ],
                      ),
                      onTap: () => unawaited(_editNode(node)),
                    ),
                  );
                },
              ),
          ],
        ),
      ),
    );
  }
}
