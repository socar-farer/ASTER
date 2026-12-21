// 不变式（创作工坊 UI 冒烟）：真实页面必须能走通完整用户路径——
// 选模式 → 选世界 → AI 访谈 → 草稿自动成形 → 手动编辑加锁 → 保存落库；
// 以及中途退出后再进来能恢复会话。全部走真实 WorkshopPage + 真实 DAO，
// 只有网络适配器是假的（与 e2e 冒烟同一 seam）。
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/workshop.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/workshop_dao.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/workshop/workshop_page.dart';

class _SeqIds {
  int _n = 0;

  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _ScriptedAdapter implements TextAdapter {
  String reply = '她叫什么名字？';
  final List<GenerationRequest> requests = <GenerationRequest>[];

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    requests.add(request);
    yield GenerationChunk(delta: reply);
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    requests.add(request);
    return GenerationResult(text: reply, usage: const TokenUsage());
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

late AppRuntime _rt;
late _ScriptedAdapter _adapter;
late WorkshopDao _dao;

void _seed() {
  _adapter = _ScriptedAdapter();
  _rt = AppRuntime.fromDatabase(
    AppDatabase.inMemory(),
    clock: FixedClock(DateTime.utc(2026, 12, 4, 12)),
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    textAdapterOverride: (ProviderProfile _) => _adapter,
  );
  _rt.providers.upsert(
    ProviderProfile(
      id: _rt.newId(),
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fake-1',
      createdAt: DateTime.utc(2026),
      updatedAt: DateTime.utc(2026),
    ),
  );
  _dao = WorkshopDao(_rt.db);
}

Future<void> _pump(WidgetTester tester) async {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(
    ProviderScope(
      overrides: <Override>[runtimeProvider.overrideWithValue(_rt)],
      child: const MaterialApp(home: WorkshopPage()),
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  setUp(_seed);
  tearDown(() async => _rt.close());

  testWidgets('角色创作全流程：访谈 → 草稿成形 → 手动加锁 → 保存落库', (WidgetTester tester) async {
    await _pump(tester);

    // 模式选择页。
    expect(find.text('创作角色'), findsOneWidget);
    expect(find.text('创作世界'), findsOneWidget);
    expect(find.text('世界 + 角色'), findsOneWidget);

    await tester.tap(find.text('创作角色'));
    await tester.pumpAndSettle();

    // 世界选择：暂不绑定。
    expect(find.text('暂不绑定（保存时再选）'), findsOneWidget);
    await tester.tap(find.text('暂不绑定（保存时再选）'));
    await tester.pumpAndSettle();

    // kickoff 已发出，AI 的第一个问题出现在对话里。
    expect(find.text('她叫什么名字？'), findsOneWidget);
    expect(_adapter.requests, hasLength(1));

    // 回答并让模型更新草稿。
    _adapter.reply = '好，记下了。\n```draft\n{"character":{"name":"阿沅","role":"船医"}}\n```';
    await tester.enterText(find.byType(TextField).last, '阿沅，是个船医');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();

    expect(find.text('好，记下了。'), findsOneWidget);
    expect(find.textContaining('```draft'), findsNothing, reason: '机器块绝不能漏进聊天');

    // 草稿页：字段已被模型填好。
    await tester.tap(find.text('草稿'));
    await tester.pumpAndSettle();
    expect(find.widgetWithText(TextFormField, '名字'), findsOneWidget);
    expect(
      tester.widget<TextFormField>(find.widgetWithText(TextFormField, '名字')).initialValue,
      '阿沅',
    );

    // 手动改人设 → 加锁标记出现。
    await tester.enterText(find.widgetWithText(TextFormField, '人设'), '我亲手写的人设');
    await tester.pumpAndSettle();
    expect(find.text('已锁定：AI 不会改动这个字段'), findsOneWidget);

    // 保存：没有绑定世界 → 弹世界选择 → 新建一个。
    await tester.tap(find.text('保存角色'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('新建世界…'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField).last, '雾港');
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();

    final List<World> worlds = _rt.worlds.list();
    expect(worlds, hasLength(1));
    expect(worlds.first.title, '雾港');
    final List<Character> cast = _rt.worlds.characters(worlds.first.id);
    expect(cast, hasLength(1));
    expect(cast.first.name, '阿沅');
    expect(cast.first.persona, '我亲手写的人设');
    expect(find.text('已保存：阿沅'), findsOneWidget);
    expect(tester.takeException(), isNull);
    // 让 SnackBar 的定时器走完，避免测试结束时留下 pending timer。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  testWidgets('中途退出再进来：会话自动恢复', (WidgetTester tester) async {
    final DateTime now = DateTime.utc(2026, 12, 4, 12);
    _dao.save(WorkshopSession(
      mode: WorkshopMode.world,
      messages: <WorkshopMessage>[
        WorkshopMessage(role: 'user', content: '来个港口世界', at: now),
        WorkshopMessage(role: 'assistant', content: '什么年代？', at: now),
      ],
      world: const WorldDraft(title: '雾港'),
      createdAt: now,
      updatedAt: now,
    ));

    await _pump(tester);

    // 直接回到会话而不是模式选择页。
    expect(find.text('创作角色'), findsNothing);
    expect(find.text('来个港口世界'), findsOneWidget);
    expect(find.text('什么年代？'), findsOneWidget);
    expect(find.text('已恢复上次的创作进度'), findsOneWidget);

    await tester.tap(find.text('草稿'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextFormField>(find.widgetWithText(TextFormField, '世界标题')).initialValue,
      '雾港',
    );
    expect(tester.takeException(), isNull);
    // 让 SnackBar 的定时器走完，避免测试结束时留下 pending timer。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });

  testWidgets('世界创作：保存世界 + 世界书条目落库', (WidgetTester tester) async {
    await _pump(tester);
    await tester.tap(find.text('创作世界'));
    await tester.pumpAndSettle();

    _adapter.reply = '记下了。\n```draft\n'
        '{"world":{"title":"雾港","premise":"雨夜的港口"},'
        '"lore":[{"title":"灯塔","content":"夜航的地标","keys":["灯塔"]}]}';
    await tester.enterText(find.byType(TextField).last, '一个雨夜的港口世界');
    await tester.tap(find.byIcon(Icons.send));
    await tester.pumpAndSettle();

    await tester.tap(find.text('草稿'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存世界'));
    await tester.pumpAndSettle();

    final List<World> worlds = _rt.worlds.list();
    expect(worlds, hasLength(1));
    expect(worlds.first.title, '雾港');
    expect(_rt.worlds.lore(worlds.first.id), hasLength(1));
    expect(find.text('已保存：雾港'), findsOneWidget);
    expect(tester.takeException(), isNull);
    // 让 SnackBar 的定时器走完，避免测试结束时留下 pending timer。
    await tester.pump(const Duration(seconds: 3));
    await tester.pumpAndSettle();
  });
}