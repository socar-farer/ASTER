// Widget tests for M3 regex editor: Tavern JSON import preview + commit,
// isolated live test-run dialog, and manual rule authoring.
import 'dart:io';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/text/regex_pipeline.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/experts/regex_editor_page.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

late AppRuntime _rt;
late String _storyId;
int _idSeq = 0;

Future<void> _seedRuntime() async {
  _idSeq = 0;
  _rt = AppRuntime.fromDatabase(
    AppDatabase.inMemory(),
    clock: FixedClock(DateTime.utc(2026, 12, 24, 12)),
    secrets: MemorySecretStore(),
    newId: () => 'gen-${++_idSeq}',
  );
  final DateTime now = DateTime.utc(2026, 12, 24, 12);
  const String worldId = 'w-regex-m3';
  _rt.worlds.upsert(World(
    id: worldId,
    title: '测试世界',
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: now,
    updatedAt: now,
  ));
  const String branchId = 'b-regex-m3';
  _storyId = 's-regex-m3';
  _rt.stories.create(
    Story(
      id: _storyId,
      worldId: worldId,
      title: '正则试跑故事',
      personaId: '',
      activeBranchId: branchId,
      createdAt: now,
      updatedAt: now,
    ),
    Branch(
      id: branchId,
      storyId: _storyId,
      name: '主线',
      isMain: true,
      createdAt: now,
    ),
  );
  _rt.messages.insert(Message(
    id: 'msg-user-1',
    storyId: _storyId,
    branchId: branchId,
    seq: 1,
    role: MessageRole.user,
    content: '玩家最近输入 moonsecret',
    createdAt: now,
  ));
  _rt.messages.insert(Message(
    id: 'msg-ai-1',
    storyId: _storyId,
    branchId: branchId,
    seq: 2,
    role: MessageRole.character,
    content: '林合说 moonsecret 再见',
    createdAt: now.add(const Duration(minutes: 1)),
  ));
}

Future<void> _pumpPage(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1080, 2200);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);

  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[
        runtimeProvider.overrideWithValue(_rt),
        stringsProvider.overrideWithValue(AppStrings.of('zh')),
      ],
      child: MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: RegexEditorPage(storyId: _storyId),
      ),
    ),
  );
  await tester.pumpAndSettle();
}

SelectableText _outputWidget(WidgetTester tester) =>
    tester.widget<SelectableText>(find.byKey(const Key('regex-trial-output')));

