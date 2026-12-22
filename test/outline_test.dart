// 不变式（故事大纲 + 推进速度）：
// 1. 拆分规则确定：空行段落 / 单段按行 / 序号剥离，产出可预期的有序节点；
// 2. 节点完成绑定回复 seq：撤销整轮或切换候选版本时，随剧情一起回滚；
// 3. 模型的 ```outline 汇报块绝不漏进正文，坏 JSON / 越界编号只能被忽略，不能炸掉回合；
// 4. 推进速度 5 是中性默认：不产生任何 prompt 文本，老故事的请求逐字节不变；
// 5. 大纲 AI 助手（生成 / 拆分）同样先授权、留审计。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/message_swipe.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _Fixed implements Clock {
  _Fixed(this._now);
  final DateTime _now;
  @override
  DateTime nowUtc() => _now;
  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

/// 每次 stream 调用消费一条脚本；complete 返回 [completeText]。
class _ScriptedAdapter implements TextAdapter {
  _ScriptedAdapter(this.scripts, {this.completeText = ''});

  final List<String> scripts;
  String completeText;
  int _calls = 0;
  final List<GenerationRequest> requests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    requests.add(request);
    final String text = scripts[_calls < scripts.length ? _calls : scripts.length - 1];
    _calls += 1;
    yield GenerationChunk(delta: text);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 800, completionTokens: 100),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    requests.add(request);
    return GenerationResult(
      text: completeText,
      usage: const TokenUsage(promptTokens: 800, completionTokens: 100),
      finishReason: 'stop',
      model: request.model,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

final DateTime t0 = DateTime.utc(2026, 12, 4, 12);

/// 建好 世界 / 故事 / 主线 / 初始快照 / 提供商 的最小库。
({AppRuntime rt, String storyId, String branchId, String providerId}) _fixtures({
  required TextAdapter adapter,
  bool grantChat = true,
  StorySettings settings = const StorySettings(maxContextTokens: 4000),
}) {
  final AppDatabase db = AppDatabase.inMemory();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    clock: _Fixed(t0),
    textAdapterOverride: (ProviderProfile _) => adapter,
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜的码头',
    setting: '1927 年，南方港城',
    rules: '没有超自然力量',
    tone: '克制',
    createdAt: t0,
    updatedAt: t0,
  ));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '沈默'));
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: t0,
      updatedAt: t0,
      settings: settings,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: t0),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState.empty(),
    createdAt: t0,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fake-1',
      contextWindow: 8000,
      enabled: true,
      createdAt: t0,
      updatedAt: t0,
    ),
    at: t0,
  );
  for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
    rt.auth.setGrant(storyId: storyId, providerId: providerId, category: c, allowed: grantChat, at: t0);
  }
  return (rt: rt, storyId: storyId, branchId: branchId, providerId: providerId);
}

