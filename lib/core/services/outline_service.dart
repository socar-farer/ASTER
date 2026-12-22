import 'dart:convert';
import 'dart:math' as math;

import 'package:crypto/crypto.dart';

import '../context/cast_dossier.dart';
import '../domain/message.dart';
import '../domain/outline.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../json_x.dart';
import '../persistence/outline_dao.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'model_router.dart';

/// A node as produced by splitting, before it gets an id and a position.
typedef OutlineNodeDraft = ({String title, String detail});

/// A generated story node that may reference a world-outline beat/constraint.
class OutlinePlanNode {
  const OutlinePlanNode({
    required this.title,
    required this.detail,
    this.worldRef = '',
  });

  final String title;
  final String detail;
  final String worldRef;

  OutlineNodeDraft get draft => (title: title, detail: detail);

  Map<String, Object?> toJson() => <String, Object?>{
        'title': title,
        'detail': detail,
        'worldRef': worldRef,
      };
}

/// Hard, numerical progress indicators for a story outline.
///
/// Unlike the model's soft completion report, these numbers come from the real
/// transcript: how many replies the current node has spanned, how far it is
/// from the minimum gate and whether it exceeded the maximum before warning.
class OutlineMetrics {
  const OutlineMetrics({
    required this.total,
    required this.done,
    required this.skipped,
    required this.pending,
    required this.currentIndex,
    required this.currentTitle,
    required this.currentDetail,
    required this.repliesOnCurrent,
    required this.minTurns,
    required this.maxTurns,
    required this.minTurnsRemaining,
    required this.isOverdue,
    required this.canReportCompletion,
  });

  final int total;
  final int done;
  final int skipped;
  final int pending;

  /// 1-based position of the current pending node, 0 when none.
  final int currentIndex;
  final String currentTitle;
  final String currentDetail;

  /// Assistant replies committed while the current node was active.
  final int repliesOnCurrent;
  final int minTurns;
  final int maxTurns;
  final int minTurnsRemaining;
  final bool isOverdue;

  /// Whether a model completion report is currently allowed by the hard gate.
  final bool canReportCompletion;

  bool get isEmpty => total == 0;
  bool get completed => total > 0 && pending == 0;
  double get progress => total == 0 ? 0 : done / total;
  double get processedProgress => total == 0 ? 0 : (done + skipped) / total;
}

/// Outcome of applying one model ```outline report.
class OutlineReportResult {
  const OutlineReportResult({
    this.applied = const <int>[],
    this.deferred = const <int>[],
    this.ignored = const <int>[],
  });

  /// 1-based node positions that became done.
  final List<int> applied;

  /// Positions rejected for now because the min-turns hard gate is not met.
  final List<int> deferred;

  /// Positions ignored (unknown, malformed, already decided).
  final List<int> ignored;

  bool get appliedAny => applied.isNotEmpty;
}

/// Story outline: authoring, splitting, prompt digest, completion reports and
/// the AI helpers (generate / sequel / smart split).
///
/// The model contract is a fenced ```outline block holding `{"done":[3]}` with
/// 1-based node numbers exactly as the digest lists them. Reports only ever
/// mark *pending* nodes done; the user's manual decisions are never overridden.
class OutlineService {
  OutlineService(this.runtime) : dao = OutlineDao(runtime.db);

  final AppRuntime runtime;
  final OutlineDao dao;

  // ------------------------------------------------------------------ author

  StoryOutline? outline(String storyId) => dao.outline(storyId);

  List<OutlineNode> nodes(String storyId) => dao.nodes(storyId);

  void setText(String storyId, String text) {
    final DateTime now = runtime.clock.nowUtc();
    final StoryOutline? existing = dao.outline(storyId);
    dao.upsertOutline(StoryOutline(
      storyId: storyId,
      text: text.trim(),
      enabled: existing?.enabled ?? true,
      minTurns: existing?.minTurns ?? 0,
      maxTurns: existing?.maxTurns ?? 0,
      updatedAt: now,
    ));
  }

  void setEnabled(String storyId, bool enabled) {
    final DateTime now = runtime.clock.nowUtc();
    final StoryOutline? existing = dao.outline(storyId);
    dao.upsertOutline(StoryOutline(
      storyId: storyId,
      text: existing?.text ?? '',
      enabled: enabled,
      minTurns: existing?.minTurns ?? 0,
      maxTurns: existing?.maxTurns ?? 0,
      updatedAt: now,
    ));
  }

