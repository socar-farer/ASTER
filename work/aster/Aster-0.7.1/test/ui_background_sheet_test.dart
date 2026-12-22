// 不变式（聊天背景 UI 冒烟）：背景 sheet 打开即可见浓度滑杆与「清除背景」，
// 拖动后保存确实把 chatBackgroundOpacity 写回故事；清除后 chatBackgroundPath 变 null 且不动浓度。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/app/seed.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/background_sheet.dart';

late AppRuntime _rt;
late String _storyId;

/// 种一个可用的库：演示故事已带背景图与 0.16 的浓度。
Future<void> _seed() async {
  _rt = AppRuntime.fromDatabase(
    AppDatabase.inMemory(),
    clock: FixedClock(DateTime.utc(2026, 1, 1, 12)),
    secrets: MemorySecretStore(),
  );
  await seedIfEmpty(_rt);
  _storyId = _rt.stories.recent(limit: 5).first.id;
}

/// 从真实入口 [openBackgroundSheet] 打开底部 sheet。
Future<void> _openSheet(WidgetTester tester) async {
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
      child: MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (BuildContext context) => Center(
              child: TextButton(
                onPressed: () => openBackgroundSheet(context, storyId: _storyId),
                child: const Text('open-background-sheet'),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open-background-sheet'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() async {
    await _seed();
  });

  tearDown(() async {
    await _rt.close();
  });

  testWidgets('打开背景 sheet：浓度滑杆与「清除背景」都在，且不抛异常', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await _openSheet(tester);

    expect(find.text('聊天背景'), findsOneWidget, reason: 'sheet 标题必须出现');
    expect(find.byType(Slider), findsOneWidget, reason: '浓度必须可调，否则「背景浓淡」功能不存在');
    expect(find.text('清除背景'), findsOneWidget,
        reason: '有背景图时必须提供清除入口，否则用户无法去掉背景');
    expect(tester.takeException(), isNull, reason: '打开背景 sheet 就抛异常说明新 UI 不可用');
  });

  testWidgets('拖动浓度滑杆并保存：chatBackgroundOpacity 写回故事，背景图不丢', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    expect(_rt.stories.byId(_storyId)!.settings.chatBackgroundOpacity, 0.16,
        reason: '前置：种子故事背景浓度应为 0.16');
    final String? pathBefore = _rt.stories.byId(_storyId)!.settings.chatBackgroundPath;
    expect(pathBefore, isNotNull, reason: '前置：种子故事应带背景图');

    await _openSheet(tester);
    await tester.drag(find.byType(Slider), const Offset(400, 0));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    final double after = _rt.stories.byId(_storyId)!.settings.chatBackgroundOpacity;
    expect(after, greaterThan(0.16), reason: '把滑杆拖到更浓后保存，落库的浓度必须变大');
    expect(after, lessThanOrEqualTo(0.60), reason: '浓度必须被限制在滑杆范围内');
    expect(_rt.stories.byId(_storyId)!.settings.chatBackgroundPath, pathBefore,
        reason: '只调浓度不得清掉背景图');
    expect(tester.takeException(), isNull, reason: '拖动/保存背景浓度不得抛异常');
  });

  testWidgets('清除背景并保存：chatBackgroundPath 变 null，浓度保持不变', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final double opacityBefore = _rt.stories.byId(_storyId)!.settings.chatBackgroundOpacity;
    expect(_rt.stories.byId(_storyId)!.settings.chatBackgroundPath, isNotNull,
        reason: '前置：只有存在背景图时「清除背景」才是可用的');

    await _openSheet(tester);
    await tester.tap(find.text('清除背景'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '保存'));
    await tester.pumpAndSettle();

    expect(_rt.stories.byId(_storyId)!.settings.chatBackgroundPath, isNull,
        reason: '清除后必须把 chatBackgroundPath 真正置空，否则背景还在');
    expect(_rt.stories.byId(_storyId)!.settings.chatBackgroundOpacity, opacityBefore,
        reason: '清除背景图不应顺手改掉用户调好的浓度');
    expect(tester.takeException(), isNull, reason: '清除/保存背景不得抛异常');
  });
}
