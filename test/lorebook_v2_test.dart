// lorebook v2 扫描的验收用例。
//
// 盯住五件事：位置分桶、二级键 AND、概率掷点的确定性、recursive 多轮上限、
// caseSensitive 与 priority 的排序。所有期望值都由公开 API 推出，不依赖内部
// 实现细节（尤其概率：断言的是「和 loreProbabilityRoll 一致」，而不是某个魔法 id）。
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/context/lorebook.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/message.dart';

final DateTime t0 = DateTime.utc(2026, 1, 1, 12);

LoreEntry loreOf(
  String id,
  String title, {
  List<String> keys = const <String>[],
  List<String> secondaryKeys = const <String>[],
  String content = '',
  int priority = 3,
  bool constant = false,
  bool enabled = true,
  bool caseSensitive = false,
  int probability = 100,
  String position = kLorePosAfterChar,
  int depth = 4,
  bool recursive = false,
}) =>
    LoreEntry(
      id: id,
      worldId: 'w1',
      title: title,
      content: content.isEmpty ? '$title 的内容。' : content,
      keys: keys,
      secondaryKeys: secondaryKeys,
      priority: priority,
      enabled: enabled,
      constant: constant,
      caseSensitive: caseSensitive,
      probability: probability,
      position: position,
      depth: depth,
      recursive: recursive,
    );

Message msgOf(int seq, String content, {MessageRole role = MessageRole.user}) => Message(
      id: 'm$seq',
      storyId: 's1',
      branchId: 'b1',
      seq: seq,
      role: role,
      content: content,
      createdAt: t0,
    );

LoreScanResult scanOf({
  List<LoreEntry> entries = const <LoreEntry>[],
  List<Message> recent = const <Message>[],
  String playerInput = '',
  int scanDepth = 4,
  int maxDepth = 3,
  int? seedSeq,
}) =>
    scanLore(
      entries: entries,
      recent: recent,
      playerInput: playerInput,
      scanDepth: scanDepth,
      maxDepth: maxDepth,
      seedSeq: seedSeq,
    );

List<String> idsOf(Iterable<LoreEntry> entries) =>
    entries.map((LoreEntry e) => e.id).toList(growable: false);