  /// Updates the hard progression limits without touching text/enabled state.
  void setHardLimits(String storyId, {int? minTurns, int? maxTurns}) {
    final DateTime now = runtime.clock.nowUtc();
    final StoryOutline? existing = dao.outline(storyId);
    int nextMin = (minTurns ?? existing?.minTurns ?? 0).clamp(0, 20);
    int nextMax = (maxTurns ?? existing?.maxTurns ?? 0).clamp(0, 50);
    if (nextMax > 0 && nextMax < nextMin) nextMax = nextMin;
    dao.upsertOutline(StoryOutline(
      storyId: storyId,
      text: existing?.text ?? '',
      enabled: existing?.enabled ?? true,
      minTurns: nextMin,
      maxTurns: nextMax,
      updatedAt: now,
    ));
  }

  /// Replaces every node with [drafts]. Progress resets — callers confirm with
  /// the user before doing this to an outline that has history.
  void replaceNodes(
    String storyId,
    List<OutlineNodeDraft> drafts, {
    List<String>? worldRefs,
    String source = kOutlineSourceManual,
  }) {
    final DateTime now = runtime.clock.nowUtc();
    runtime.db.write(() {
      dao.deleteNodes(storyId);
      for (int i = 0; i < drafts.length; i += 1) {
        dao.upsertNode(OutlineNode(
          id: runtime.newId(),
          storyId: storyId,
          position: i,
          title: drafts[i].title,
          detail: drafts[i].detail,
          worldRef: worldRefs != null && i < worldRefs.length ? worldRefs[i].trim() : '',
          source: source,
          createdAt: now,
        ));
      }
    });
  }

  /// Replaces nodes from a world-guided generation result, preserving each
  /// node's `worldRef` and marking provenance.
  void replaceNodesFromPlan(
    String storyId,
    List<OutlinePlanNode> plan, {
    String source = kOutlineSourceWorld,
  }) {
    replaceNodes(
      storyId,
      plan.map((OutlinePlanNode n) => n.draft).toList(growable: false),
      worldRefs: plan.map((OutlinePlanNode n) => n.worldRef).toList(growable: false),
      source: source,
    );
  }

  /// Appends nodes after the existing ones (used by the sequel flow).
  void appendNodes(
    String storyId,
    List<OutlineNodeDraft> drafts, {
    List<String>? worldRefs,
    String source = kOutlineSourceManual,
  }) {
    final DateTime now = runtime.clock.nowUtc();
    final int base = dao.nodes(storyId).length;
    runtime.db.write(() {
      for (int i = 0; i < drafts.length; i += 1) {
        dao.upsertNode(OutlineNode(
          id: runtime.newId(),
          storyId: storyId,
          position: base + i,
          title: drafts[i].title,
          detail: drafts[i].detail,
          worldRef: worldRefs != null && i < worldRefs.length ? worldRefs[i].trim() : '',
          source: source,
          createdAt: now,
        ));
      }
    });
  }

  void appendNodesFromPlan(
    String storyId,
    List<OutlinePlanNode> plan, {
    String source = kOutlineSourceWorld,
  }) {
    appendNodes(
      storyId,
      plan.map((OutlinePlanNode n) => n.draft).toList(growable: false),
      worldRefs: plan.map((OutlinePlanNode n) => n.worldRef).toList(growable: false),
      source: source,
    );
  }

  OutlineNode addNode(
    String storyId, {
    String title = '',
    String detail = '',
    String worldRef = '',
  }) {
    final OutlineNode node = OutlineNode(
      id: runtime.newId(),
      storyId: storyId,
      position: dao.nodes(storyId).length,
      title: title,
      detail: detail,
      worldRef: worldRef.trim(),
      createdAt: runtime.clock.nowUtc(),
    );
    dao.upsertNode(node);
    return node;
  }

  void updateNode(
    String id, {
    String? title,
    String? detail,
    String? worldRef,
  }) {
    final OutlineNode? node = dao.nodeById(id);
    if (node == null) return;
    dao.upsertNode(node.copyWith(
      title: title,
      detail: detail,
      worldRef: worldRef?.trim(),
    ));
  }

  void deleteNode(String id) => dao.deleteNode(id);

  /// ReorderableList semantics: [newIndex] is the slot *before* removal.
  void moveNode(String storyId, int oldIndex, int newIndex) {
    final List<OutlineNode> list = dao.nodes(storyId).toList();
    if (oldIndex < 0 || oldIndex >= list.length) return;
    int target = newIndex;
    if (target > oldIndex) target -= 1;
    target = target.clamp(0, list.length - 1);
    final OutlineNode moved = list.removeAt(oldIndex);
    list.insert(target, moved);
    runtime.db.write(() {
      for (int i = 0; i < list.length; i += 1) {
        dao.upsertNode(list[i].copyWith(position: i));
      }
    });
  }

