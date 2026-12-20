// 不变式（swipe 与内容版本一致）：
// 1. 每个已提交的 assistant 消息至少有 slot 0，且 slot 0 指向它提交时的状态快照；
// 2. 切换 swipe 必须同时切换正文与世界状态，并让分支 head_version 前进一次（CAS）；
// 3. 非法槽位被拒绝、重复切到当前槽是 no-op；
// 4. 切换后，位于该消息之后的派生记忆/摘要必须被标 stale，不能再被静默召回。
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/common.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/message_swipe.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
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

/// 固定脚本：一段正文 + 一个 fenced state 块（weather 改写 + rainLevel 递增），
/// 这样第一个回合会真正应用补丁并写下提交版本的状态快照。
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
      usage: TokenUsage(promptTokens: 700, completionTokens: 80),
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
      usage: const TokenUsage(promptTokens: 700, completionTokens: 80),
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

final DateTime _t0 = DateTime.utc(2026, 11, 24, 9);

const String _stateScript = '\n```state\n'
    '{"ops":['
    '{"kind":"set","path":"scene.weather","value":"大雨"},'
    '{"kind":"increment","path":"flags.rainLevel","value":1}'
    ']}\n```';

const String _prose = '雨更大了。她把台灯拧暗了一格。';

class _Ctx {
  _Ctx(this.rt, this.storyId, this.branchId);

  final AppRuntime rt;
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
    textAdapterOverride: (ProviderProfile _) => _FakeAdapter(<String>[_prose, _stateScript]),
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
  for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: c,
      allowed: true,
      at: _t0,
    );
  }
  return _Ctx(rt, storyId, branchId);
}

/// 插入第二条候选（slot 1）：正文不同，状态里天气是「晴」。
/// 快照版本用 0：它只是候选内容的存档，不是分支上的提交版本，
/// 不能比当前 head 的版本更高，否则 `states.latest()` 会误把它当成最新世界状态。
String _seedSecondSwipe(_Ctx ctx, Message reply) {
  const String altSnapshotId = 'snap-alt-sunny';
  ctx.rt.states.insertSnapshot(
    id: altSnapshotId,
    storyId: ctx.storyId,
    branchId: ctx.branchId,
    version: 0,
    seq: reply.seq,
    state: StoryState(<String, Object?>{
      'scene': <String, Object?>{'weather': '晴', 'location': '码头'},
      'flags': <String, Object?>{'rainLevel': 7},
    }),
    createdAt: _t0,
    reason: 'swipe',
  );
  ctx.rt.swipes.insert(MessageSwipe(
    id: 'swipe-slot-1',
    messageId: reply.id,
    branchId: ctx.branchId,
    swipeIndex: 1,
    content: '另一个版本：天放晴了。',
    segments: const <NarrativeSegment>[
      NarrativeSegment.narration('另一个版本：天放晴了。'),
    ],
    stateSnapshotId: altSnapshotId,
    createdAt: _t0,
  ));
  return altSnapshotId;
}

Future<Message> _sendOnce(StorySession session) async {
  final List<TurnEvent> events = await session.send('我推门进去，雨水顺着袖口往下滴。').toList();
  expect(events.last, isA<TurnCommitted>(),
      reason: '前置：第一轮必须正常提交，才有可切换的候选版本');
  final List<Message> messages = session.recent(limit: 10);
  expect(messages.length, 2, reason: '前置：一轮应产生玩家消息 + assistant 回复');
  return messages.last;
}

