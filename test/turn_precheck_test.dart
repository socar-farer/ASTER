// 保护的不变式：一次提交在写入任何数据之前，必须由 precheckCommit 判定「能不能提交」——
// 只有 story/branch 存在且归属正确、版本未被抢占、requestId 未重放、补丁合法、
// 且未被状态写开关拦截时，才可能得到 PrecheckPass，且 nextVersion 恒为 headVersion + 1。

import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/state_patch.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:test/test.dart';

final DateTime t0 = DateTime.utc(2026, 11, 20, 10);

Story storyOf({String id = 'story1'}) => Story(
      id: id,
      worldId: 'world1',
      title: '测试故事',
      personaId: 'persona1',
      createdAt: t0,
      updatedAt: t0,
    );

Branch branchOf({
  String id = 'br1',
  String storyId = 'story1',
  int headVersion = 3,
}) =>
    Branch(
      id: id,
      storyId: storyId,
      name: '主线',
      createdAt: t0,
      headVersion: headVersion,
    );

Message msgOf({
  String id = 'm1',
  String storyId = 'story1',
  String branchId = 'br1',
  int seq = 1,
  String content = '我推开门。',
}) =>
    Message(
      id: id,
      storyId: storyId,
      branchId: branchId,
      seq: seq,
      role: MessageRole.user,
      content: content,
      createdAt: t0,
    );

CommitRequest requestOf({
  String turnId = 'turn1',
  String storyId = 'story1',
  String branchId = 'br1',
  int expectedVersion = 3,
  String requestId = 'req1',
  List<Message>? messages,
  StoryState? state,
  StatePatch patch = StatePatch.none,
  LockedFacts locked = const LockedFacts.none(),
  String prose = '',
  bool allowModelStateWrites = true,
  StateWriteMode stateWriteMode = StateWriteMode.autoCommit,
  bool userConfirmed = false,
  String payloadHash = 'hash-a',
}) =>
    CommitRequest(
      turnId: turnId,
      storyId: storyId,
      branchId: branchId,
      expectedVersion: expectedVersion,
      requestId: requestId,
      messages: messages ?? <Message>[msgOf()],
      state: state ?? StoryState(<String, Object?>{'scene': <String, Object?>{'location': 'dock'}}),
      patch: patch,
      locked: locked,
      prose: prose,
      allowModelStateWrites: allowModelStateWrites,
      stateWriteMode: stateWriteMode,
      userConfirmed: userConfirmed,
      payloadHash: payloadHash,
    );

StatePatch patchSet() => const StatePatch(
      ops: <PatchOp>[
        PatchOp(kind: PatchKind.set, path: 'scene.location', value: 'wharf', evidence: '你走上码头'),
      ],
    );