  /// Manual status change. [atSeq] binds a completion to the current transcript
  /// head so undo rolls it back too.
  void setStatus(String id, OutlineNodeStatus status, {int atSeq = 0}) {
    final OutlineNode? node = dao.nodeById(id);
    if (node == null) return;
    dao.upsertNode(node.copyWith(
      status: status,
      completedSeq: status == OutlineNodeStatus.done ? atSeq : null,
      clearCompletedSeq: status != OutlineNodeStatus.done,
    ));
  }

  // ---------------------------------------------------------------- splitting

  static final RegExp _numbering = RegExp(
    r'^\s*(?:[0-9]{1,3}[\.、\)．]|[一二三四五六七八九十百]+[、\.．]|第[一二三四五六七八九十百0-9]+[章节幕部]|[-*•])\s*',
  );

  /// Rule-based split: blank-line paragraphs first; a single paragraph (or a
  /// paragraph whose lines all carry numbering/bullets) splits per line. The
  /// first line becomes the title (numbering stripped), the rest the detail.
  static List<OutlineNodeDraft> splitText(String text) {
    final String normalized = text.replaceAll('\r\n', '\n').trim();
    if (normalized.isEmpty) return const <OutlineNodeDraft>[];
    List<String> chunks = normalized
        .split(RegExp(r'\n[ \t]*\n'))
        .map((String c) => c.trim())
        .where((String c) => c.isNotEmpty)
        .toList();
    if (chunks.length == 1) {
      final List<String> lines = _lines(chunks.first);
      if (lines.length > 1) chunks = lines;
    } else {
      final List<String> expanded = <String>[];
      for (final String chunk in chunks) {
        final List<String> lines = _lines(chunk);
        final bool allNumbered = lines.length > 1 &&
            lines.every((String l) => _numbering.hasMatch(l));
        if (allNumbered) {
          expanded.addAll(lines);
        } else {
          expanded.add(chunk);
        }
      }
      chunks = expanded;
    }
    final List<OutlineNodeDraft> out = <OutlineNodeDraft>[];
    for (final String chunk in chunks) {
      final List<String> lines = _lines(chunk);
      if (lines.isEmpty) continue;
      final String title = lines.first.replaceFirst(_numbering, '').trim();
      final String detail = lines.skip(1).join('\n').trim();
      if (title.isEmpty && detail.isEmpty) continue;
      out.add((title: title.isEmpty ? detail : title, detail: title.isEmpty ? '' : detail));
    }
    return out;
  }

  static List<String> _lines(String chunk) => chunk
      .split('\n')
      .map((String l) => l.trim())
      .where((String l) => l.isNotEmpty)
      .toList(growable: false);

  // ------------------------------------------------------------------ prompt

  // --------------------------------------------------------------- metrics

  String? _resolveBranchId(String storyId, String? branchId) {
    if (branchId != null && branchId.isNotEmpty) return branchId;
    final Story? story = runtime.stories.byId(storyId);
    if (story == null) return null;
    final Branch? branch = (story.activeBranchId == null
            ? null
            : runtime.stories.branchById(story.activeBranchId!)) ??
        runtime.stories.mainBranch(story.id);
    return branch?.id;
  }

  int _headSeqOf(String? branchId, int? explicit) {
    if (explicit != null) return explicit;
    if (branchId == null) return 0;
    return runtime.messages.visibleTail(branchId: branchId, limit: 1).firstOrNull?.seq ?? 0;
  }

  int _repliesBetween(String? branchId, int fromExclusive, int toInclusive) {
    if (branchId == null || toInclusive <= fromExclusive) return 0;
    return runtime.db.scalarInt(
      "SELECT count(*) FROM messages WHERE branch_id = ? AND deleted = 0 "
      "AND role != 'user' AND seq > ? AND seq <= ?",
      <Object?>[branchId, fromExclusive, toInclusive],
    );
  }

  /// Replies committed on [node]'s watch: after the previous done node's
  /// completion seq (or from the beginning) up to [upToSeq].
  int _repliesOnNode(
    OutlineNode node,
    List<OutlineNode> all,
    String? branchId,
    int upToSeq,
  ) {
    int startSeq = 0;
    for (final OutlineNode n in all) {
      if (n.position >= node.position) continue;
      if (n.status == OutlineNodeStatus.done && (n.completedSeq ?? 0) > startSeq) {
        startSeq = n.completedSeq!;
      }
    }
    return _repliesBetween(branchId, startSeq, upToSeq);
  }

