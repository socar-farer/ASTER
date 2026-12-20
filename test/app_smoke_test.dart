// 保护不变式：冷启动（空库 → 迁移 → 种子 → 首页）必须能真正渲染出可玩的首页：
// 种子故事可见、新建入口（FAB）可点，而不是停在 loading/error 或空货架。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/app.dart';
import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/app/seed.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/secrets.dart';

void main() {
  testWidgets('空库冷启动 → 种子 → 首页展示「第三个雨夜」与新建 FAB', (WidgetTester tester) async {
    final AppRuntime rt = AppRuntime.fromDatabase(
      AppDatabase.inMemory(),
      clock: FixedClock(DateTime.utc(2026, 1, 1, 12)),
      secrets: MemorySecretStore(),
    );
    addTearDown(() async {
      await rt.close();
    });

    await seedIfEmpty(rt);

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
        child: const AsterApp(),
      ),
    );
    // FutureProvider 在首个微任务后完成；先用固定步长推进，再等动画收敛。
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pumpAndSettle();

    expect(find.text('第三个雨夜'), findsWidgets,
        reason: '种子故事必须出现在首页，否则新用户看到的是空货架');
    expect(
      find.byWidgetPredicate((Widget w) => w is FloatingActionButton),
      findsWidgets,
      reason: '首页必须提供新建入口（FAB），否则无法创建世界/故事',
    );
    expect(find.text('新故事'), findsWidgets,
        reason: 'FAB 的文案应可被用户理解');
    expect(find.byType(CircularProgressIndicator), findsNothing,
        reason: '首页不应停留在 loading 状态');
  });
}
