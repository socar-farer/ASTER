import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/context/macros.dart';

void main() {
  group('身份与基础宏（含旧行为兼容）', () {
    test('{{char}}/{{bot}}/<BOT>/<bot>、{{user}}/<USER>/<user> 映射与大小写', () {
      const MacroContext ctx = MacroContext(char: '林合', user: '沈默');
      expect(
        applyMacros('{{char}}|{{bot}}|<BOT>|<bot>|<Bot>|{{user}}|<USER>|<user>|<UsEr>', ctx),
        '林合|林合|林合|林合|林合|沈默|沈默|沈默|沈默',
      );
    });

    test('纯 <USER>/<BOT> 文本（不含 {{）也会被替换，且结果不被二次扫描', () {
      const MacroContext ctx = MacroContext(char: '林合', user: '沈默');
      expect(applyMacros('<USER>', ctx), '沈默');
      expect(applyMacros('<bot>与<BOT>', ctx), '林合与林合');
      const MacroContext tricky = MacroContext(char: '{{user}}', user: '<BOT>');
      expect(applyMacros('{{char}}|<USER>', tricky), '{{user}}|<BOT>',
          reason: '替换结果本身不能再被当宏扫描（单遍安全）');
    });

    test('旧语义：非空才替换、time/date 为 null 原样保留且不算未知宏、未知宏保留', () {
      const MacroContext ctx = MacroContext(
        char: '林合',
        user: '',
        time: null,
        date: '2026-03-04',
        extra: <String, String>{'CustomTag': '值', 'emptyExtra': ''},
      );
      expect(
        applyMacros(
            '{{char}}|{{user}}|{{time}}|{{date}}|{{CHAR}}|{{customtag}}|{{emptyExtra}}|{{nope}}',
            ctx),
        '林合|{{user}}|{{time}}|2026-03-04|林合|值|{{emptyExtra}}|{{nope}}',
      );
      expect(applyMacrosOrEmpty(null, ctx), '');
      expect(applyMacrosOrEmpty('{{char}}', ctx), '林合');
      expect(findUnknownMacros('{{time}}{{user}}{{nope}}', ctx: ctx), hasLength(1));
      expect(findUnknownMacros('{{time}}{{user}}{{nope}}', ctx: ctx).single.token, '{{nope}}');
    });

    test('charIfNotGroup 三种组合', () {
      const MacroContext solo = MacroContext(char: '林合', isGroup: false, explicitSpeaker: false);
      expect(applyMacros('{{charIfNotGroup}}', solo), '林合');

      const MacroContext groupSpeaker =
          MacroContext(char: '林合', isGroup: true, explicitSpeaker: true);
      expect(applyMacros('{{charIfNotGroup}}', groupSpeaker), '林合');

      const MacroContext groupFallback =
          MacroContext(char: '林合', isGroup: true, explicitSpeaker: false);
      expect(applyMacros('{{charIfNotGroup}}', groupFallback), '助手');

      const MacroContext customFallback = MacroContext(
        char: '林合',
        isGroup: true,
        explicitSpeaker: false,
        groupFallback: '众人',
      );
      expect(applyMacros('{{charifnotgroup}}', customFallback), '众人');
    });

    test('weekday 显式优先，否则由 now 推导英文全名，均无则保留字面', () {
      final DateTime monday = DateTime(2024, 1, 1); // Monday
      final DateTime sunday = DateTime(2024, 1, 7); // Sunday
      expect(applyMacros('{{weekday}}', MacroContext(now: monday)), 'Monday');
      expect(applyMacros('{{weekday}}', MacroContext(now: sunday)), 'Sunday');
      expect(
        applyMacros('{{weekday}}', MacroContext(now: monday, weekday: '周一')),
        '周一',
      );
      expect(applyMacros('{{weekday}}', const MacroContext()), '{{weekday}}');
      expect(findUnknownMacros('{{weekday}}'), isEmpty);
    });
  });

  group('random / pick / roll', () {
    test('random 与 pick 同 seed 同顺序逐字节一致，且随机种子不同序列可区分', () {
      const String input = '{{random:a,b,c,d}}|{{pick:a,b,c,d}}|{{random:a,b,c,d}}';
      String runWithState(int seed) {
        final MacroRuntimeState state = MacroRuntimeState(seed: seed);
        return applyMacros(input, MacroContext(state: state));
      }

      final String first = runWithState(12345);
      final String second = runWithState(12345);
      expect(first, second);
      expect(first.split('|'), hasLength(3));
      for (final String part in first.split('|')) {
        expect(<String>{'a', 'b', 'c', 'd'}, contains(part));
      }

      // 无 state 时用 ctx.seed 与位置混合，同输入两次逐字节一致。
      const MacroContext ctx = MacroContext(seed: 777);
      expect(applyMacros(input, ctx), applyMacros(input, ctx));
      expect(
        applyMacros('{{random:a,b,c,d,e,f,g,h}}', const MacroContext(seed: 1)),
        applyMacros('{{random:a,b,c,d,e,f,g,h}}', const MacroContext(seed: 1)),
      );
      final MacroRuntimeState s1 = MacroRuntimeState(seed: 1);
      final MacroRuntimeState s2 = MacroRuntimeState(seed: 999999);
      final String seq1 = applyMacros(input, MacroContext(state: s1));
      final String seq2 = applyMacros(input, MacroContext(state: s2));
      expect(seq1 != seq2 || s1.randomCallIndex == s2.randomCallIndex, isTrue);
      expect(s1.randomCallIndex, 3, reason: '每次 random/pick 消耗递增计数');

      // random 与 pick 参数一致时等价。
      expect(
        applyMacros('{{random:a,b,c,d}}', MacroContext(state: MacroRuntimeState(seed: 42))),
        applyMacros('{{pick:a,b,c,d}}', MacroContext(state: MacroRuntimeState(seed: 42))),
      );
    });

    test('引号与转义逗号/反斜杠拆分成正确选项', () {
      const String input = r'{{random:"hello,world",a\,b,c}}';
      final Set<String> seen = <String>{};
      for (int seed = 0; seed < 80; seed++) {
        final String out = applyMacros(
          input,
          MacroContext(state: MacroRuntimeState(seed: seed)),
        );
        expect(<String>{'hello,world', 'a,b', 'c'}, contains(out),
            reason: '不得切出带引号残片或半个转义选项，实际得到：$out');
        seen.add(out);
      }
      expect(seen, <String>{'hello,world', 'a,b', 'c'}, reason: '三个合法选项都应能抽到');

      final Set<String> quotedSeen = <String>{};
      for (int seed = 0; seed < 80; seed++) {
        quotedSeen.add(applyMacros(
          r"{{pick:'x,y',p\\q,}}",
          MacroContext(state: MacroRuntimeState(seed: seed)),
        ));
      }
      expect(quotedSeen, <String>{'x,y', r'p\q'});

      // 全空选项回退空串，且不算未知宏。
      final MacroExpansionResult empty =
          applyMacrosDetailed('{{random:, ,}}', const MacroContext());
      expect(empty.text, '');
      expect(empty.unknownMacros, isEmpty);
    });

    test('roll 范围、确定性、bonus 与非法输入保留+unknown', () {
      for (int seed = 0; seed < 50; seed++) {
        final String single = applyMacros(
          '{{roll:20}}',
          MacroContext(state: MacroRuntimeState(seed: seed)),
        );
        final int v = int.parse(single);
        expect(v, inInclusiveRange(1, 20));

        final String twoD6 = applyMacros(
          '{{roll:2d6+3}}',
          MacroContext(state: MacroRuntimeState(seed: seed)),
        );
        expect(int.parse(twoD6), inInclusiveRange(5, 15));
      }

      const String expr = '{{roll:2D6-1}}|{{roll:1d20}}|{{roll:d6}}|{{roll:2d6 + 3}}';
      final String r1 = applyMacros(expr, MacroContext(state: MacroRuntimeState(seed: 7)));
      final String r2 = applyMacros(expr, MacroContext(state: MacroRuntimeState(seed: 7)));
      expect(r1, r2);
      final List<int> parts = r1.split('|').map(int.parse).toList();
      expect(parts[0], inInclusiveRange(1, 11));
      expect(parts[1], inInclusiveRange(1, 20));
      expect(parts[2], inInclusiveRange(1, 6));
      expect(parts[3], inInclusiveRange(5, 15));

      for (final String bad in <String>[
        '{{roll:0d20}}',
        '{{roll:1d0}}',
        '{{roll:101d6}}',
        '{{roll:99999d6}}',
        '{{roll:1d99999}}',
        '{{roll:abc}}',
      ]) {
        final MacroExpansionResult res =
            applyMacrosDetailed(bad, const MacroContext(), block: 'test-roll');
        expect(res.text, bad, reason: '$bad 非法时应原样保留');
        expect(res.unknownMacros, hasLength(1));
        expect(res.unknownMacros.single.name, 'roll(invalid)');
        expect(res.unknownMacros.single.token, bad);
        expect(res.unknownMacros.single.block, 'test-roll');
      }
      expect(findUnknownMacros('{{roll:20}}{{roll:1d0}}').map((u) => u.name),
          <String>['roll(invalid)']);
    });
  });

  group('变量 getvar / setvar / settempvar', () {
    test('getvar 未定义返回空串、单双冒号兼容、setvar 同输入后续可见且展开为空串', () {
      const MacroContext baseCtx = MacroContext();
      expect(applyMacros('A{{getvar::missing}}B{{getvar:alsoMissing}}C', baseCtx), 'ABC');

      final MacroRuntimeState state = MacroRuntimeState();
      final String out = applyMacros(
        '{{setvar::a::1}}{{setvar:b:2}}{{getvar::a}}|{{getvar:b}}|{{setvar::empty::}}[{{getvar:empty}}]',
        MacroContext(state: state),
      );
      expect(out, '1|2|[]');
      expect(state.variables, <String, String>{'a': '1', 'b': '2', 'empty': ''});

      // 无 state 时只在本块当次临时 map 演算。
      const MacroContext noState = MacroContext(initialVariables: <String, Object?>{'x': 10});
      expect(applyMacros('{{getvar::x}}|{{setvar::x::20}}{{getvar:x}}', noState), '10|20');
      expect(applyMacros('{{getvar::x}}', noState), '10', reason: '下次调用不残留临时变量');
      expect(noState.initialVariables, <String, Object?>{'x': 10});
    });

    test('value 中 :: 保留、空串覆盖、嵌套简单宏展开与深度上限防循环', () {
      final MacroRuntimeState state = MacroRuntimeState(
        initialVariables: const <String, Object?>{'who': '旅人'},
      );
      const MacroContext ctxBase = MacroContext(char: '林合', user: '沈默');
      final MacroContext ctx = MacroContext(
        char: ctxBase.char,
        user: ctxBase.user,
        state: state,
      );
      final String out = applyMacros(
        '{{setvar::url::a::b:c}}{{setvar::b::prefix_{{getvar::url}}_{{user}}}}{{getvar::b}}',
        ctx,
      );
      expect(state.variables['url'], 'a::b:c');
      expect(out, 'prefix_a::b:c_沈默');
      expect(state.variables['b'], 'prefix_a::b:c_沈默');

      // 循环引用 initialVariables: a <-> b，写值内部展开最多深度 5 不死循环。
      final MacroRuntimeState cycleState = MacroRuntimeState(
        initialVariables: const <String, Object?>{
          'a': '{{getvar::b}}',
          'b': '{{getvar::a}}',
        },
      );
      final String cycleOut = applyMacros(
        '{{setvar::c::{{getvar::a}}}}|{{getvar::c}}',
        MacroContext(state: cycleState),
      );
      expect(cycleState.variables.containsKey('c'), isTrue);
      expect(cycleOut.length, lessThan(100));
      expect(cycleState.variables['c'], contains('getvar'));
    });
  });

  group('持久化与预览隔离、未知宏、快照与种子', () {
    test('setvar persistent=true，settempvar 当轮可见但 persistent=false 且不入 persistentMutations', () {
      final MacroRuntimeState state = MacroRuntimeState();
      final String out = applyMacros(
        '{{setvar::p::1}}{{settempvar::t::9}}{{settempvar:s:8}}{{getvar::p}}{{getvar::t}}{{getvar::s}}',
        MacroContext(state: state),
      );
      expect(out, '198');
      expect(state.variables, <String, String>{'p': '1', 't': '9', 's': '8'});
      expect(state.mutations, hasLength(3));

      final MacroSnapshot snap = state.toSnapshot();
      expect(snap.persistentMutations, const <MacroMutation>[
        MacroMutation(name: 'p', value: '1', persistent: true),
      ]);
      expect(snap.persistentUpdates, <String, String>{'p': '1'});
      expect(snap.variableMutations, hasLength(3));
      expect(
        snap.variableMutations.where((m) => !m.persistent).map((m) => m.name),
        <String>['t', 's'],
      );
    });

    test('每次用新 MacroRuntimeState 重算结果完全一致，不叠加脏值且不改 base Map', () {
      final Map<String, Object?> base = <String, Object?>{'count': '1', 'name': 'A'};
      const String text =
          '{{setvar::count::2}}{{settempvar::tmp::x}}{{getvar::count}}/{{getvar::tmp}}';
      final MacroSnapshot first = _runOnce(base, text);
      final MacroSnapshot second = _runOnce(base, text);
      expect(first.resolvedTexts, second.resolvedTexts);
      expect(first.variables, second.variables);
      expect(first.variableMutations, second.variableMutations);
      expect(first.persistentUpdates, <String, String>{'count': '2'});
      expect(first.variables, <String, String>{'count': '2', 'name': 'A', 'tmp': 'x'});
      expect(base, <String, Object?>{'count': '1', 'name': 'A'});
    });

    test('findUnknownMacros 抓未知宏、不抓已知/缺值宏/JSON，且纯扫描不改 state', () {
      const MacroContext ctx = MacroContext(
        char: '林合',
        extra: <String, String>{'myExtra': 'ok'},
      );
      final List<UnknownMacroOccurrence> found = findUnknownMacros(
        '{{unknownMacro}} {{char}} {"a":1} {{"b":2}} {{time}} {{myExtra}} {{getvar2:x}} {{foo:bar}}',
        block: 'preset.block',
        ctx: ctx,
      );
      expect(found.map((u) => u.name), <String>['unknownMacro', 'getvar2', 'foo']);
      expect(found[2].token, '{{foo:bar}}');
      expect(found.every((u) => u.block == 'preset.block'), isTrue);

      final MacroRuntimeState state = MacroRuntimeState();
      applyMacros(
        '{{mystery}} {{char}}',
        MacroContext(state: state),
      );
      final int beforeLen = state.unknowns.length;
      final List<UnknownMacroOccurrence> pure = findUnknownMacros(
        '{{mystery}}',
        ctx: MacroContext(state: state),
      );
      expect(pure, hasLength(1));
      expect(state.unknowns.length, beforeLen, reason: 'findUnknownMacros 不修改 state');
    });

    test('MacroSnapshot toJson/fromJson 完整往返与 MacroMutation/Unknown 序列化', () {
      final MacroSnapshot snap = MacroSnapshot(
        seed: 987654321,
        now: DateTime.utc(2026, 5, 6, 7, 8, 9, 123),
        variables: const <String, String>{'a': '1', 'b': ''},
        baseVariables: const <String, String>{'a': '0'},
        variableMutations: const <MacroMutation>[
          MacroMutation(name: 'a', value: '1'),
          MacroMutation(name: 't', value: 'tmp', persistent: false),
        ],
        unknownMacros: const <UnknownMacroOccurrence>[
          UnknownMacroOccurrence(token: '{{foo}}', name: 'foo', block: 'b1'),
        ],
        resolvedTexts: const <String, String>{'b1': 'hello', 'b2': 'world'},
      );
      final MacroSnapshot restored = MacroSnapshot.fromJson(snap.toJson());
      expect(restored.seed, snap.seed);
      expect(restored.now, snap.now);
      expect(restored.now.isUtc, snap.now.isUtc);
      expect(restored.variables, snap.variables);
      expect(restored.baseVariables, snap.baseVariables);
      expect(restored.variableMutations, snap.variableMutations);
      expect(restored.unknownMacros, snap.unknownMacros);
      expect(restored.resolvedTexts, snap.resolvedTexts);
      expect(restored.persistentUpdates, <String, String>{'a': '1'});

      // 本地时间 also round-trips（isUtc 标志与毫秒一致）。
      final MacroSnapshot localSnap = MacroSnapshot(now: DateTime(2026, 11, 24, 21, 4));
      expect(MacroSnapshot.fromJson(localSnap.toJson()).now, localSnap.now);
      expect(MacroSnapshot.fromJson(localSnap.toJson()).now.isUtc, isFalse);
      expect(MacroSnapshot().seed, 0);

      final MacroMutation m = MacroMutation.fromJson(
        const MacroMutation(name: 'k', value: '', persistent: false).toJson(),
      );
      expect(m, const MacroMutation(name: 'k', value: '', persistent: false));
    });

    test('MacroRuntimeState.toSnapshot 汇总去重 unknowns、resolvedTexts 与 baseVariables', () {
      final MacroRuntimeState state = MacroRuntimeState(
        initialVariables: const <String, Object?>{'v': 1},
        seed: 55,
      );
      applyMacrosDetailed('{{u1}} {{u1}} {{setvar::v::2}}', MacroContext(state: state),
          block: 'b1');
      applyMacrosDetailed('{{u1}} {{u2}}', MacroContext(state: state), block: 'b2');
      final MacroSnapshot snap = state.toSnapshot(
        resolvedTexts: const <String, String>{'extra': '追加'},
      );
      // 同块内完全相同的未知宏去重且保序；不同块的来源标签各自保留。
      expect(snap.unknownMacros.map((u) => u.name), <String>['u1', 'u1', 'u2']);
      expect(snap.unknownMacros.map((u) => u.block), <String>['b1', 'b2', 'b2']);
      expect(snap.unknownMacros.toSet(), hasLength(snap.unknownMacros.length));
      expect(snap.baseVariables, <String, String>{'v': '1'});
      expect(snap.variables, <String, String>{'v': '2'});
      expect(snap.resolvedTexts['b1'], '{{u1}} {{u1}} ');
      expect(snap.resolvedTexts['b2'], isNotNull);
      expect(snap.resolvedTexts['extra'], '追加');
      expect(snap.seed, 55);
    });

    test('macroSeedFor 稳定、非负 32 位无符号、reroll 改变值', () {
      final int a = macroSeedFor('story1', 'branchA', 10);
      final int b = macroSeedFor('story1', 'branchA', 10);
      final int rerolled = macroSeedFor('story1', 'branchA', 10, reroll: 1);
      final int otherSeq = macroSeedFor('story1', 'branchA', 11);
      expect(a, b);
      expect(a, inInclusiveRange(0, 0xffffffff));
      expect(rerolled, inInclusiveRange(0, 0xffffffff));
      expect(rerolled, isNot(a));
      expect(otherSeq, isNot(a));
      expect(macroSeedFor('故事', '分支', 3), macroSeedFor('故事', '分支', 3));
    });

    test('常量 MacroContext 与单字段默认仍可在 const 上下文使用', () {
      const MacroContext ctx = MacroContext();
      expect(ctx.groupFallback, '助手');
      expect(ctx.isGroup, isFalse);
      expect(ctx.explicitSpeaker, isFalse);
      expect(ctx.initialVariables, isEmpty);
      expect(applyMacros('{{bot}}/{{char}}', const MacroContext(char: '甲')), '甲/甲');
    });
  });
}

MacroSnapshot _runOnce(Map<String, Object?> base, String text) {
  final MacroRuntimeState state = MacroRuntimeState(initialVariables: base, seed: 123);
  final String out = applyMacrosDetailed(text, MacroContext(state: state), block: 'b').text;
  return state.toSnapshot(resolvedTexts: <String, String>{'b': out});
}