void main() {
  group('规则拆分 splitText', () {
    test('空行分段：每段一个节点，首行是标题其余是描述', () {
      final List<OutlineNodeDraft> nodes = OutlineService.splitText(
        '开局钩子\n码头出现一具无名尸体。\n\n转折\n死者手里攥着主角的名片。\n\n结局\n真相指向警署内部。',
      );
      expect(nodes.length, 3);
      expect(nodes[0].title, '开局钩子');
      expect(nodes[0].detail, '码头出现一具无名尸体。');
      expect(nodes[2].title, '结局');
    });

    test('单段多行：按行拆，序号剥离', () {
      final List<OutlineNodeDraft> nodes = OutlineService.splitText(
        '1. 开端：雨夜命案\n2. 调查：走访船工\n3. 反转：证词互相矛盾\n4. 结局：凶手自首',
      );
      expect(nodes.length, 4);
      expect(nodes[0].title, '开端：雨夜命案');
      expect(nodes[3].title, '结局：凶手自首');
      expect(nodes[0].detail, '');
    });

    test('中文序号与章节标记也能剥离', () {
      final List<OutlineNodeDraft> nodes = OutlineService.splitText(
        '一、雨夜命案\n第二章 走访船工\n第三幕 真凶浮现\n- 尾声：雨停了',
      );
      expect(nodes.map((OutlineNodeDraft n) => n.title).toList(),
          <String>['雨夜命案', '走访船工', '真凶浮现', '尾声：雨停了']);
    });

    test('多段中全序号段落展开成多个节点，普通段落保持整体', () {
      final List<OutlineNodeDraft> nodes = OutlineService.splitText(
        '这是一段自由的背景描述，\n跨了两行但不是序号。\n\n1. 第一节点\n2. 第二节点',
      );
      expect(nodes.length, 3);
      expect(nodes[0].detail, '跨了两行但不是序号。');
      expect(nodes[1].title, '第一节点');
    });

    test('空文本拆不出节点', () {
      expect(OutlineService.splitText(''), isEmpty);
      expect(OutlineService.splitText('  \n\n '), isEmpty);
    });
  });

  group('持久化与回滚', () {
    late AppRuntime rt;
    late String storyId;
    late OutlineService service;

    setUp(() {
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: _ScriptedAdapter(<String>['正文']));
      rt = f.rt;
      storyId = f.storyId;
      service = rt.outlineService;
      addTearDown(rt.close);
    });

    test('setText 保留 enabled 开关；replaceNodes 重置进度', () {
      service.setText(storyId, '1. 甲\n2. 乙');
      service.setEnabled(storyId, false);
      service.setText(storyId, '1. 甲改\n2. 乙');
      expect(service.outline(storyId)!.enabled, isFalse, reason: '改文本不应悄悄重新启用大纲');
      service.replaceNodes(storyId, OutlineService.splitText('1. 甲\n2. 乙'));
      final List<OutlineNode> nodes = service.nodes(storyId);
      service.setStatus(nodes.first.id, OutlineNodeStatus.done, atSeq: 4);
      service.replaceNodes(storyId, OutlineService.splitText('1. 新\n2. 节点'));
      expect(service.nodes(storyId).every((OutlineNode n) => n.status == OutlineNodeStatus.pending),
          isTrue, reason: '重新拆分必须重置进度');
    });

    test('resetCompletedFrom 只回滚 seq >= 阈值的完成，跳过与更早的完成不动', () {
      service.replaceNodes(storyId, const <OutlineNodeDraft>[
        (title: '一', detail: ''),
        (title: '二', detail: ''),
        (title: '三', detail: ''),
        (title: '四', detail: ''),
      ]);
      final List<OutlineNode> nodes = service.nodes(storyId);
      service.setStatus(nodes[0].id, OutlineNodeStatus.done, atSeq: 2);
      service.setStatus(nodes[1].id, OutlineNodeStatus.done, atSeq: 4);
      service.setStatus(nodes[2].id, OutlineNodeStatus.skipped);
      rt.outlines.resetCompletedFrom(storyId, 4);
      final List<OutlineNode> after = service.nodes(storyId);
      expect(after[0].status, OutlineNodeStatus.done, reason: '第 1 轮完成的节点不受第 2 轮回滚影响');
      expect(after[0].completedSeq, 2);
      expect(after[1].status, OutlineNodeStatus.pending, reason: '绑定 seq=4 的完成必须回滚');
      expect(after[1].completedSeq, isNull);
      expect(after[2].status, OutlineNodeStatus.skipped, reason: '用户跳过的节点不是 AI 完成，不参与回滚');
      expect(after[3].status, OutlineNodeStatus.pending);
    });

    test('moveNode 按 ReorderableList 语义移动并保持 position 连续', () {
      service.replaceNodes(storyId, const <OutlineNodeDraft>[
        (title: 'A', detail: ''),
        (title: 'B', detail: ''),
        (title: 'C', detail: ''),
      ]);
      service.moveNode(storyId, 0, 3); // A 拖到末尾
      expect(service.nodes(storyId).map((OutlineNode n) => n.title).toList(), <String>['B', 'C', 'A']);
      expect(service.nodes(storyId).map((OutlineNode n) => n.position).toList(), <int>[0, 1, 2]);
    });

    test('删除故事级联清掉大纲与节点', () {
      service.setText(storyId, '1. 甲');
      service.replaceNodes(storyId, const <OutlineNodeDraft>[(title: '甲', detail: '')]);
      rt.stories.deleteCascade(storyId);
      expect(service.outline(storyId), isNull);
      expect(service.nodes(storyId), isEmpty);
    });
  });

  group('digest 与汇报', () {
    late AppRuntime rt;
    late String storyId;
    late OutlineService service;

    setUp(() {
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: _ScriptedAdapter(<String>['正文']));
      rt = f.rt;
      storyId = f.storyId;
      service = rt.outlineService;
      addTearDown(rt.close);
      service.setText(storyId, '1. 开端\n2. 调查\n3. 反转\n4. 结局');
      service.replaceNodes(storyId, OutlineService.splitText('1. 开端\n2. 调查\n3. 反转\n4. 结局'));
    });

    test('停用或无节点时 digest 为空：不污染没有大纲的故事', () {
      service.setEnabled(storyId, false);
      expect(service.digest(storyId), '');
      service.setEnabled(storyId, true);
      rt.outlines.deleteNodes(storyId);
      expect(service.digest(storyId), '');
    });

    test('digest 聚焦当前节点并给出 outline 汇报契约', () {
      final String d = service.digest(storyId);
      expect(d, contains('【故事大纲】'));
      expect(d, contains('→ 当前节点 [1] 开端'));
      expect(d, contains('```outline'));
      expect(d, contains('{"done":[1]}'));
      expect(d, contains('后续 [2] 调查'));
    });

    test('全部处理完后 digest 改为自由发展指令，不再要求汇报', () {
      for (final OutlineNode n in service.nodes(storyId)) {
        service.setStatus(n.id, OutlineNodeStatus.done, atSeq: 2);
      }
      final String d = service.digest(storyId);
      expect(d, contains('大纲节点已全部处理完'));
      expect(d, isNot(contains('```outline')));
    });

    test('applyReport：数字 / 字符串编号 / 节点 id 都能命中，越界与坏 JSON 被忽略', () {
      final List<OutlineNode> nodes = service.nodes(storyId);
      service.applyReport(storyId, '{"done":[1,"2",99]}', seq: 2);
      List<OutlineNode> after = service.nodes(storyId);
      expect(after[0].status, OutlineNodeStatus.done);
      expect(after[0].completedSeq, 2);
      expect(after[1].status, OutlineNodeStatus.done);
      expect(after[2].status, OutlineNodeStatus.pending, reason: '越界编号必须被忽略');
      service.applyReport(storyId, '{broken', seq: 4);
      service.applyReport(storyId, '[]', seq: 4);
      service.applyReport(storyId, '{"done":"not-a-list"}', seq: 4);
      after = service.nodes(storyId);
      expect(after[2].status, OutlineNodeStatus.pending, reason: '坏汇报不能改变任何节点');
      service.applyReport(storyId, '{"done":["${nodes[2].id}"]}', seq: 4);
      expect(service.nodes(storyId)[2].status, OutlineNodeStatus.done, reason: '按节点 id 汇报也应命中');
    });

    test('applyReport 永不覆盖用户的跳过 / 已完成决定', () {
      final List<OutlineNode> nodes = service.nodes(storyId);
      service.setStatus(nodes[0].id, OutlineNodeStatus.skipped);
      service.setStatus(nodes[1].id, OutlineNodeStatus.done, atSeq: 2);
      service.applyReport(storyId, '{"done":[1,2]}', seq: 6);
      final List<OutlineNode> after = service.nodes(storyId);
      expect(after[0].status, OutlineNodeStatus.skipped);
      expect(after[1].completedSeq, 2, reason: '已完成节点的 seq 不能被重复汇报改写');
    });
  });

  group('推进速度 pacing', () {
    test('5 是中性默认：不产生任何文本', () {
      expect(buildPacingNote(5, hasOutline: true), '');
      expect(buildPacingNote(5, hasOutline: false), '');
    });

    test('档位边界正确，且有无大纲用不同规则', () {
      expect(buildPacingNote(1, hasOutline: true), contains('极慢'));
      expect(buildPacingNote(2, hasOutline: true), contains('极慢'));
      expect(buildPacingNote(3, hasOutline: true), contains('偏慢'));
      expect(buildPacingNote(4, hasOutline: true), contains('偏慢'));
      expect(buildPacingNote(6, hasOutline: true), contains('偏快'));
      expect(buildPacingNote(7, hasOutline: true), contains('偏快'));
      expect(buildPacingNote(8, hasOutline: true), contains('（快）'));
      expect(buildPacingNote(9, hasOutline: true), contains('（快）'));
      expect(buildPacingNote(10, hasOutline: true), contains('极快'));
      expect(buildPacingNote(10, hasOutline: true), contains('节点'));
      expect(buildPacingNote(10, hasOutline: false), isNot(contains('节点')));
    });

    test('StorySettings.pacing JSON 往返 + 越界收敛', () {
      const StorySettings s = StorySettings(pacing: 8);
      expect(StorySettings.fromJson(s.toJson()).pacing, 8);
      expect(StorySettings.fromJson(<String, Object?>{'pacing': 0}).pacing, 1);
      expect(StorySettings.fromJson(<String, Object?>{'pacing': 99}).pacing, 10);
      expect(StorySettings.fromJson(<String, Object?>{}).pacing, 5);
    });

    test('编译器：默认无大纲且 pacing=5 时 prompt 不含大纲 / 速度块（老请求不变）', () {
      final Story story = Story(
        id: 's1',
        worldId: 'w1',
        title: 't',
        personaId: 'p1',
        createdAt: t0,
        updatedAt: t0,
      );
      final World world = World(
        id: 'w1', title: 'w', premise: 'p', setting: 's', rules: 'r', tone: 't',
        createdAt: t0, updatedAt: t0,
      );
      final CompiledPrompt p = const ContextCompiler().compile(CompileRequest(
        story: story,
        world: world,
        characters: const <Character>[],
        persona: Persona(id: 'p1', worldId: 'w1', name: '我'),
        state: StoryState.empty(),
        transcript: const <Message>[],
        playerInput: '你好。',
      ));
      final String sys = p.messages.first.content;
      expect(sys, isNot(contains('【故事大纲】')));
      expect(sys, isNot(contains('【推进速度】')));
    });

    test('编译器：digest 与 pacing 都进入 system 前缀', () {
      final Story story = Story(
        id: 's1',
        worldId: 'w1',
        title: 't',
        personaId: 'p1',
        createdAt: t0,
        updatedAt: t0,
        settings: const StorySettings(pacing: 9),
      );
      final World world = World(
        id: 'w1', title: 'w', premise: 'p', setting: 's', rules: 'r', tone: 't',
        createdAt: t0, updatedAt: t0,
      );
      final CompiledPrompt p = const ContextCompiler().compile(CompileRequest(
        story: story,
        world: world,
        characters: const <Character>[],
        persona: Persona(id: 'p1', worldId: 'w1', name: '我'),
        state: StoryState.empty(),
        transcript: const <Message>[],
        playerInput: '你好。',
        outlineDigest: '【故事大纲】共 2 个节点…\n→ 当前节点 [1] 开端',
      ));
      final String sys = p.messages.first.content;
      expect(sys, contains('【故事大纲】'));
      expect(sys, contains('【推进速度】当前 9/10'));
      expect(sys.indexOf('【故事大纲】'), lessThan(sys.indexOf('【推进速度】')),
          reason: '大纲在前、速度紧随其后，顺序固定利于 prompt 缓存');
    });
  });

  group('回合管线联动', () {
    test('汇报块进正文前被剥离；节点完成绑定 seq；undo 一起回滚', () async {
      final _ScriptedAdapter adapter = _ScriptedAdapter(<String>[
        '尸体在清晨被发现。\n```outline\n{"done":[1]}\n```',
        '船工的证词彼此矛盾。',
      ]);
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: adapter);
      final AppRuntime rt = f.rt;
      addTearDown(rt.close);
      rt.outlineService.replaceNodes(f.storyId, const <OutlineNodeDraft>[
        (title: '开端', detail: '发现尸体'),
        (title: '调查', detail: '走访船工'),
      ]);

      final StorySession session = StorySession(rt, story: rt.stories.byId(f.storyId)!);
      session.load();
      await session.send('我走向码头。').toList();

      final List<OutlineNode> nodes = rt.outlineService.nodes(f.storyId);
      expect(nodes[0].status, OutlineNodeStatus.done, reason: '模型汇报节点 1 完成');
      expect(nodes[0].completedSeq, 2, reason: '完成必须绑定本轮回复的 seq');
      expect(nodes[1].status, OutlineNodeStatus.pending);
      final Message reply = session.recent(limit: 10).last;
      expect(reply.content, isNot(contains('outline')), reason: '汇报块绝不能漏进读者可见正文');
      expect(reply.content, isNot(contains('```')));
      // 第二轮的 prompt 应带大纲 digest 且聚焦节点 2。
      await session.send('我去找船工聊聊。').toList();
      final String sys = adapter.requests.last.messages.first.content;
      expect(sys, contains('【故事大纲】'));
      expect(sys, contains('→ 当前节点 [2] 调查'));

      session.undoLastMessage();
      expect(rt.outlineService.nodes(f.storyId)[1].status, OutlineNodeStatus.pending);
      session.undoLastMessage();
      final List<OutlineNode> after = rt.outlineService.nodes(f.storyId);
      expect(after[0].status, OutlineNodeStatus.pending, reason: '撤销第 1 轮必须连带回滚节点 1 的完成');
      expect(after[0].completedSeq, isNull);
    });

    test('坏汇报块不影响回合提交', () async {
      final _ScriptedAdapter adapter = _ScriptedAdapter(<String>[
        '正文照常。\n```outline\n{broken json\n```',
      ]);
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: adapter);
      final AppRuntime rt = f.rt;
      addTearDown(rt.close);
      rt.outlineService.replaceNodes(f.storyId, const <OutlineNodeDraft>[(title: '开端', detail: '')]);
      final StorySession session = StorySession(rt, story: rt.stories.byId(f.storyId)!);
      session.load();
      await session.send('开始。').toList();
      expect(session.recent(limit: 5).length, 2, reason: '坏汇报只能被忽略，不能炸掉已提交的回合');
      expect(rt.outlineService.nodes(f.storyId).single.status, OutlineNodeStatus.pending);
      expect(session.recent(limit: 5).last.content, isNot(contains('```')));
    });

    test('再生成候选不带汇报，swipeTo 切换后旧完成被回滚待重判', () async {
      final _ScriptedAdapter adapter = _ScriptedAdapter(<String>[
        '尸体在清晨被发现。\n```outline\n{"done":[1]}\n```',
      ], completeText: '另一种写法：清晨风平浪静，什么都没发生。');
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: adapter);
      final AppRuntime rt = f.rt;
      addTearDown(rt.close);
      rt.outlineService.replaceNodes(f.storyId, const <OutlineNodeDraft>[(title: '开端', detail: '')]);
      final StorySession session = StorySession(rt, story: rt.stories.byId(f.storyId)!);
      session.load();
      await session.send('我走向码头。').toList();
      expect(rt.outlineService.nodes(f.storyId).single.status, OutlineNodeStatus.done);

      final Message reply = session.recent(limit: 5).last;
      final MessageSwipe added = await session.regenerateSwipe(reply.id);
      expect(added.content, isNot(contains('outline')), reason: '候选正文同样不能带汇报块');
      await session.swipeTo(reply.id, added.swipeIndex);
      expect(rt.outlineService.nodes(f.storyId).single.status, OutlineNodeStatus.pending,
          reason: '切到没有完成剧情的候选后，节点必须回到待推进，由后续回合重判');
      await session.swipeTo(reply.id, 0);
      // 切回原候选：状态回到 seq 之前，节点保持 pending，等模型下一轮重新汇报。
      expect(rt.outlineService.nodes(f.storyId).single.status, OutlineNodeStatus.pending);
    });
  });

  group('大纲 AI 助手：授权与审计', () {
    test('未授权时 generateOutline 被拒且零外发', () async {
      final _ScriptedAdapter adapter = _ScriptedAdapter(<String>['x'], completeText: '1. 大纲');
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: adapter, grantChat: false);
      final AppRuntime rt = f.rt;
      addTearDown(rt.close);
      await expectLater(
        rt.outlineService.generateOutline(rt.stories.byId(f.storyId)!),
        throwsA(isA<AppException>().having((AppException e) => e.kind, 'kind', FailureKind.unauthorized)),
      );
      expect(adapter.requests, isEmpty, reason: '被拒的调用不能发出任何请求');
    });

    test('授权后 generateOutline 返回文本并留一条外发审计', () async {
      final _ScriptedAdapter adapter = _ScriptedAdapter(<String>['x'], completeText: '1. 开端：雨夜命案');
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: adapter);
      final AppRuntime rt = f.rt;
      addTearDown(rt.close);
      final String text = await rt.outlineService.generateOutline(rt.stories.byId(f.storyId)!);
      expect(text, contains('开端'));
      final List<OutboundAudit> audits = rt.providers.audits(f.storyId);
      expect(audits.length, 1, reason: '大纲生成也是一次外发，必须留审计');
      expect(audits.single.category, DataCategory.chat);
    });

    test('aiSplit 解析 json 数组；坏输出抛 invalidOutput', () async {
      final _ScriptedAdapter adapter = _ScriptedAdapter(<String>['x'],
          completeText: '```json\n[{"title":"开端","detail":"命案"},{"title":"结局","detail":"自首"}]\n```');
      final ({AppRuntime rt, String storyId, String branchId, String providerId}) f =
          _fixtures(adapter: adapter);
      final AppRuntime rt = f.rt;
      addTearDown(rt.close);
      final Story story = rt.stories.byId(f.storyId)!;
      final List<OutlineNodeDraft> drafts = await rt.outlineService.aiSplit(story, '一段大纲');
      expect(drafts.length, 2);
      expect(drafts.first.title, '开端');
      adapter.completeText = '不是 JSON';
      await expectLater(
        rt.outlineService.aiSplit(story, '另一段大纲'),
        throwsA(isA<AppException>()
            .having((AppException e) => e.kind, 'kind', FailureKind.invalidOutput)),
      );
    });
  });
}