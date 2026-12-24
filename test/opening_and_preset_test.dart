// 不变式（开场白与预设注入）：
// 1. 开场白是一条正常的叙事/角色消息：占 seq 1、把 head_version 推进 1、并带 segments；
// 2. 空开场白必须被拒绝，且不能留下半条消息或推进版本；
// 3. 连续追加开场白时 seq 与 head_version 逐条递增，顺序与时间线一致；
// 4. 预设只注入 enabled 且非 marker 的块，作者注以「作者注：」出现在系统文本里。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/preset.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

/// 开场白不调用模型，但 `preview()` 仍要求有可用的文本接口，所以给一个不联网的桩。
class _StubAdapter implements TextAdapter {
  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async =>
      const GenerationResult(text: '', usage: TokenUsage());

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

class _Ctx {
  _Ctx(this.rt, this.worldId, this.storyId, this.branchId);

  final AppRuntime rt;
  final String worldId;
  final String storyId;
  final String branchId;

  StorySession openSession() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

_Ctx _build(AppDatabase db) {
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    clock: FixedClock(_t0),
    textAdapterOverride: (ProviderProfile _) => _StubAdapter(),
  );

  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜的码头',
    setting: '1927 年，南方港城',
    rules: '没有超自然力量',
    tone: '冷静、克制、潮湿',
    createdAt: _t0,
    updatedAt: _t0,
  ));
  rt.worlds.upsertCharacter(Character(
    id: rt.newId(),
    worldId: worldId,
    name: '林合',
    role: '警探',
    sortOrder: 1,
    status: EntityStatus.active,
  ));

  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: rt.newId(),
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      lastPlayedAt: _t0,
      settings: const StorySettings(maxContextTokens: 4000),
    ),
    Branch(
      id: branchId,
      storyId: storyId,
      name: '主线',
      headVersion: 0,
      isMain: true,
      createdAt: _t0,
    ),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{
      'scene': <String, Object?>{'weather': '小雨', 'location': '码头'},
      'flags': <String, Object?>{'rainLevel': 1},
    }),
    createdAt: _t0,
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
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.auth.setGrant(
    storyId: storyId,
    providerId: providerId,
    category: DataCategory.chat,
    allowed: true,
    at: _t0,
  );
  return _Ctx(rt, worldId, storyId, branchId);
}

String _systemText(CompiledPrompt prompt) => prompt.messages
    .where((PromptMessage m) => m.role == 'system')
    .map((PromptMessage m) => m.content)
    .join('\n\n');