void main() {
  group('关键词与位置', () {
    test('主键命中后进入对应位置桶', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('a', '雾港', keys: <String>['雾港'], position: kLorePosBeforeChar),
          loreOf('b', '守夜人', keys: <String>['守夜'], position: kLorePosAfterChar),
        ],
        playerInput: '雾港的守夜人还在吗？',
      );
      expect(idsOf(r.beforeChar), <String>['a']);
      expect(idsOf(r.afterChar), <String>['b']);
      expect(r.count, 2);
    });

    test('没有命中主键的词条不入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[loreOf('a', '雾港', keys: <String>['雾港'])],
        playerInput: '今天风很大。',
      );
      expect(r.isEmpty, isTrue);
      expect(r.notes, isEmpty, reason: '干净扫描不应该留下诊断噪音');
    });

    test('secondaryKeys 非空时必须再中其一（AND）', () {
      final LoreEntry entry = loreOf(
        'a',
        '雨夜',
        keys: <String>['雾港'],
        secondaryKeys: <String>['雨'],
      );
      expect(scanOf(entries: <LoreEntry>[entry], playerInput: '雾港。').isEmpty, isTrue,
          reason: '只中主键不算命中');
      expect(idsOf(scanOf(entries: <LoreEntry>[entry], playerInput: '雾港的雨。').afterChar),
          <String>['a']);
    });

    test('只有 secondaryKeys 没有主键的词条永不入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[loreOf('a', '半条', secondaryKeys: <String>['雾港'])],
        playerInput: '雾港。',
      );
      expect(r.isEmpty, isTrue);
    });

    test('禁用词条不入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[loreOf('a', '雾港', keys: <String>['雾港'], enabled: false)],
        playerInput: '雾港。',
      );
      expect(r.isEmpty, isTrue);
    });

    test('at_depth 按 depth 分组，键升序', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('deep', '深处', keys: <String>['雾港'], position: kLorePosAtDepth, depth: 4),
          loreOf('near', '近处', keys: <String>['雾港'], position: kLorePosAtDepth, depth: 2),
        ],
        playerInput: '雾港。',
      );
      expect(r.depths, <int>[2, 4]);
      expect(idsOf(r.atDepth[2]!), <String>['near']);
      expect(idsOf(r.atDepth[4]!), <String>['deep']);
      expect(r.beforeChar, isEmpty);
    });

    test('未知 position 回退 after_char 并留下 note', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('a', '怪词条', keys: <String>['雾港'], position: 'somewhere_else'),
        ],
        playerInput: '雾港。',
      );
      expect(idsOf(r.afterChar), <String>['a'], reason: '导入的词条不能静默消失');
      expect(r.notes.join('\n'), contains('unknown position'));
    });
  });

  group('概率掷点', () {
    test('probability=0 永不入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('a', '铁律', keys: <String>['雾港'], probability: 0),
        ],
        playerInput: '雾港。',
        seedSeq: 7,
      );
      expect(r.isEmpty, isTrue);
      expect(r.notes.join('\n'), contains('probability miss'));
    });

    test('probability=100 必中（不打乱随机）', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('a', '铁律', keys: <String>['雾港'], probability: 100),
        ],
        playerInput: '雾港。',
        seedSeq: 7,
      );
      expect(idsOf(r.afterChar), <String>['a']);
    });

    test('probability=50 的结果与 loreProbabilityRoll 一致，且同 seed 稳定', () {
      final int roll = loreProbabilityRoll('half', 11);
      final LoreEntry entry = loreOf('half', '半概率', keys: <String>['雾港'], probability: 50);
      final LoreScanResult first =
          scanOf(entries: <LoreEntry>[entry], playerInput: '雾港。', seedSeq: 11);
      final LoreScanResult second =
          scanOf(entries: <LoreEntry>[entry], playerInput: '雾港。', seedSeq: 11);
      expect(first.selected.length, roll < 50 ? 1 : 0);
      expect(idsOf(second.selected), idsOf(first.selected),
          reason: '同一轮重编译（预览/重试）不能因为随机数换了词条');
    });

    test('loreProbabilityRoll 落在 0..99 且可复现', () {
      for (final int seed in <int>[0, 1, 11, 2026]) {
        for (final String id in <String>['a', 'half', 'lore-42']) {
          final int roll = loreProbabilityRoll(id, seed);
          expect(roll, inInclusiveRange(0, 99));
          expect(loreProbabilityRoll(id, seed), roll);
        }
      }
    });

    test('不同 seed 会让 50% 词条有机会翻转（掷点确实按轮次变化）', () {
      final Set<int> rolls = <int>{
        for (int seed = 0; seed < 40; seed += 1) loreProbabilityRoll('lore-42', seed),
      };
      expect(rolls.length, greaterThan(1), reason: '掷点不能退化成常量');
    });
  });

  group('constant 与递归', () {
    test('constant 无视关键词总是入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('a', '常驻', constant: true, position: kLorePosBeforeAuthorsNote),
        ],
        playerInput: '',
      );
      expect(idsOf(r.beforeNote), <String>['a']);
    });

    test('recursive 按轮扩散，受 maxDepth 限制', () {
      final List<LoreEntry> entries = <LoreEntry>[
        loreOf('e1', '甲', keys: <String>['alpha'], content: 'beta 出现在这里。', recursive: true),
        loreOf('e2', '乙', keys: <String>['beta'], content: 'gamma 出现在这里。', recursive: true),
        loreOf('e3', '丙', keys: <String>['gamma']),
      ];
      expect(idsOf(scanOf(entries: entries, playerInput: 'alpha', maxDepth: 1).selected),
          <String>['e1', 'e2'],
          reason: 'maxDepth=1 只允许扩散一轮');
      expect(idsOf(scanOf(entries: entries, playerInput: 'alpha', maxDepth: 2).selected),
          <String>['e1', 'e2', 'e3']);
    });

    test('recursive 不会让同一条目重复入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('loop', '自激', keys: <String>['alpha'], content: 'alpha 又出现了。', recursive: true),
        ],
        playerInput: 'alpha',
        maxDepth: 5,
      );
      expect(idsOf(r.selected), <String>['loop']);
    });

    test('没有 recursive 词条命中时不会多扫一轮', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('plain', '普通', keys: <String>['alpha']),
          loreOf('hidden', '隐藏', keys: <String>['beta'], content: 'beta'),
        ],
        playerInput: 'alpha',
        maxDepth: 3,
      );
      expect(idsOf(r.selected), <String>['plain']);
      expect(r.notes.join('\n'), isNot(contains('recursive round')));
    });
  });

  group('大小写、排序与边界', () {
    test('caseSensitive=true 区分大小写，false 不区分', () {
      final LoreEntry strict =
          loreOf('strict', '严格', keys: <String>['Rain'], caseSensitive: true);
      final LoreEntry loose = loreOf('loose', '宽松', keys: <String>['Rain']);
      expect(scanOf(entries: <LoreEntry>[strict], playerInput: 'rain').isEmpty, isTrue);
      expect(idsOf(scanOf(entries: <LoreEntry>[strict], playerInput: 'Rain').afterChar),
          <String>['strict']);
      expect(idsOf(scanOf(entries: <LoreEntry>[loose], playerInput: 'rain').afterChar),
          <String>['loose']);
    });

    test('同位置按 priority 降序，同优先级按标题稳定', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('low', '低', keys: <String>['雾港'], priority: 2, position: kLorePosBeforeChar),
          loreOf('high', '高', keys: <String>['雾港'], priority: 7, position: kLorePosBeforeChar),
          loreOf('b', 'B 标题', keys: <String>['雾港'], priority: 4, position: kLorePosBeforeChar),
          loreOf('a', 'A 标题', keys: <String>['雾港'], priority: 4, position: kLorePosBeforeChar),
        ],
        playerInput: '雾港。',
      );
      expect(idsOf(r.beforeChar), <String>['high', 'a', 'b', 'low']);
    });

    test('scanDepth 只扫最近 N 条消息', () {
      final List<Message> recent = <Message>[
        msgOf(1, '雾港。'),
        msgOf(2, '雨。'),
        msgOf(3, '伞。'),
        msgOf(4, '灯。'),
      ];
      final List<LoreEntry> entries = <LoreEntry>[loreOf('a', '雾港', keys: <String>['雾港'])];
      expect(scanOf(entries: entries, recent: recent, scanDepth: 2).isEmpty, isTrue,
          reason: '窗口外的话不能触发词条');
      expect(idsOf(scanOf(entries: entries, recent: recent, scanDepth: 4).afterChar),
          <String>['a']);
    });

    test('空输入不炸，也不会凭空塞词条', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[loreOf('a', '雾港', keys: <String>['雾港'])],
      );
      expect(r.isEmpty, isTrue);
      expect(r.count, 0);
      expect(r.depths, isEmpty);
      expect(r.toJson()['notes'], isEmpty);
    });

    test('空 html/符号文本不抛异常，且常量词条仍然入选', () {
      final LoreScanResult r = scanOf(
        entries: <LoreEntry>[
          loreOf('c', '常驻', constant: true),
          loreOf('a', '雾港', keys: <String>['雾港']),
        ],
        playerInput: '   \n\t  ',
      );
      expect(idsOf(r.selected), <String>['c']);
    });
  });
}
