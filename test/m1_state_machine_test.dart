import 'dart:async';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/memory.dart' show MemoryLayer;
import 'package:aster_rp/core/domain/message_swipe.dart';
import 'package:aster_rp/core/domain/turn_beat.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/turns_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/services/turn_post_commit_coordinator.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/play_controller.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 24, 9);

class _ScriptedAdapter implements TextAdapter {
  final List<Object> scripts = <Object>[];
  final List<GenerationRequest> requests = <GenerationRequest>[];
  final List<Stream<GenerationChunk> Function()> customStreams =
      <Stream<GenerationChunk> Function()>[];
  int streamCalls = 0;
  void Function()? onCancel;
  int cancelCalls = 0;

  Stream<GenerationChunk> _body(Object item) async* {
    if (item is Stream<GenerationChunk> Function()) {
      yield* item();
      return;
    }
    if (item is Stream<GenerationChunk>) {
      yield* item;
      return;
    }
    if (item is AppException) throw item;
    if (item is String) {
      yield GenerationChunk(delta: item);
      yield const GenerationChunk(done: true, finishReason: 'stop');
      return;
    }
    throw StateError('unknown script $item');
  }

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    requests.add(request);
    streamCalls += 1;
    final Object item = scripts.isEmpty ? '默认回应。' : scripts.removeAt(0);
    yield* _body(item);
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    requests.add(request);
    final Object item = scripts.isEmpty ? '默认回应。' : scripts.removeAt(0);
    if (item is AppException) throw item;
    if (item is String) {
      return GenerationResult(text: item, usage: const TokenUsage(), finishReason: 'stop');
    }
    final StringBuffer b = StringBuffer();
    await for (final GenerationChunk c in _body(item)) {
      b.write(c.delta);
    }
    return GenerationResult(text: b.toString(), usage: const TokenUsage(), finishReason: 'stop');
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {
    cancelCalls += 1;
    onCancel?.call();
  }
}

class _CountingCoordinator extends TurnPostCommitCoordinator {
  _CountingCoordinator(super.runtime);

  int turnCalls = 0;
  int beatCalls = 0;

  @override
  Future<bool> runForTurn(
    StorySession session,
    Turn turn, {
    PostCommitHooks hooks = const PostCommitHooks(),
  }) {
    turnCalls += 1;
    return Future<bool>.value(true);
  }

  @override
  Future<bool> runForTurns(
    StorySession session,
    List<Turn> turns, {
    PostCommitHooks hooks = const PostCommitHooks(),
    String? scopeKey,
  }) {
    beatCalls += 1;
    return Future<bool>.value(true);
  }
}

class _Ctx {
  _Ctx({
    required this.db,
    required this.rt,
    required this.adapter,
    required this.storyId,
    required this.branchId,
    required this.characterIds,
  });

  final AppDatabase db;
  final AppRuntime rt;
  final _ScriptedAdapter adapter;
  final String storyId;
  final String branchId;
  final List<String> characterIds;

  StorySession openSession() => StorySession(rt, story: rt.stories.byId(storyId)!)..load();
}

_Ctx _fixture({
  StorySettings settings = const StorySettings(
    suggestionsEnabled: false,
    summarizeEveryTurns: 100,
  ),
  int characterCount = 1,
  _ScriptedAdapter? adapter,
}) {
  final AppDatabase db = AppDatabase.inMemory();
  final _ScriptedAdapter a = adapter ?? _ScriptedAdapter();
  int next = 0;
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    clock: FixedClock(_t0),
    newId: () => 'm1_${(++next).toString().padLeft(5, '0')}',
    textAdapterOverride: (_) => a,
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '测试港',
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: _t0,
    updatedAt: _t0,
  ));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '旅人', description: '旅人'));
  final List<String> characterIds = <String>[];
  for (int i = 0; i < characterCount; i += 1) {
    final String id = 'char_${i + 1}';
    characterIds.add(id);
    rt.worlds.upsertCharacter(Character(
      id: id,
      worldId: worldId,
      name: characterCount == 1 ? '林合' : '角色${String.fromCharCode(65 + i)}',
      sortOrder: i + 1,
      importance: 3,
    ));
  }
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: 'M1',
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      settings: settings,
    ),
    Branch(
      id: branchId,
      storyId: storyId,
      name: '主线',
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
    }),
    createdAt: _t0,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'http://127.0.0.1:1/v1',
      defaultModel: 'fake-model',
      contextWindow: 16000,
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
      at: _t0);
  rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: DataCategory.memory,
      allowed: true,
      at: _t0);
  return _Ctx(
    db: db,
    rt: rt,
    adapter: a,
    storyId: storyId,
    branchId: branchId,
    characterIds: characterIds,
  );
}

