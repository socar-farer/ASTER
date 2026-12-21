// 不变式（大纲 UI 冒烟）：
// 1. 编辑页：写文本 → 拆分为节点，节点真实落库并出现在列表里；
// 2. 聊天面板：进度可见，勾选节点立即写库（绑定当前 head seq），
//    拖动推进速度滑杆把 pacing 写回故事设置。
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/app/seed.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/outline_editor_page.dart';
import 'package:aster_rp/features/play/outline_sheet.dart';

late AppRuntime _rt;
late String _storyId;

Future<void> _seed() async {
  _rt = AppRuntime.fromDatabase(
    AppDatabase.inMemory(),
    clock: FixedClock(DateTime.utc(2026, 12, 4, 12)),
    secrets: MemorySecretStore(),
  );
  await seedIfEmpty(_rt);
  _storyId = _rt.stories.recent(limit: 5).first.id;
}

void _bigView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  setUp(() async {
    await _seed();
  });

  tearDown(() async {
    await _rt.close();
  });

  testWidgets('编辑页：写大纲文本并规则拆分，节点落库且列表可见', (WidgetTester tester) async {
    _bigView(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
        child: MaterialApp(home: OutlineEditorPage(storyId: _storyId)),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('故事大纲'), findsOneWidget);
    expect(find.textContaining('还没有节点'), findsOneWidget, reason: '初始应提示先拆分');

    await tester.enterText(find.byType(TextField).first, '1. 开端：命案\n2. 调查：走访\n3. 结局：自首');
    await tester.tap(find.text('拆分为节点'));
    await tester.pumpAndSettle();

    final List<OutlineNode> nodes = _rt.outlineService.nodes(_storyId);
    expect(nodes.length, 3, reason: '拆分必须真实落库');
    expect(find.text('1. 开端：命案'), findsOneWidget);
    expect(find.text('3. 结局：自首'), findsOneWidget);
    expect(_rt.outlineService.outline(_storyId)!.text, contains('开端'),
        reason: '拆分同时应保存大纲文本');
    expect(tester.takeException(), isNull);
  });

  testWidgets('聊天面板：进度可见；勾选节点写库；拖速度滑杆写回 pacing', (WidgetTester tester) async {
    _bigView(tester);
    _rt.outlineService.setText(_storyId, '1. 开端\n2. 结局');
    _rt.outlineService.replaceNodes(_storyId, OutlineService.splitText('1. 开端\n2. 结局'));

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => Center(
                child: TextButton(
                  onPressed: () => showOutlineSheet(context, storyId: _storyId),
                  child: const Text('open-outline-sheet'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-outline-sheet'));
    await tester.pumpAndSettle();

    expect(find.text('大纲进度：0/2'), findsOneWidget);
    expect(find.text('AI 推进速度：5/10'), findsOneWidget);

    await tester.tap(find.byType(Checkbox).first);
    await tester.pumpAndSettle();
    expect(_rt.outlineService.nodes(_storyId).first.status, OutlineNodeStatus.done,
        reason: '勾选必须立即写库');
    expect(find.text('大纲进度：1/2'), findsOneWidget);

    await tester.drag(find.byType(Slider), const Offset(400, 0));
    await tester.pumpAndSettle();
    expect(_rt.stories.byId(_storyId)!.settings.pacing, greaterThan(5),
        reason: '拖动滑杆必须把 pacing 写回故事设置');
    expect(tester.takeException(), isNull);
  });

  testWidgets('聊天面板：已跳过的节点点整行不会被误标为完成', (WidgetTester tester) async {
    _bigView(tester);
    _rt.outlineService.setText(_storyId, '1. 开端\n2. 结局');
    _rt.outlineService.replaceNodes(_storyId, OutlineService.splitText('1. 开端\n2. 结局'));
    final OutlineNode first = _rt.outlineService.nodes(_storyId).first;
    _rt.outlineService.setStatus(first.id, OutlineNodeStatus.skipped);

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => Center(
                child: TextButton(
                  onPressed: () => showOutlineSheet(context, storyId: _storyId),
                  child: const Text('open-outline-sheet'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-outline-sheet'));
    await tester.pumpAndSettle();

    await tester.tap(find.text('1. 开端'));
    await tester.pumpAndSettle();
    expect(_rt.outlineService.nodes(_storyId).first.status, OutlineNodeStatus.skipped,
        reason: '跳过是用户的明确决定，点行不能悄悄改成完成');
    expect(tester.takeException(), isNull);
  });

  testWidgets('编辑页：未保存文本返回时先确认，确认后放弃修改', (WidgetTester tester) async {
    _bigView(tester);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
        child: MaterialApp(home: OutlineEditorPage(storyId: _storyId)),
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(find.byType(TextField).first, '1. 还没保存的新大纲');
    await tester.pumpAndSettle();

    final NavigatorState nav = tester.state<NavigatorState>(find.byType(Navigator).first);
    unawaited(nav.maybePop());
    await tester.pumpAndSettle();
    expect(find.text('大纲文本还没有保存，放弃修改并返回？'), findsOneWidget,
        reason: '未保存就返回必须先问，否则用户的修改会静默丢失');

    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(OutlineEditorPage), findsOneWidget, reason: '取消应留在编辑页');

    unawaited(nav.maybePop());
    await tester.pumpAndSettle();
    await tester.tap(find.text('确认'));
    await tester.pumpAndSettle();
    expect(find.byType(OutlineEditorPage), findsNothing);
    expect(_rt.outlineService.outline(_storyId)?.text ?? '', isNot(contains('还没保存')),
        reason: '放弃修改不应写库');
    expect(tester.takeException(), isNull);
  });
}