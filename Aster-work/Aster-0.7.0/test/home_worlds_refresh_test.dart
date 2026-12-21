// 回归（工坊保存 → 主页可见）：工坊保存世界只 bump dataRevision，而主页世界条
// 读的是缓存的 worldsProvider。它必须跟随 dataRevision 失效重查，否则新建的
// 世界永远不出现在主页，用户也就打不开世界页去导出角色卡。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/domain/workshop.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/creation_studio.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/home/home_page.dart';

void main() {
  testWidgets('工坊保存世界后，主页世界条立即可见（无需手动刷新）', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final DateTime now = DateTime.utc(2026, 12, 4, 12);
    final AppRuntime rt = AppRuntime.fromDatabase(
      AppDatabase.inMemory(),
      clock: FixedClock(now),
      secrets: MemorySecretStore(),
    );
    addTearDown(rt.close);

    final ProviderContainer container = ProviderContainer(
      overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: const MaterialApp(home: HomePage()),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('工坊新世界'), findsNothing, reason: '前置：世界里还没有这一条');

    // 模拟工坊保存：写库 + bump dataRevision（与 workshop_page._saveWorld 相同）。
    final CreationStudio studio = CreationStudio(rt);
    WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
    s = studio.mergeDraft(s, <String, Object?>{
      'world': <String, Object?>{'title': '工坊新世界', 'premise': '雨夜码头'},
    });
    studio.saveWorld(s);
    container.read(dataRevisionProvider.notifier).state++;
    await tester.pumpAndSettle();

    expect(find.text('工坊新世界'), findsOneWidget,
        reason: '保存后主页世界条必须立即出现新世界，否则用户找不到也导出不了');

    // worldsProvider 本身也要反映新行（其他读取方依赖它）。
    final List<World> worlds = await container.read(worldsProvider.future);
    expect(worlds.any((World w) => w.title == '工坊新世界'), isTrue);
  });
}