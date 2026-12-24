// M3 P-04 regex pipeline, Tavern regex import mapping, depth/macro semantics and
// isolate timeout guard tests.
import 'dart:io';

import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/misc_dao.dart';
import 'package:aster_rp/core/tavern/regex_import.dart';
import 'package:aster_rp/core/text/regex_pipeline.dart';
import 'package:test/test.dart';

const RegexPipeline pipeline = RegexPipeline();

RegexRule makeRule(
  String id,
  String pattern,
  String replacement, {
  RegexStage stage = RegexStage.output,
  String placement = '',
  bool promptOnly = false,
  bool displayOnly = false,
  int order = 0,
  bool enabled = true,
  bool caseSensitive = false,
  int? minDepth,
  int? maxDepth,
  int substituteRegex = 0,
  Map<String, Object?> sourceJson = const <String, Object?>{},
}) =>
    RegexRule(
      id: id,
      name: id,
      pattern: pattern,
      replacement: replacement,
      stage: stage,
      placement: placement,
      promptOnly: promptOnly,
      displayOnly: displayOnly,
      order: order,
      enabled: enabled,
      caseSensitive: caseSensitive,
      minDepth: minDepth,
      maxDepth: maxDepth,
      substituteRegex: substituteRegex,
      sourceJson: sourceJson,
    );

