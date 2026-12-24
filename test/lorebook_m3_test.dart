// M3 P-05 世界书高级规则与触发/匹配纯逻辑、导入导出映射与编辑 UI 验收测试。
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/context/lorebook.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/worlds_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/tavern/world_info.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/lore_editor.dart';
import 'package:aster_rp/l10n/strings.dart';

final DateTime _t0 = DateTime.utc(2026, 12, 24, 10);

LoreEntry _entry(
  String id, {
  List<String> keys = const <String>['Ann'],
  List<String> secondaryKeys = const <String>[],
  String content = '内容',
  bool enabled = true,
  bool constant = false,
  bool caseSensitive = false,
  bool matchWholeWords = false,
  bool useRegex = false,
  bool selective = true,
  int selectiveLogic = 0,
  int probability = 100,
  int priority = 3,
  int insertionOrder = 100,
  String position = kLorePosAfterChar,
  int depth = 4,
  bool recursive = false,
  String injectionRole = 'system',
  bool budgetProtected = false,
}) =>
    LoreEntry(
      id: id,
      worldId: 'w1',
      title: '词条$id',
      content: content,
      keys: keys,
      secondaryKeys: secondaryKeys,
      enabled: enabled,
      constant: constant,
      caseSensitive: caseSensitive,
      matchWholeWords: matchWholeWords,
      useRegex: useRegex,
      selective: selective,
      selectiveLogic: selectiveLogic,
      probability: probability,
      priority: priority,
      insertionOrder: insertionOrder,
      position: position,
      depth: depth,
      recursive: recursive,
      injectionRole: injectionRole,
      budgetProtected: budgetProtected,
    );

LoreScanResult _scan(
  List<LoreEntry> entries,
  String input, {
  List<Message> recent = const <Message>[],
  int maxDepth = 3,
  int scanDepth = 4,
  int? seedSeq,
  Set<String> ignoreProbabilityIds = const <String>{},
  bool ignoreAllProbability = false,
}) =>
    scanLore(
      entries: entries,
      recent: recent,
      playerInput: input,
      maxDepth: maxDepth,
      scanDepth: scanDepth,
      seedSeq: seedSeq,
      ignoreProbabilityIds: ignoreProbabilityIds,
      ignoreAllProbability: ignoreAllProbability,
    );

