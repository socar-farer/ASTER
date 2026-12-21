// 保护不变式：状态补丁是"候选变更"，必须先在当前状态下校验（路径、锁、类型、
// 大小、过期修订），只有校验无 error 才能 apply；apply 后 revision 单调 +1 且树
// 规范化（键排序），保证快照哈希与 diff 稳定。
import 'package:test/test.dart';

import 'package:aster_rp/core/domain/state_patch.dart';
import 'package:aster_rp/core/domain/story_state.dart';

final PatchEngine engine = const PatchEngine();

StoryState stateWith(Object? root, {int revision = 0}) =>
    StoryState(root is Map<String, Object?> ? root : <String, Object?>{}, revision: revision);

PatchOp set(String path, Object? value) => PatchOp(kind: PatchKind.set, path: path, value: value);

StatePatch patchOf(List<PatchOp> ops, {int? baseRevision}) =>
    StatePatch(ops: ops, baseRevision: baseRevision);

List<String> codes(PatchValidation v) => v.issues.map((PatchIssue i) => i.code).toList();

void main() {
  group('PatchEngine.validate', () {
    test('空补丁是合法结果：不产生任何 issue，也不算失败', () {
      final PatchValidation v = engine.validate(stateWith(<String, Object?>{}), StatePatch.none);
      expect(v.ok, isTrue, reason: '没有 op 的补丁不应是 error');
      expect(v.issues, isEmpty,
          reason: '这一轮模型没有事实变更属于正常结果，不应在 UI 里制造警告噪音');
    });

    test('ops 数超过 maxOps 报 too_many_ops', () {
      const PatchEngine small = PatchEngine(maxOps: 2);
      final StatePatch p = patchOf(<PatchOp>[set('a', 1), set('b', 2), set('c', 3)]);
      final PatchValidation v = small.validate(stateWith(<String, Object?>{}), p);
      expect(v.ok, isFalse, reason: '超过上限的补丁必须被拒绝');
      expect(codes(v), contains('too_many_ops'), reason: '应给出 too_many_ops 定位问题');
    });

    test('非法 path 报 invalid_path（error）', () {
      final PatchValidation v =
          engine.validate(stateWith(<String, Object?>{}), patchOf(<PatchOp>[set('a//b', 1)]));
      expect(v.ok, isFalse, reason: '空段路径不合法，必须拒绝');
      expect(codes(v), contains('invalid_path'), reason: '应给出 invalid_path');
    });

    test('锁定路径与其祖先都被 refused（locked_fact）', () {
      // 内部规范分隔符是 '.'（kPathSeparator）；锁 hero.alive 时：
      // 写入 hero.alive.misread（后代）与 hero（祖先）都必须被拒绝。
      final LockedFacts locked = const LockedFacts.none().plus('hero.alive', '死亡事实不可回滚');
      final StoryState s = stateWith(<String, Object?>{
        'hero': <String, Object?>{'alive': true},
      });
      final PatchValidation under = engine.validate(
        s,
        patchOf(<PatchOp>[set('hero.alive.misread', true)]),
        locked: locked,
      );
      expect(codes(under), contains('locked_fact'), reason: '锁路径的子路径不能被改');
      final PatchValidation ancestor = engine.validate(
        s,
        patchOf(<PatchOp>[
          const PatchOp(
            kind: PatchKind.merge,
            path: 'hero',
            value: <String, Object?>{'alive': false},
          ),
        ]),
        locked: locked,
      );
      expect(codes(ancestor), contains('locked_fact'), reason: '改写锁路径的祖先会连带改锁，必须拒绝');
    });

    test('入站斜杠路径与点号路径等价，锁依然生效', () {
      final LockedFacts locked = const LockedFacts.none().plus('hero.alive', '死亡事实不可回滚');
      final StoryState s = stateWith(<String, Object?>{
        'hero': <String, Object?>{'alive': true},
      });
      // 模型常写 scene/weather 这种斜杠路径，规范化后必须和点号路径指向同一个叶子。
      final PatchValidation v = engine.validate(
        s,
        patchOf(<PatchOp>[set('hero/alive/misread', true)]),
        locked: locked,
      );
      expect(codes(v), contains('locked_fact'),
          reason: '斜杠写法只是入站容忍，规范化后不能绕过锁');
    });

    test('同一 path 重复写入在非 increment 时只给 duplicate_path 警告', () {
      final PatchValidation v = engine.validate(
        stateWith(<String, Object?>{'hp': 1}),
        patchOf(<PatchOp>[
          const PatchOp(kind: PatchKind.increment, path: 'hp', value: 1),
          const PatchOp(kind: PatchKind.increment, path: 'hp', value: 1),
        ]),
      );
      expect(v.ok, isTrue, reason: 'increment 重复是合法的叠加');
      expect(codes(v), isNot(contains('duplicate_path')), reason: 'increment 不应触发重复警告');

      final PatchValidation dup = engine.validate(
        stateWith(<String, Object?>{'hp': 1}),
        patchOf(<PatchOp>[set('hp', 2), set('hp', 3)]),
      );
      expect(dup.ok, isTrue, reason: '重复 set 是警告而不是错误');
      expect(codes(dup), contains('duplicate_path'), reason: '重复 set 应提示后者胜出');
    });

    test('值过大只给 large_value 警告（防止散文漏进状态）', () {
      const PatchEngine tight = PatchEngine(maxValueBytes: 16);
      final PatchValidation v = tight.validate(
        stateWith(<String, Object?>{}),
        patchOf(<PatchOp>[set('note', 'x' * 100)]),
      );
      expect(v.ok, isTrue, reason: '大值只是可疑，不应阻断提交');
      expect(codes(v), contains('large_value'), reason: '应在 issues 中提示 large_value');
    });

    test('baseRevision 过期报 stale_base_revision', () {
      final PatchValidation v = engine.validate(
        stateWith(<String, Object?>{'hp': 1}, revision: 7),
        patchOf(<PatchOp>[set('hp', 2)], baseRevision: 3),
      );
      expect(v.ok, isTrue, reason: '过期修订只是警告，冲突由 CAS 兜底');
      expect(codes(v), contains('stale_base_revision'), reason: '应提示补丁基于旧 revision');
    });

    test('merge 打到标量、append 打到非列表、increment 打到字符串都报 type_conflict', () {
      final StoryState s = stateWith(<String, Object?>{
        'scalar': 1,
        'text': 'abc',
      });
      expect(
        codes(engine.validate(s, patchOf(<PatchOp>[
          const PatchOp(kind: PatchKind.merge, path: 'scalar', value: <String, Object?>{'a': 1}),
        ]))),
        contains('type_conflict'),
        reason: 'merge 目标必须是对象',
      );
      expect(
        codes(engine.validate(s, patchOf(<PatchOp>[
          const PatchOp(kind: PatchKind.append, path: 'scalar', value: 1),
        ]))),
        contains('type_conflict'),
        reason: 'append 目标必须是列表',
      );
      expect(
        codes(engine.validate(s, patchOf(<PatchOp>[
          const PatchOp(kind: PatchKind.increment, path: 'text', value: 1),
        ]))),
        contains('type_conflict'),
        reason: 'increment 目标必须是数字',
      );
    });

    test('模型 op 缺 evidence 默认警告，requireEvidence 时升级为 error', () {
      final StatePatch p = patchOf(<PatchOp>[set('a', 1)]);
      expect(
        codes(engine.validate(stateWith(<String, Object?>{}), p)),
        contains('missing_evidence'),
        reason: '模型改动应引用原文依据',
      );
      const PatchEngine strict = PatchEngine(requireEvidence: true);
      final PatchValidation v = strict.validate(stateWith(<String, Object?>{}), p);
      expect(v.ok, isFalse, reason: 'requireEvidence 下无依据必须拒绝');
    });

    test('evidence 在 prose 中找不到时给 evidence_unverified 警告', () {
      final PatchValidation v = engine.validate(
        stateWith(<String, Object?>{}),
        patchOf(<PatchOp>[
          PatchOp(kind: PatchKind.set, path: 'a', value: 1, evidence: '她倒下了'),
        ]),
        prose: '她仍然站着，望着门口。',
      );
      expect(v.ok, isTrue, reason: '证据不匹配只是可疑，不应阻断');
      expect(codes(v), contains('evidence_unverified'), reason: '应提示证据无法在正文中验证');
    });
  });

  group('PatchEngine.apply', () {
    test('set/merge/remove/increment 与列表下标语义', () {
      final PatchEngine e = const PatchEngine();
      final StoryState s = stateWith(<String, Object?>{
        'hp': 10,
        'hero': <String, Object?>{'name': 'A'},
        'tags': <Object?>['a', 'b'],
        'gone': 1,
        'list': <Object?>[1, 2],
      });
      final StoryState out = e.apply(
        s,
        patchOf(<PatchOp>[
          set('hp', 20),
          const PatchOp(kind: PatchKind.merge, path: 'hero', value: <String, Object?>{'title': 'B'}),
          const PatchOp(kind: PatchKind.remove, path: 'gone'),
          const PatchOp(kind: PatchKind.increment, path: 'hp', value: 5),
          set('list/1', 9),
        ]),
      );
      expect(out.read('hp'), 25, reason: 'set 后再 increment 应得到 25');
      expect(out.readMap('hero')['name'], 'A', reason: 'merge 必须保留原有键');
      expect(out.readMap('hero')['title'], 'B', reason: 'merge 必须写入新键');
      expect(out.has('gone'), isFalse, reason: 'remove 后路径必须消失');
      expect(out.read('list/1'), 9, reason: '列表下标路径应能定位并写入');
    });

    test('append 追加到已存在列表、appendUnique 幂等且都推进 revision', () {
      final PatchEngine e = const PatchEngine();
      final StoryState s = stateWith(<String, Object?>{
        'flags': <String, Object?>{
          'events': <Object?>['rain'],
        },
      });

      final StoryState appended = e.apply(
        s,
        patchOf(<PatchOp>[
          const PatchOp(kind: PatchKind.append, path: 'flags.events', value: 'bell'),
        ]),
      );
      expect(appended.readList('flags.events'), <Object?>['rain', 'bell'],
          reason: 'append 必须能向已存在的列表追加，而不是抛定长列表错误');
      expect(appended.revision, s.revision + 1, reason: 'append 成功也应推进 revision');

      final StoryState deduped = e.apply(
        appended,
        patchOf(<PatchOp>[
          const PatchOp(kind: PatchKind.appendUnique, path: 'flags.events', value: 'rain'),
        ]),
      );
      expect(deduped.readList('flags.events'), <Object?>['rain', 'bell'],
          reason: 'appendUnique 对已存在的值必须幂等，不能重复插入');
      expect(deduped.revision, appended.revision + 1,
          reason: '即使内容没变，一条成功应用的补丁仍需推进 revision（调用方依赖它做 CAS）');
    });

    test('apply 后 revision 加一且根对象键排序（canonical）', () {
      final StoryState s = stateWith(<String, Object?>{
        'zebra': 1,
        'apple': <String, Object?>{'y': 1, 'x': 2},
      });
      final StoryState out = engine.apply(s, patchOf(<PatchOp>[set('mango', true)]));
      expect(out.revision, 1, reason: '一次提交后 revision 必须 +1');
      expect(out.root.keys.toList(), <String>['apple', 'mango', 'zebra'],
          reason: '规范化必须按键排序，否则哈希与 diff 不稳定');
      expect((out.root['apple']! as Map<String, Object?>).keys.toList(), <String>['x', 'y'],
          reason: '嵌套对象的键也必须排序');
    });

    test('空补丁不改 revision', () {
      final StoryState s = stateWith(<String, Object?>{'a': 1}, revision: 4);
      final StoryState out = engine.apply(s, StatePatch.none);
      expect(out.revision, 4, reason: '没有 op 不应推进 revision');
      expect(identical(out, s), isTrue, reason: '空补丁应原样返回同一个状态对象');
    });

    test('apply 对非法 path 抛 StateError（防御校验被绕过）', () {
      final StoryState s = stateWith(<String, Object?>{});
      expect(
        () => engine.apply(s, patchOf(<PatchOp>[set('a//b', 1)])),
        throwsA(isA<StateError>()),
        reason: '未校验的非法路径必须在写入前抛错，而不是静默写坏状态',
      );
    });

    test('列表下标越界时抛 StateError', () {
      final StoryState s = stateWith(<String, Object?>{
        'list': <Object?>[1],
      });
      expect(
        () => engine.apply(s, patchOf(<PatchOp>[set('list/5', 1)])),
        throwsA(isA<StateError>()),
        reason: '越界下标不能被静默扩展成空对象',
      );
    });
  });

  group('PatchEngine.diff', () {
    test('diff 输出按键排序，覆盖新增/修改/删除', () {
      final StoryState before = stateWith(<String, Object?>{
        'a': 1,
        'b': 2,
        'c': 3,
      });
      final StoryState after = stateWith(<String, Object?>{
        'a': 1,
        'b': 20,
        'd': 4,
      });
      final List<PatchOp> ops = engine.diff(before, after);
      expect(ops.map((PatchOp o) => o.path).toList(), <String>['b', 'c', 'd'],
          reason: 'diff 应按路径排序并只输出真正变化的叶子');
      expect(ops.first.kind, PatchKind.set, reason: 'b 被改写应为 set');
      expect(ops[1].kind, PatchKind.remove, reason: 'c 消失应为 remove');
    });
  });

  group('StatePatch.parseModelBlock 路径规范化', () {
    test('set 简写与 ops 数组写法指向同一叶子（点号 / 斜杠都接受）', () {
      final StatePatch shorthand =
          StatePatch.parseModelBlock('{"set":{"scene.weather":"大雨"}}');
      final StatePatch explicitOps = StatePatch.parseModelBlock(
        '{"ops":[{"kind":"set","path":"scene/weather","value":"大雨"}]}',
      );

      expect(shorthand.ops.length, 1, reason: 'set 简写应解析出一条 op');
      expect(explicitOps.ops.length, 1, reason: 'ops 数组应解析出一条 op');
      expect(shorthand.ops.single.path, explicitOps.ops.single.path,
          reason: '两种写法必须落到同一个规范路径，否则同一个补丁会写两个不同的叶子');
      expect(shorthand.ops.single.path, 'scene.weather',
          reason: '内部规范路径使用点号分隔符');
      expect(shorthand.ops.single.kind, PatchKind.set, reason: 'set 简写应映射为 PatchKind.set');
      expect(shorthand.ops.single.value, '大雨', reason: '值必须原样保留');
      expect(engine.apply(stateWith(<String, Object?>{'scene': <String, Object?>{}}), shorthand)
          .readString('scene.weather'), '大雨',
          reason: '点号写法必须真正写到 scene.weather 这个叶子');
      expect(engine.apply(stateWith(<String, Object?>{'scene': <String, Object?>{}}), explicitOps)
          .readString('scene.weather'), '大雨',
          reason: '斜杠写法规范化后必须写到同一个叶子');
    });

    test('空文本 / 非对象内容返回空补丁', () {
      expect(StatePatch.parseModelBlock(null).isEmpty, isTrue, reason: 'null 应是空补丁');
      expect(StatePatch.parseModelBlock('   ').isEmpty, isTrue, reason: '空白应是空补丁');
      expect(StatePatch.parseModelBlock('[1,2]').isEmpty, isTrue,
          reason: '顶层不是对象时不应凭空构造 op');
    });
  });
}
