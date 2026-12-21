// 不变式（文风 UI 冒烟）：文风列表、新建 sheet、效果预览、删除确认这四条用户路径
// 打开时都不得抛异常，并且确实读写 StoryDao 背后的同一份数据（数量增/减、绑定标记）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/app/seed.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/style/style_editor_page.dart';

late AppRuntime _rt;
late String _storyId;

/// 种一个可用的库：种子故事已绑定「硬冷黑白」，另有全局「潮湿抒情」。
Future<void> _seed() async {
  _rt = AppRuntime.fromDatabase(
    AppDatabase.inMemory(),
    clock: FixedClock(DateTime.utc(2026, 1, 1, 12)),
    secrets: MemorySecretStore(),
  );
  await seedIfEmpty(_rt);
  _storyId = _rt.stories.recent(limit: 5).first.id;
}

/// 从真实入口 [openStyleEditor] 进入页面（走 Navigator.push，而不是直接 pump 页面）。
Future<void> _openEditor(WidgetTester tester) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) => Center(
              child: TextButton(
                onPressed: () => openStyleEditor(context, storyId: _storyId),
                child: const Text('open-style-editor'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open-style-editor'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() async {
    await _seed();
  });

  tearDown(() async {
    await _rt.close();
  });

  testWidgets('打开文风页：列出种子里的两个文风，且只有绑定项带「当前」标记', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final List<StyleProfile> before = _rt.styles.all(storyId: _storyId);
    expect(before.length, 2, reason: '前置：种子应提供「硬冷黑白」「潮湿抒情」两个文风');

    await _openEditor(tester);

    expect(find.text('文风'), findsWidgets, reason: '文风页标题必须出现，否则用户不知道自己在哪');
    expect(find.text('硬冷黑白'), findsWidgets, reason: '列表必须显示种子文风「硬冷黑白」');
    expect(find.text('潮湿抒情'), findsWidgets, reason: '列表必须显示种子文风「潮湿抒情」');
    expect(find.text('当前'), findsOneWidget, reason: '只有被故事绑定的那个文风应带「当前」角标');
    expect(tester.takeException(), isNull, reason: '打开文风页就抛异常说明新 UI 不可用');
  });

  testWidgets('从空白新建并保存：名称落库、列表数量 +1', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final int before = _rt.styles.all(storyId: _storyId).length;
    await _openEditor(tester);

    await tester.tap(find.text('新建'));
    await tester.pumpAndSettle();
    expect(find.text('从空白新建'), findsOneWidget, reason: '新建入口应提供「从空白新建」');

    await tester.tap(find.text('从空白新建'));
    await tester.pumpAndSettle();
    expect(find.text('新建文风'), findsOneWidget, reason: '应从底部弹出新建文风 sheet');

    await tester.enterText(find.widgetWithText(TextField, '名称'), '雨夜短句');
    await tester.pump();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    final List<StyleProfile> after = _rt.styles.all(storyId: _storyId);
    expect(after.length, before + 1, reason: '保存后文风数量必须 +1，否则数据没有真正写入');
    expect(after.map((StyleProfile s) => s.name), contains('雨夜短句'),
        reason: '新文风名称必须写进 DAO 并出现在列表里');
    expect(tester.takeException(), isNull, reason: '新建/保存流程不得抛异常');
  });

  testWidgets('效果预览渲染权威 buildStyleGuide 文本（含「写作风格：」）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openEditor(tester);

    // 点列表里的卡片（当前文风卡片在上面，列表项用 last 取到列表那张）。
    await tester.tap(find.text('硬冷黑白').last);
    await tester.pumpAndSettle();
    expect(find.text('编辑文风'), findsOneWidget, reason: '点卡片应打开编辑 sheet');

    await tester.tap(find.text('效果预览'));
    await tester.pumpAndSettle();

    final Finder guide = find.byWidgetPredicate(
      (Widget w) => w is SelectableText && (w.data ?? '').contains('写作风格：'),
    );
    expect(guide, findsWidgets,
        reason: '效果预览必须直接渲染 buildStyleGuide 的权威文本，而不是编辑器自己的摘要');
    expect(tester.takeException(), isNull, reason: '展开效果预览不得抛异常');
  });

  testWidgets('删除非当前绑定的文风：确认后数量 -1，绑定项保留', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final int before = _rt.styles.all(storyId: _storyId).length;
    await _openEditor(tester);

    final Finder card = find.ancestor(
      of: find.text('潮湿抒情'),
      matching: find.byType(Card),
    );
    await tester.tap(find.descendant(of: card.first, matching: find.byIcon(Icons.more_vert)));
    await tester.pumpAndSettle();

    await tester.tap(find.text('删除'));
    await tester.pumpAndSettle();
    expect(find.textContaining('确定删除「潮湿抒情」吗？'), findsOneWidget,
        reason: '删除必须先弹出确认对话框，不能一点就删');

    await tester.tap(find.widgetWithText(FilledButton, '删除'));
    await tester.pumpAndSettle();

    final List<StyleProfile> after = _rt.styles.all(storyId: _storyId);
    expect(after.length, before - 1, reason: '确认删除后文风数量必须 -1');
    expect(after.map((StyleProfile s) => s.name), isNot(contains('潮湿抒情')),
        reason: '被删除的文风不能再出现在列表里');
    expect(after.map((StyleProfile s) => s.name), contains('硬冷黑白'),
        reason: '删除一个非绑定文风不得顺手删掉当前绑定项');
    expect(tester.takeException(), isNull, reason: '删除确认流程不得抛异常');
  });
}