  OutlineMetrics metrics(
    String storyId, {
    String? branchId,
    int? headSeq,
  }) {
    final StoryOutline? outline = dao.outline(storyId);
    final List<OutlineNode> all = dao.nodes(storyId);
    if (all.isEmpty) {
      return OutlineMetrics(
        total: 0,
        done: 0,
        skipped: 0,
        pending: 0,
        currentIndex: 0,
        currentTitle: '',
        currentDetail: '',
        repliesOnCurrent: 0,
        minTurns: outline?.minTurns ?? 0,
        maxTurns: outline?.maxTurns ?? 0,
        minTurnsRemaining: 0,
        isOverdue: false,
        canReportCompletion: false,
      );
    }
    final int done = all.where((OutlineNode n) => n.status == OutlineNodeStatus.done).length;
    final int skipped =
        all.where((OutlineNode n) => n.status == OutlineNodeStatus.skipped).length;
    final OutlineNode? current =
        all.where((OutlineNode n) => n.status == OutlineNodeStatus.pending).firstOrNull;
    final String? resolvedBranch = _resolveBranchId(storyId, branchId);
    final int head = _headSeqOf(resolvedBranch, headSeq);
    final int minTurns = outline?.minTurns ?? 0;
    final int maxTurns = outline?.maxTurns ?? 0;
    final int replies =
        current == null ? 0 : _repliesOnNode(current, all, resolvedBranch, head);
    final int remaining = current == null ? 0 : math.max(0, minTurns - replies);
    return OutlineMetrics(
      total: all.length,
      done: done,
      skipped: skipped,
      pending: all.length - done - skipped,
      currentIndex: current == null ? 0 : current.position + 1,
      currentTitle: current?.title ?? '',
      currentDetail: current?.detail ?? '',
      repliesOnCurrent: replies,
      minTurns: minTurns,
      maxTurns: maxTurns,
      minTurnsRemaining: remaining,
      isOverdue: current != null && maxTurns > 0 && replies > maxTurns,
      canReportCompletion:
          current != null && (minTurns == 0 || replies >= minTurns),
    );
  }

  /// Compact steering block for the compiler. Empty when the outline is off or
  /// has no nodes, so stories without one keep their existing prompt byte for
  /// byte.
  String digest(String storyId, {String? branchId, int? headSeq}) {
    final StoryOutline? o = dao.outline(storyId);
    if (o != null && !o.enabled) return '';
    final List<OutlineNode> all = dao.nodes(storyId);
    if (all.isEmpty) return '';
    final OutlineMetrics m = metrics(storyId, branchId: branchId, headSeq: headSeq);
    final int done = m.done;
    final int skipped = m.skipped;
    final OutlineNode? current =
        all.where((OutlineNode n) => n.status == OutlineNodeStatus.pending).firstOrNull;
    final StringBuffer b = StringBuffer();
    final World? world = runtime.stories.byId(storyId) == null
        ? null
        : runtime.worlds.byId(runtime.stories.byId(storyId)!.worldId);
    final bool hasWorldOutline = world != null && world.outline.trim().isNotEmpty;
    b.writeln('【故事大纲】共 ${all.length} 个节点，已完成 $done，已跳过 $skipped。');
    if (hasWorldOutline) {
      b.writeln('故事大纲服从世界大纲；冲突以世界大纲/世界规则为准（世界大纲已在上方世界事实中给出）。');
    }
    b.writeln('硬指标：完成率 ${(m.progress * 100).round()}%，'
        '当前节点已进行 ${m.repliesOnCurrent} 回合，'
        '下限 ${m.minTurns} 回合/节点，上限 ${m.maxTurns == 0 ? '不限' : '${m.maxTurns} 回合'}。');
    final List<OutlineNode> finished = all
        .where((OutlineNode n) => n.status != OutlineNodeStatus.pending)
        .toList(growable: false);
    if (finished.isNotEmpty) {
      b.writeln('已发生：${finished.map((OutlineNode n) => '${n.position + 1}.${n.title}').join('；')}');
    }
    if (current == null) {
      b.writeln('大纲节点已全部处理完。顺着已有剧情自然发展，不要生硬回收旧节点。');
      return b.toString().trimRight();
    }
    if (m.isOverdue) {
      b.writeln('【硬指标警告】当前节点已超过上限 ${m.maxTurns} 回合（已进行 ${m.repliesOnCurrent} 回合），'
          '本回合必须优先收束当前节点、给出明确阶段性结果，不要继续拖延或另起支线。');
    }
    b.writeln('→ 当前节点 [${current.position + 1}] ${current.title}'
        '${current.detail.isEmpty ? '' : '：${current.detail}'}'
        '${current.worldRef.isEmpty ? '' : '（世界大纲：${current.worldRef}）'}');
    final List<OutlineNode> upcoming = all
        .where((OutlineNode n) => n.status == OutlineNodeStatus.pending && n.position > current.position)
        .toList(growable: false);
    for (final OutlineNode n in upcoming.take(3)) {
      b.writeln('后续 [${n.position + 1}] ${n.title}${n.detail.isEmpty ? '' : '：${n.detail}'}'
          '${n.worldRef.isEmpty ? '' : '（世界大纲：${n.worldRef}）'}');
    }
    if (upcoming.length > 3) b.writeln('（其后还有 ${upcoming.length - 3} 个节点，随推进再给出）');
    b.writeln('沿大纲推进：聚焦当前节点，衔接已发生的剧情，不要提前完成后续节点。');
    if (!m.canReportCompletion) {
      b.writeln('硬性门槛：当前节点仅进行 ${m.repliesOnCurrent} 回合，还差 ${m.minTurnsRemaining} 回合才达到最少回合数；'
          '本回合禁止输出 outline 汇报代码块，继续把当前节点演完整。');
      return b.toString();
    }
    b.writeln('当某个节点的剧情在正文中确实完整发生时，在正文之后追加汇报块（读者不会看到）：');
    b.writeln('```outline');
    b.writeln('{"done":[${current.position + 1}]}');
    b.writeln('```');
    b.write('done 填上面列出的节点编号，可一次汇报多个；只有真正完成才汇报，否则不要输出该块。');
    return b.toString();
  }

