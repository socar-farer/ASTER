// 不变式（候选版本再生成）：
// 1. 对同一条回复再生成只追加一个候选槽（slot 1），绝不动当前显示的正文；
// 2. 再生成的上下文是「这条回复之前」的转录，不含它自己，否则新版本会变成它的续写；
// 3. 玩家消息没有候选版本可再生成，必须被明确拒绝；
// 4. 模型这次没给出正文时失败，不能写一个空候选；
// 5. 候选版本的状态快照带 version 0，永远不能被 `states.latest()` 误认为分支当前状态。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/message_swipe.dart';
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

/// 会记录请求的假适配器：`stream` 供首轮生成，`complete` 供再生成。
class _Adapter implements TextAdapter {
  _Adapter({required this.streamText, this.completeText = ''});

  final String streamText;
  String completeText;

  /// 每次调用（stream / complete）的请求都记下来，断言「发了什么」。
  final List<GenerationRequest> requests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    requests.add(request);
    yield GenerationChunk(delta: streamText);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 500, completionTokens: 40),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    requests.add(request);
    return GenerationResult(
      text: completeText,
      usage: const TokenUsage(promptTokens: 500, completionTokens: 40),
      finishReason: 'stop',
      model: request.model,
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

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

const String _playerInput = '我推门进去，雨水顺着袖口往下滴。';
const String _firstProse = '第一版：她把账本合上，推到灯影外面。';
const String _secondProse = '第二版：她先熄了灯，才把账本推过来。';

class _Ctx {
  _Ctx(this.rt, this.adapter, this.storyId, this.branchId);

  final AppRuntime rt;
  final _Adapter adapter;
  final String storyId;
  final String branchId;

  StorySession openSession() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

_Ctx _build(AppDatabase db, {String completeText = _secondProse}) {
  final _Adapter adapter = _Adapter(streamText: _firstProse, completeText: completeText);
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    clock: FixedClock(_t0),
    textAdapterOverride: (ProviderProfile _) => adapter,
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
      settings: const StorySettings(
        maxContextTokens: 4000,
        // 本组旧用例显式验证「不自动激活 + complete」分支；新默认由新测试覆盖。
        streamingEnabled: false,
        autoSwitchNewSwipe: false,
      ),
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
  for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: c,
      allowed: true,
      at: _t0,
    );
  }
  return _Ctx(rt, adapter, storyId, branchId);
}

/// 跑一个正常回合，返回 assistant 回复（seq 2）。
Future<Message> _sendOnce(StorySession session) async {
  final List<TurnEvent> events = await session.send(_playerInput).toList();
  expect(events.last, isA<TurnCommitted>(), reason: '前置：首轮必须正常提交，才有可再生成的回复');
  final Message reply = session.recent(limit: 10).last;
  expect(reply.role, isNot(MessageRole.user), reason: '前置：最后一条应是模型回复而不是玩家消息');
  return reply;
}

String _joinRequest(GenerationRequest request) =>
    request.messages.map((ChatMessage m) => m.content).join('\n');

