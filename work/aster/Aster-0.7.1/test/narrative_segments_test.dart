// 不变式（结构化段落与流式清洗）：
// 1. 模型按 `<seg>` 契约输出时，旁白/台词必须逐段还原、顺序不变、属性宽松可读；
// 2. 模型不按契约输出时必须降级到启发式拆分，且 `structured` 明确标为 false；
// 3. 流式阅读器在任何分块边界都不得吐出半个 ```state 块或半截标记；
// 4. 段落 JSON 往返与纯文本视图必须无损。
import 'package:test/test.dart';

import 'package:aster_rp/core/domain/narrative_segments.dart';

SegmentParser parser({List<String> known = const <String>[]}) =>
    SegmentParser(knownSpeakers: known, defaultSpeaker: null);

void main() {
  group('<seg> 标签解析', () {
    test('旁白与台词混合时顺序正确，并标记 structured', () {
      const String raw = '<seg kind="narration">雨敲在铁皮棚上。</seg>\n'
          '<seg kind="dialogue" speaker="林合">你迟到了。</seg>';
      final SegmentParseResult r = parser().parse(raw, speakerIds: <String, String>{'林合': 'c-lin'});

      expect(r.structured, isTrue, reason: '模型按契约输出标签时必须标记 structured=true');
      expect(r.segments.length, 2, reason: '两个标签必须产出两段，不能合并成一段');
      expect(r.segments[0].kind, SegmentKind.narration, reason: '第一段应是旁白');
      expect(r.segments[0].text, '雨敲在铁皮棚上。', reason: '旁白文本不得包含标签本身');
      expect(r.segments[1].kind, SegmentKind.dialogue, reason: '第二段应是台词');
      expect(r.segments[1].text, '你迟到了。', reason: '台词文本不得包含标签与引号');
      expect(r.segments[1].speakerName, '林合', reason: 'speaker 属性必须映射为角色名');
      expect(r.segments[1].speakerId, 'c-lin', reason: 'speakerIds 映射必须落到角色 id');
    });

    test('属性可单引号或裸写', () {
      const String raw = "<seg kind='narration'>裸属性前</seg>"
          '<seg kind=dialogue speaker=林合>嗨</seg>';
      final SegmentParseResult r = parser().parse(raw);

      expect(r.segments.length, 2, reason: '单引号/裸值属性也必须能解析出两段');
      expect(r.segments[0].text, '裸属性前', reason: '单引号值的旁白正文应完整');
      expect(r.segments[1].kind, SegmentKind.dialogue, reason: '裸写 kind=dialogue 也必须认出台词');
      expect(r.segments[1].speakerName, '林合', reason: '裸写 speaker 值必须解析出角色名');
      expect(r.segments[1].text, '嗨', reason: '台词正文应完整');
    });

    test('只有 speaker 没有 kind 时按台词处理', () {
      final SegmentParseResult r = parser().parse('<seg speaker="林合">别动。</seg>');

      expect(r.segments.single.kind, SegmentKind.dialogue,
          reason: '带 speaker 的段落必然是某人说的话，缺 kind 也要当台词而不是旁白');
      expect(r.segments.single.speakerName, '林合', reason: '说话人必须保留');
      expect(r.segments.single.text, '别动。', reason: '台词正文应剥掉标签');
    });

    test('未知 kind 回落为旁白，不吞掉正文', () {
      final SegmentParseResult r = parser().parse('<seg kind="aside">她把伞收好。</seg>');

      expect(r.segments.single.kind, SegmentKind.narration,
          reason: '未约定的 kind 应保守地当旁白，而不是丢弃该段');
      expect(r.segments.single.text, '她把伞收好。', reason: '正文不能因为 kind 未识别而丢失');
    });

    test('emotion/mood 别名与 speakerIds 映射都保留', () {
      final SegmentParseResult r = parser().parse(
        '<seg kind="dialogue" speaker="林合" mood="迟疑">走吧。</seg>',
        speakerIds: <String, String>{'林合': 'c-lin'},
      );

      expect(r.segments.single.emotion, '迟疑', reason: 'mood 属性必须落到 emotion，供阅读界面标注语气');
      expect(r.segments.single.speakerId, 'c-lin', reason: 'speakerIds 映射必须生效');
    });

    test('标签外的散落文本成为旁白', () {
      final SegmentParseResult r = parser().parse('前言<seg kind="narration">正文</seg>后记');

      expect(r.segments.length, 3, reason: '标签前后各有一段散落文本，应各成一段旁白');
      expect(r.segments[0].text, '前言', reason: '开标签前的散落文本不能丢');
      expect(r.segments[1].text, '正文', reason: '标签内正文必须保留');
      expect(r.segments[2].text, '后记', reason: '闭标签后的散落文本不能丢');
      expect(r.segments.every((NarrativeSegment s) => s.isNarration), isTrue,
          reason: '标签外的散落文本应一律视为旁白');
    });

    test('缺失闭合标签的截断流只产出首个段落，且不重复原文', () {
      final SegmentParseResult r = parser().parse('<seg kind="narration">没有闭合');

      expect(r.segments.first.text, '没有闭合', reason: '截断流仍应产出首个已到达的段落（流式安全）');
      expect(r.segments.first.kind, SegmentKind.narration, reason: '首个段落应是旁白');
      expect(
        r.segments.length,
        1,
        reason: '缺少闭合标签时不能把整段原文再追加一次，否则读者会看到重复的同一段文字',
      );
    });

    test('maxSegments 截断生效', () {
      const String raw = '<seg kind="narration">一</seg>'
          '<seg kind="narration">二</seg>'
          '<seg kind="narration">三</seg>';
      final SegmentParseResult r =
          SegmentParser(maxSegments: 2).parse(raw);

      expect(r.segments.length, 2, reason: 'maxSegments 是硬上限，防止异常输出撑爆界面');
      expect(r.segments[0].text, '一', reason: '截断必须保留最早的段落');
      expect(r.segments[1].text, '二', reason: '截断必须按顺序保留');
    });

    test('空输入返回空结果且 structured=false', () {
      final SegmentParseResult r = parser().parse('   \n  ');

      expect(r.isEmpty, isTrue, reason: '空白输入不应产出空段落');
      expect(r.structured, isFalse, reason: '空白输入没有命中任何标签，不能声称结构化');
      expect(r.plainText, '', reason: '空段落列表的纯文本视图应为空串');
    });
  });

  group('启发式降级', () {
    test('「角色名：台词」识别为台词并标记 structured=false', () {
      final SegmentParseResult r =
          SegmentParser(knownSpeakers: <String>['林合']).parse('林合：「你迟到了。」');

      expect(r.structured, isFalse, reason: '启发式拆分不是模型给出的结构，必须诚实地标 false');
      expect(r.segments.single.kind, SegmentKind.dialogue,
          reason: '已知角色名加冒号应识别为台词，而不是整段旁白');
      expect(r.segments.single.speakerName, '林合', reason: '冒号前的已知角色名就是说话人');
      expect(r.segments.single.text, '你迟到了。', reason: '台词正文必须剥掉外层「」');
    });

    test('引号台词与叙述句拆成两段', () {
      final SegmentParseResult r = parser().parse('"别动。"她说');

      expect(r.segments.length, 2, reason: '引号内是台词、引号后是叙述，应拆成两段');
      expect(r.segments[0].kind, SegmentKind.dialogue, reason: '第一段应是引号内的台词');
      expect(r.segments[0].text, '别动。', reason: '台词正文不得带引号');
      expect(r.segments[1].kind, SegmentKind.narration, reason: '第二段应是「她说」这类叙述');
      expect(r.segments[1].text, '她说', reason: '引号后的叙述必须保留');
      expect(r.structured, isFalse, reason: '启发式拆分必须标记 structured=false');
    });

    test('纯旁白整段成为一条 narration 且 structured=false', () {
      final SegmentParseResult r = parser().parse('雨敲在铁皮棚上。她把灯拧暗。');

      expect(r.structured, isFalse, reason: '没有标签也没有台词时必须标记非结构化');
      expect(r.segments.single.kind, SegmentKind.narration, reason: '纯旁白应整段成为旁白段');
      expect(r.segments.single.text, '雨敲在铁皮棚上。她把灯拧暗。', reason: '旁白正文必须完整');
    });

    test('knownSpeakers 不含「时间」时冒号不被误判为说话人', () {
      final SegmentParseResult r =
          SegmentParser(knownSpeakers: <String>['林合']).parse('时间：1927年，雨很大。');

      expect(r.segments.single.kind, SegmentKind.narration,
          reason: '「时间」不是在场角色，不能因为冒号就当成有人说话');
      expect(r.segments.single.text, '时间：1927年，雨很大。',
          reason: '普通旁白里的冒号与数字必须原样保留');
    });
  });

  group('JSON 与纯文本', () {
    test('segmentsToJson/segmentsFromJson 往返保留 emotion 与 speakerId', () {
      const List<NarrativeSegment> original = <NarrativeSegment>[
        NarrativeSegment.narration('雨更大了。'),
        NarrativeSegment.dialogue(
          '你迟到了。',
          speakerId: 'c-lin',
          speakerName: '林合',
          emotion: '冷淡',
        ),
      ];

      final List<NarrativeSegment> back = segmentsFromJson(segmentsToJson(original));

      expect(back.length, 2, reason: '往返后段落数必须一致');
      expect(back[0].kind, SegmentKind.narration, reason: '往返后旁白类型必须一致');
      expect(back[0].text, '雨更大了。', reason: '往返后旁白正文必须一致');
      expect(back[1].kind, SegmentKind.dialogue, reason: '往返后台词类型必须一致');
      expect(back[1].text, '你迟到了。', reason: '往返后台词正文必须一致');
      expect(back[1].speakerId, 'c-lin', reason: '往返后 speakerId 必须保留');
      expect(back[1].speakerName, '林合', reason: '往返后 speakerName 必须保留');
      expect(back[1].emotion, '冷淡', reason: '往返后 emotion 必须保留');
    });

    test('坏 JSON 与空值都返回空列表，不抛异常', () {
      expect(segmentsFromJson(null), isEmpty, reason: 'null 应视为没有分段（旧消息）');
      expect(segmentsFromJson(''), isEmpty, reason: '空串应视为没有分段');
      expect(segmentsFromJson('not json'), isEmpty, reason: '损坏的 JSON 不能让整条消息读不出来');
      expect(segmentsFromJson('{"a":1}'), isEmpty, reason: '顶层不是数组时同样安全返回空');
      expect(segmentsFromJson('[]'), isEmpty, reason: '空数组应返回空列表');
    });

    test('segmentsToPlainText 用「」包裹台词并带上角色名', () {
      const List<NarrativeSegment> segments = <NarrativeSegment>[
        NarrativeSegment.narration('雨更大了。'),
        NarrativeSegment.dialogue('你迟到了。', speakerName: '林合'),
        NarrativeSegment.dialogue('我没有。'),
      ];

      final String text = segmentsToPlainText(segments);

      expect(text.contains('林合：「你迟到了。」'), isTrue,
          reason: '台词纯文本必须带角色名与直角引号，导出/搜索时才不丢说话人');
      expect(text.contains('台词：「我没有。」'), isTrue,
          reason: '没有角色名的台词要用「台词」占位，不能变成裸引号');
      expect(text.contains('雨更大了。'), isTrue, reason: '旁白必须原样出现在纯文本里');
    });
  });

  group('流式清洗', () {
    test('sanitizeProse 去掉 ```state 块与 <think> 内容', () {
      const String raw = '正文。\n```state\n{"ops":[{"kind":"set"}]}\n```\n'
          '<think>内心盘算</think>尾巴。';

      final String clean = sanitizeProse(raw);

      expect(clean, contains('正文。'), reason: '小说正文必须保留');
      expect(clean, contains('尾巴。'), reason: '状态块之后仍在继续的正文必须保留');
      expect(clean.contains('ops'), isFalse, reason: '状态补丁 JSON 绝不能出现在阅读界面');
      expect(clean.contains('state'), isFalse, reason: '```state 围栏本身必须被删掉');
      expect(clean.contains('内心盘算'), isFalse, reason: '<think> 推理内容不得进入正文');
    });

    test('sanitizeProse 隐藏未闭合的 ```state 之后的所有内容', () {
      const String raw = '正文。\n```state\n{"ops":[{"kind":"set","path":"scene';

      final String clean = sanitizeProse(raw);

      expect(clean, '正文。', reason: '未闭合围栏之后的半截 JSON 必须整体隐藏，只留围栏前的正文');
    });

    test('流式逐块 push 时完整 ```state 块的内容从不泄漏', () {
      final StreamSanitizer s = StreamSanitizer();
      final StringBuffer shown = StringBuffer();
      for (final String chunk in <String>[
        '正文。',
        '\n```state\n{"ops":[{"kind":"set","path":"scene.weather"}]}\n```',
        '\n尾巴。',
      ]) {
        shown.write(s.push(chunk));
      }
      shown.write(s.flush());

      final String out = shown.toString();
      expect(out.contains('ops'), isFalse, reason: '逐块流式输出绝不能闪现状态补丁内容');
      expect(out.contains('`'), isFalse, reason: '围栏反引号不得泄漏给读者');
      expect(out, contains('正文。'), reason: '正文必须照常流出');
      expect(out, contains('尾巴。'), reason: '围栏结束后的正文必须继续流出');
      expect(
        out,
        sanitizeProse('正文。\n```state\n{"ops":[{"kind":"set","path":"scene.weather"}]}\n```\n尾巴。'),
        reason: '清洗后的流式结果应与一次性清洗逐字节一致（允许状态块位置留下换行）',
      );
    });

    test('flush 后拼接结果等于 sanitizeProse(全文)', () {
      final StreamSanitizer s = StreamSanitizer();
      const List<String> chunks = <String>['甲<thi', 'nk>内心</thi', 'nk>乙。'];
      final StringBuffer shown = StringBuffer();
      for (final String chunk in chunks) {
        shown.write(s.push(chunk));
      }
      shown.write(s.flush());

      expect(shown.toString(), sanitizeProse(chunks.join()),
          reason: '分段推送与一次性清洗必须得到同一结果，否则流式与重放会显示不同文本');
      expect(shown.toString(), '甲乙。', reason: '被 <think> 包住的内容必须在逐块模式下也不泄漏');
    });

    test('半个围栏标记必须被 hold 住，visible 不得泄漏反引号', () {
      final StreamSanitizer s = StreamSanitizer();
      final String emitted = s.push('```sta');

      expect(s.visible, isEmpty,
          reason: '只收到半个围栏时必须什么都不显示，否则读者会看到游离的反引号');
      expect(emitted, isEmpty, reason: 'push 的返回值是真正追加到界面的文本，半截围栏不能追加');
    });
  });
}
