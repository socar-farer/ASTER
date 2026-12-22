// 保护不变式：head_version 的推进是数据库层的 compare-and-swap——两个回合都基于
// 同一 expectedVersion 时只能有一个成功，失败方不留下任何消息/账本行，head 只 +1。
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/turns_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';

final DateTime t0 = DateTime.utc(2026, 1, 1, 12);

/// 只使用内存库与确定性 id，测试之间零共享。
AppRuntime newRuntime(AppDatabase db) {
  int n = 0;
  return AppRuntime.fromDatabase(
    db,
    clock: FixedClock(t0),
    secrets: MemorySecretStore(),
    newId: () => 'id${n++}',
  );
}

void seedStory(AppRuntime rt) {
  rt.worlds.upsert(World(
    id: 'w1',
    title: '雾港',
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: t0,
    updatedAt: t0,
  ));
  rt.stories.create(
    Story(
      id: 's1',
      worldId: 'w1',
      title: '第三个雨夜',
      personaId: 'p1',
      activeBranchId: 'b1',
      createdAt: t0,
      updatedAt: t0,
    ),
    Branch(id: 'b1', storyId: 's1', name: '主线', isMain: true, createdAt: t0),
  );
}

CommitRequest requestOf({
  String turnId = 't1',
  String requestId = 'r1',
  int expectedVersion = 0,
  int seq = 1,
  String messageId = 'm1',
}) =>
    CommitRequest(
      turnId: turnId,
      storyId: 's1',
      branchId: 'b1',
      expectedVersion: expectedVersion,
      requestId: requestId,
      messages: <Message>[
        Message(
          id: messageId,
          storyId: 's1',
          branchId: 'b1',
          seq: seq,
          role: MessageRole.user,
          content: '我推开门。',
          createdAt: t0,
        ),
      ],
      state: StoryState.empty(),
    );

CommitOutcome commit(
  AppRuntime rt, {
  String turnId = 't1',
  String requestId = 'r1',
  int expectedVersion = 0,
  int seq = 1,
  String messageId = 'm1',
}) =>
    rt.turns.commit(
      request: requestOf(
        turnId: turnId,
        requestId: requestId,
        expectedVersion: expectedVersion,
        seq: seq,
        messageId: messageId,
      ),
      pass: PrecheckPass(nextVersion: expectedVersion + 1, applyPatch: false),
      nextState: StoryState.empty(),
      snapshotId: 'snap-$turnId',
      patchRecordId: 'patch-$turnId',
      now: t0,
      newSnapshotId: () => 'snap-auto-$turnId',
    );

void main() {
  late AppDatabase db;
  late AppRuntime rt;

  setUp(() {
    db = AppDatabase.inMemory();
    rt = newRuntime(db);
    seedStory(rt);
  });

  tearDown(() async {
    await rt.close();
  });

  test('内存库可打开并完成迁移（CAS 测试的前提）', () {
    expect(db.schemaVersion, greaterThanOrEqualTo(1),
        reason: '内存库必须跑完迁移，否则后续表不存在');
    expect(sqlite3.version.libVersion, isNotEmpty, reason: 'sqlite3 原生库未加载，本文件无法工作');
  });

  test('第一个回合提交成功，head_version 从 0 推进到 1', () {
    final CommitOutcome out = commit(rt, expectedVersion: 0);
    expect(out.version, 1, reason: '成功提交应返回新版本号 1');
    expect(db.scalarInt('SELECT head_version FROM branches WHERE id = ?', <Object?>['b1']), 1,
        reason: 'branches.head_version 必须落库为 1');
    expect(rt.messages.countInBranch('b1'), 1, reason: '应只写入一条消息');
  });

  test('两个回合基于同一 expectedVersion：第二个抛 versionConflict', () {
    final CommitOutcome first = commit(rt, expectedVersion: 0);
    expect(first.version, 1, reason: '第一个回合应胜出');

    expect(
      () => commit(
        rt,
        turnId: 't2',
        requestId: 'r2',
        expectedVersion: 0,
        seq: 2,
        messageId: 'm2',
      ),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.versionConflict)),
      reason: '落后的回合必须收到 versionConflict，而不是覆盖别人的提交',
    );

    expect(db.scalarInt('SELECT head_version FROM branches WHERE id = ?', <Object?>['b1']), 1,
        reason: '失败方不得推进 head_version（仍应为 1）');
    expect(rt.messages.countInBranch('b1'), 1, reason: '失败方不得写入任何消息');
    expect(db.scalarInt('SELECT COUNT(*) FROM request_ledger'), 1,
        reason: '失败方不得留下幂等账本行，否则重试会被误判为重放');
  });

  test('冲突回滚后，基于新 head 的重试可以成功', () {
    commit(rt, expectedVersion: 0);
    expect(
      () => commit(rt, turnId: 't2', requestId: 'r2', expectedVersion: 0, seq: 2, messageId: 'm2'),
      throwsA(isA<AppException>()),
      reason: '旧版本必须被拒绝',
    );
    final CommitOutcome retried =
        commit(rt, turnId: 't2', requestId: 'r2', expectedVersion: 1, seq: 2, messageId: 'm2');
    expect(retried.version, 2, reason: '重试应把 head 从 1 推进到 2');
    expect(db.scalarInt('SELECT head_version FROM branches WHERE id = ?', <Object?>['b1']), 2,
        reason: 'head_version 必须连续递增，不能跳号');
    expect(rt.messages.countInBranch('b1'), 2, reason: '重试成功后应有两条消息');
  });

  test('后一个回合基于最新 head 时不再冲突（CAS 放行）', () {
    commit(rt, expectedVersion: 0);
    final CommitOutcome second =
        commit(rt, turnId: 't2', requestId: 'r2', expectedVersion: 1, seq: 2, messageId: 'm2');
    expect(second.version, 2, reason: '基于 1 的提交应成功并返回 2');
  });

  test('提交事务内回写 turn 状态，调用方不必再 upsert', () {
    rt.turns.upsert(Turn(
      id: 't1',
      storyId: 's1',
      branchId: 'b1',
      baseVersion: 0,
      status: TurnStatus.drafting,
      requestId: 'r1',
      playerMessageId: 'm1',
      createdAt: t0,
      updatedAt: t0,
    ));

    commit(rt, expectedVersion: 0);

    final Turn? stored = rt.turns.byId('t1');
    expect(stored, isNotNull, reason: '前置：turn 行必须存在');
    expect(stored!.status, TurnStatus.committed,
        reason: '提交必须在同一事务内把 turn 标为 committed；否则进程中途崩溃会留下永远无法确认的 drafting 僵尸回合');
    expect(stored.appliedPatch, isFalse,
        reason: '本次 pass.applyPatch=false，turn 不应记录已应用补丁');
  });
}