void main() {
  late AppDatabase db;
  late _Ctx ctx;
  late StorySession session;

  setUp(() {
    db = AppDatabase.inMemory();
    ctx = _build(db);
    session = ctx.openSession();
  });

  tearDown(() {
    ctx.rt.close();
    db.close();
  });

  test('再生成旁白回复：候选从 1 个变 2 个，新槽是 slot 1，且不自动激活', () async {
    final Message reply = await _sendOnce(session);
    expect(session.swipesOf(reply.id).length, 1, reason: '前置：一轮提交后应只有 slot 0');

    final MessageSwipe added = await session.regenerateSwipe(reply.id);

    final List<MessageSwipe> swipes = session.swipesOf(reply.id);
    expect(swipes.length, 2, reason: '再生成必须只追加一个候选，不能替换掉已有的 slot 0');
    expect(added.swipeIndex, 1, reason: '新候选的槽位必须是当前最大值 +1，从 slot 0 之后排');
    expect(swipes.map((MessageSwipe s) => s.swipeIndex), <int>[0, 1],
        reason: '候选槽位必须从 0 起连续，界面才能按 1 / N 显示');
    expect(added.content, contains('第二版'), reason: '新槽必须保存模型这次真正生成的正文');
    expect(ctx.rt.messages.byId(reply.id)!.activeSwipeIndex, 0,
        reason: '再生成只生产候选，不能擅自改变当前显示，切换必须由读者显式触发');
    expect(ctx.rt.messages.byId(reply.id)!.content, contains('第一版'),
        reason: '不自动激活时，消息正文必须还是原来那一版');
  });

  test('连续再生成：槽位继续递增到 2，仍然不激活、不推进分支版本', () async {
    final Message reply = await _sendOnce(session);
    final int headBefore = session.headVersion;

    ctx.adapter.completeText = '第二版：她把账本推过来。';
    await session.regenerateSwipe(reply.id);
    ctx.adapter.completeText = '第三版：她干脆把账本收进抽屉。';
    await session.regenerateSwipe(reply.id);

    final List<MessageSwipe> swipes = session.swipesOf(reply.id);
    expect(swipes.map((MessageSwipe s) => s.swipeIndex), <int>[0, 1, 2],
        reason: '每再生成一次只追加一个槽，槽号必须连续递增，界面才能按 1 / N 翻页');
    expect(swipes.last.content, contains('第三版'), reason: '最后一个槽必须保存最近一次生成的正文，不能被前一次覆盖');
    expect(ctx.rt.messages.byId(reply.id)!.activeSwipeIndex, 0, reason: '连续再生成也不能擅自切换当前显示的版本');
    expect(ctx.rt.messages.byId(reply.id)!.content, contains('第一版'),
        reason: '候选只进槽，正文保持不变，直到读者显式切换');
    expect(session.headVersion, headBefore, reason: '再生成是候选生产，不是分支提交，不能推进 head_version');
  });

  test('再生成的上下文是「这条回复之前」的转录：不含它自己，也不含它之后的玩家消息', () async {
    final Message reply = await _sendOnce(session);
    // 回复之后又来了一句玩家消息：再生成不能被它带偏，也不能把旧回复喂回去。
    ctx.rt.messages.insert(Message(
      id: ctx.rt.newId(),
      storyId: ctx.storyId,
      branchId: ctx.branchId,
      seq: 3,
      role: MessageRole.user,
      content: '后来的一句：先别管账本。',
      createdAt: _t0,
    ));
    session.load();
    ctx.adapter.requests.clear();

    await session.regenerateSwipe(reply.id);

    final GenerationRequest request = ctx.adapter.requests.single;
    final String sent = _joinRequest(request);
    expect(sent, isNot(contains('第一版')), reason: '把被重生成的回复放进上下文，新版本只会变成它的续写');
    expect(sent, isNot(contains('后来的一句')), reason: '再生成必须站在旧回复的位置上，不能用回复之后的对话');
    expect(sent, contains(_playerInput), reason: '再生成仍要看到触发这条回复的玩家输入');
    expect(request.messages.last.role, 'user', reason: '玩家输入应作为最后一条 user 消息发送');
    expect(request.messages.last.content, contains(_playerInput),
        reason: 'playerInput 取自该回复之前最后一条玩家消息');
  });

  test('玩家消息没有候选版本：再生成抛 badRequest', () async {
    final List<TurnEvent> events = await session.send(_playerInput).toList();
    expect(events.last, isA<TurnCommitted>(), reason: '前置：需要一条已提交的玩家消息');
    final Message player =
        session.recent(limit: 10).firstWhere((Message m) => m.role == MessageRole.user);

    expect(
      () => session.regenerateSwipe(player.id),
      throwsA(
          isA<AppException>().having((AppException e) => e.kind, 'kind', FailureKind.badRequest)),
      reason: '玩家自己写的话不能被模型重写，否则读者输入会被悄悄改掉',
    );
  });

  test('模型返回空正文：抛 invalidOutput，且不新增候选', () async {
    final Message reply = await _sendOnce(session);
    ctx.adapter.completeText = '   \n  ';

    await expectLater(
      session.regenerateSwipe(reply.id),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.invalidOutput)),
      reason: '空正文必须当作失败，不能写一条空候选让读者点到空白',
    );
    expect(session.swipesOf(reply.id).length, 1, reason: '失败的再生成不能留下半成品候选');
    expect(ctx.rt.messages.byId(reply.id)!.activeSwipeIndex, 0, reason: '失败时当前版本必须原样保留');
  });

  test('合法 state 补丁：候选快照用 version 0 与 reason swipe-candidate，latest 不受影响', () async {
    final Message reply = await _sendOnce(session);
    final int revisionBefore = session.state.revision;
    ctx.adapter.completeText = '第二版：她先熄了灯，才把账本推过来。\n```state\n{"set":{"scene.weather":"晴"}}\n```';

    final MessageSwipe added = await session.regenerateSwipe(reply.id);

    expect(added.stateSnapshotId, isNotNull, reason: '带合法补丁的候选必须保存自己的世界状态，切过去才能还原');
    final StoryState? candidate = ctx.rt.states.byId(added.stateSnapshotId!);
    expect(candidate, isNotNull, reason: '候选快照必须能按 id 读回');
    expect(candidate!.readString('scene.weather'), '晴', reason: '候选快照必须装着候选版本演算出的世界状态');
    expect(candidate.revision, revisionBefore + 1, reason: '补丁应用一次，候选状态的 revision 应相对基线 +1');

    final List<Map<String, Object?>> snapshots = ctx.rt.states.snapshots(ctx.branchId);
    expect(
      snapshots
          .any((Map<String, Object?> r) => r['version'] == 0 && r['reason'] == 'swipe-candidate'),
      isTrue,
      reason: '候选快照必须标记 reason=swipe-candidate 且 version=0，才能与提交快照区分开',
    );
    expect(ctx.rt.states.latest(ctx.branchId)!.revision, revisionBefore,
        reason: '候选不是分支当前状态，latest() 不能被它污染');
    expect(session.headVersion, 1, reason: '再生成不推进分支版本，切换候选时才推进');
  });
}
