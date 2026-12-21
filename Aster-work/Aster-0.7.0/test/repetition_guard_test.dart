// 不变式：跨回复重复检测只提示、不改文——同一措辞在至少两条不同回复里复现才
// 进入提示；单条回复内部的重复不算（那可能是刻意的修辞）。tidyProse 只收拾
// 空白，绝不改动任何文字与标点，否则提交链路会悄悄改写模型正文。
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/text/repetition_guard.dart';
import 'package:test/test.dart';

void main() {
  const RepetitionGuard guard = RepetitionGuard();

  group('RepetitionGuard', () {
    test('同一措辞出现在两条不同回复中才被点名', () {
      const String tic = '嘴角勾起一抹熟悉的弧度，眼神里闪过一丝';
      // 两条前缀等长，保证 shingle 网格对齐（stride=5 的采样是位置对齐的）。
      final List<String> phrases = guard.repeatedPhrases(<String>[
        '他走进雨里，$tic玩味。',
        '她站在灯下，$tic迟疑。',
      ]);
      expect(phrases, isNotEmpty, reason: '跨回复复现的口头禅必须被检出');
      expect(phrases.any(tic.contains), isTrue,
          reason: '检出的短语应来自真正重复的那段措辞');
    });

    test('只在一条回复内部重复不算跨回复口头禅', () {
      const String line = '指尖微微一颤，又缓缓收紧了。';
      final List<String> phrases = guard.repeatedPhrases(<String>[
        '$line$line$line',
        '完全不同的另一段回复，没有任何相同的长句。',
      ]);
      expect(phrases, isEmpty,
          reason: '单条内的排比/反复是修辞，不能被当成模型口头禅');
    });

    test('少于两条回复直接返回空，不抛异常', () {
      expect(guard.repeatedPhrases(const <String>[]), isEmpty);
      expect(guard.repeatedPhrases(<String>['只有一条回复，内容再长也不够。']), isEmpty);
    });

    test('avoidanceNote 把短语写进提示；无重复时为 null', () {
      const String tic = '空气仿佛在这一瞬间凝固了，谁也没有';
      final String? note = guard.avoidanceNote(<String>[
        '开头一。$tic开口。',
        '开头二。$tic沉默。',
      ]);
      expect(note, isNotNull);
      expect(note, contains('措辞'), reason: '提示应说明是措辞层面的回避要求');
      expect(guard.avoidanceNote(<String>['甲', '乙']), isNull);
    });

    test('提示短语数量受 maxPhrases 限制', () {
      final String long = List<String>.generate(
        8,
        (int j) => '这是第$j段足够长的独特措辞用来触发检测器。',
      ).join();
      // 两条完全相同的长回复会产出大量候选，但提示最多列 maxPhrases 条。
      final List<String> phrases = guard.repeatedPhrases(<String>[long, long]);
      expect(phrases.length, lessThanOrEqualTo(guard.maxPhrases));
      expect(phrases, isNotEmpty);
    });
  });

  group('tidyProse', () {
    test('去掉行尾空白并把 3+ 连续空行压成一个空行', () {
      expect(
        tidyProse('第一段。  \n\n\n\n第二段。\t\n'),
        '第一段。\n\n第二段。',
      );
    });

    test('行内多余空格折叠为一个，但文字与标点原样保留', () {
      expect(
        tidyProse('他说：  “走吧。”   然后转身。'),
        '他说： “走吧。” 然后转身。',
      );
    });

    test('普通文本不被改动（幂等）', () {
      const String clean = '雨停了。\n\n她收起伞，走进巷口。';
      expect(tidyProse(clean), clean);
      expect(tidyProse(tidyProse(clean)), clean);
    });

    test('保留中间行的段首缩进（作者可能用缩进排版对白）', () {
      expect(tidyProse('第一段。\n  “缩进的对白。”'), '第一段。\n  “缩进的对白。”');
    });
  });
}