void main() {
  group('precheckCommit 存在性与归属', () {
    test('story 不存在时返回 storyNotFound', () {
      final PrecheckResult r = precheckCommit(
        requestOf(),
        PrecheckInputs(branch: branchOf()),
      );
      expect(r, isA<PrecheckBlock>(), reason: '故事已被删除时提交必须被 block，而不是写进悬空数据');
      final PrecheckBlock b = r as PrecheckBlock;
      expect(b.code, PrecheckCode.storyNotFound, reason: '错误码必须是 storyNotFound');
    });

    test('branch 不存在时返回 branchNotFound', () {
      final PrecheckResult r = precheckCommit(
        requestOf(),
        PrecheckInputs(story: storyOf()),
      );
      expect(r, isA<PrecheckBlock>(), reason: '分支已不存在时提交必须被 block');
      expect((r as PrecheckBlock).code, PrecheckCode.branchNotFound, reason: '错误码必须是 branchNotFound');
    });

    test('branch 属于其它故事时返回 branchStoryMismatch', () {
      final PrecheckResult r = precheckCommit(
        requestOf(storyId: 'story1', branchId: 'br2'),
        PrecheckInputs(story: storyOf(), branch: branchOf(id: 'br2', storyId: 'story9')),
      );
      expect(r, isA<PrecheckBlock>(), reason: '跨故事的 branch 绝不能被写入当前故事');
      expect((r as PrecheckBlock).code, PrecheckCode.branchStoryMismatch,
          reason: '错误码必须是 branchStoryMismatch，防止串台写入');
    });
  });

  group('precheckCommit 版本 CAS', () {
    test('expectedVersion 落后于 headVersion 时返回 versionMismatch 并带上真实版本', () {
      final PrecheckResult r = precheckCommit(
        requestOf(expectedVersion: 2),
        PrecheckInputs(story: storyOf(), branch: branchOf(headVersion: 3)),
      );
      expect(r, isA<PrecheckBlock>(), reason: '基于旧版本生成的补丁不能直接落库，必须先 block');
      final PrecheckBlock b = r as PrecheckBlock;
      expect(b.code, PrecheckCode.versionMismatch, reason: '错误码必须是 versionMismatch');
      expect(b.actualVersion, 3, reason: '必须回报分支真实版本 3，前端才能提示刷新重试');
    });

    test('expectedVersion 超前于 headVersion 时同样返回 versionMismatch', () {
      final PrecheckResult r = precheckCommit(
        requestOf(expectedVersion: 5),
        PrecheckInputs(story: storyOf(), branch: branchOf(headVersion: 3)),
      );
      expect(r, isA<PrecheckBlock>(), reason: '任何版本不等都必须视为冲突');
      expect((r as PrecheckBlock).code, PrecheckCode.versionMismatch, reason: '超前于 head 也是版本不匹配');
    });

    test('turn 已被提交过时返回 turnAlreadyCommitted 并带上真实版本', () {
      final PrecheckResult r = precheckCommit(
        requestOf(),
        PrecheckInputs(story: storyOf(), branch: branchOf(headVersion: 3), turnAlreadyCommitted: true),
      );
      expect(r, isA<PrecheckBlock>(), reason: '同一 turn 重复提交必须被 block，避免重复写入');
      final PrecheckBlock b = r as PrecheckBlock;
      expect(b.code, PrecheckCode.turnAlreadyCommitted, reason: '错误码必须是 turnAlreadyCommitted');
      expect(b.actualVersion, 3, reason: '必须回报真实版本供上层对账');
    });
  });

  group('precheckCommit 幂等与冲突', () {
    test('同一 requestId 同一 payload 返回 PrecheckReplay，而不是再写一次', () {
      final PrecheckResult r = precheckCommit(
        requestOf(payloadHash: 'hash-a'),
        PrecheckInputs(story: storyOf(), branch: branchOf(), existingRequestHash: 'hash-a'),
      );
      expect(r, isA<PrecheckReplay>(), reason: '网络重试必须命中重放，不能产生第二条消息');
      expect((r as PrecheckReplay).actualVersion, 3, reason: '重放应回报当前 headVersion，供上层直接复用结果');
    });

    test('同一 requestId 不同 payload 返回 requestConflict', () {
      final PrecheckResult r = precheckCommit(
        requestOf(payloadHash: 'hash-b'),
        PrecheckInputs(story: storyOf(), branch: branchOf(), existingRequestHash: 'hash-a'),
      );
      expect(r, isA<PrecheckBlock>(), reason: '同 id 不同内容说明客户端复用了 requestId，必须拒绝');
      expect((r as PrecheckBlock).code, PrecheckCode.requestConflict, reason: '错误码必须是 requestConflict');
    });
  });

  group('precheckCommit 内容校验', () {
    test('既没有消息也没有补丁时返回 nothingToCommit', () {
      final PrecheckResult r = precheckCommit(
        requestOf(messages: <Message>[]),
        PrecheckInputs(story: storyOf(), branch: branchOf()),
      );
      expect(r, isA<PrecheckBlock>(), reason: '空提交不能推进版本号');
      expect((r as PrecheckBlock).code, PrecheckCode.nothingToCommit, reason: '错误码必须是 nothingToCommit');
    });

    test('补丁校验出错时返回 patchInvalid 并带出 issues', () {
      final StatePatch bad = const StatePatch(
        ops: <PatchOp>[
          // hp 是数字，merge 一个对象进去属于类型冲突，validate 必须判为 error。
          PatchOp(kind: PatchKind.merge, path: 'hp', value: <String, Object?>{'x': 1}, evidence: '不该发生'),
        ],
      );
      final PrecheckResult r = precheckCommit(
        requestOf(patch: bad, state: StoryState(<String, Object?>{'hp': 1})),
        PrecheckInputs(story: storyOf(), branch: branchOf()),
      );
      expect(r, isA<PrecheckBlock>(), reason: '非法补丁必须在写库前被拦下');
      final PrecheckBlock b = r as PrecheckBlock;
      expect(b.code, PrecheckCode.patchInvalid, reason: '错误码必须是 patchInvalid');
      expect(b.issues, isNotEmpty, reason: '必须带出具体校验问题，便于 UI 展示');
      expect(b.issues.any((PatchIssue i) => i.code == 'type_conflict'), isTrue,
          reason: '问题列表应包含 type_conflict');
    });
  });

  group('precheckCommit 状态写开关', () {
    test('allowModelStateWrites=false 时模型补丁降级为提案，不落库', () {
      final PrecheckResult r = precheckCommit(
        requestOf(patch: patchSet(), allowModelStateWrites: false),
        PrecheckInputs(story: storyOf(), branch: branchOf()),
      );
      expect(r, isA<PrecheckPass>(), reason: '关闭模型写状态不应阻止回合本身完成');
      final PrecheckPass p = r as PrecheckPass;
      expect(p.applyPatch, isFalse, reason: '关闭写入后补丁只能作为提案，绝不能落库');
      expect(p.nextVersion, 4, reason: '回合仍要推进一个版本');
      expect(p.warnings.any((PatchIssue i) => i.code == 'writes_disabled'), isTrue,
          reason: '必须留下 writes_disabled 警告，说明补丁被降级');
    });

    test('confirm 模式下未经用户确认的模型补丁必须 block', () {
      final PrecheckResult r = precheckCommit(
        requestOf(patch: patchSet(), stateWriteMode: StateWriteMode.confirm),
        PrecheckInputs(story: storyOf(), branch: branchOf()),
      );
      expect(r, isA<PrecheckBlock>(), reason: '确认模式下未确认的补丁不能直接应用');
      expect((r as PrecheckBlock).code, PrecheckCode.patchNeedsConfirmation,
          reason: '错误码必须是 patchNeedsConfirmation');
    });

    test('confirm 模式下用户已确认的模型补丁可以应用', () {
      final PrecheckResult r = precheckCommit(
        requestOf(patch: patchSet(), stateWriteMode: StateWriteMode.confirm, userConfirmed: true),
        PrecheckInputs(story: storyOf(), branch: branchOf()),
      );
      expect(r, isA<PrecheckPass>(), reason: '用户确认后应放行');
      expect((r as PrecheckPass).applyPatch, isTrue, reason: '确认后补丁应真正落库');
    });

    test('用户自己提交的补丁不受模型写开关影响', () {
      final StatePatch userPatch = StatePatch(
        ops: const <PatchOp>[
          PatchOp(kind: PatchKind.set, path: 'scene.location', value: 'wharf'),
        ],
        source: PatchSource.user,
      );
      final PrecheckResult r = precheckCommit(
        requestOf(patch: userPatch, allowModelStateWrites: false),
        PrecheckInputs(story: storyOf(), branch: branchOf()),
      );
      expect(r, isA<PrecheckPass>(), reason: '用户手动改状态不应被模型开关拦截');
      expect((r as PrecheckPass).applyPatch, isTrue, reason: '用户补丁必须直接生效');
    });
  });

  group('precheckCommit 正常路径', () {
    test('纯消息提交得到 nextVersion = headVersion + 1 且不改状态', () {
      final PrecheckResult r = precheckCommit(
        requestOf(expectedVersion: 7),
        PrecheckInputs(story: storyOf(), branch: branchOf(headVersion: 7)),
      );
      expect(r, isA<PrecheckPass>(), reason: '合法提交必须放行');
      final PrecheckPass p = r as PrecheckPass;
      expect(p.nextVersion, 8, reason: '版本必须严格 +1，否则 CAS 会漂移');
      expect(p.applyPatch, isFalse, reason: '没有补丁时不应宣称应用了状态补丁');
      expect(p.warnings, isEmpty, reason: '干净提交不应产生警告');
    });

    test('带合法补丁的提交 applyPatch=true 且版本同样 +1', () {
      final PrecheckResult r = precheckCommit(
        requestOf(patch: patchSet()),
        PrecheckInputs(story: storyOf(), branch: branchOf(headVersion: 3)),
      );
      expect(r, isA<PrecheckPass>(), reason: '合法补丁应放行');
      final PrecheckPass p = r as PrecheckPass;
      expect(p.applyPatch, isTrue, reason: '合法补丁必须标记为已应用');
      expect(p.nextVersion, 4, reason: '有补丁时版本同样只 +1');
    });
  });
}
