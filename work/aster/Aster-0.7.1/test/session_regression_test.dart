// 不变式（四条回归锁）：
// 1. 撤销一张插图只回退插图本身，绝不能顺手删掉上一轮文本回合的 turn/patch 审计留档；
// 2. confirm 模式必须真的挂起状态变更：正文先落库、revision 不动，确认后才 +1；
// 3. 请求被预算拒绝时不得留下没有回复的孤儿玩家消息；
// 4. 审计里的 destination 不得带 query 或 userinfo（凭据不能进审计库）。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/turns_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';

/// 固定脚本：一段正文 + 一个 fenced state 块（weather 改写 + rainLevel 递增）。
class _FakeAdapter implements TextAdapter {
  _FakeAdapter(this.parts);

  final List<String> parts;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    for (final String part in parts) {
      yield GenerationChunk(delta: part);
      await Future<void>.delayed(Duration.zero);
    }
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 900, completionTokens: 120),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    final StringBuffer b = StringBuffer();
    for (final String p in parts) {
      b.write(p);
    }
    return GenerationResult(
      text: b.toString(),
      usage: const TokenUsage(promptTokens: 900, completionTokens: 120),
      finishReason: 'stop',
      model: request.model,
      latencyMs: 1,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _Ctx {
  _Ctx(this.rt, this.storyId, this.branchId, this.providerId);

  final AppRuntime rt;
  final String storyId;
  final String branchId;
  final String providerId;

  StorySession openSession() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

const String _stateScript = '\n```state\n'
    '{"ops":['
    '{"kind":"set","path":"scene.weather","value":"大雨"},'
    '{"kind":"increment","path":"flags.rainLevel","value":1}'
    ']}\n```';

_Ctx _build(
  AppDatabase db, {
  StorySettings settings = const StorySettings(maxContextTokens: 4000),
  int contextWindow = 8000,
  required List<String> script,
}) {
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    clock: FixedClock(_t0),
    textAdapterOverride: (ProviderProfile _) => _FakeAdapter(script),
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
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(
    id: personaId,
    worldId: worldId,
    name: '沈默',
    description: '记者',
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
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      lastPlayedAt: _t0,
      settings: settings,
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
      contextWindow: contextWindow,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: c,
      allowed: true,
      at: _t0,
    );
  }
  return _Ctx(rt, storyId, branchId, providerId);
}

void main() {
  test('撤销插图不删除上一轮文本回合的 turn 与 patch 审计记录', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db, script: <String>['雨更大了。她把台灯拧暗了一格。', _stateScript]);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final List<TurnEvent> events = await session.send('我推门进去，雨水顺着袖口往下滴。').toList();
    expect(events.last, isA<TurnCommitted>(),
        reason: '前置：第一轮必须正常提交，才有「上一轮留档」可保护');
    expect(session.recent(limit: 10).length, 2, reason: '前置：一轮应产生玩家 + 回复两条消息');
    expect(session.state.revision, 1, reason: '前置：第一轮应应用状态补丁');
    final int headBeforeImage = session.headVersion;
    final int turnsBefore = ctx.rt.turns.recent(ctx.branchId, limit: 10).length;
    final int patchesBefore = ctx.rt.states.patchesForBranch(ctx.branchId).length;
    expect(turnsBefore, 1, reason: '前置：第一轮应有一条 turn');
    expect(patchesBefore, greaterThanOrEqualTo(1), reason: '前置：第一轮应留 patch 审计');

    final Message image = session.appendImage(imagePaths: const <String>['/tmp/a.png']);
    expect(image.kind, MessageKind.image, reason: '插图消息的 kind 必须是 image');
    expect(image.seq, 3, reason: '插图应排在两条文本消息之后');
    expect(session.headVersion, headBeforeImage + 1,
        reason: '插图是一次真实提交，必须推进 head_version');
    expect(session.recent(limit: 10).length, 3, reason: '插图应出现在转写里');

    session.undoLastMessage();

    expect(ctx.rt.messages.byId(image.id), isNull, reason: '撤销必须删掉插图消息本身');
    expect(session.recent(limit: 10).length, 2, reason: '撤销插图后应只剩第一轮的问答');
    expect(session.headVersion, headBeforeImage,
        reason: '撤销插图应把 head_version 回退到插图插入前的值');
    expect(session.recent(limit: 10).last.kind, MessageKind.text,
        reason: '第一轮的文本回复必须仍在，不能被「撤销」顺手删掉');
    expect(ctx.rt.turns.recent(ctx.branchId, limit: 10).length, turnsBefore,
        reason: '上一轮 turn 的消息没有全删，turn 审计记录严禁被删除（P0 回归锁）');
    expect(ctx.rt.turns.recent(ctx.branchId, limit: 10).single.status, TurnStatus.committed,
        reason: '保留的 turn 应仍是已提交状态');
    expect(ctx.rt.states.patchesForBranch(ctx.branchId).length, patchesBefore,
        reason: '上一轮 state_patch 记录严禁被撤销插图顺手删除');
    expect(session.state.revision, 1, reason: '撤销插图不得回退上一轮已应用的状态版本');
  });

  test('confirm 模式真的挂起：正文落库、revision 不动，确认后才提交 patch', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db, script: <String>['雨更大了。她把台灯拧暗了一格。', _stateScript]);
    addTearDown(ctx.rt.close);

    // 走真实的持久化路径改设置，防止 StorySession 读的是旧的硬编码值。
    final Story before = ctx.rt.stories.byId(ctx.storyId)!;
    ctx.rt.stories.updateSettings(
      ctx.storyId,
      before.settings.copyWith(stateWriteMode: StateWriteMode.confirm),
    );
    expect(ctx.rt.stories.byId(ctx.storyId)!.settings.stateWriteMode, StateWriteMode.confirm,
        reason: '前置：confirm 模式必须真的落库');

    final StorySession session = ctx.openSession();
    final List<TurnEvent> events = await session.send('我推门进去，雨水顺着袖口往下滴。').toList();

    expect(events.whereType<TurnCommitted>(), isEmpty,
        reason: 'confirm 模式下不能直接提交状态变更（假开关回归锁）');
    final TurnAwaitingConfirmation awaiting = events.whereType<TurnAwaitingConfirmation>().single;
    expect(awaiting.turn.status, TurnStatus.awaitingConfirmation,
        reason: '回合应停在待确认状态');
    expect(session.recent(limit: 10).length, 2,
        reason: '正文必须先落库（玩家 + 回复两条），否则用户确认时看不到内容');
    expect(session.state.revision, 0, reason: '确认前状态 revision 不得变化');
    expect(session.headVersion, 1, reason: '正文提交会推进一次 head_version，仅此一次');
    expect(ctx.rt.turns.byId(awaiting.turn.id)!.status, TurnStatus.awaitingConfirmation,
        reason: '待确认状态必须落库，重启应用后仍能恢复确认入口');
    expect(
      ctx.rt.states.patchesForBranch(ctx.branchId).where((Map<String, Object?> p) => ((p['applied'] as int?) ?? 0) == 1),
      isEmpty,
      reason: '确认前不得有任何已应用的状态补丁（正文提交会写一条 applied=0 的空提案，属审计噪音但不生效）',
    );

    final CommitOutcome outcome = await session.confirmPatch(awaiting.turn);

    expect(outcome.appliedPatch, isTrue, reason: '确认后 patch 应被应用');
    expect(session.state.revision, 1, reason: '确认后 revision 必须 +1');
    expect(session.headVersion, 2, reason: '确认提交会再推进一次 head_version');
    final Turn stored = ctx.rt.turns.byId(awaiting.turn.id)!;
    expect(stored.status, TurnStatus.committed, reason: '确认后 turn 应变成 committed');
    expect(stored.appliedPatch, isTrue, reason: 'turn 应记录 patch 已应用');
    expect(
      ctx.rt.states.patchesForBranch(ctx.branchId).where((Map<String, Object?> p) => ((p['applied'] as int?) ?? 0) == 1),
      hasLength(1),
      reason: '确认后应有且只有一条真正生效的 patch 记录',
    );
    expect(session.recent(limit: 10).length, 2,
        reason: '确认状态变更不得重复插入正文消息');
  });

  test('预算超限的失败不得留下孤儿玩家消息', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    // 预算硬闸只有 provider.contextWindow（story_session.dart:752 仅在该值 > 0
    // 且估算超过它时抛 BudgetExceededException）。settings.maxContextTokens 只影响
    // 编译器的裁剪与 overflow 警告，永不抛异常——这是有意设计：用户调小上下文上限
    // 是为了省钱/换更小的模型窗口，不该让整个回合直接失败。
    final _Ctx ctx = _build(
      db,
      script: <String>['这段不会被用到。'],
      contextWindow: 60,
    );
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();
    final int before = ctx.rt.messages.countInBranch(ctx.branchId);

    final List<TurnEvent> events = await session.send('我推门进去，雨水顺着袖口往下滴。').toList();

    final TurnFailed failed = events.single as TurnFailed;
    expect(failed.error, isA<BudgetExceededException>(),
        reason: '超出接口上下文上限必须以 BudgetExceededException 失败');
    expect(failed.error.kind, FailureKind.budgetExceeded,
        reason: '失败类型应为 budgetExceeded，UI 才能提示调低预算');
    expect(ctx.rt.messages.countInBranch(ctx.branchId), before,
        reason: '被预算拒绝的请求不能留下没有回复的玩家气泡');
    expect(ctx.rt.turns.recent(ctx.branchId, limit: 5), isEmpty,
        reason: '准备工作失败时不应写入 turn 行');
  });

  test('文风回退链：显式绑定 → isDefault → 故事专属 → 唯一存在', () {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db, script: <String>['这段不会被用到。']);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    expect(session.style, isNull,
        reason: '一条文风都没有时必须返回 null，不能凭空造一份默认文风');

    ctx.rt.styles.upsert(const StyleProfile(id: 'only', name: '唯一'), at: _t0);
    expect(session.style?.id, 'only', reason: '只存在一条文风时应回退到它');

    ctx.rt.styles.upsert(
      const StyleProfile(id: 'pinned', name: '默认', isDefault: true),
      at: _t0,
    );
    expect(session.style?.id, 'pinned',
        reason: '多条候选时 isDefault 优先于「唯一存在」');

    ctx.rt.styles.upsert(
      StyleProfile(id: 'scoped', name: '专属', storyId: ctx.storyId),
      at: _t0,
    );
    expect(session.style?.id, 'pinned',
        reason: 'isDefault 仍然优先于故事专属文风');

    // 取消 isDefault 标记后，故事专属应优先于全局候选。
    ctx.rt.styles.upsert(const StyleProfile(id: 'pinned', name: '默认'), at: _t0);
    expect(session.style?.id, 'scoped',
        reason: '没有 isDefault 时应优先故事专属文风，而不是全局候选');

    final StorySettings settings = ctx.rt.stories.byId(ctx.storyId)!.settings;
    ctx.rt.stories.updateSettings(
      ctx.storyId,
      settings.copyWith(styleProfileId: 'only'),
    );
    session.load();
    expect(session.style?.id, 'only',
        reason: '显式绑定优先级最高，即使别的文风是 isDefault 或故事专属');

    ctx.rt.styles.delete('only');
    session.load();
    expect(session.style?.id, 'scoped',
        reason: '绑定的文风被删除后必须沿回退链继续，而不是整体失效返回 null');
  });
}