  /// Applies a model report. Unknown numbers, already-decided nodes and
  /// malformed JSON are ignored, never fatal. When the outline has a minimum
  /// turns gate, a node whose reply count is still below it is deferred instead
  /// of silently completing early; manual user marks bypass this gate.
  OutlineReportResult applyReport(
    String storyId,
    String block, {
    required int seq,
    String? branchId,
  }) {
    final Object? decoded;
    try {
      decoded = jsonDecode(block.trim());
    } on FormatException {
      return const OutlineReportResult();
    }
    if (decoded is! Map) return const OutlineReportResult();
    final Object? done = decoded['done'];
    if (done is! List) return const OutlineReportResult();
    final int minTurns = dao.outline(storyId)?.minTurns ?? 0;
    final List<OutlineNode> all = dao.nodes(storyId);
    final String? resolvedBranch = _resolveBranchId(storyId, branchId);
    final List<int> applied = <int>[];
    final List<int> deferred = <int>[];
    final List<int> ignored = <int>[];
    for (final Object? entry in done) {
      OutlineNode? node;
      if (entry is int) {
        node = all.where((OutlineNode n) => n.position == entry - 1).firstOrNull;
      } else if (entry is String) {
        final int? asInt = int.tryParse(entry.trim());
        node = all.where((OutlineNode n) => n.id == entry).firstOrNull ??
            (asInt == null
                ? null
                : all.where((OutlineNode n) => n.position == asInt - 1).firstOrNull);
      }
      if (node == null || node.status != OutlineNodeStatus.pending) {
        if (node != null) ignored.add(node.position + 1);
        continue;
      }
      if (minTurns > 0) {
        final int replies = _repliesOnNode(node, all, resolvedBranch, seq);
        if (replies < minTurns) {
          deferred.add(node.position + 1);
          continue;
        }
      }
      dao.upsertNode(node.copyWith(status: OutlineNodeStatus.done, completedSeq: seq));
      applied.add(node.position + 1);
    }
    return OutlineReportResult(applied: applied, deferred: deferred, ignored: ignored);
  }

  // -------------------------------------------------------------- AI helpers

  /// One-click outline draft from the world, cast and what has happened so far.
  Future<String> generateOutline(Story story) {
    final String worldOutline = _worldOutlineOf(story);
    final String guidance = worldOutline.isEmpty
        ? ''
        : '世界大纲是上位约束：故事节点必须服务世界大纲的至少一个阶段/约束，不得改写世界规则，'
            '不得与世界大纲的核心事实冲突。\n世界大纲：\n${CastDossier.clip(worldOutline, 1200)}\n\n';
    final String prompt = '请为这个故事写一份剧情大纲：6~12 个按时间顺序排列的剧情节点，'
        '每个节点一段（用 "1. 标题：剧情描述" 的形式），从开局钩子写到结局方向，'
        '节点之间要有因果推进。只输出大纲文本本身，不要解释。\n\n$guidance${_storyContext(story)}';
    return _cachedComplete(story, prompt, maxTokens: 1500);
  }