void main() {
  group('selectiveLogic 四模式真值表与边界', () {
    // 主键固定命中 'Ann'；次级两个 key：night、rain。
    const Map<int, List<bool>> expected = <int, List<bool>>{
      // 顺序：[both, nightOnly, rainOnly, neither]
      0: <bool>[true, true, true, false], // AND_ANY = 0
      1: <bool>[false, true, true, true], // NOT_ALL = 1
      2: <bool>[false, false, false, true], // NOT_ANY = 2
      3: <bool>[true, false, false, false], // AND_ALL = 3
    };
    const List<String> inputs = <String>[
      'Ann night rain',
      'Ann night',
      'Ann rain',
      'Ann alone',
    ];

    for (final int logic in <int>[0, 1, 2, 3]) {
      test('selectiveLogic=$logic 组合正反例与 secondary_logic_miss 原因', () {
        for (int i = 0; i < inputs.length; i++) {
          final LoreScanResult r = _scan(
            <LoreEntry>[
              _entry('s', secondaryKeys: const <String>['night', 'rain'], selectiveLogic: logic),
            ],
            inputs[i],
          );
          final bool want = expected[logic]![i];
          expect(r.selected.length, want ? 1 : 0,
              reason: 'logic=$logic input="${inputs[i]}" 期望 $want');
          if (want) {
            expect(r.skipped, isEmpty);
          } else {
            expect(r.skipped.single.reason, 'secondary_logic_miss',
                reason: '主键命中但次级未过不能报 keyword_miss');
            expect(r.skipped.single.detail, isNotNull);
            expect(r.skippedWithReason('keyword_miss'), isEmpty);
          }
        }
      });

      test('selectiveLogic=$logic 在 secondaryKeys 为空时不拦截主命中', () {
        final LoreScanResult hit = _scan(
          <LoreEntry>[
            _entry('s', secondaryKeys: const <String>[], selective: true, selectiveLogic: logic),
          ],
          'Ann',
        );
        expect(hit.selected, hasLength(1));
        final LoreScanResult miss = _scan(
          <LoreEntry>[
            _entry('s', secondaryKeys: const <String>[], selective: true, selectiveLogic: logic),
          ],
          'nobody here',
        );
        expect(miss.selected, isEmpty);
        expect(miss.skipped.single.reason, 'keyword_miss');
      });
    }

    test('单个 secondary 命中时 NOT_ALL 为 false（ST 语义）', () {
      final LoreEntry e = _entry(
        'single',
        secondaryKeys: const <String>['night'],
        selectiveLogic: 1,
      );
      expect(_scan(<LoreEntry>[e], 'Ann night').selected, isEmpty);
      expect(_scan(<LoreEntry>[e], 'Ann day').selected, hasLength(1));
    });

    test('selective=false 时忽略非空次级 key', () {
      for (final int logic in <int>[0, 1, 2, 3]) {
        final LoreScanResult r = _scan(
          <LoreEntry>[
            _entry('s',
                secondaryKeys: const <String>['missing'], selective: false, selectiveLogic: logic),
          ],
          'Ann',
        );
        expect(r.selected, hasLength(1), reason: 'selective=false logic=$logic');
      }
    });

    test('递归扩散轮同样遵守 selectiveLogic 与 maxDepth 上限', () {
      final List<LoreEntry> entries = <LoreEntry>[
        _entry('r1', keys: const <String>['tokA'], content: 'tokB night', recursive: true),
        // 递归补充 'tokB night' 后，主键 tokB + 次级 AND_ALL(night, tokB) 才能过。
        _entry('r2',
            keys: const <String>['tokB'],
            secondaryKeys: const <String>['night'],
            selectiveLogic: 0,
            content: 'tokC'),
        _entry('r3',
            keys: const <String>['tokC'],
            secondaryKeys: const <String>['forbidden'],
            selectiveLogic: 2, // NOT_ANY：forbidden 不在文本中 → 通过
            content: 'tokD',
            recursive: true),
        _entry('r4', keys: const <String>['tokD']),
      ];
      expect(
          _scan(entries, 'tokA', maxDepth: 0).selected.map((LoreEntry e) => e.id), <String>['r1']);
      expect(_scan(entries, 'tokA', maxDepth: 1).selected.map((LoreEntry e) => e.id),
          <String>['r1', 'r2']);
      expect(_scan(entries, 'tokA', maxDepth: 2).selected.map((LoreEntry e) => e.id),
          <String>['r1', 'r2']);
      // r3 次级 NOT_ANY 需要 'tokC' 主键命中：tokC 来自 r2 正文，但 r2 未开 recursive。
      final List<LoreEntry> chain = <LoreEntry>[
        entries[0],
        entries[1].copyWith(content: 'tokC night', recursive: true),
        entries[2],
        entries[3],
      ];
      expect(_scan(chain, 'tokA', maxDepth: 3).selected.map((LoreEntry e) => e.id),
          <String>['r1', 'r2', 'r3', 'r4']);
      // maxDepth 限制轮数上限，不因自激无限循环。
      final List<LoreEntry> loop = <LoreEntry>[
        _entry('loop', keys: const <String>['alpha'], content: 'alpha', recursive: true),
      ];
      expect(_scan(loop, 'alpha', maxDepth: 10).selected, hasLength(1));
    });
  });

  group('caseSensitive、matchWholeWords 与 CJK 回退', () {
    test('大小写开关正反例（含 Unicode lowerCase）', () {
      final LoreEntry strict = _entry('strict', keys: const <String>['Rain'], caseSensitive: true);
      final LoreEntry loose = _entry('loose', keys: const <String>['Rain'], caseSensitive: false);
      expect(_scan(<LoreEntry>[strict], 'rain').selected, isEmpty);
      expect(_scan(<LoreEntry>[strict], 'Rain').selected, hasLength(1));
      expect(_scan(<LoreEntry>[loose], 'rAiN').selected, hasLength(1));

      final LoreEntry uni = _entry('uni', keys: const <String>['ÉTÉ'], caseSensitive: false);
      expect(_scan(<LoreEntry>[uni], 'un été pluvieux').selected, hasLength(1));
    });

    test('matchWholeWords 英文边界正反例', () {
      final LoreEntry whole = _entry('w', keys: const <String>['Ann'], matchWholeWords: true);
      expect(_scan(<LoreEntry>[whole], 'Anniversary party').selected, isEmpty);
      expect(_scan(<LoreEntry>[whole], 'Ann left').selected, hasLength(1));
      expect(_scan(<LoreEntry>[whole], '(Ann)').selected, hasLength(1));

      final LoreEntry wholeCs =
          _entry('wc', keys: const <String>['Ann'], matchWholeWords: true, caseSensitive: true);
      expect(_scan(<LoreEntry>[wholeCs], 'ann left').selected, isEmpty);
      expect(_scan(<LoreEntry>[wholeCs], 'Ann left').selected, hasLength(1));
    });

    test('matchWholeWords 对 CJK / 非 ASCII 回退子串且 caseSensitive 仍生效', () {
      final LoreEntry cjk =
          _entry('cjk', keys: const <String>['林合'], matchWholeWords: true, caseSensitive: true);
      expect(_scan(<LoreEntry>[cjk], '林合走了').selected, hasLength(1));
      expect(_scan(<LoreEntry>[cjk], '今天林合没说话').selected, hasLength(1));

      final LoreEntry cjkKeyCase =
          _entry('case', keys: const <String>['林合'], matchWholeWords: true, caseSensitive: true);
      // CJK 无大小写之分，但混入拉丁后缀时仍区分大小写。
      final LoreEntry mixed =
          _entry('mix', keys: const <String>['林合A'], matchWholeWords: true, caseSensitive: true);
      expect(_scan(<LoreEntry>[mixed], '林合A来了').selected, hasLength(1));
      expect(_scan(<LoreEntry>[mixed], '林合a来了').selected, isEmpty);
      expect(_scan(<LoreEntry>[cjkKeyCase], '林合走了').selected, hasLength(1));
    });
  });

  group('正则触发关键字', () {
    test('useRegex=true 配 ^雨\\d+\$ 命中/不命中（multiLine）', () {
      final LoreEntry e = _entry('rx', keys: const <String>[r'^雨\d+$'], useRegex: true);
      expect(_scan(<LoreEntry>[e], '雨42').selected, hasLength(1));
      expect(_scan(<LoreEntry>[e], '今夜雨42下个不停').selected, isEmpty);
      expect(_scan(<LoreEntry>[e], '雨四十二').selected, isEmpty);
      // multiLine: true 让 ^/$ 在换行处匹配。
      expect(_scan(<LoreEntry>[e], '天黑了\n雨42\n晚安').selected, hasLength(1));
    });

    test('/pattern/i 在 useRegex=false 下识别为正则且 i 覆盖大小写', () {
      final LoreEntry e = _entry('slash', keys: const <String>['/night[0-9]+/i']);
      expect(isLoreRegexKey('/night[0-9]+/i'), isTrue);
      expect(_scan(<LoreEntry>[e], 'NIGHT42').selected, hasLength(1));
      expect(_scan(<LoreEntry>[e], 'no digits here').selected, isEmpty);

      final LoreEntry withI =
          _entry('withI', keys: const <String>['/night/i'], caseSensitive: true);
      expect(_scan(<LoreEntry>[withI], 'NIGHT').selected, hasLength(1),
          reason: 'key 带 i 标志时覆盖 caseSensitive=true');
      final LoreEntry strictNoI =
          _entry('strictNoI', keys: const <String>['/NIGHT/'], caseSensitive: true);
      expect(_scan(<LoreEntry>[strictNoI], 'night').selected, isEmpty);
      final LoreEntry csRe =
          _entry('csRe', keys: const <String>['Night'], useRegex: true, caseSensitive: true);
      expect(_scan(<LoreEntry>[csRe], 'night').selected, isEmpty, reason: '正则必须跑在原始 raw 文本而非小写文本上');
      expect(_scan(<LoreEntry>[csRe], 'Night').selected, hasLength(1));
    });

    test('转义斜杠、路径字面量与 matchWholeWords 对正则不额外套边界', () {
      expect(
          _scan(<LoreEntry>[
            _entry('esc', keys: const <String>[r'/a\/b/'])
          ], '去 a/b 看看')
              .selected,
          hasLength(1));
      expect(
          _scan(<LoreEntry>[
            _entry('path', keys: const <String>['/usr/bin'])
          ], 'ls /usr/bin')
              .selected,
          hasLength(1),
          reason: '/usr/bin 尾部不是合法 flags，不当成 /.../ 正则');

      final LoreEntry wholeRe =
          _entry('wre', keys: const <String>['Ann'], useRegex: true, matchWholeWords: true);
      expect(_scan(<LoreEntry>[wholeRe], 'Anniversary').selected, hasLength(1),
          reason: '正则按 pattern 直接匹配，不额外套词边界');
    });

    test('次级触发词同样支持正则 key', () {
      final LoreEntry e = _entry(
        'sec',
        keys: const <String>[r'^雨\d+$'],
        useRegex: true,
        secondaryKeys: const <String>['/夜\\d/i'],
      );
      expect(_scan(<LoreEntry>[e], '雨12\n夜3里').selected, hasLength(1));
      final LoreScanResult secMiss = _scan(<LoreEntry>[e], '雨12\n夜里');
      expect(secMiss.selected, isEmpty);
      expect(secMiss.skipped.single.reason, 'secondary_logic_miss');
      final LoreScanResult primMiss = _scan(<LoreEntry>[e], '雨12 白天');
      expect(primMiss.selected, isEmpty);
      expect(primMiss.skipped.single.reason, 'keyword_miss');
    });

    test('非法正则 key 不崩溃、不命中且 reason/notes 标记 invalid_regex', () {
      final LoreEntry bad = _entry('bad', keys: const <String>['[unclosed'], useRegex: true);
      final LoreScanResult r = _scan(<LoreEntry>[bad], '这里有 [unclosed 原文');
      expect(r.selected, isEmpty);
      expect(r.skipped, hasLength(1));
      expect(r.skipped.single.reason, 'invalid_regex');
      expect(r.notes.join('\n'), contains('invalid regex key on "词条bad"'));
      expect(loreSkipReasonLabel('invalid_regex'), isNot('invalid_regex'));
      expect(r.skipped.single.toJson()['reason'], 'invalid_regex');

      // 分隔形式的非法正则（useRegex=false 也会识别）。
      final LoreEntry badSlash = _entry('badSlash', keys: const <String>['/(/']);
      final LoreScanResult r2 = _scan(<LoreEntry>[badSlash], 'abc ( def');
      expect(r2.selected, isEmpty);
      expect(r2.skipped.single.reason, 'invalid_regex');
      expect(r2.notes.join('\n'), contains('invalid regex key on'));

      // 部分正则 key 非法但其它主 key 命中时：坏 key 视为不命中，条目仍可命中并记警告。
      final LoreEntry mixed = _entry('mixed', keys: const <String>['[bad', 'good'], useRegex: true);
      final LoreScanResult r3 = _scan(<LoreEntry>[mixed], 'good day');
      expect(r3.selected, hasLength(1));
      expect(r3.notes.join('\n'), contains('invalid regex key on "词条mixed"'));
    });

    test('危险回溯形状与超长正则 key 被拒绝且不卡死', () {
      final Stopwatch sw = Stopwatch()..start();
      final LoreEntry nested = _entry('nested', keys: const <String>[r'(a+)+$'], useRegex: true);
      final LoreScanResult r1 =
          _scan(<LoreEntry>[nested], 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa!');
      expect(r1.selected, isEmpty);
      expect(r1.skipped.single.reason, 'invalid_regex');
      expect(loreRegexKeyError(r'(a+)+$', useRegex: true), 'dangerous');
      expect(loreRegexKeyError(r'(a|ab)+', useRegex: true), 'dangerous');
      expect(loreRegexKeyError(List<String>.filled(301, 'a').join(), useRegex: true), 'too_long');
      expect(loreRegexKeyError('普通词', useRegex: false), isNull);
      expect(loreRegexKeyError('normal.*', useRegex: true), isNull);
      expect(sw.elapsedMilliseconds, lessThan(2000));
    });

    test('isLoreRegexKey / loreRegexDelimitedParts 识别边界', () {
      expect(isLoreRegexKey('plain', useRegex: true), isTrue);
      expect(isLoreRegexKey('plain', useRegex: false), isFalse);
      expect(isLoreRegexKey('//'), isFalse, reason: '空 pattern 不算 /.../ 分隔形式');
      expect(isLoreRegexKey('/foo/gims'), isTrue);
      expect(isLoreRegexKey('/foo/z'), isFalse, reason: '非法 flag 字母');
      expect(loreRegexDelimitedParts(r'/a\/b/i')?.pattern, r'a\/b');
      expect(loreRegexDelimitedParts(r'/a\/b/i')?.ignoreCase, isTrue);
      expect(isLoreRegexKey('/foo/'), isTrue);
      expect(loreRegexDelimitedParts(r'/foo\/'), isNull, reason: '末尾斜杠被转义未闭合');
      expect(_entry('g1', useRegex: true, keys: const <String>['a']).usesRegexKeys, isTrue);
      expect(_entry('g2', keys: const <String>['/x/']).usesRegexKeys, isTrue);
      expect(_entry('g3', keys: const <String>['x']).usesRegexKeys, isFalse);
    });
  });

  group('概率掷点与临时忽略概率', () {
    test('probability=0 必 miss 且 LoreSkip.roll/probability 有值', () {
      final LoreEntry e = _entry('p0', probability: 0);
      final int expectedRoll = loreProbabilityRoll('p0', 7);
      final LoreScanResult r = _scan(<LoreEntry>[e], 'Ann', seedSeq: 7);
      expect(r.selected, isEmpty);
      expect(r.skipped.single.reason, 'probability_miss');
      expect(r.skipped.single.roll, expectedRoll);
      expect(r.skipped.single.probability, 0);
      expect(r.probabilityRolls['p0'], expectedRoll);
      expect(r.toJson()['probabilityRolls'], containsPair('p0', expectedRoll));
    });

    test('ignoreProbabilityIds 与 ignoreAllProbability 临时放行且 roll 值不变', () {
      final List<LoreEntry> entries = <LoreEntry>[
        _entry('a', probability: 0),
        _entry('b', probability: 0),
      ];
      final LoreScanResult normal = _scan(entries, 'Ann', seedSeq: 12);

      final LoreScanResult byIds = _scan(
        entries,
        'Ann',
        seedSeq: 12,
        ignoreProbabilityIds: const <String>{'a'},
      );
      expect(byIds.selected.map((LoreEntry e) => e.id), <String>['a']);
      expect(byIds.skipped.single.id, 'b');
      expect(byIds.skipped.single.reason, 'probability_miss');
      expect(byIds.notes.join('\n'), contains('probability bypassed for "词条a"'));
      expect(byIds.probabilityRolls['a'], normal.probabilityRolls['a']);
      expect(byIds.probabilityRolls['b'], normal.probabilityRolls['b']);

      final LoreScanResult all = _scan(
        entries,
        'Ann',
        seedSeq: 12,
        ignoreAllProbability: true,
      );
      expect(all.selected.map((LoreEntry e) => e.id), <String>['a', 'b']);
      expect(all.skipped, isEmpty);
      expect(all.probabilityRolls['a'], normal.probabilityRolls['a']);
      expect(all.probabilityRolls['b'], normal.probabilityRolls['b']);
      expect(all.notes.where((String n) => n.contains('probability bypassed')).length, 2);
    });

    test('probability=100 通过，constant 不 roll 也不因 0 概率拦截', () {
      final LoreEntry p100 = _entry('p100', probability: 100);
      final LoreEntry constantZero = _entry('c0',
          keys: const <String>['[bad'], constant: true, probability: 0, useRegex: true);
      final LoreScanResult r = _scan(<LoreEntry>[p100, constantZero], 'Ann', seedSeq: 3);
      expect(r.selected.map((LoreEntry e) => e.id).toSet(), <String>{'p100', 'c0'});
      expect(r.probabilityRolls.containsKey('c0'), isFalse);
      expect(r.notes.where((String n) => n.contains('invalid regex')), isEmpty,
          reason: '常驻条目不评估触发词正则');
    });

    test('skip reason 列表标签齐全且 LoreSkip JSON 可选字段只在非空时输出', () {
      const LoreSkip plain = LoreSkip(id: '1', title: 't', reason: 'keyword_miss');
      expect(plain.toJson(), <String, Object?>{'id': '1', 'title': 't', 'reason': 'keyword_miss'});
      for (final String reason in <String>[
        'disabled',
        'keyword_miss',
        'secondary_logic_miss',
        'invalid_regex',
        'probability_miss',
      ]) {
        expect(loreSkipReasonLabel(reason), isNot(reason), reason: '缺少 $reason 的文案');
      }
    });
  });

  group('world_info 导入导出映射核对', () {
    test('insertionOrder / order / insertion_order 与 priority 映射', () {
      expect(parseLoreEntry(<String, Object?>{'order': 42})!.insertionOrder, 42);
      expect(parseLoreEntry(<String, Object?>{'insertion_order': 17})!.insertionOrder, 17);
      expect(parseLoreEntry(<String, Object?>{'insertionOrder': '25'})!.insertionOrder, 25);
      expect(
          parseLoreEntry(<String, Object?>{
            'order': 'bad',
            'insertion_order': '9',
          })!
              .insertionOrder,
          9,
          reason: 'order 非数字时容错回退到 insertion_order');
      expect(
          parseLoreEntry(<String, Object?>{
            'order': 42,
            'insertion_order': 99,
            'priority': 7,
          })!
              .insertionOrder,
          42,
          reason: 'ST order 优先');
      expect(parseLoreEntry(<String, Object?>{'order': 42})!.priority, 10);
      expect(parseLoreEntry(<String, Object?>{'priority': 7})!.priority, 7);
    });

    test('selectiveLogic 支持 int、数字字符串与 ST 常量名别名', () {
      final Map<Object?, int> cases = <Object?, int>{
        0: 0,
        '0': 0,
        'AND_ANY': 0,
        'and_any': 0,
        'AND ANY': 0,
        1: 1,
        '1': 1,
        'NOT_ALL': 1,
        'not_all': 1,
        'not all': 1,
        'not-all': 1,
        2: 2,
        '2': 2,
        'NOT_ANY': 2,
        'not_any': 2,
        'Not Any': 2,
        3: 3,
        '3': 3,
        'AND_ALL': 3,
        'and_all': 3,
        'and-all': 3,
        99: 3,
        -1: 0,
      };
      for (final MapEntry<Object?, int> c in cases.entries) {
        expect(parseLoreEntry(<String, Object?>{'selectiveLogic': c.key})!.selectiveLogic, c.value,
            reason: 'selectiveLogic=${c.key}');
      }
      expect(
          parseLoreEntry(<String, Object?>{
            'extensions': <String, Object?>{'selectiveLogic': 'NOT_ANY'},
          })!
              .selectiveLogic,
          2);
    });

    test('injection_role / role / extensions.role 与 use_regex 映射并 roundtrip', () {
      expect(parseLoreEntry(<String, Object?>{'injection_role': 'assistant'})!.injectionRole,
          'assistant');
      expect(parseLoreEntry(<String, Object?>{'role': 'user'})!.injectionRole, 'user');
      expect(
          parseLoreEntry(<String, Object?>{
            'extensions': <String, Object?>{'role': 'assistant'},
          })!
              .injectionRole,
          'assistant');
      expect(
          parseLoreEntry(<String, Object?>{
            'extensions': <String, Object?>{'injection_role': 'user'},
          })!
              .injectionRole,
          'user');
      expect(parseLoreEntry(<String, Object?>{'role': 'robot'})!.injectionRole, 'system');

      expect(parseLoreEntry(<String, Object?>{'use_regex': true})!.useRegex, isTrue);
      expect(parseLoreEntry(<String, Object?>{'useRegex': true})!.useRegex, isTrue);
      expect(
          parseLoreEntry(<String, Object?>{
            'extensions': <String, Object?>{'use_regex': 1},
          })!
              .useRegex,
          isTrue);

      const TavernWorldInfo book = TavernWorldInfo(
        name: '书',
        entries: <TavernLoreEntry>[
          TavernLoreEntry(
            keys: <String>['/night/i', 'plain'],
            secondaryKeys: <String>['rain'],
            content: '正文',
            name: '标题',
            insertionOrder: 12,
            priority: 12,
            selectiveLogic: 1,
            useRegex: false,
            injectionRole: 'assistant',
            budgetProtected: true,
            position: kLorePositionAtDepth,
            depth: 2,
          ),
        ],
      );
      final String json = exportWorldInfoJson(book);
      final Map<String, Object?> decoded = jsonDecode(json) as Map<String, Object?>;
      final Map<String, Object?> rawEntry =
          (decoded['entries']! as Map<String, Object?>)['0']! as Map<String, Object?>;
      expect(rawEntry['order'], 12);
      expect(rawEntry['insertion_order'], 12);
      expect(rawEntry['injection_role'], 'assistant');
      expect(rawEntry['use_regex'], isFalse);

      final TavernLoreEntry back = parseWorldInfoJson(json)!.entries.single;
      expect(back.insertionOrder, 12);
      expect(back.priority, 12);
      expect(back.selectiveLogic, 1);
      expect(back.injectionRole, 'assistant');
      expect(back.budgetProtected, isTrue);
      expect(back.useRegex, isFalse);
      expect(back.keys, <String>['/night/i', 'plain']);
      expect(back.position, kLorePositionAtDepth);
      expect(back.depth, 2);

      // /pattern/i 即使 useRegex=false 也能在扫描器里作为正则触发。
      final LoreEntry domain = LoreEntry(
        id: 'imp',
        worldId: 'w1',
        title: back.name ?? '',
        content: back.content,
        keys: back.keys,
        insertionOrder: back.insertionOrder,
        injectionRole: back.injectionRole,
        useRegex: back.useRegex,
      );
      expect(_scan(<LoreEntry>[domain], 'NIGHT TIME').selected, hasLength(1));
    });
  });

  group('持久化 roundtrip', () {
    test('upsertLore 写入/更新后 useRegex、injectionRole、budgetProtected 等一致', () {
      final AppDatabase db = AppDatabase.inMemory();
      addTearDown(db.close);
      final WorldDao worlds = WorldDao(db);
      worlds.upsert(World(
        id: 'w1',
        title: '雾港',
        premise: '',
        setting: '',
        rules: '',
        tone: '',
        createdAt: _t0,
        updatedAt: _t0,
      ));

      const LoreEntry initial = LoreEntry(
        id: 'lore1',
        worldId: 'w1',
        title: '正则条目',
        content: '雨夜规则',
        keys: <String>[r'^雨\d+$'],
        secondaryKeys: <String>['/夜/i'],
        priority: 37,
        insertionOrder: 37,
        probability: 65,
        position: kLorePosAtDepth,
        depth: 2,
        selectiveLogic: 2,
        caseSensitive: true,
        matchWholeWords: true,
        useRegex: true,
        injectionRole: 'assistant',
        budgetProtected: true,
      );
      worlds.upsertLore(initial);
      final LoreEntry read1 = worlds.loreById('lore1')!;
      expect(read1.useRegex, isTrue);
      expect(read1.injectionRole, 'assistant');
      expect(read1.budgetProtected, isTrue);
      expect(read1.selectiveLogic, 2);
      expect(read1.insertionOrder, 37);
      expect(read1.priority, 37);
      expect(read1.depth, 2);
      expect(read1.position, kLorePosAtDepth);
      expect(read1.caseSensitive, isTrue);
      expect(read1.matchWholeWords, isTrue);
      expect(read1.probability, 65);
      expect(read1.keys, <String>[r'^雨\d+$']);
      expect(read1.secondaryKeys, <String>['/夜/i']);

      // 再测 ON CONFLICT 更新路径。
      worlds.upsertLore(initial.copyWith(
        useRegex: false,
        injectionRole: 'user',
        budgetProtected: false,
        insertionOrder: 8,
        priority: 8,
      ));
      final LoreEntry read2 = worlds.loreById('lore1')!;
      expect(read2.useRegex, isFalse);
      expect(read2.injectionRole, 'user');
      expect(read2.budgetProtected, isFalse);
      expect(read2.insertionOrder, 8);
      expect(read2.priority, 8);
    });
  });

  group('世界书编辑 UI', () {
    testWidgets('高级字段齐全、非法正则红字并阻止保存、统一顺序保存与重开一致且无溢出', (WidgetTester tester) async {
      tester.view.physicalSize = const Size(360, 740);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      final AppDatabase db = AppDatabase.inMemory();
      final AppRuntime rt = AppRuntime.fromDatabase(
        db,
        clock: FixedClock(_t0),
        secrets: MemorySecretStore(),
      );
      addTearDown(() {
        rt.close();
        db.close();
      });
      rt.worlds.upsert(World(
        id: 'w1',
        title: '雾港',
        premise: '',
        setting: '',
        rules: '',
        tone: '',
        createdAt: _t0,
        updatedAt: _t0,
      ));
      const AppStrings s = AppStrings.zh;

      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[
            runtimeProvider.overrideWithValue(rt),
            stringsProvider.overrideWithValue(s),
          ],
          child: const MaterialApp(
            home: Scaffold(body: LoreEditorSheet(worldId: 'w1')),
          ),
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.widgetWithIcon(IconButton, Icons.add));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      Finder textFieldOf(String label) => find.byWidgetPredicate(
            (Widget w) => w is TextField && w.decoration?.labelText == label,
          );
      Finder switchOf(String title) => find.widgetWithText(SwitchListTile, title);
      Finder dropdownOf(String label) => find.byWidgetPredicate(
            (Widget w) => w is DropdownButtonFormField<String> && w.decoration.labelText == label,
          );

      // 字段齐全断言。
      expect(find.text(s['lore.useRegex']), findsWidgets);
      expect(find.text(s['lore.injectionRole']), findsWidgets);
      expect(find.text(s['lore.budgetProtected']), findsWidgets);
      expect(find.text(s['loreM3.insertionOrderLabel']), findsWidgets);
      expect(find.text(s['lore.selectiveLogic']), findsWidgets);
      expect(find.text(s['lore.caseSensitive']), findsWidgets);
      expect(find.text(s['lore.matchWholeWords']), findsWidgets);
      expect(find.text(s['lore.constant']), findsWidgets);
      expect(find.text(s['lore.probability']), findsNothing); // label 是带数值的富文本前缀
      expect(find.textContaining('${s['lore.probability']}:'), findsOneWidget);

      final Finder saveBtn = find.widgetWithText(FilledButton, s['common.save']);
      final Finder cancelBtn = find.widgetWithText(TextButton, s['common.cancel']);
      expect(tester.widget<FilledButton>(saveBtn).onPressed, isNotNull);
      expect(tester.getSize(saveBtn).height, greaterThanOrEqualTo(44));
      expect(tester.getSize(cancelBtn).height, greaterThanOrEqualTo(44));

      // 非 at_depth 时不显示 depth 提示；切到 at_depth 后显示。
      expect(find.text(s['loreM3.depthHint']), findsNothing);

      // 开启 useRegex 并输入非法正则。
      await tester.ensureVisible(switchOf(s['lore.useRegex']));
      await tester.pumpAndSettle();
      await tester.tap(switchOf(s['lore.useRegex']));
      await tester.pumpAndSettle();

      await tester.enterText(textFieldOf(s['lore.keys']), '[unclosed');
      await tester.pumpAndSettle();
      expect(find.textContaining(s['loreM3.regexErrorSyntax']), findsWidgets);
      expect(find.text(s['loreM3.regexErrorSummary']), findsOneWidget);
      expect(tester.widget<FilledButton>(saveBtn).onPressed, isNull, reason: '非法正则必须阻止保存');
      expect(tester.takeException(), isNull, reason: '窄屏 + 红字不应溢出');

      // 改成合法正则（含 /.../ 标注），分隔形式也支持。
      await tester.enterText(textFieldOf(s['lore.keys']), r'^雨\d+$');
      await tester.pumpAndSettle();
      expect(tester.widget<FilledButton>(saveBtn).onPressed, isNotNull);
      expect(find.textContaining(s['loreM3.regexKeysLabel'].split('{')[0]), findsWidgets);

      // 次级 key：逗号/中文逗号/换行混合分隔。
      await tester.enterText(textFieldOf(s['lore.secondaryKeys']), '夜, 雾，灯\n港');
      await tester.pumpAndSettle();

      // 标题、顺序、角色、预算保护、at_depth。
      await tester.enterText(textFieldOf(s['lore.fieldTitle']), '雨夜正则');
      await tester.enterText(textFieldOf(s['loreM3.insertionOrderLabel']), '42');

      final Finder roleDrop = dropdownOf(s['lore.injectionRole']);
      await tester.ensureVisible(roleDrop);
      await tester.pumpAndSettle();
      await tester.tap(roleDrop);
      await tester.pumpAndSettle();
      await tester.tap(find.text(s['loreM3.role.assistant']).last);
      await tester.pumpAndSettle();

      final Finder posDrop = dropdownOf(s['lore.position']);
      await tester.ensureVisible(posDrop);
      await tester.pumpAndSettle();
      await tester.tap(posDrop);
      await tester.pumpAndSettle();
      await tester.tap(find.text(s['lore.position.at_depth']).last);
      await tester.pumpAndSettle();
      expect(find.text(s['loreM3.depthHint']), findsOneWidget);

      final Finder bpSwitch = switchOf(s['lore.budgetProtected']);
      await tester.ensureVisible(bpSwitch);
      await tester.pumpAndSettle();
      await tester.tap(bpSwitch);
      await tester.pumpAndSettle();

      await tester.ensureVisible(saveBtn);
      await tester.pumpAndSettle();
      await tester.tap(saveBtn);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      final List<LoreEntry> saved = rt.worlds.lore('w1', onlyEnabled: false);
      expect(saved, hasLength(1));
      final LoreEntry e = saved.single;
      expect(e.title, '雨夜正则');
      expect(e.keys, <String>[r'^雨\d+$']);
      expect(e.secondaryKeys, <String>['夜', '雾', '灯', '港']);
      expect(e.useRegex, isTrue);
      expect(e.insertionOrder, 42);
      expect(e.priority, 42);
      expect(e.injectionRole, 'assistant');
      expect(e.budgetProtected, isTrue);
      expect(e.position, kLorePosAtDepth);
      expect(e.depth, 4);

      // 重开编辑确认显示同一值。
      final Finder entryTile =
          find.ancestor(of: find.text('雨夜正则'), matching: find.byType(ListTile));
      await tester
          .tap(find.descendant(of: entryTile, matching: find.byType(PopupMenuButton<String>)));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(PopupMenuItem<String>, s['lore.edit']));
      await tester.pumpAndSettle();

      expect(
          tester.widget<TextField>(textFieldOf(s['loreM3.insertionOrderLabel'])).controller?.text,
          '42');
      expect(tester.widget<SwitchListTile>(switchOf(s['lore.useRegex'])).value, isTrue);
      expect(tester.widget<SwitchListTile>(switchOf(s['lore.budgetProtected'])).value, isTrue);
      expect(find.text(s['loreM3.role.assistant']), findsWidgets);
      expect(tester.takeException(), isNull);
    });
  });
}
