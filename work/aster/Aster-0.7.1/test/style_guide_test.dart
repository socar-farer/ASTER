// 不变式（文风指南渲染）：buildStyleGuide 是对模型的唯一文风事实来源——
// 空字段不得产生空段落、全部硬约束必须按固定顺序出现、禁用词与范例的格式稳定、
// 且从数据库往返（toRow → fromRow）后渲染结果必须逐字节一致。
import 'package:test/test.dart';

import 'package:aster_rp/core/context/context_compiler.dart';
import 'package:aster_rp/core/domain/style.dart';

/// 断言 [markers] 在 [text] 中按给定顺序出现（用 indexOf 比较，而非各自存在）。
void expectInOrder(String text, List<String> markers) {
  int previous = -1;
  for (final String marker in markers) {
    final int index = text.indexOf(marker);
    expect(index, isNot(-1), reason: '文风指南缺少必要段落：$marker\n实际文本：\n$text');
    expect(index, greaterThan(previous),
        reason: '段落「$marker」顺序错误：应出现在上一段之后\n实际文本：\n$text');
    previous = index;
  }
}

/// 只填名字的空 profile：其余字段保持默认值。
const StyleProfile _emptyProfile = StyleProfile(id: 's-empty', name: '无名');

/// 全字段 profile：硬约束 → 口味 → 禁用词 → 范例 → 优先级，每段都有内容。
const StyleProfile _fullProfile = StyleProfile(
  id: 's-full',
  name: '硬冷黑白',
  narrativeStyle: '冷硬、克制、只写可见动作',
  dialogueStyle: '短句，少用语气词',
  sceneStyle: '雨夜、霓虹、狭窄街巷',
  sentenceRhythm: '长短交替，结尾短促',
  pov: StylePov.thirdPerson,
  tense: StyleTense.past,
  bannedPhrases: <String>['不禁', '猛地'],
  samples: <StyleSample>[
    StyleSample(
      text: '复合样例正文',
      kinds: <SampleKind>[SampleKind.story, SampleKind.dialogue],
      weight: 0.4,
      note: '复合',
    ),
    StyleSample(text: '普通一正文', kinds: <SampleKind>[SampleKind.story], weight: 5, note: '重'),
    StyleSample(text: '普通二正文', kinds: <SampleKind>[SampleKind.scene], weight: 3),
    StyleSample(text: '被禁用的第四条', kinds: <SampleKind>[SampleKind.story], weight: 0),
    StyleSample(text: '权重最低的第五条', kinds: <SampleKind>[SampleKind.dialogue], weight: 1),
  ],
);