  /// Sequel outline after every node is done: continues from the current plot.
  Future<String> generateSequel(Story story) {
    final StoryOutline? o = dao.outline(story.id);
    final String previous = o?.text ?? '';
    final String worldOutline = _worldOutlineOf(story);
    final List<OutlineNode> all = dao.nodes(story.id);
    final String doneNodes = all
        .where((OutlineNode n) => n.status == OutlineNodeStatus.done)
        .map((OutlineNode n) => '${n.position + 1}.${n.title}')
        .join('；');
    final String prompt = '故事的原大纲已经全部完成。请基于已有剧情写一份续篇大纲：'
        '4~8 个新的剧情节点，延续人物与冲突，给出新的目标和转折。'
        '格式与原大纲一致（"1. 标题：剧情描述"，每节点一段）。只输出续篇大纲文本。\n\n'
        '${worldOutline.isEmpty ? '' : '世界大纲（上位约束，续篇不得改写）：\n${CastDossier.clip(worldOutline, 1000)}\n\n'}'
        '原大纲：\n$previous\n\n'
        '${doneNodes.isEmpty ? '' : '已完成节点：$doneNodes\n\n'}'
        '${_storyContext(story)}';
    return _cachedComplete(story, prompt, maxTokens: 1200);
  }

  /// Generates story nodes explicitly steered by the world outline. Returns
  /// parsed nodes (not yet written) so the UI can preview/edit before replacing
  /// or appending. Malformed output throws [FailureKind.invalidOutput].
  Future<List<OutlinePlanNode>> generateFromWorld(
    Story story, {
    bool includeExisting = false,
  }) async {
    final String worldOutline = _worldOutlineOf(story);
    final StoryOutline? existing = dao.outline(story.id);
    final List<OutlineNode> nodes = dao.nodes(story.id);
    final StringBuffer prompt = StringBuffer();
    prompt.writeln('你是剧情策划。请根据世界大纲为故事「${story.title}」生成 6~12 个按时间顺序排列的故事节点。');
    prompt.writeln('规则：');
    prompt.writeln('1. 世界大纲是上位约束，故事节点必须服务世界大纲的至少一个阶段/约束，不得改写世界规则；');
    prompt.writeln('2. 每个节点给出 title、detail、worldRef（引用所服务的世界大纲阶段/约束原文或简短标题）；');
    prompt.writeln('3. 只输出一个 ```json 代码块，内容为数组：[{"title":"...","detail":"...","worldRef":"..."}]；');
    prompt.writeln('4. 节点之间要有因果推进，从开局写到阶段性结局方向；不要输出其他文字。');
    if (worldOutline.isEmpty) {
      prompt.writeln('（当前世界没有显式世界大纲，请依据世界设定与规则推断上位约束，worldRef 可留空。）');
    } else {
      prompt.writeln('\n世界大纲：\n${CastDossier.clip(worldOutline, 1600)}');
    }
    if (includeExisting) {
      if (existing != null && existing.text.trim().isNotEmpty) {
        prompt.writeln('\n现有故事大纲（可参考，但不要照抄旧进度）：\n${CastDossier.clip(existing.text, 800)}');
      }
      if (nodes.isNotEmpty) {
        final String progress = nodes
            .map((OutlineNode n) =>
                '${n.position + 1}.${n.title}[${n.status.name}]${n.worldRef.isEmpty ? '' : '(${n.worldRef})'}')
            .join('；');
        prompt.writeln('现有节点与进度：$progress');
      }
    }
    prompt.writeln('\n${_storyContext(story)}');
    final String raw = await _cachedComplete(
      story,
      prompt.toString(),
      maxTokens: 1800,
      temperature: 0.5,
      requireJsonArray: true,
    );
    final String body = extractFencedBlock(raw, tag: 'json') ?? raw;
    final Object? decoded;
    try {
      decoded = jsonDecode(body.trim());
    } on FormatException {
      throw AppException(FailureKind.invalidOutput, '世界大纲生成结果无法解析，请重试');
    }
    if (decoded is! List || decoded.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '世界大纲生成结果为空，请重试');
    }
    final List<OutlinePlanNode> out = <OutlinePlanNode>[];
    for (final Object? e in decoded) {
      if (e is! Map) continue;
      final String title = (e['title'] ?? '').toString().trim();
      final String detail = (e['detail'] ?? '').toString().trim();
      final Object? rawRef = e['worldRef'] ?? e['world_ref'];
      final String worldRef = rawRef == null ? '' : rawRef.toString().trim();
      if (title.isEmpty && detail.isEmpty) continue;
      out.add(OutlinePlanNode(
        title: title.isEmpty ? detail : title,
        detail: title.isEmpty ? '' : detail,
        worldRef: worldRef,
      ));
    }
    if (out.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '世界大纲生成结果为空，请重试');
    }
    return out;
  }

  String _worldOutlineOf(Story story) {
    final World? w = runtime.worlds.byId(story.worldId);
    return w?.outline.trim() ?? '';
  }

  /// Smart split: the model restructures the free text into ordered nodes
  /// without inventing plot. Falls back to nothing on malformed output — the
  /// caller surfaces the error and the rule split stays available.
  Future<List<OutlinePlanNode>> aiSplitPlan(Story story, String text) async {
    const String instruction = '你是剧情编辑。把用户给出的故事大纲拆成有序的剧情节点，'
        '保持原有顺序与内容，不要新增剧情。只输出一个 ```json 代码块，内容为数组：'
        '[{"title":"节点标题（短句）","detail":"该节点的剧情描述","worldRef":"可选：关联的世界大纲阶段"}]';
    final String raw = await _cachedComplete(
      story,
      '$instruction\n\n大纲原文：\n$text',
      maxTokens: 2000,
      temperature: 0.2,
      requireJsonArray: true,
    );
    final String body = extractFencedBlock(raw, tag: 'json') ?? raw;
    final Object? decoded;
    try {
      decoded = jsonDecode(body.trim());
    } on FormatException {
      throw AppException(FailureKind.invalidOutput, 'AI 拆分结果无法解析，请重试或使用规则拆分');
    }
    if (decoded is! List || decoded.isEmpty) {
      throw AppException(FailureKind.invalidOutput, 'AI 拆分结果为空，请重试或使用规则拆分');
    }
    final List<OutlinePlanNode> out = <OutlinePlanNode>[];
    for (final Object? e in decoded) {
      if (e is! Map) continue;
      final String title = (e['title'] ?? '').toString().trim();
      final String detail = (e['detail'] ?? '').toString().trim();
      final Object? rawRef = e['worldRef'] ?? e['world_ref'];
      final String worldRef = rawRef == null ? '' : rawRef.toString().trim();
      if (title.isEmpty && detail.isEmpty) continue;
      out.add(OutlinePlanNode(
        title: title.isEmpty ? detail : title,
        detail: title.isEmpty ? '' : detail,
        worldRef: worldRef,
      ));
    }
    if (out.isEmpty) {
      throw AppException(FailureKind.invalidOutput, 'AI 拆分结果为空，请重试或使用规则拆分');
    }
    return out;
  }

  /// Backwards-compatible split returning the legacy draft shape.
  Future<List<OutlineNodeDraft>> aiSplit(Story story, String text) async {
    final List<OutlinePlanNode> plan = await aiSplitPlan(story, text);
    return plan.map((OutlinePlanNode n) => n.draft).toList(growable: false);
  }

  String _storyContext(Story story) {
    final StringBuffer b = StringBuffer();
    final World? w = runtime.worlds.byId(story.worldId);
    if (w != null) {
      b.writeln('世界「${w.title}」 前提：${w.premise} 设定：${w.setting} 规则：${w.rules} 基调：${w.tone}');
      if (w.outline.isNotEmpty) {
        b.writeln('世界大纲（必须尊重）：\n${CastDossier.clip(w.outline, 1200)}');
      }
      final List<Character> cast = CastDossier.ranked(runtime.worlds.characters(story.worldId));
      if (cast.isNotEmpty) {
        b.writeln('角色（按重要度排序，核心角色必须贯穿主线）：');
        for (final Character c in cast.take(10)) {
          b.writeln(CastDossier.compact(c));
        }
      }
    }
    if (story.synopsis.trim().isNotEmpty) b.writeln('故事简介：${story.synopsis}');
    final Branch? branch = (story.activeBranchId == null
            ? null
            : runtime.stories.branchById(story.activeBranchId!)) ??
        runtime.stories.mainBranch(story.id);
    if (branch != null) {
      final List<Message> recent =
          runtime.messages.visibleTail(branchId: branch.id, limit: 16).reversed.toList(growable: false);
      if (recent.isNotEmpty) {
        b.writeln('最近的剧情（旧→新）：');
        for (final Message m in recent) {
          final String text = m.content.length > 200 ? '${m.content.substring(0, 200)}…' : m.content;
          b.writeln('${m.role == MessageRole.user ? '玩家' : '叙述'}：$text');
        }
      }
    }
    return b.toString().trimRight();
  }

  /// Resolves the provider/model used for outline calls. Shared by the cache
  /// key and [_complete] so a cached draft can never be served for a different
  /// provider/model.
  ({ProviderProfile provider, String model}) _resolveRoute(
    Story story, {
    required int maxTokens,
    required double temperature,
  }) {
    final ModelRoute? route = runtime.modelRouter.route(
      story.settings,
      ModelTask.outline,
      maxTokens: maxTokens,
      temperature: temperature,
    );
    final ProviderProfile provider = route?.provider ?? _resolveProvider(story);
    final bool utility = route?.isUtility ?? _isUtility(story, provider);
    final String model = route?.model ??
        (utility
            ? (story.settings.utilityModelId ?? provider.defaultModel)
            : (story.settings.modelId ?? provider.defaultModel));
    return (provider: provider, model: model);
  }

  /// Exact-input cache for user-triggered outline drafts. Only successful
  /// outputs are stored; malformed JSON is never cached.
  Future<String> _cachedComplete(
    Story story,
    String prompt, {
    required int maxTokens,
    double temperature = 0.7,
    bool requireJsonArray = false,
  }) async {
    final ({ProviderProfile provider, String model}) route =
        _resolveRoute(story, maxTokens: maxTokens, temperature: temperature);
    final String key = 'cache.outline.${sha256.convert(utf8.encode(<String>[
          'v1',
          route.provider.id,
          route.model,
          '$temperature',
          '$maxTokens',
          prompt,
        ].join('\u0001')))}';
    final String? cached = runtime.settings.get(key);
    if (cached != null && cached.trim().isNotEmpty) {
      if (!requireJsonArray || _isJsonArrayText(cached)) return cached;
      runtime.settings.remove(key);
    }
    final String text = await _complete(story, prompt, maxTokens: maxTokens, temperature: temperature);
    if (!requireJsonArray || _isJsonArrayText(text)) {
      try {
        runtime.settings.set(key, text);
      } on Object {
        // Cache is best-effort; the draft still returns.
      }
    }
    return text;
  }

  static bool _isJsonArrayText(String raw) {
    final String body = (extractFencedBlock(raw, tag: 'json') ?? raw).trim();
    try {
      return jsonDecode(body) is List;
    } on FormatException {
      return false;
    }
  }

  Future<String> _complete(
    Story story,
    String prompt, {
    required int maxTokens,
    double temperature = 0.7,
  }) async {
    final ({ProviderProfile provider, String model}) route =
        _resolveRoute(story, maxTokens: maxTokens, temperature: temperature);
    final ProviderProfile provider = route.provider;
    runtime.auth.assertAllowed(
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );
    final String model = route.model;
    final GenerationRequest request = runtime.modelRouter.buildRequest(
      route: ModelRoute(
        task: ModelTask.outline,
        provider: provider,
        model: model,
        maxTokens: maxTokens,
        temperature: temperature,
      ),
      messages: <ChatMessage>[ChatMessage('user', prompt)],
      temperature: temperature,
      maxTokens: maxTokens,
      stream: false,
    );
    runtime.auth.record(
      id: runtime.newId(),
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: sanitizeDestination(provider.baseUrl),
      model: model,
      estimatedTokens: const TokenEstimator().estimate(prompt) + maxTokens,
      at: runtime.clock.nowUtc(),
    );
    final GenerationResult result = await runtime.textAdapter(provider).complete(request);
    final String text = result.text.trim();
    if (text.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '模型没有返回内容，请重试');
    }
    return text;
  }

  ProviderProfile _resolveProvider(Story story) {
    final StorySettings s = story.settings;
    if (s.useUtilityModel && s.utilityProviderId != null) {
      final ProviderProfile? p = runtime.providers.byId(s.utilityProviderId!);
      if (p != null && p.enabled && p.kind.isTextKind && p.capabilities.text) return p;
    }
    return runtime.requireTextProvider(s);
  }

  bool _isUtility(Story story, ProviderProfile provider) =>
      story.settings.useUtilityModel && provider.id == story.settings.utilityProviderId;
}