// 保护不变式：正则管线按"阶段隔离 + order 升序 + 命中才计数"应用规则；单条规则
// 写错（非法 pattern）只会进 failures，绝不能让整段正文丢失或让后续规则停摆。
import 'package:test/test.dart';

import 'package:aster_rp/core/text/regex_pipeline.dart';

const RegexPipeline pipeline = RegexPipeline();

RegexRule rule(
  String id,
  String pattern,
  String replacement, {
  RegexStage stage = RegexStage.output,
  int order = 0,
  bool enabled = true,
  bool caseSensitive = false,
  String? storyId,
}) =>
    RegexRule(
      id: id,
      name: id,
      pattern: pattern,
      replacement: replacement,
      stage: stage,
      order: order,
      enabled: enabled,
      caseSensitive: caseSensitive,
      storyId: storyId,
    );

void main() {
  group('RegexPipeline 阶段隔离', () {
    test('只应用与请求阶段相同的规则', () {
      final List<RegexRule> rules = <RegexRule>[
        rule('in', 'x', 'IN', stage: RegexStage.input),
        rule('out', 'x', 'OUT', stage: RegexStage.output),
        rule('disp', 'x', 'DISP', stage: RegexStage.display),
      ];
      expect(pipeline.apply(rules, 'x', RegexStage.input).text, 'IN',
          reason: 'input 阶段不能执行 output/display 规则');
      expect(pipeline.apply(rules, 'x', RegexStage.output).text, 'OUT',
          reason: 'output 阶段不能执行 input/display 规则');
      expect(pipeline.apply(rules, 'x', RegexStage.display).text, 'DISP',
          reason: 'display 阶段不能执行生成阶段的规则');
    });

    test('关闭的规则被跳过', () {
      final List<RegexRule> rules = <RegexRule>[rule('off', 'x', 'Y', enabled: false)];
      final RegexApplication app = pipeline.apply(rules, 'x', RegexStage.output);
      expect(app.text, 'x', reason: '禁用规则不得改动文本');
      expect(app.changed, isFalse, reason: '没有任何命中时 changed 必须为 false');
    });

    test('属于其他故事的规则不串台', () {
      final List<RegexRule> rules = <RegexRule>[
        rule('global', 'a', 'A'),
        rule('other', 'b', 'B', storyId: 's2'),
        rule('mine', 'c', 'C', storyId: 's1'),
      ];
      const String text = 'abc';
      expect(pipeline.apply(rules, text, RegexStage.output, storyId: 's1').text, 'AbC',
          reason: '只应执行全局规则与当前故事的规则');
      expect(pipeline.apply(rules, text, RegexStage.output, storyId: 's2').text, 'ABc',
          reason: '切换到另一故事时规则集合必须随之切换');
      expect(pipeline.apply(rules, text, RegexStage.output).text, 'Abc',
          reason: '没有 storyId 时只应用全局规则');
    });
  });

  group('RegexPipeline 顺序与大小写', () {
    test('按 order 升序执行，顺序影响最终文本', () {
      // 若顺序正确：先 order=1 的 y->z（此时无 y），再 order=10 的 x->y，结果为 y。
      // 若顺序颠倒则输出 z。这是一条能区分"是否排序"的判别性断言。
      final List<RegexRule> rules = <RegexRule>[
        rule('late', 'x', 'y', order: 10),
        rule('early', 'y', 'z', order: 1),
      ];
      final RegexApplication app = pipeline.apply(rules, 'x', RegexStage.output);
      expect(app.text, 'y', reason: '规则必须按 order 升序执行，而不是按列表顺序');
    });

    test('同 order 时保持传入顺序', () {
      final List<RegexRule> rules = <RegexRule>[
        rule('a', 'x', 'y', order: 0),
        rule('b', 'y', 'z', order: 0),
      ];
      expect(pipeline.apply(rules, 'x', RegexStage.output).text, 'z',
          reason: 'order 相同时应先执行先传入的规则');
    });

    test('caseSensitive=false 时大小写不敏感匹配', () {
      final List<RegexRule> rules = <RegexRule>[rule('ci', 'HELLO', 'hi')];
      expect(pipeline.apply(rules, 'hello HELLO', RegexStage.output).text, 'hi hi',
          reason: '默认大小写不敏感，应命中两种写法');
    });

    test('caseSensitive=true 时只匹配原样大小写', () {
      final List<RegexRule> rules = <RegexRule>[rule('cs', 'HELLO', 'hi', caseSensitive: true)];
      expect(pipeline.apply(rules, 'hello HELLO', RegexStage.output).text, 'hello hi',
          reason: '开启大小写敏感后不能命中小写形式');
    });
  });

  group('RegexPipeline 命中统计与容错', () {
    test('hit 计数等于替换次数，未命中的规则不产生 hit', () {
      final List<RegexRule> rules = <RegexRule>[
        rule('many', 'a', 'A'),
        rule('none', 'zzz', 'Z'),
      ];
      final RegexApplication app = pipeline.apply(rules, 'a-a-a', RegexStage.output);
      expect(app.text, 'A-A-A', reason: '所有出现都应被替换');
      expect(app.hits.length, 1, reason: '只有真正命中的规则才进入 hits');
      expect(app.hits.single.ruleId, 'many', reason: 'hits 必须记录命中的规则 id');
      expect(app.hits.single.count, 3, reason: 'count 必须是实际替换次数');
      expect(app.changed, isTrue, reason: '有命中时 changed 必须为 true');
    });

    test('非法 pattern 只进入 failures，不抛异常且后续规则继续执行', () {
      final List<RegexRule> rules = <RegexRule>[
        rule('broken', '[', 'x'),
        rule('good', 'abc', 'XYZ'),
      ];
      final RegexApplication app = pipeline.apply(rules, 'abc', RegexStage.output);
      expect(app.failures.containsKey('broken'), isTrue,
          reason: '非法 pattern 必须被记录而不是让整段正文渲染失败');
      expect(app.failures['broken'], isNotEmpty, reason: 'failures 应带出可读的错误信息');
      expect(app.text, 'XYZ', reason: '坏规则之后的规则仍必须生效');
    });

    test('validatePattern 对合法/非法 pattern 给出可读结论', () {
      expect(pipeline.validatePattern('a+b'), isNull, reason: '合法 pattern 不应报告问题');
      expect(pipeline.validatePattern('['), isNotNull, reason: '非法 pattern 必须返回错误说明');
    });

    test('toTrace 只暴露 hits 与 failures，不含正文', () {
      final RegexApplication app = pipeline.apply(
        <RegexRule>[rule('r', 'a', 'b'), rule('bad', '(', 'x')],
        'a',
        RegexStage.output,
      );
      final Map<String, Object?> trace = app.toTrace();
      expect(trace.keys, containsAll(<String>['hits', 'failures']),
          reason: 'trace 必须足以在"为什么这么渲染"面板里复盘');
      expect(trace.containsKey('text'), isFalse, reason: 'trace 不应泄漏正文内容');
    });
  });
}