void main() {
  test('首轮回复自动生成 slot 0，且指向提交版本的状态快照', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    final List<MessageSwipe> swipes = session.swipesOf(reply.id);

    expect(swipes.length, 1, reason: '每条已提交的 assistant 消息至少要有一个候选版本（1 / N 的 N≥1）');
    expect(swipes.single.swipeIndex, 0, reason: '提交时的版本必须是 slot 0');
    expect(swipes.single.content, reply.content, reason: 'slot 0 必须镜像消息当前正文');
    expect(swipes.single.stateSnapshotId, isNotNull,
        reason: '应用了状态补丁的回合，slot 0 必须带上提交版本的状态快照');
    expect(swipes.single.stateSnapshotId, ctx.rt.states.snapshotIdAt(ctx.branchId, session.headVersion),
        reason: 'slot 0 的快照必须是该消息提交版本（分支 head）对应的那一份，否则切回时状态会错位');
    expect(
        ctx.rt.states.byId(swipes.single.stateSnapshotId!)!.readString('scene.weather'), '大雨',
        reason: 'slot 0 指向的快照必须真的装着本回合提交后的世界状态');
    expect(session.headVersion, 1, reason: '前置：首轮提交后 head_version 应为 1');
    expect(reply.version, 0, reason: '新消息的编辑版本从 0 开始；分支提交版本记在 head_version 上');
  });

  test('swipeTo(1)：正文、激活槽、head_version 与世界状态一起切换', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    final String altSnapshot = _seedSecondSwipe(ctx, reply);
    expect(session.swipesOf(reply.id).length, 2, reason: '前置：应有两条候选版本');
    expect(ctx.rt.states.latest(ctx.branchId)!.readString('scene.weather'), '大雨',
        reason: '前置：首轮提交后世界状态应是「大雨」');

    await session.swipeTo(reply.id, 1);

    final Message after = ctx.rt.messages.byId(reply.id)!;
    expect(after.content, '另一个版本：天放晴了。', reason: '切换候选必须把阅读界面上的正文换成该候选');
    expect(after.activeSwipeIndex, 1, reason: '消息必须记住当前激活的是 slot 1');
    expect(session.headVersion, 2, reason: '切换到另一个世界状态是一次真实提交，head_version 必须 +1');
    expect(session.state.readString('scene.weather'), '晴',
        reason: '会话状态必须跟随候选版本，否则「读到的」与「世界是」不一致');
    expect(ctx.rt.states.latest(ctx.branchId)!.readString('scene.weather'), '晴',
        reason: '分支最新状态快照必须是该候选版本对应的状态');
    expect(ctx.rt.states.latest(ctx.branchId)!.readInt('flags.rainLevel'), 7,
        reason: '候选版本的状态必须整份生效，不能只换天气一个字段');
    expect(ctx.rt.states.snapshotIdAt(ctx.branchId, 2), isNotNull,
        reason: 'head_version 前进后必须写下同版本的新快照，否则回滚会找不到状态');
    expect(ctx.rt.states.byId(altSnapshot)!.readString('scene.weather'), '晴',
        reason: '候选自己的快照不能被切换过程改动');
    expect(ctx.rt.stories.branchById(ctx.branchId)!.headVersion, session.headVersion,
        reason: '分支 head_version 必须与会话读到的版本一致');
  });

  test('swipeTo(0) 回到原文与旧状态，head_version 再 +1', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    final String original = reply.content;
    _seedSecondSwipe(ctx, reply);
    await session.swipeTo(reply.id, 1);
    expect(session.headVersion, 2, reason: '前置：切到 slot 1 后 head 应为 2');

    await session.swipeTo(reply.id, 0);

    final Message back = ctx.rt.messages.byId(reply.id)!;
    expect(back.content, original, reason: '切回 slot 0 必须恢复原始正文');
    expect(back.activeSwipeIndex, 0, reason: '激活槽必须指回 slot 0');
    expect(session.headVersion, 3, reason: '切回旧状态同样是一次提交，head 必须再 +1');
    expect(session.state.readString('scene.weather'), '大雨',
        reason: '切回后世界状态必须恢复到 slot 0 的「大雨」');
    expect(ctx.rt.states.latest(ctx.branchId)!.readString('scene.weather'), '大雨',
        reason: '分支最新快照必须同样是 slot 0 的状态');
    expect(ctx.rt.states.latest(ctx.branchId)!.readInt('flags.rainLevel'), 2,
        reason: 'slot 0 的 rainLevel 是首轮递增后的 2，切回时必须恢复');
  });

  test('非法槽位抛 badRequest，且不移动 head_version', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    _seedSecondSwipe(ctx, reply);
    final int headBefore = session.headVersion;

    await expectLater(
      session.swipeTo(reply.id, 2),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.badRequest)),
      reason: '只有 2 个候选时 index 2 必须被拒绝，不能让界面读到不存在的版本',
    );
    await expectLater(
      session.swipeTo(reply.id, -1),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.badRequest)),
      reason: '负数槽位必须被拒绝',
    );
    expect(session.headVersion, headBefore, reason: '被拒绝的切换不得推进 head_version');
    expect(ctx.rt.messages.byId(reply.id)!.activeSwipeIndex, 0,
        reason: '被拒绝的切换不得改动当前激活槽');
  });

  test('切到已激活的槽位是 no-op：head_version 不变、正文不变', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    final int headBefore = session.headVersion;
    final String contentBefore = ctx.rt.messages.byId(reply.id)!.content;

    await session.swipeTo(reply.id, 0);

    expect(session.headVersion, headBefore,
        reason: '重复选择当前候选不应被当成一次提交，否则每次点击都会推进版本');
    expect(ctx.rt.messages.byId(reply.id)!.content, contentBefore,
        reason: 'no-op 切换不得改写正文');
  });

  test('切换后消息之后的派生工件被标 stale', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    _seedSecondSwipe(ctx, reply);

    ctx.rt.db.write(() {
      ctx.rt.db.db.execute(
        'INSERT INTO derived_artifacts(id, story_id, branch_id, kind, from_seq, to_seq, stale, payload, created_at) '
        'VALUES(?, ?, ?, ?, ?, ?, 0, ?, ?)',
        <Object?>[
          'derived-after-reply',
          ctx.storyId,
          ctx.branchId,
          'summary',
          reply.seq + 1,
          reply.seq + 40,
          '{}',
          _t0.millisecondsSinceEpoch,
        ],
      );
    });
    int staleOf(String id) => ctx.rt.db
        .scalarInt('SELECT stale FROM derived_artifacts WHERE id = ?', <Object?>[id]);

    expect(staleOf('derived-after-reply'), 0, reason: '前置：新插入的派生工件应是新鲜的');

    await session.swipeTo(reply.id, 1);

    expect(staleOf('derived-after-reply'), 1,
        reason: '正文被换掉后，覆盖其后续 seq 的摘要必须标 stale，否则会召回已不存在的情节');
  });

  test('updateActiveSwipe 就地改写当前槽并把消息标为已编辑', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    final Message reply = await _sendOnce(session);
    _seedSecondSwipe(ctx, reply);

    session.updateActiveSwipe(
      messageId: reply.id,
      content: '人工润色后的正文。',
      segments: const <NarrativeSegment>[
        NarrativeSegment.narration('人工润色后的正文。'),
      ],
    );

    final Message after = ctx.rt.messages.byId(reply.id)!;
    expect(after.content, '人工润色后的正文。', reason: '块编辑器保存后正文必须立即生效');
    expect(after.activeSwipeIndex, 0, reason: '就地编辑不应跳到别的候选槽');
    expect(after.edited, isTrue, reason: '人工改过的消息必须标记 edited，供界面与审计区分');
    expect(after.segments.single.text, '人工润色后的正文。',
        reason: '段落结构必须随正文一起更新，否则阅读界面仍显示旧分段');
    expect(ctx.rt.swipes.at(reply.id, 0)!.content, reply.content,
        reason: '就地编辑只改当前消息，不改写候选表里的历史 slot 0 原文');
  });

  test('对不存在的消息切换抛 storage', () async {
    final AppDatabase db = AppDatabase.inMemory();
    addTearDown(db.close);
    final _Ctx ctx = _build(db);
    addTearDown(ctx.rt.close);
    final StorySession session = ctx.openSession();

    await expectLater(
      session.swipeTo('missing-message', 0),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.storage)),
      reason: '消息不存在属于数据不一致，必须显式失败而不是静默 no-op',
    );
  });
}