void main() {
  setUp(() async {
    await _seedRuntime();
  });

  tearDown(() async {
    await _rt.close();
  });

  testWidgets('页面启动展示 5 个阶段 Tab 且不溢出', (WidgetTester tester) async {
    await _pumpPage(tester);
    expect(find.text('输入'), findsOneWidget);
    expect(find.text('输出'), findsOneWidget);
    expect(find.text('显示'), findsOneWidget);
    expect(find.text('模型 Prompt'), findsOneWidget);
    expect(find.text('世界书'), findsOneWidget);
    expect(find.text('导入酒馆 JSON'), findsNothing); // icon button tooltip before long-press
    expect(find.byTooltip('导入酒馆 JSON'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('粘贴酒馆 JSON -> 预览 placement 与斜杠黄字 -> 默认全选导入落库', (WidgetTester tester) async {
    await _pumpPage(tester);
    final String pack = File('test/fixtures/tavern_regex_pack.json').readAsStringSync();
    expect(_rt.regexes.forStory(_storyId), isEmpty);

    await tester.tap(find.byKey(const Key('regex-import-tavern-button')));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('regex-paste-json-field')), pack);
    await tester.tap(find.byKey(const Key('regex-parse-preview')));
    await tester.pumpAndSettle();

    expect(find.text('解析到 5 个酒馆脚本'), findsOneWidget);
    expect(find.textContaining('SLASH_COMMAND'), findsWidgets);
    expect(find.textContaining('在世界书内容注入提示词前套用'), findsNothing);
    // Slash placement warning is rendered in amber yellow.
    final Finder slashWarning = find.text('不支持执行、仅保存（当前版本无斜杠命令脚本引擎）');
    expect(slashWarning, findsOneWidget);
    final Text warnText = tester.widget<Text>(slashWarning);
    expect(warnText.style?.color, Colors.amber);
    // promptOnly rule preview mentions it only touches Prompt, not stored text.
    expect(find.textContaining('只改模型 Prompt 副本'), findsWidgets);
    expect(tester.takeException(), isNull);

    await tester.tap(find.byKey(const Key('regex-confirm-import')));
    await tester.pumpAndSettle();

    final List<RegexRule> saved = _rt.regexes.forStory(_storyId);
    expect(saved.length, 5, reason: '默认全选 5 个候选规则全部落库到当前故事');
    expect(saved.every((RegexRule r) => r.storyId == _storyId), isTrue);

    final RegexRule slash = saved.singleWhere((RegexRule r) => r.placement == 'slashCommand');
    expect(slash.isExecutable, isFalse);
    expect(slash.executionTargetLabel, 'save_only');
    expect(slash.sourceJson['id'], 'm3-st-5-slash-cmd');

    final RegexRule displayRule = saved.singleWhere((RegexRule r) => r.placement == 'display');
    expect(displayRule.executionStage, RegexStage.display);
    expect(displayRule.displayOnly, isTrue);

    final List<RegexRule> promptRules =
        saved.where((RegexRule r) => r.placement == 'prompt').toList();
    expect(promptRules.length, 3);
    final RegexRule depthRule = promptRules.singleWhere((RegexRule r) => r.minDepth != null);
    expect(depthRule.minDepth, 1);
    expect(depthRule.maxDepth, 3);

    // Prompt tab lists prompt-mapped rules; card target label is visible.
    await tester.tap(find.text('模型 Prompt'));
    await tester.pumpAndSettle();
    expect(find.text('用户输入问候捕获'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('预览取消勾选与全局库作用域生效，多 placement 拆分为 input/prompt 两条', (WidgetTester tester) async {
    await _pumpPage(tester);
    await tester.tap(find.byKey(const Key('regex-import-tavern-button')));
    await tester.pumpAndSettle();

    const String json = '''
[
 {"scriptName":"双目标","findRegex":"foo","replaceString":"bar","placement":[1,2]},
 {"scriptName":"世界书","findRegex":"lore","replaceString":"LORE","placement":[5]},
 {"scriptName":"斜杠","findRegex":"/cmd/g","replaceString":"x","placement":[3]}
]
''';
    await tester.enterText(find.byKey(const Key('regex-paste-json-field')), json);
    await tester.tap(find.byKey(const Key('regex-parse-preview')));
    await tester.pumpAndSettle();

    expect(find.textContaining('按 placement 拆成 2 条规则'), findsWidgets);
    expect(find.textContaining('在世界书内容注入提示词前套用'), findsWidgets);
    // Uncheck the last candidate (index 3, slash save-only).
    await tester.ensureVisible(find.byKey(const Key('regex-import-check-3')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const Key('regex-import-check-3')));
    await tester.pumpAndSettle();

    // Choose global scope.
    await tester.tap(find.byKey(const Key('regex-import-scope-global')));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const Key('regex-confirm-import')));
    await tester.pumpAndSettle();

    final List<RegexRule> globals = _rt.regexes.forStory(null);
    expect(globals.length, 3, reason: '4 个候选取消勾选斜杠项后导入其余 3 条');
    expect(globals.every((RegexRule r) => r.storyId == null), isTrue);
    expect(globals.map((RegexRule r) => r.placement).toSet(),
        <String>{'userInput', 'prompt', 'worldInfo'});
    expect(_rt.regexes.forStory(_storyId).where((RegexRule r) => r.storyId == _storyId), isEmpty);
    expect(tester.takeException(), isNull);
  });

  testWidgets('试跑对话框：最近 AI 回复填充、运行试跑显示替换结果/匹配数、目标说明与 save_only 手动预览', (WidgetTester tester) async {
    final RegexRule promptRule = RegexRule(
      id: 'r-prompt-trial',
      name: '月光替换',
      pattern: '/moonsecret/gi',
      replacement: 'sunshine',
      stage: RegexStage.prompt,
      placement: 'prompt',
      promptOnly: true,
      storyId: _storyId,
      order: 1,
    );
    _rt.regexes.upsert(promptRule);
    final RegexRule slashRule = RegexRule(
      id: 'r-slash-trial',
      name: '斜杠仅保存',
      pattern: '/cmd/g',
      replacement: 'OK',
      stage: RegexStage.output,
      placement: 'slashCommand',
      storyId: _storyId,
      order: 2,
    );
    _rt.regexes.upsert(slashRule);

    await _pumpPage(tester);
    await tester.tap(find.text('模型 Prompt'));
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(Key('regex-trial-${promptRule.id}')));
    await tester.pumpAndSettle();

    expect(find.text('只改 Prompt，不改数据库原文'), findsOneWidget);

    // Use real async zone so real Timer + Isolate.spawn in applyIsolated run naturally.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('regex-use-last-ai')));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();

    expect(_outputWidget(tester).data, '林合说 sunshine 再见');
    expect(find.textContaining('匹配 1 次'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.enterText(
        find.byKey(const Key('regex-trial-sample')),
        'MOONSECRET moonsecret',
      );
      await tester.tap(find.byKey(const Key('regex-run-trial')));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();

    expect(_outputWidget(tester).data, 'sunshine sunshine');
    expect(find.textContaining('匹配 2 次'), findsOneWidget);
    expect(tester.takeException(), isNull);

    // Close dialog and test save-only rule manual preview.
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('输出'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(Key('regex-trial-${slashRule.id}')));
    await tester.pumpAndSettle();

    expect(find.text('手动预览，规则本身不自动执行（仅保存不执行）'), findsOneWidget);
    await tester.runAsync(() async {
      await tester.enterText(
        find.byKey(const Key('regex-trial-sample')),
        'cmd run',
      );
      await tester.tap(find.byKey(const Key('regex-run-trial')));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();
    expect(_outputWidget(tester).data, 'OK run');
    expect(tester.takeException(), isNull);
  });

  testWidgets('试跑对话框「最近一条玩家输入」按钮填充玩家消息', (WidgetTester tester) async {
    final RegexRule rule = RegexRule(
      id: 'r-input-trial',
      name: '输入试跑',
      pattern: 'moonsecret',
      replacement: 'sun',
      stage: RegexStage.input,
      storyId: _storyId,
    );
    _rt.regexes.upsert(rule);

    await _pumpPage(tester);
    await tester.tap(find.byKey(Key('regex-trial-${rule.id}')));
    await tester.pumpAndSettle();
    expect(find.text('输入发送前处理（作用于玩家发送的文本）'), findsOneWidget);

    await tester.runAsync(() async {
      await tester.tap(find.byKey(const Key('regex-use-last-user')));
      await Future<void>.delayed(const Duration(milliseconds: 500));
    });
    await tester.pumpAndSettle();

    expect(_outputWidget(tester).data, '玩家最近输入 sun');
    expect(tester.takeException(), isNull);
  });

  testWidgets('手动新建规则支持深度/substitute/目标选择，非法语法阻止保存，危险形状仅警告仍可保存', (WidgetTester tester) async {
    await _pumpPage(tester);
    await tester.tap(find.text('新增规则'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(const Key('regex-edit-name')), '自定义Prompt');
    await tester.enterText(find.byKey(const Key('regex-edit-pattern')), '[');
    await tester.tap(find.byKey(const Key('regex-edit-save')));
    await tester.pumpAndSettle();
    expect(find.byKey(const Key('regex-edit-save')), findsOneWidget, reason: '非法正则语法必须阻止保存并留在对话框');
    expect(_rt.regexes.forStory(_storyId), isEmpty);

    // Fix syntax to a nested-quantifier dangerous pattern -> warning shown, save allowed.
    await tester.enterText(find.byKey(const Key('regex-edit-pattern')), '(a+)+z');
    await tester.pumpAndSettle();
    expect(find.textContaining('静态风险提示'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('regex-edit-min-depth')), '1');
    await tester.enterText(find.byKey(const Key('regex-edit-max-depth')), '3');
    await tester.tap(find.byKey(const Key('regex-edit-save')));
    await tester.pumpAndSettle();

    final List<RegexRule> saved = _rt.regexes.forStory(_storyId);
    expect(saved.length, 1);
    expect(saved.single.name, '自定义Prompt');
    expect(saved.single.minDepth, 1);
    expect(saved.single.maxDepth, 3);
    expect(tester.takeException(), isNull);
  });
}