Future<void> _pumpUntil(
  bool Function() condition, {
  Duration timeout = const Duration(seconds: 5),
}) async {
  final Stopwatch sw = Stopwatch()..start();
  while (!condition()) {
    if (sw.elapsed > timeout) throw TimeoutException('condition timed out');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

String _stateBlock(String opsJson) => '\n```state\n$opsJson\n```\n';

void main() {
  test('原文入史保留引号星号与排版，确认编辑同步 segments，老脏数据 rawProseAvailable=false', () async {
    final _Ctx ctx = _fixture();
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    const String raw = '她说“别走”，*雨*还没停。\n\nMary Jane：『回头见』';
    ctx.adapter.scripts.addAll(<Object>[
      raw,
      '$raw\n${'第二段保持不变。'}${_stateBlock('{"ops":[{"kind":"set","path":"scene.weather","value":"暴雨"}]}')}',
    ]);
    final StorySession session = ctx.openSession();

    final List<TurnEvent> first = await session.send('我推门进去').toList();
    expect(first.whereType<TurnCommitted>(), hasLength(1));
    final Message firstReply = session.recent(limit: 10).last;
    expect(firstReply.content, raw);
    expect(firstReply.rawProseAvailable, isTrue);
    expect(session.swipesOf(firstReply.id).single.content, raw);
    expect(session.swipesOf(firstReply.id).single.rawProseAvailable, isTrue);

    await session.send('再发一句').toList();
    final GenerationRequest secondRequest = ctx.adapter.requests.last;
    final List<GenerationRequest> secondList =
        ctx.adapter.requests.where((r) => r != secondRequest).toList();
    final GenerationRequest firstRequest = secondList.single;
    expect(firstRequest.messages, isNotEmpty);
    final Map<String, Object?> rawRow = ctx.db.queryOne(
      'SELECT content FROM messages WHERE id = ?',
      <Object?>[firstReply.id],
    )!;
    expect(rawRow['content'], raw);

    final Message secondReply = session.recent(limit: 4).last;
    expect(secondReply.content, contains('*雨*'));
    expect(secondReply.content, isNot(contains('```state')));
    expect(session.state.readString('scene.weather'), '暴雨');
    final List<dynamic> sentHistory = secondRequest.messages
        .where((ChatMessage m) => m.role == 'assistant')
        .map((ChatMessage m) => m.content)
        .toList();
    expect(sentHistory, contains(raw));

    // Legacy v10-like row: non-empty segments and formatted content stay untouched by migration.
    final Message legacy = Message(
      id: 'legacy-msg',
      storyId: ctx.storyId,
      branchId: ctx.branchId,
      seq: 20,
      role: MessageRole.narrator,
      content: '林合：「你好」',
      createdAt: _t0,
      segments: const <NarrativeSegment>[
        NarrativeSegment.dialogue('你好', speakerName: '林合'),
      ],
    );
    ctx.rt.db.write(() => ctx.rt.messages.insert(legacy));
    expect(ctx.rt.messages.byId(legacy.id)!.rawProseAvailable, isFalse);

    session.editMessage(legacy.id, '林合低声说：“新版台词”');
    final Message editedLegacy = ctx.rt.messages.byId(legacy.id)!;
    expect(editedLegacy.content, '林合低声说：“新版台词”');
    expect(editedLegacy.segments, isNotEmpty);
    expect(editedLegacy.segments.map((NarrativeSegment s) => s.text).join(), contains('新版台词'));
    expect(editedLegacy.rawProseAvailable, isFalse);

    session.editMessage(firstReply.id, '用户亲手改写的自然原文。');
    final Message editedNew = ctx.rt.messages.byId(firstReply.id)!;
    expect(editedNew.content, '用户亲手改写的自然原文。');
    expect(editedNew.segments.single.text, isNot(contains('名字：')));
    expect(editedNew.rawProseAvailable, isTrue);
  });

  test('confirm 部分勾选只应用选中项、重启恢复 pending、拒绝写终态且收尾幂等一次', () async {
    final _Ctx ctx = _fixture(
      settings: const StorySettings(
        stateWriteMode: StateWriteMode.confirm,
        suggestionsEnabled: false,
        summarizeEveryTurns: 100,
      ),
    );
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    final String twoOps = _stateBlock(
        '{"ops":[{"kind":"set","path":"scene.weather","value":"暴雨"},{"kind":"set","path":"scene.location","value":"灯塔"}]}');
    ctx.adapter.scripts.addAll(<Object>[
      '她抬头看雨。$twoOps',
      '他点头。$twoOps',
    ]);
    final StorySession session = ctx.openSession();
    final List<TurnEvent> firstEvents = await session.send('我问天气').toList();
    final TurnAwaitingConfirmation awaiting =
        firstEvents.whereType<TurnAwaitingConfirmation>().single;
    expect(awaiting.reply.content, '她抬头看雨。');
    expect(session.state.readString('scene.weather'), '小雨');
    expect(session.state.readString('scene.location'), '码头');
    expect(session.recent(limit: 10), hasLength(2));

    // Simulated restart: fresh session restores pending from SQLite, then partial apply.
    final StorySession reopened = ctx.openSession();
    final Turn? restored = await reopened.init();
    expect(restored, isNotNull);
    expect(restored!.status, TurnStatus.awaitingConfirmation);

    final Turn storedTurn = ctx.rt.turns.byId(restored.id)!;
    final CommitOutcome outcome = await reopened.resolvePatch(
      storedTurn,
      selectedIndices: <int>[1],
    );
    expect(outcome.appliedPatch, isTrue);
    // session and reopened share SQLite; reload session sees location update.
    session.load();
    expect(session.state.readString('scene.location'), '灯塔');
    expect(session.state.readString('scene.weather'), '小雨');
    expect(session.recent(limit: 10), hasLength(2));
    expect(ctx.rt.messages.byId(awaiting.reply.id)!.content, '她抬头看雨。');
    expect(ctx.rt.turns.byId(restored.id)!.status, TurnStatus.committed);

    // Coordinator runs once and persists per-task done/skipped state.
    final Turn committedTurn = ctx.rt.turns.byId(restored.id)!;
    final TurnPostCommitCoordinator coordinator = TurnPostCommitCoordinator(ctx.rt);
    int summaryCount = 0;
    int suggestionCount = 0;
    final PostCommitHooks hooks = PostCommitHooks(
      summaryRoll: (_) {
        summaryCount += 1;
      },
      suggestions: (_) {
        suggestionCount += 1;
      },
      critic: (_) {},
      autoImage: (_) {},
    );
    expect(await coordinator.runForTurn(reopened, committedTurn, hooks: hooks), isTrue);
    expect(await coordinator.runForTurn(reopened, committedTurn, hooks: hooks), isFalse);
    expect(summaryCount, 1);
    expect(suggestionCount, 1);
    expect(coordinator.taskStates(restored.id), hasLength(5));

    // Second pending turn rejected -> terminal rejected, gone after restart.
    final List<TurnEvent> secondEvents = await session.send('第二句').toList();
    final Turn turn2 = secondEvents.whereType<TurnAwaitingConfirmation>().single.turn;
    final Turn rejected = await session.rejectPatch(turn2.id);
    expect(rejected.status, TurnStatus.rejected);
    final StorySession afterRejectRestart = ctx.openSession();
    expect(await afterRejectRestart.init(), isNull);
    expect(ctx.rt.turns.byId(turn2.id)!.status, TurnStatus.rejected);
    await session.rejectPatch(turn2.id); // idempotent terminal write
  });

  test('PlayController 跨实例恢复 pending，apply/discard 接协调器且不重复插正文', () async {
    final _Ctx ctx = _fixture(
      settings: const StorySettings(
        stateWriteMode: StateWriteMode.confirm,
        suggestionsEnabled: false,
        summarizeEveryTurns: 100,
      ),
    );
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    final String patch = _stateBlock(
        '{"ops":[{"kind":"set","path":"scene.location","value":"灯塔"},{"kind":"set","path":"scene.weather","value":"暴雨"}]}');
    ctx.adapter.scripts.addAll(<Object>['原文一。$patch', '原文二。$patch']);

    final ProviderContainer container1 =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    final _CountingCoordinator counter1 = _CountingCoordinator(ctx.rt);
    final Provider<PlayController> provider1 = Provider<PlayController>(
        (Ref ref) => PlayController(ref, ctx.storyId, postCommitCoordinator: counter1));
    final PlayController c1 = container1.read(provider1);
    await c1.init();
    expect(await c1.send('第一条'), isTrue);
    await _pumpUntil(() => c1.state.pending != null && !c1.state.busy);
    expect(c1.state.pending, isNotNull);
    expect(c1.state.messages, hasLength(2));

    // New controller instance simulates reopening the page/app without touching DB turns.
    final ProviderContainer container2 =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    final _CountingCoordinator counter2 = _CountingCoordinator(ctx.rt);
    final Provider<PlayController> provider2 = Provider<PlayController>(
        (Ref ref) => PlayController(ref, ctx.storyId, postCommitCoordinator: counter2));
    final PlayController c2 = container2.read(provider2);
    await c2.init();
    expect(c2.state.pending?.id, c1.state.pending?.id);

    await c2.applyPending(selectedIndices: <int>[0]);
    await _pumpUntil(() => counter2.turnCalls == 1);
    expect(ctx.rt.messages.countInBranch(ctx.branchId), 2);
    expect(c2.state.session!.state.readString('scene.location'), '灯塔');
    expect(c2.state.session!.state.readString('scene.weather'), '小雨');
    await c2.applyPending();
    expect(counter2.turnCalls, 1);

    // Second turn via c2 (c1 stays idle) then reject it.
    await c2.send('第二条');
    await _pumpUntil(() => c2.state.pending != null && !c2.state.busy);
    expect(c2.state.messages, hasLength(4));
    await c2.discardPending();
    await _pumpUntil(() => counter2.turnCalls == 2);
    final List<Turn> turns = ctx.rt.turns.recent(ctx.branchId, limit: 10);
    expect(turns.where((Turn t) => t.status == TurnStatus.rejected), hasLength(1));
    expect(ctx.rt.turns.byId(turns.first.id), isNotNull);

    c1.dispose();
    c2.dispose();
    container1.dispose();
    container2.dispose();
  });

  test('Swipe 默认流式并自动切换；关闭自动切换不顶原版；中途取消无孤儿候选', () async {
    final _Ctx ctx = _fixture();
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    ctx.adapter.scripts.add('初版「原样」。');
    final StorySession session = ctx.openSession();
    await session.send('开始').toList();
    final Message original = session.recent(limit: 5).last;
    final List<String> previewDeltas = <String>[];

    ctx.adapter.scripts.add('新版“对白”与*星号*。');
    final MessageSwipe added = await session.regenerateSwipe(
      original.id,
      onDelta: previewDeltas.add,
    );
    expect(previewDeltas.join(), '新版“对白”与*星号*。');
    expect(added.content, '新版“对白”与*星号*。');
    expect(added.rawProseAvailable, isTrue);
    expect(ctx.rt.messages.byId(original.id)!.activeSwipeIndex, 1);
    expect(ctx.rt.messages.byId(original.id)!.content, added.content);

    final Story oldStory = ctx.rt.stories.byId(ctx.storyId)!;
    ctx.rt.stories
        .updateSettings(ctx.storyId, oldStory.settings.copyWith(autoSwitchNewSwipe: false));
    session.load();
    ctx.adapter.scripts.add('不自动激活的第三版。');
    await session.regenerateSwipe(original.id);
    expect(ctx.rt.messages.byId(original.id)!.activeSwipeIndex, 1);
    expect(ctx.rt.messages.byId(original.id)!.content, added.content);
    expect(session.swipesOf(original.id), hasLength(3));

    final Completer<void> started = Completer<void>();
    final Completer<void> release = Completer<void>();
    ctx.adapter.onCancel = () {
      if (!release.isCompleted) release.complete();
    };
    ctx.adapter.scripts.add(() async* {
      yield const GenerationChunk(delta: '半截未入库候选');
      started.complete();
      await release.future;
    });
    final int activeBefore = ctx.rt.messages.byId(original.id)!.activeSwipeIndex;
    final Future<Object?> future = session
        .regenerateSwipe(original.id, autoSwitch: false)
        .then<Object?>((v) => v)
        .catchError((Object e) => e);
    await started.future;
    ctx.rt.turns.upsert(ctx.rt.turns.recent(ctx.branchId, limit: 1).first);
    session.cancelActiveGeneration();
    final Object? outcome = await future.timeout(const Duration(seconds: 3));
    expect(outcome, isA<AppException>());
    expect((outcome! as AppException).kind, FailureKind.cancelled);
    final Message afterCancel = ctx.rt.messages.byId(original.id)!;
    expect(afterCancel.activeSwipeIndex, activeBefore);
    expect(afterCancel.content, added.content);
    expect(session.swipesOf(original.id), hasLength(3));
    final List<Map<String, Object?>> nonTerminal = ctx.db.query(
      "SELECT id FROM turns WHERE branch_id = ? AND status IN ('drafting','validating','committing')",
      <Object?>[ctx.branchId],
    );
    expect(nonTerminal, isEmpty);
  });

  test('改稿撤销快照、Undo 状态补丁与分支变量快照同事务回滚', () async {
    final _Ctx ctx = _fixture();
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    ctx.rt.progress.writeVariables(ctx.branchId, <String, Object?>{'trust': 1}, _t0);
    ctx.rt.progress
        .saveVariableSnapshot(id: 'vars0', branchId: ctx.branchId, seqAnchor: 0, createdAt: _t0);

    final String p1 = _stateBlock('{"ops":[{"kind":"set","path":"scene.weather","value":"暴雨"}]}');
    ctx.adapter.scripts.addAll(<Object>['第一版台词“你好”。$p1', '第二回合正文。']);
    final StorySession session = ctx.openSession();
    await session.send('第一轮玩家话').toList();
    final Message reply1 = session.recent(limit: 5).last;
    expect(session.state.readString('scene.weather'), '暴雨');

    session.editMessage(reply1.id, '改后的正文：「好」。');
    expect(ctx.rt.messages.byId(reply1.id)!.segments, isNotEmpty);
    expect(session.undoLastEdit(), isTrue);
    expect(ctx.rt.messages.byId(reply1.id)!.content, reply1.content);

    session.deleteMessage(reply1.id);
    expect(ctx.rt.messages.byId(reply1.id)!.deleted, isTrue);
    expect(session.undoLastEdit(), isTrue);
    expect(ctx.rt.messages.byId(reply1.id)!.deleted, isFalse);

    // Advance a second turn, mutate branch variable to 2, then undo second turn.
    ctx.rt.progress
        .saveVariableSnapshot(id: 'vars2', branchId: ctx.branchId, seqAnchor: 2, createdAt: _t0);
    ctx.rt.progress.writeVariables(ctx.branchId, <String, Object?>{'trust': 2}, _t0);
    await session.send('第二轮玩家话').toList();
    final int headBeforeSecondUndo =
        ctx.rt.turns.byId(session.recent(limit: 1).last.turnId!)!.baseVersion;
    expect(session.recent(limit: 10), hasLength(4));

    final String? restoredDraftInput = session.undoLastMessage();
    expect(restoredDraftInput, '第二轮玩家话');
    expect(session.recent(limit: 10), hasLength(2));
    expect(session.state.readString('scene.weather'), '暴雨');
    expect(session.headVersion, headBeforeSecondUndo);
    expect(ctx.rt.progress.variables(ctx.branchId)['trust'], 1);
    expect(session.undoLastEdit(), isTrue);
    expect(session.recent(limit: 10), hasLength(4));
    expect(ctx.rt.progress.variables(ctx.branchId)['trust'], 2);
  });

  test('群聊控制器：第一人成功后第二人失败，断点重试不重跑 A、不重复玩家、整拍 busy 与收尾一次', () async {
    final _ScriptedAdapter adapter = _ScriptedAdapter();
    final _Ctx ctx = _fixture(characterCount: 3, adapter: adapter);
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    final _CountingCoordinator coordinator = _CountingCoordinator(ctx.rt);
    final ProviderContainer container =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    late PlayController controller;
    final Provider<PlayController> provider = Provider<PlayController>((Ref ref) {
      controller = PlayController(ref, ctx.storyId, postCommitCoordinator: coordinator);
      return controller;
    });
    addTearDown(() {
      controller.dispose();
      container.dispose();
    });

    bool busyWhenSecondStarted = false;
    // Position 0..2 scripts run sequentially; per-character counts assert no rerun.
    // Scripts produce speaker-specific text based on prompt's active character via fixed queue order.
    // Scheduler ties break by sortOrder and local scene plan keeps scheduler order for 3 fresh roles.
    adapter.scripts.add('角色A先答。');
    adapter.scripts.add(() async* {
      busyWhenSecondStarted = controller.state.busy;
      throw AppException(FailureKind.server, '角色B模拟断网');
    });
    adapter.scripts.add('角色B重试后答。');
    adapter.scripts.add('角色C最后答。');

    controller = container.read(provider);
    await controller.init();
    controller.toggleGroupMode();
    expect(await controller.send('大家商量一下。'), isTrue);
    await _pumpUntil(() => !controller.state.busy && controller.state.error != null);

    expect(busyWhenSecondStarted, isTrue, reason: '第一人已提交但整拍未结束时 busy 不得释放');
    expect(adapter.streamCalls, 2);
    expect(coordinator.beatCalls, 0, reason: '失败半拍不提前跑整拍后台收尾');
    final TurnBeat failedBeat = ctx.rt.beats.latestForBranch(ctx.branchId)!;
    expect(failedBeat.status, 'failed');
    final List<TurnBeatItem> items1 = ctx.rt.beats.items(failedBeat.id);
    expect(items1[0].status, 'committed');
    expect(items1[1].status, 'failed');
    expect(items1[2].status, 'pending');
    final String firstSpeakerMessageId = items1[0].messageId!;
    final String firstTurnId = items1[0].turnId!;

    final List<Message> afterFail = ctx.rt.messages.visibleTail(branchId: ctx.branchId, limit: 20)
      ..sort((a, b) => a.seq.compareTo(b.seq));
    expect(afterFail.where((Message m) => m.role == MessageRole.user), hasLength(1));

    expect(await controller.retry(), isTrue);
    expect(controller.state.busy, isTrue);
    await _pumpUntil(() => !controller.state.busy && adapter.streamCalls == 4);
    await _pumpUntil(() => coordinator.beatCalls == 1);

    expect(adapter.streamCalls, 4, reason: 'A 不重发，B 失败1+重试1，C 1');
    expect(coordinator.beatCalls, 1, reason: '整拍恢复完成后只跑一次后台协调器');
    final TurnBeat completed = ctx.rt.beats.byId(failedBeat.id)!;
    expect(completed.status, 'completed');
    final List<TurnBeatItem> items2 = ctx.rt.beats.items(completed.id);
    expect(items2.every((TurnBeatItem i) => i.status == 'committed'), isTrue);
    expect(items2[0].messageId, firstSpeakerMessageId);
    expect(items2[0].turnId, firstTurnId);

    final List<Message> all = _sessionAllMessages(ctx, ctx.branchId);
    expect(all.where((Message m) => m.role == MessageRole.user), hasLength(1));
    for (final String cid in ctx.characterIds) {
      expect(all.where((Message m) => m.characterId == cid), hasLength(1),
          reason: '每位计划角色最终恰好发言一次');
    }
  });

  test('群聊「插话并停止」：剩余角色不请求、已生成消息保留、半截入草稿且 DB 无 running', () async {
    final _ScriptedAdapter adapter = _ScriptedAdapter();
    final Completer<void> bStarted = Completer<void>();
    final Completer<void> releaseB = Completer<void>();
    adapter.onCancel = () {
      if (!releaseB.isCompleted) releaseB.complete();
    };
    adapter.scripts.addAll(<Object>[
      'A 已经说完的话。',
      () async* {
        yield const GenerationChunk(delta: 'B 只说了半截');
        bStarted.complete();
        await releaseB.future;
      },
      'C 绝不应该被请求。',
    ]);
    final _Ctx ctx = _fixture(characterCount: 3, adapter: adapter);
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    final ProviderContainer container =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    late PlayController controller;
    final Provider<PlayController> provider = Provider<PlayController>((Ref ref) {
      controller = PlayController(ref, ctx.storyId);
      return controller;
    });

    controller = container.read(provider);
    await controller.init();
    controller.toggleGroupMode();
    await controller.send('先聊两句');
    await bStarted.future;
    await _pumpUntil(() => controller.state.streaming.contains('B 只说了半截'));
    expect(controller.state.busy, isTrue);

    await controller.cancelActiveRun();

    expect(adapter.streamCalls, 2, reason: '第三人从未发起模型请求');
    expect(controller.state.busy, isFalse);
    expect(controller.state.streaming, isEmpty);
    expect(controller.state.phase, PlayRunPhase.idle);
    expect(controller.draftText(), contains('B 只说了半截'));
    final List<Message> all = _sessionAllMessages(ctx, ctx.branchId);
    expect(all.where((Message m) => m.role == MessageRole.user), hasLength(1));
    expect(all.where((Message m) => m.characterId == ctx.characterIds.first), hasLength(1));
    expect(all.where((Message m) => m.content.contains('B 只说了半截')), isEmpty);
    final TurnBeat beat = ctx.rt.beats.latestForBranch(ctx.branchId)!;
    expect(beat.status, 'cancelled');
    final List<Map<String, Object?>> running = ctx.db.query(
      "SELECT id FROM turns WHERE branch_id = ? AND status IN ('drafting','validating','committing')",
      <Object?>[ctx.branchId],
    );
    expect(running, isEmpty);

    controller.dispose();
    container.dispose();
  });

  test('群拍含 confirm 补丁时：正文后不收尾，逐条确认/拒绝后整拍记忆与收尾恰好一次', () async {
    final String patch =
        _stateBlock('{"ops":[{"kind":"set","path":"scene.location","value":"甲板"}]}');
    final _ScriptedAdapter adapter = _ScriptedAdapter()
      ..scripts.addAll(<Object>['A确认前正文。$patch', 'B确认前正文。$patch']);
    final _Ctx ctx = _fixture(
      characterCount: 2,
      adapter: adapter,
      settings: const StorySettings(
        stateWriteMode: StateWriteMode.confirm,
        suggestionsEnabled: false,
        summarizeEveryTurns: 100,
      ),
    );
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    final ProviderContainer container =
        ProviderContainer(overrides: <Override>[runtimeProvider.overrideWithValue(ctx.rt)]);
    final PlayController controller = container.read(playControllerProvider(ctx.storyId).notifier);

    await controller.init();
    controller.toggleGroupMode();
    await controller.send('两人回答');
    await _pumpUntil(
        () => !controller.state.busy && _sessionAllMessages(ctx, ctx.branchId).length == 3);

    final TurnBeat beat = ctx.rt.beats.latestForBranch(ctx.branchId)!;
    expect(beat.status, 'completed');
    expect(_sessionAllMessages(ctx, ctx.branchId), hasLength(3));
    // Neither per-speaker immediate memory nor early group post-commit ran.
    expect(
      ctx.rt.memory.all(ctx.storyId, layer: MemoryLayer.immediate).length,
      0,
    );
    expect(
      ctx.rt.db.scalarInt('SELECT count(*) FROM turn_post_commit_tasks'),
      0,
    );

    await controller.applyPending(selectedIndices: <int>[0]);
    await _pumpUntil(() =>
        ctx.rt.db.scalarInt(
          "SELECT count(*) FROM turns WHERE status = 'awaitingConfirmation'",
        ) ==
        1);
    // Resolve the remaining (first/oldest) pending via session discard path too.
    final Turn? remaining =
        controller.state.pending ?? controller.state.session?.pendingConfirmation();
    if (remaining != null) {
      await controller.discardPending();
    }
    await _pumpUntil(() => ctx.rt.db.scalarInt('SELECT count(*) FROM turn_post_commit_tasks') >= 5);
    await Future<void>.delayed(const Duration(milliseconds: 50));

    expect(_sessionAllMessages(ctx, ctx.branchId), hasLength(3));
    expect(ctx.rt.memory.all(ctx.storyId, layer: MemoryLayer.immediate).length, 1);
    final int immediateTasks = ctx.rt.db.scalarInt(
      "SELECT count(*) FROM turn_post_commit_tasks WHERE task_kind = 'memoryImmediate' AND status = 'done'",
    );
    expect(immediateTasks, 1);

    controller.dispose();
    container.dispose();
  });

  test('progress_events 逆操作回滚变量与大纲，fork 取锚点变量快照且分支隔离', () async {
    final _Ctx ctx = _fixture();
    addTearDown(() {
      ctx.rt.close();
      ctx.db.close();
    });
    final DateTime now = _t0;
    final OutlineNode before = OutlineNode(
      id: 'node-rb',
      storyId: ctx.storyId,
      position: 0,
      title: '节点一',
      detail: '',
      createdAt: now,
    );
    ctx.rt.outlines.upsertNode(before);
    ctx.rt.outlines.upsertNode(OutlineNode(
      id: before.id,
      storyId: ctx.storyId,
      position: 0,
      title: '节点一',
      status: OutlineNodeStatus.done,
      completedSeq: 3,
      createdAt: now,
    ));
    ctx.rt.progress.recordEvent(
      id: 'pe-outline',
      storyId: ctx.storyId,
      branchId: ctx.branchId,
      seqAnchor: 3,
      kind: 'outline',
      payload: <String, Object?>{'status': 'done'},
      inverse: <String, Object?>{
        'nodes': <Map<String, Object?>>[before.toRow()],
      },
      createdAt: now,
    );
    ctx.rt.progress.writeVariables(ctx.branchId, <String, Object?>{'trust': 1}, now);
    ctx.rt.progress.saveVariableSnapshot(
        id: 'var-anchor-1', branchId: ctx.branchId, seqAnchor: 1, createdAt: now);
    ctx.rt.progress.writeVariables(ctx.branchId, <String, Object?>{'trust': 9}, now);
    ctx.rt.progress.recordEvent(
      id: 'pe-var',
      storyId: ctx.storyId,
      branchId: ctx.branchId,
      seqAnchor: 3,
      kind: 'variable',
      payload: <String, Object?>{'name': 'trust', 'value': 9},
      inverse: <String, Object?>{'name': 'trust', 'value': 1},
      createdAt: now,
    );

    final StorySession session = ctx.openSession();
    final Map<String, int> summary = session.rollbackBranchProgress(1);
    expect(summary['appliedInverseEvents'], 1);
    expect(ctx.rt.outlines.nodeById(before.id)!.status, OutlineNodeStatus.pending);
    expect(ctx.rt.progress.variables(ctx.branchId)['trust'], 1);

    // Restore source branch later head variable to 9, then fork from seq=1 anchor (trust=1).
    ctx.rt.progress.writeVariables(ctx.branchId, <String, Object?>{'trust': 9}, now);
    ctx.rt.db.write(() {
      ctx.rt.messages.insert(Message(
          id: 'fork-m1',
          storyId: ctx.storyId,
          branchId: ctx.branchId,
          seq: 1,
          role: MessageRole.user,
          content: '第一句',
          createdAt: now));
      ctx.rt.messages.insert(Message(
          id: 'fork-m2',
          storyId: ctx.storyId,
          branchId: ctx.branchId,
          seq: 2,
          role: MessageRole.narrator,
          content: '第二句',
          createdAt: now));
    });
    final Branch forked = session.forkAt(1, '锚点分支');
    expect(forked.id, isNot(ctx.branchId));
    expect(ctx.rt.progress.variables(forked.id)['trust'], 1);
    ctx.rt.progress.writeVariables(forked.id, <String, Object?>{'trust': 42}, now);
    expect(ctx.rt.progress.variables(ctx.branchId)['trust'], 9);
  });
}

List<Message> _sessionAllMessages(_Ctx ctx, String branchId) => ctx.rt.db
    .query(
      'SELECT * FROM messages WHERE branch_id = ? AND deleted = 0 ORDER BY seq',
      <Object?>[branchId],
    )
    .map(Message.fromRow)
    .toList();