void main() {
  group('RegexStage 与 RegexRule 兼容扩展', () {
    test('RegexStage 枚举索引保持 input=0 output=1 display=2，末尾追加 prompt/worldInfo', () {
      expect(RegexStage.input.index, 0);
      expect(RegexStage.output.index, 1);
      expect(RegexStage.display.index, 2);
      expect(RegexStage.prompt.index, 3);
      expect(RegexStage.worldInfo.index, 4);
      expect(RegexStage.values.length, 5);
    });

    test('copyWith 覆盖全部新字段并支持 clear 清空可空字段', () {
      const RegexRule base = RegexRule(
        id: 'r',
        name: 'n',
        pattern: 'p',
        replacement: 'q',
        stage: RegexStage.input,
        storyId: 's1',
        minDepth: 1,
        maxDepth: 3,
      );
      final RegexRule copied = base.copyWith(
        id: 'r2',
        name: 'n2',
        pattern: 'p2',
        replacement: 'q2',
        stage: RegexStage.worldInfo,
        enabled: false,
        order: 42,
        caseSensitive: true,
        storyId: 's2',
        placement: 'worldInfo',
        promptOnly: true,
        displayOnly: true,
        minDepth: 2,
        maxDepth: 5,
        runOnEdit: true,
        substituteRegex: 1,
        sourceJson: const <String, Object?>{'k': 'v'},
      );
      expect(copied.id, 'r2');
      expect(copied.storyId, 's2');
      expect(copied.minDepth, 2);
      expect(copied.maxDepth, 5);
      expect(copied.runOnEdit, isTrue);
      expect(copied.substituteRegex, 1);
      expect(copied.sourceJson['k'], 'v');
      expect(copied.placement, 'worldInfo');

      final RegexRule cleared = copied.copyWith(
        clearStoryId: true,
        clearMinDepth: true,
        clearMaxDepth: true,
      );
      expect(cleared.storyId, isNull);
      expect(cleared.minDepth, isNull);
      expect(cleared.maxDepth, isNull);
    });
  });

  group('捕获组展开 expandReplacement', () {
    test(r'$1/$2/$&/\$/\\ 与 $0 字面语义', () {
      final RegExp re = RegExp(r'(a)(b)');
      final Match m = re.firstMatch('ab')!;
      expect(RegexPipeline.expandReplacement(r'$2$1', m), 'ba');
      expect(RegexPipeline.expandReplacement(r'<$&>', m), '<ab>');
      expect(RegexPipeline.expandReplacement(r'\$1', m), r'$1');
      expect(RegexPipeline.expandReplacement(r'\\', m), r'\');
      expect(RegexPipeline.expandReplacement(r'$0', m), r'$0');
      expect(RegexPipeline.expandReplacement(r'cost \$5 for $1', m), r'cost $5 for a');
    });

    test(r'$10 JS 回退：组数>=10 取第 10 组，组数=1 回退 $1 + 字面 0', () {
      final Match m10 = RegExp(r'(a)(b)(c)(d)(e)(f)(g)(h)(i)(j)').firstMatch('abcdefghij')!;
      expect(RegexPipeline.expandReplacement(r'$10', m10), 'j');

      final Match m1 = RegExp(r'(a)').firstMatch('a')!;
      bool invalid = false;
      expect(
        RegexPipeline.expandReplacement(r'$10', m1, onInvalidGroup: () => invalid = true),
        'a0',
      );
      expect(invalid, isFalse, reason: r'$10 回退到存在的 $1 时不应报越界');
    });

    test('越界组展开空串不抛异常，无捕获组时 \$1 触发一次 onInvalidGroup', () {
      final Match mNoGroup = RegExp(r'a').firstMatch('a')!;
      int calls = 0;
      final String out = RegexPipeline.expandReplacement(
        r'[$1][$99]',
        mNoGroup,
        onInvalidGroup: () => calls++,
      );
      expect(out, '[][]');
      expect(calls, 2, reason: r'$1 与 $99 各越界一次');

      final Match m1 = RegExp(r'(a)').firstMatch('a')!;
      expect(RegexPipeline.expandReplacement(r'$99', m1), '', reason: r'$99 两位组号越界且一位 $9 也越界时整段为空');
      // 可选未参与匹配的捕获组返回 null -> 空串，不算越界。
      final Match mOpt = RegExp(r'(a)(b)?').firstMatch('a')!;
      bool optInvalid = false;
      expect(
        RegexPipeline.expandReplacement(r'<$2>', mOpt, onInvalidGroup: () => optInvalid = true),
        '<>',
      );
      expect(optInvalid, isFalse);
    });

    test('apply 遇到越界捕获组仍替换其余部分、记录 invalidGroupIds 与命中数，且不抛异常', () {
      final RegexRule r = makeRule('grp', r'(a)', r'[$3:$1]', order: 1);
      final RegexApplication app = pipeline.apply(<RegexRule>[r], 'a a', RegexStage.output);
      expect(app.text, '[:a] [:a]');
      expect(app.hits.length, 1);
      expect(app.hits.single.count, 2);
      expect(app.invalidGroupIds, contains('grp'));
      expect(app.failures['grp'], isNotEmpty);
      expect(app.toTrace().containsKey('text'), isFalse);
    });
  });

  group('/pattern/flags 解析与替换', () {
    test('/hello/gi 全局大小写不敏感替换，显式 i 覆盖 caseSensitive=true', () {
      final RegexRule r = makeRule('ci', '/hello/gi', 'hi', caseSensitive: true);
      final RegexApplication app =
          pipeline.apply(<RegexRule>[r], 'Hello hELLO hello HELLO!', RegexStage.output);
      expect(app.text, 'hi hi hi hi!');
    });

    test(r'm 多行 ^/$ 与 s dotAll 标志生效', () {
      final RegexRule multiline = makeRule('m', '/^foo/gm', 'X', caseSensitive: true);
      expect(
        pipeline.apply(<RegexRule>[multiline], 'foo\nbar\nfoo', RegexStage.output).text,
        'X\nbar\nX',
      );
      final RegexRule dotAll = makeRule('s', '/a.b/s', 'Z');
      expect(
        pipeline.apply(<RegexRule>[dotAll], 'a\nb axb', RegexStage.output).text,
        'Z Z',
      );
    });

    test('未知 flag（如 u/y）不崩溃且解析到 unknownFlags；u 忽略后正常替换', () {
      final ParsedRegexPattern parsed = RegexPipeline.parsePattern('/abc/guy');
      expect(parsed.hasDelimiters, isTrue);
      expect(parsed.pattern, 'abc');
      expect(parsed.global, isTrue);
      expect(parsed.unknownFlags, <String>['u', 'y']);

      final RegexApplication app = pipeline.apply(
        <RegexRule>[makeRule('u', '/abc/gu', 'Q')],
        'abc ABC',
        RegexStage.output,
      );
      expect(app.text, 'Q Q', reason: 'u 被忽略且默认 caseSensitive=false 时全局替换成功');
      expect(app.failures, isEmpty);
    });

    test(r'\/ 转义还原为 / 并正确匹配', () {
      final ParsedRegexPattern parsed = RegexPipeline.parsePattern(r'/foo\/bar/gi');
      expect(parsed.hasDelimiters, isTrue);
      expect(parsed.pattern, 'foo/bar');
      expect(parsed.caseSensitive, isFalse);

      final RegexApplication app = pipeline.apply(
        <RegexRule>[makeRule('esc', r'/foo\/bar/g', 'OK')],
        'foo/bar FOO/BAR',
        RegexStage.output,
        // 无 i 的 /.../ 遵循规则 caseSensitive（默认 false），两条写法都命中。
      );
      expect(app.text, 'OK OK');
    });

    test('无 i 的 /.../ 遵循规则 caseSensitive；普通 pattern 遵循 caseSensitive 默认', () {
      final ParsedRegexPattern p1 = RegexPipeline.parsePattern('/Hello/g');
      expect(p1.caseSensitive, isFalse, reason: 'defaultCaseSensitive 默认 false');
      final ParsedRegexPattern p2 =
          RegexPipeline.parsePattern('/Hello/g', defaultCaseSensitive: true);
      expect(p2.caseSensitive, isTrue);

      final ParsedRegexPattern nonLetterSuffix = RegexPipeline.parsePattern('/foo/g1');
      expect(nonLetterSuffix.hasDelimiters, isFalse);

      expect(
        pipeline.apply(
          <RegexRule>[makeRule('cs', 'abc', 'X', caseSensitive: true)],
          'abc ABC',
          RegexStage.output,
        ).text,
        'X ABC',
      );
      expect(
        pipeline.apply(
          <RegexRule>[makeRule('plainCi', 'abc', 'X')],
          'abc ABC',
          RegexStage.output,
        ).text,
        'X X',
      );
    });
  });

  group('酒馆 JSON 解析与 placement 映射', () {
    test('非 JSON / 非对象项容错并写 warnings，支持单对象、数组和 regexes 包装', () {
      final List<String> warnings = <String>[];
      expect(parseTavernRegexScripts('not json', warnings: warnings), isEmpty);
      expect(warnings, isNotEmpty);

      warnings.clear();
      final List<TavernRegexScript> mixed =
          parseTavernRegexScripts('[123, {"scriptName":"ok","findRegex":"a"}]', warnings: warnings);
      expect(mixed.length, 1);
      expect(mixed.single.scriptName, 'ok');
      expect(warnings.length, 1);

      final List<TavernRegexScript> single = parseTavernRegexScripts(
        '{"scriptName":"one","findRegex":"a","placement":2}',
      );
      expect(single.length, 1);
      expect(single.single.placements, <int>[2]);
      expect(single.single.rawPlacement, 2);
    });

    test('五种官方 placement 映射目标、isExecutable 与执行标签', () {
      final List<TavernRegexScript> scripts = parseTavernRegexScripts('''
[
 {"id":"p1","scriptName":"in","findRegex":"a","replaceString":"A","placement":[1]},
 {"id":"p2","scriptName":"out","findRegex":"b","replaceString":"B","placement":[2]},
 {"id":"p5","scriptName":"wi","findRegex":"c","replaceString":"C","placement":[5]},
 {"id":"p3","scriptName":"slash","findRegex":"d","replaceString":"D","placement":[3]},
 {"id":"p6","scriptName":"rea","findRegex":"e","replaceString":"E","placement":[6]}
]
''');
      expect(scripts.length, 5);
      final List<List<TavernRegexRuleCandidate>> cands =
          scripts.map((TavernRegexScript s) => s.candidates()).toList();
      for (final List<TavernRegexRuleCandidate> c in cands) {
        expect(c.length, 1);
      }

      final RegexRule r1 = cands[0].single.rule;
      expect(r1.stage, RegexStage.input);
      expect(r1.placement, 'userInput');
      expect(r1.executionStage, RegexStage.input);
      expect(r1.executionTargetLabel, 'input');
      expect(r1.isExecutable, isTrue);

      final RegexRule r2 = cands[1].single.rule;
      expect(r2.stage, RegexStage.prompt);
      expect(r2.placement, 'prompt');
      expect(r2.executionStage, RegexStage.prompt);
      expect(r2.executionTargetLabel, 'prompt');

      final RegexRule r5 = cands[2].single.rule;
      expect(r5.stage, RegexStage.worldInfo);
      expect(r5.placement, 'worldInfo');
      expect(r5.executionStage, RegexStage.worldInfo);
      expect(r5.executionTargetLabel, 'worldInfo');
      expect(cands[2].single.targetDescription, contains('在世界书内容注入提示词前套用'));

      final RegexRule r3 = cands[3].single.rule;
      expect(r3.placement, 'slashCommand');
      expect(r3.isExecutable, isFalse);
      expect(r3.executionTargetLabel, 'save_only');
      expect(cands[3].single.warnings.join('\n'), contains('仅保存'));
      expect(cands[3].single.warnings.join('\n'), contains('斜杠命令'));

      final RegexRule r6 = cands[4].single.rule;
      expect(r6.placement, 'reasoning');
      expect(r6.isExecutable, isFalse);
      expect(r6.executionTargetLabel, 'save_only');
      expect(cands[4].single.warnings.join('\n'), contains('仅保存'));

      // save-only rules never auto-execute even when matching their storage stage.
      final RegexApplication outApp = pipeline.apply(
        <RegexRule>[r3.copyWith(stage: RegexStage.output), r6],
        'abc',
        RegexStage.output,
      );
      expect(outApp.text, 'abc');
      expect(outApp.hits, isEmpty);
    });

    test('未知 placement、未知 flag、substituteRegex=2 黄字提示；多 placement 拆分独立规则', () {
      final List<TavernRegexScript> unknown =
          parseTavernRegexScripts('{"scriptName":"u","findRegex":"/a/gu","placement":[99]}');
      final TavernRegexRuleCandidate uc = unknown.single.candidates().single;
      expect(uc.rule.isExecutable, isFalse);
      expect(uc.targetLabel, 'save_only');
      expect(uc.warnings.join('\n'), contains('未知 placement'));
      expect(uc.warnings.join('\n'), contains('flag u'));

      final List<TavernRegexScript> sub2 = parseTavernRegexScripts(
        '{"scriptName":"s2","findRegex":"a","placement":[2],"substituteRegex":"2"}',
      );
      final TavernRegexRuleCandidate s2c = sub2.single.candidates().single;
      expect(s2c.rule.substituteRegex, 2, reason: '原始 substituteRegex=2 必须保留在规则上');
      expect(s2c.warnings.join('\n'), contains('降级为 1（替换后匹配）执行'));

      final List<TavernRegexScript> multi =
          parseTavernRegexScripts('{"scriptName":"m","findRegex":"x","placement":[1,2]}');
      final List<TavernRegexRuleCandidate> mc = multi.single.candidates(baseId: 'b');
      expect(mc.length, 2);
      expect(mc.every((TavernRegexRuleCandidate c) => c.splitNote), isTrue);
      expect(mc.map((TavernRegexRuleCandidate c) => c.rule.id).toSet().length, 2);
      expect(mc[0].rule.placement, 'userInput');
      expect(mc[1].rule.placement, 'prompt');
      expect(
          mc.every((TavernRegexRuleCandidate c) => c.rule.sourceJson['scriptName'] == 'm'), isTrue);
    });

    test('promptOnly 强制 Prompt 优先于 placement 1 与 markdownOnly；markdownOnly 走 display', () {
      final List<TavernRegexScript> scripts = parseTavernRegexScripts('''
[
 {"scriptName":"po","findRegex":"cat","replaceString":"dog","placement":[1,2],"promptOnly":true},
 {"scriptName":"md","findRegex":"hide","replaceString":"","placement":[2],"markdownOnly":true,"promptOnly":false}
]
''');
      final List<RegexRule> poRules = scripts[0].toRuleDrafts();
      expect(poRules.length, 2);
      for (final RegexRule r in poRules) {
        expect(r.executionStage, RegexStage.prompt,
            reason: 'promptOnly 即使 placement 含 1 也强制 prompt');
        expect(r.promptOnly, isTrue);
        expect(r.displayOnly, isFalse);
        expect(r.executionTargetLabel, 'prompt');
      }
      final RegexApplication poPrompt = pipeline.apply(poRules, 'cat', RegexStage.prompt);
      expect(poPrompt.text, 'dog');
      final RegexApplication poInput = pipeline.apply(poRules, 'cat', RegexStage.input);
      expect(poInput.text, 'cat', reason: 'promptOnly 不得改动发送前原文阶段');

      final RegexRule mdRule = scripts[1].toRuleDrafts().single;
      expect(mdRule.stage, RegexStage.display);
      expect(mdRule.placement, 'display');
      expect(mdRule.displayOnly, isTrue);
      expect(mdRule.executionStage, RegexStage.display);
      expect(pipeline.apply(<RegexRule>[mdRule], 'x hide y', RegexStage.display).text, 'x  y');
      expect(pipeline.apply(<RegexRule>[mdRule], 'x hide y', RegexStage.prompt).text, 'x hide y');
    });

    test('minDepth=1 maxDepth=3 的 depth 0/1/3/4 边界精确断言', () {
      final RegexRule r = makeRule('depth', 'SECRET', 'MASK', minDepth: 1, maxDepth: 3);
      expect(r.appliesToDepth(0), isFalse);
      expect(r.appliesToDepth(1), isTrue);
      expect(r.appliesToDepth(2), isTrue);
      expect(r.appliesToDepth(3), isTrue);
      expect(r.appliesToDepth(4), isFalse);

      expect(pipeline.apply(<RegexRule>[r], 'SECRET', RegexStage.output, depth: 0).text, 'SECRET');
      expect(pipeline.apply(<RegexRule>[r], 'SECRET', RegexStage.output, depth: 1).text, 'MASK');
      expect(pipeline.apply(<RegexRule>[r], 'SECRET', RegexStage.output, depth: 3).text, 'MASK');
      expect(pipeline.apply(<RegexRule>[r], 'SECRET', RegexStage.output, depth: 4).text, 'SECRET');
    });

    test('substituteRegex 0 不替换宏、1 RAW 替换宏（大小写不敏感键）、2 降级按 1 执行', () {
      final RegexRule sub0 = makeRule('sub0', '{{char}}', 'X', substituteRegex: 0);
      final RegexRule sub1 = makeRule('sub1', '{{char}}', 'X', substituteRegex: 1, order: 1);
      final RegexRule sub2 = makeRule('sub2', '{{CHAR}}', 'X', substituteRegex: 2, order: 2);

      const String sample = '林.合 和 林合 和 {{char}}';
      const Map<String, String> macros = <String, String>{'cHaR': '林.合'};

      final RegexApplication r0 =
          pipeline.apply(<RegexRule>[sub0], sample, RegexStage.output, macroValues: macros);
      expect(r0.text, '林.合 和 林合 和 X',
          reason: 'substituteRegex=0 不展开宏：只替换字面 {{char}} 子串，绝不命中宏值「林.合」');

      final RegexApplication r1 =
          pipeline.apply(<RegexRule>[sub1], sample, RegexStage.output, macroValues: macros);
      expect(r1.text, 'X 和 林合 和 {{char}}', reason: 'RAW 语义：宏值中的 . 作为正则通配符原样拼入 pattern');

      final RegexApplication r2 =
          pipeline.apply(<RegexRule>[sub2], '林.合', RegexStage.output, macroValues: macros);
      expect(r2.text, 'X', reason: 'substituteRegex=2 明确降级按 1 执行');
      expect(sub2.substituteRegex, 2);
    });

    test('substituteRegex=2 在 applyIsolated 隔离执行中也按 1 替换宏', () async {
      final RegexRule sub2 = makeRule('sub2i', '{{char}}', 'ISO', substituteRegex: 2);
      final RegexApplication r = await pipeline.applyIsolated(
        <RegexRule>[sub2],
        '林合来了',
        RegexStage.output,
        macroValues: const <String, String>{'char': '林合'},
      );
      expect(r.text, 'ISO来了');
      expect(sub2.substituteRegex, 2);
    });

    test('RegexDao 落库读回保留 v11 新列与 sourceJson', () {
      final AppDatabase db = AppDatabase.inMemory();
      addTearDown(db.close);
      final RegexDao dao = RegexDao(db);
      final RegexRule rule = makeRule(
        'db1',
        '/a/gi',
        '\$1',
        stage: RegexStage.worldInfo,
        placement: 'worldInfo',
        minDepth: 1,
        maxDepth: 3,
        substituteRegex: 2,
        sourceJson: const <String, Object?>{
          'scriptName': 'orig',
          'placement': <int>[5]
        },
      ).copyWith(runOnEdit: true, storyId: 'story-x');
      dao.upsert(rule);
      final RegexRule read = dao.forStory('story-x').single;
      expect(read.placement, 'worldInfo');
      expect(read.stage, RegexStage.worldInfo);
      expect(read.minDepth, 1);
      expect(read.maxDepth, 3);
      expect(read.runOnEdit, isTrue);
      expect(read.substituteRegex, 2);
      expect(read.sourceJson['scriptName'], 'orig');
      expect(read.executionStage, RegexStage.worldInfo);

      dao.upsert(read.copyWith(storyId: null, clearStoryId: true, enabled: false));
      final RegexRule global = dao.forStory(null).single;
      expect(global.storyId, isNull);
      expect(global.enabled, isFalse);
    });
  });

  group('交付夹具 tavern_regex_pack.json', () {
    test('恰好 5 条标准酒馆脚本且映射与执行行为符合预期', () {
      final String raw = File('test/fixtures/tavern_regex_pack.json').readAsStringSync();
      final List<String> warnings = <String>[];
      final List<TavernRegexScript> scripts = parseTavernRegexScripts(raw, warnings: warnings);
      expect(warnings, isEmpty);
      expect(scripts.length, 5);

      final List<RegexRule> r = scripts.map((TavernRegexScript s) {
        final List<RegexRule> drafts = s.toRuleDrafts();
        expect(drafts.length, 1);
        return drafts.single;
      }).toList();

      // 1: $1 + gi, placement [1] promptOnly true -> prompt stage, substituteRegex 0.
      expect(r[0].promptOnly, isTrue);
      expect(r[0].executionStage, RegexStage.prompt);
      expect(r[0].substituteRegex, 0);
      expect(
        pipeline.apply(<RegexRule>[r[0]], 'hello Alice HELLO Bob', RegexStage.prompt).text,
        'Hi Alice Hi Bob',
      );

      // 2: /moonsecret/gi -> sunshine, placement [2] promptOnly true, substituteRegex 1.
      expect(r[1].promptOnly, isTrue);
      expect(r[1].executionStage, RegexStage.prompt);
      expect(r[1].substituteRegex, 1);
      expect(
        pipeline.apply(<RegexRule>[r[1]], 'MOONSECRET moonSecret', RegexStage.prompt).text,
        'sunshine sunshine',
      );

      // 3: minDepth 1..3 depth mask.
      expect(r[2].minDepth, 1);
      expect(r[2].maxDepth, 3);
      expect(r[2].executionStage, RegexStage.prompt);
      expect(
        pipeline.apply(<RegexRule>[r[2]], 'BRACKET_SECRET', RegexStage.prompt, depth: 0).text,
        'BRACKET_SECRET',
      );
      expect(
        pipeline.apply(<RegexRule>[r[2]], 'BRACKET_SECRET', RegexStage.prompt, depth: 2).text,
        'MASKED',
      );

      // 4: display only token removal.
      expect(r[3].sourceJson['markdownOnly'], isTrue);
      expect(r[3].displayOnly, isTrue);
      expect(r[3].executionStage, RegexStage.display);
      expect(
        pipeline.apply(<RegexRule>[r[3]], 'a DISPLAY_ONLY_TOKEN b', RegexStage.display).text,
        'a  b',
      );
      expect(
        pipeline.apply(<RegexRule>[r[3]], 'a DISPLAY_ONLY_TOKEN b', RegexStage.prompt).text,
        'a DISPLAY_ONLY_TOKEN b',
      );

      // 5: slash command save-only.
      expect(r[4].placement, 'slashCommand');
      expect(r[4].isExecutable, isFalse);
      expect(r[4].executionTargetLabel, 'save_only');
      expect(r[4].sourceJson['findRegex'], r[4].pattern);
      final RegexApplication manual = pipeline.apply(
        <RegexRule>[r[4].copyWith(placement: 'prompt')],
        'cmd hello world',
        RegexStage.prompt,
      );
      expect(manual.text, 'hello world');
    });
  });

  group('隔离超时保护 applyIsolated', () {
    test(r'(a+)+$ 在 120ms 超时被杀死且后续规则继续成功执行，2 秒内返回', () async {
      final RegexRule bomb = makeRule('bomb', r'(a+)+$', 'HACK', order: 1);
      final RegexRule tail = makeRule('tail', '!', 'SAFE', order: 2);
      expect(RegexPipeline.dangerousShape(bomb.pattern), isNotNull);

      final Stopwatch sw = Stopwatch()..start();
      final RegexApplication result = await pipeline.applyIsolated(
        <RegexRule>[bomb, tail],
        '${'a' * 60000}!',
        RegexStage.output,
        timeoutMs: 120,
      ).timeout(const Duration(seconds: 2));
      sw.stop();

      expect(sw.elapsed, lessThan(const Duration(seconds: 2)), reason: '超时 kill 必须在预算附近结束而不是挂起');
      expect(result.timedOutIds, contains('bomb'));
      expect(result.timedOutIds, isNot(contains('tail')));
      expect(result.failures['bomb'], isNotEmpty);
      expect(result.failures['bomb'], contains('正则超时已拦截'));
      expect(result.text, '${'a' * 60000}SAFE', reason: '超时的 bomb 不得污染文本，排在后面的正常规则必须继续生效');
      expect(result.hits.map((RegexHit h) => h.ruleId), contains('tail'));
      expect(result.toTrace()['timedOutIds'], contains('bomb'));
    });

    test('applyIsolated 不因 dangerousShape 预先拒绝（短输入可正常完成危险形状规则）', () async {
      final RegexRule risky = makeRule('risky', r'(a+)+', 'R', order: 1);
      final RegexApplication iso = await pipeline.applyIsolated(
        <RegexRule>[risky],
        'aaaa',
        RegexStage.output,
        timeoutMs: 500,
      );
      expect(iso.text, 'R');
      expect(iso.timedOutIds, isEmpty);

      final RegexApplication sync = pipeline.apply(
        <RegexRule>[risky],
        'aaaa',
        RegexStage.output,
      );
      expect(sync.text, 'aaaa');
      expect(sync.failures['risky'], isNotNull);
    });

    test('同步 apply 对灾难性 pattern 立即跳过不卡死；applyIsolated 正常规则展开捕获组与 flags', () async {
      final Stopwatch sw = Stopwatch()..start();
      final RegexApplication sync = pipeline.apply(
        <RegexRule>[
          makeRule('b', r'(a+)+$', 'B', order: 1),
          makeRule('ok', 'abc', 'OK', order: 2),
        ],
        'abc',
        RegexStage.output,
      );
      sw.stop();
      expect(sw.elapsedMilliseconds, lessThan(500));
      expect(sync.text, 'OK');
      expect(sync.failures['b'], isNotNull);

      final RegexApplication iso = await pipeline.applyIsolated(
        <RegexRule>[
          makeRule('off', 'a', 'NO', enabled: false),
          makeRule('cap', '/(ab)/gi', '<\$1>', order: 1),
          makeRule('bad', '[', 'x', order: 2),
          makeRule('end', 'z', 'Z', order: 3),
        ],
        'ab AB z',
        RegexStage.output,
        timeoutMs: 500,
      );
      expect(iso.text, '<ab> <AB> Z');
      expect(iso.hits.length, 2);
      expect(iso.failures['bad'], isNotNull);
      expect(iso.failures.containsKey('off'), isFalse);
    });
  });
}