void main() {
  group('buildStyleGuide 空 profile', () {
    test('只填名字时仍声明视角、时态与结尾约束，且不渲染任何空段落', () {
      final String text = buildStyleGuide(_emptyProfile);

      expect(text.startsWith('写作风格：无名'), isTrue,
          reason: '首行必须是「写作风格：<name>」，模型靠它识别当前文风');
      expect(text.contains('视角：第二人称（"你"）'), isTrue,
          reason: '默认视角第二人称必须写进指南，否则模型不知道用「你」称呼玩家');
      expect(text.contains('时态：现在时'), isTrue, reason: '默认时态现在时必须写进指南');
      expect(text.trimRight().endsWith('以上风格要求优先于你的默认写作习惯；与世界观冲突时以世界观设定为准。'),
          isTrue, reason: '结尾的优先级声明是所有文风的共同硬约束，任何 profile 都不能丢');

      for (final String empty in <String>['叙述：', '对白：', '场景：', '句式节奏：', '禁止出现：', '范例']) {
        expect(text.contains(empty), isFalse,
            reason: '空字段「$empty」不得产生空段落，否则会白占预算并干扰模型');
      }
    });
  });

  group('buildStyleGuide 全字段', () {
    test('按「硬约束 → 口味 → 禁用词 → 范例 → 优先级」顺序渲染', () {
      final String text = buildStyleGuide(_fullProfile);

      expectInOrder(text, <String>[
        '写作风格：硬冷黑白',
        '视角：第三人称；时态：过去时',
        '叙述：冷硬、克制、只写可见动作',
        '对白：短句，少用语气词',
        '场景：雨夜、霓虹、狭窄街巷',
        '句式节奏：长短交替，结尾短促',
        '禁止出现：',
        '范例（模仿语感与节奏，不要照抄其中的事件与专名）：',
        '以上风格要求优先于你的默认写作习惯；与世界观冲突时以世界观设定为准。',
      ]);
      expect(text.contains('视角：第三人称'), isTrue, reason: '第三人称标签应固定为「第三人称」');
      expect(text.contains('时态：过去时'), isTrue, reason: '过去时标签应固定为「过去时」');
    });

    test('禁用词用直角引号包裹、顿号分隔', () {
      final String text = buildStyleGuide(_fullProfile);
      expect(text.contains('禁止出现：「不禁」、「猛地」'), isTrue,
          reason: '禁用词必须逐项加直角引号并用顿号连接，模型才会当作词组而不是散字');
    });

    test('样例最多渲染 3 条：composite 优先、weight 降序、weight=0 被过滤', () {
      final String text = buildStyleGuide(_fullProfile);
      final List<String> lines = text.split('\n').where((String l) => l.startsWith('· ')).toList();

      expect(lines.length, 3, reason: '范例只取 3 条，避免样例挤占上下文预算');
      expect(lines[0], '· [叙述+对白]（复合） 复合样例正文',
          reason: '复合样例（kinds 多于一种）应排第一并渲染出「叙述+对白」标签与括号备注');
      expect(lines[1], '· [叙述]（重） 普通一正文', reason: '其余按 weight 降序，权重 5 排第二');
      expect(lines[2], '· [场景] 普通二正文', reason: '权重 3 排第三；无备注时不渲染空括号');
      expect(text.contains('被禁用的第四条'), isFalse,
          reason: 'weight=0 的样例表示停用，绝不能进入提示词');
      expect(text.contains('权重最低的第五条'), isFalse, reason: '超出 3 条的样例必须被截断');
      expectInOrder(text, <String>['· [叙述+对白]', '· [叙述]', '· [场景]']);
    });
  });

  group('buildStyleGuide 持久化往返', () {
    test('fromRow(toRow()) 往返后渲染结果逐字节一致', () {
      final StyleProfile restored = StyleProfile.fromRow(_fullProfile.toRow());

      expect(restored.id, _fullProfile.id, reason: '往返后 id 必须保留，否则文风无法被再次引用');
      expect(restored.name, _fullProfile.name, reason: '往返后名称必须保留');
      expect(restored.pov, _fullProfile.pov, reason: '往返后视角必须保留');
      expect(restored.tense, _fullProfile.tense, reason: '往返后时态必须保留');
      expect(restored.narrativeStyle, _fullProfile.narrativeStyle, reason: '往返后叙述风格必须保留');
      expect(restored.dialogueStyle, _fullProfile.dialogueStyle, reason: '往返后对白风格必须保留');
      expect(restored.sceneStyle, _fullProfile.sceneStyle, reason: '往返后场景风格必须保留');
      expect(restored.sentenceRhythm, _fullProfile.sentenceRhythm, reason: '往返后句式节奏必须保留');
      expect(restored.bannedPhrases, _fullProfile.bannedPhrases, reason: '往返后禁用词列表必须逐项保留');
      expect(restored.samples.length, _fullProfile.samples.length, reason: '往返后样例数量必须保留');

      expect(buildStyleGuide(restored), buildStyleGuide(_fullProfile),
          reason: '往返后指南必须逐字节一致，否则重启应用会悄悄改变写作风格');
    });
  });

  group('buildStyleGuide 标签', () {
    test('pov / tense 中文标签固定', () {
      final String first = buildStyleGuide(
        const StyleProfile(id: 'p1', name: '甲', pov: StylePov.firstPerson),
      );
      final String second = buildStyleGuide(
        const StyleProfile(id: 'p2', name: '乙', pov: StylePov.secondPerson),
      );
      final String third = buildStyleGuide(
        const StyleProfile(id: 'p3', name: '丙', pov: StylePov.thirdPerson),
      );

      expect(first.contains('视角：第一人称'), isTrue, reason: '第一人称必须渲染为「第一人称」');
      expect(second.contains('视角：第二人称（"你"）'), isTrue,
          reason: '第二人称要带上「你」的提示，模型才知道用第二人称称呼玩家');
      expect(third.contains('视角：第三人称'), isTrue, reason: '第三人称必须渲染为「第三人称」');
      expect(third.contains('第二人称'), isFalse, reason: '不同视角的标签不能互相串用');
      expect(third.contains('时态：现在时'), isTrue, reason: '默认时态现在时必须出现');
      expect(
        buildStyleGuide(const StyleProfile(id: 'p4', name: '丁', tense: StyleTense.past))
            .contains('时态：过去时'),
        isTrue,
        reason: '过去时必须渲染为「过去时」',
      );
      expect(styleKindLabel(SampleKind.story), '叙述', reason: '种类标签 story 应为「叙述」');
      expect(styleKindLabel(SampleKind.dialogue), '对白', reason: '种类标签 dialogue 应为「对白」');
      expect(styleKindLabel(SampleKind.scene), '场景', reason: '种类标签 scene 应为「场景」');
    });
  });
}