void main() {
  late AppDatabase db;
  late _Ctx ctx;

  setUp(() {
    db = AppDatabase.inMemory();
    ctx = _build(db);
  });

  tearDown(() {
    ctx.rt.close();
    db.close();
  });

  test('appendOpening：写入 seq=1 的叙事消息并把 head_version 推进到 1', () async {
    final StorySession session = ctx.openSession();
    final Message opening = await session.appendOpening('雨声把整条街压低了。');

    expect(opening.seq, 1, reason: '开场白必须是分支上的第一条消息，seq 从 1 开始');
    expect(opening.role, MessageRole.narrator, reason: '未指定角色时，开场白是旁白');
    expect(opening.content, '雨声把整条街压低了。', reason: '不含台词的整段旁白应原样保存');
    expect(ctx.rt.messages.countInBranch(ctx.branchId), 1, reason: '追加开场白只写一条消息');
    expect(session.headVersion, 1, reason: '开场白是一次真实提交，head_version 必须前进 1');
    expect(ctx.rt.stories.branchById(ctx.branchId)!.headVersion, 1,
        reason: 'head_version 必须落库，不能只改内存里的 branch 对象');
    expect(session.recent(limit: 5).single.id, opening.id, reason: '开场白必须能被正常读回');
  });

  test('appendOpening：启发式把 `林合：「你迟到了。」` 拆成台词段', () async {
    final StorySession session = ctx.openSession();
    final Message opening = await session.appendOpening('林合：「你迟到了。」');

    expect(opening.segments, isNotEmpty, reason: '回复必须带分段，前端才能按段落渲染');
    expect(opening.segments.length, 1, reason: '「名字：台词」应只产生一个台词段，不该再补一段空的旁白');
    final NarrativeSegment seg = opening.segments.single;
    expect(seg.kind, SegmentKind.dialogue, reason: '带引号的说话内容必须归为台词');
    expect(seg.speakerName, '林合', reason: '冒号前的人名应被识别成说话者');
    expect(seg.text, '你迟到了。', reason: '段落正文不应包含外层引号和说话者前缀');
    expect(opening.content, segmentsToPlainText(opening.segments),
        reason: '保存的正文必须与分段渲染结果一致，否则编辑后会漂移');
  });

  test('appendOpening：显式 <seg> 标签优先于启发式', () async {
    final StorySession session = ctx.openSession();
    final Message opening = await session.appendOpening(
      '<seg kind="narration">雨声更密了。</seg><seg kind="dialogue" speaker="林合">你迟到了。</seg>',
    );

    expect(opening.segments.length, 2, reason: '两个 <seg> 标签必须产出两段，顺序与标签一致');
    expect(opening.segments.first.kind, SegmentKind.narration, reason: '第一段是旁白');
    expect(opening.segments.first.text, '雨声更密了。', reason: '旁白正文不能带标签');
    expect(opening.segments.last.kind, SegmentKind.dialogue, reason: '第二段是台词');
    expect(opening.segments.last.speakerName, '林合', reason: 'speaker 属性必须落到 speakerName');
    expect(opening.content, isNot(contains('<seg')), reason: '保存的正文里不能残留分段标签');
  });

  test('appendOpening：空字符串被拒绝，且不写消息、不推进版本', () async {
    final StorySession session = ctx.openSession();

    await expectLater(
      session.appendOpening('   \n  '),
      throwsA(
          isA<AppException>().having((AppException e) => e.kind, 'kind', FailureKind.badRequest)),
      reason: '空开场白没有意义，必须明确拒绝而不是写入一条空消息',
    );
    expect(ctx.rt.messages.countInBranch(ctx.branchId), 0, reason: '被拒绝的开场白不能留下半条消息');
    expect(session.headVersion, 0, reason: '被拒绝的开场白不能推进分支版本');
  });

  test('appendOpening：连续两次 seq=1,2 且 head=1,2', () async {
    final StorySession session = ctx.openSession();
    final Message first = await session.appendOpening('第一段开场。');
    final Message second = await session.appendOpening('第二段开场。');

    expect(<int>[first.seq, second.seq], <int>[1, 2], reason: '连续追加必须按时间线递增 seq，不能覆盖前一条');
    expect(session.headVersion, 2, reason: '每条开场白都是一次提交，head_version 应逐条 +1');
    expect(first.role, MessageRole.narrator, reason: '未指定角色的是旁白');
    expect(second.role, MessageRole.narrator, reason: '未指定角色时第二条同样是旁白');
    expect(ctx.rt.messages.countInBranch(ctx.branchId), 2, reason: '两条开场白必须都留在分支里');
  });

  test('appendOpening：characterId 非空时消息归属该角色', () async {
    final StorySession session = ctx.openSession();
    final Character lin =
        ctx.rt.worlds.characters(ctx.worldId).firstWhere((Character c) => c.name == '林合');

    final Message opening = await session.appendOpening('林合：「别站在雨里。」', characterId: lin.id);

    expect(opening.role, MessageRole.character, reason: '指定 characterId 时消息必须以角色身份呈现');
    expect(opening.characterId, lin.id, reason: '角色消息必须记录 characterId，界面才能显示头像与名字');
    expect(opening.segments, isNotEmpty, reason: '角色台词同样要分段');
    expect(opening.segments.any((NarrativeSegment s) => s.kind == SegmentKind.dialogue), isTrue,
        reason: '角色开场白里的引号台词必须被识别成台词段');
  });

  test('预设注入：enabled 块进系统文本，disabled 与 marker 块不贡献任何文本', () async {
    final StorySession session = ctx.openSession();
    final Preset preset = Preset(
      id: 'preset-1',
      name: '硬冷黑白',
      isDefault: true,
      createdAt: _t0,
      updatedAt: _t0,
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'tone', name: '语气', content: '保持冷硬的短句。'),
        PresetBlock(identifier: 'facts', name: '事实', content: '不要描写超自然现象。'),
        PresetBlock(
          identifier: 'off',
          name: '已禁用',
          content: '这条被禁用的块不应出现。',
          enabled: false,
        ),
        PresetBlock(
          identifier: 'chatHistory',
          name: '聊天历史',
          marker: 'chatHistory',
          content: 'marker 块的内容不应直接注入。',
        ),
      ],
    );
    ctx.rt.presets.upsert(preset);
    expect(ctx.rt.presets.defaultFor(ctx.storyId)!.id, preset.id,
        reason: '前置：isDefault 的全局预设必须被这个故事选中');

    final CompiledPrompt prompt = session.preview('我推门进去。');
    final String system = _systemText(prompt);
    expect(system, contains('保持冷硬的短句。'), reason: 'enabled 的预设块必须进入系统文本');
    expect(system, contains('不要描写超自然现象。'), reason: '多个 enabled 块都必须注入');
    expect(system, isNot(contains('这条被禁用的块不应出现。')), reason: 'disabled 块必须被跳过，否则编辑器里的开关就是摆设');
    expect(system, isNot(contains('marker 块的内容不应直接注入。')), reason: 'marker 块只表示位置，不能把占位符自身的内容当成指令');
  });

  test('预设注入：作者注按配置 role 深度注入聊天，不再拍平成「作者注：」前缀', () async {
    final StorySession session = ctx.openSession();
    ctx.rt.presets.upsert(Preset(
      id: 'preset-2',
      name: '带作者注',
      isDefault: true,
      createdAt: _t0,
      updatedAt: _t0,
      authorsNote: '雨天要写得更冷。',
      authorsNoteDepth: 2,
      blocks: const <PresetBlock>[
        PresetBlock(identifier: 'tone', name: '语气', content: '保持冷硬的短句。'),
      ],
    ));

    final CompiledPrompt compiled = session.preview('我推门进去。');
    expect(compiled.messages.any((PromptMessage m) => m.content.contains('保持冷硬的短句。')), isTrue);
    final List<PromptMessage> noteMessages = compiled.messages
        .where((PromptMessage m) => m.content.contains('雨天要写得更冷。'))
        .toList(growable: false);
    expect(noteMessages, isNotEmpty, reason: '作者注仍须送达模型');
    expect(noteMessages.single.content, isNot(contains('作者注：')),
        reason: 'P-01 要求作者注独立深度注入，不再拼进 extraSystemNotes 前缀');
    final PromptMessage noteMsg = noteMessages.single;
    expect(compiled.messages.indexOf(noteMsg),
        lessThan(compiled.messages.indexWhere((PromptMessage m) => m.content.contains('我推门进去。'))),
        reason: '无更长历史时深度注入位于当轮玩家输入之前/附近，而非静态前缀尾部');
  });
}
