import 'dart:async';

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/play_controller.dart';
import 'package:aster_rp/features/play/play_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _HangingStreamAdapter implements TextAdapter {
  _HangingStreamAdapter(this.firstChunk);

  final String? firstChunk;
  final Completer<void> release = Completer<void>();
  final Completer<void> started = Completer<void>();
  bool cancelled = false;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    if (!started.isCompleted) started.complete();
    final String? text = firstChunk;
    if (text != null) yield GenerationChunk(delta: text);
    await release.future;
    if (cancelled) throw StateError('cancelled');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async =>
      const GenerationResult(text: '', usage: TokenUsage());

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {
    cancelled = true;
    if (!release.isCompleted) release.complete();
  }
}

Future<AppRuntime> _runtimeWithAdapter(_HangingStreamAdapter adapter) async {
  final AppDatabase db = AppDatabase.inMemory();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    secrets: MemorySecretStore(),
    textAdapterOverride: (_) => adapter,
  );
  final DateTime now = DateTime.utc(2026, 12, 24, 11);
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
      id: worldId,
      title: 'W',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: now,
      updatedAt: now));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '玩家'));
  rt.worlds.upsertCharacter(Character(id: 'c1', worldId: worldId, name: '林合', sortOrder: 1));
  final String storyId = 'story-widget';
  final String branchId = 'branch-widget';
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '流式底座测试',
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: now,
      updatedAt: now,
      settings: const StorySettings(suggestionsEnabled: false, summarizeEveryTurns: 100),
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: now),
  );
  rt.states.insertSnapshot(
      id: 'snap0',
      storyId: storyId,
      branchId: branchId,
      version: 0,
      seq: 0,
      state: StoryState(<String, Object?>{}),
      createdAt: now);
  final String providerId = rt.newId();
  rt.providers.upsert(
      ProviderProfile(
          id: providerId,
          name: 'fake',
          kind: ProviderKind.openAiCompatible,
          baseUrl: 'http://127.0.0.1:1/v1',
          defaultModel: 'm',
          createdAt: now,
          updatedAt: now),
      at: now);
  rt.auth.setGrant(
      storyId: storyId,
      providerId: providerId,
      category: DataCategory.chat,
      allowed: true,
      at: now);
  return rt;
}

void main() {
  testWidgets('preparing（尚无文本）时发送键位置显示可点击停止，点击后清 busy', (WidgetTester tester) async {
    final _HangingStreamAdapter adapter = _HangingStreamAdapter(null);
    final AppRuntime rt = await _runtimeWithAdapter(adapter);
    addTearDown(rt.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
        child: const MaterialApp(
          home: PlayPage(storyId: 'story-widget'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 100));

    await tester.enterText(find.byType(TextField).first, '先别出字');
    await tester.tap(find.widgetWithIcon(IconButton, Icons.arrow_upward));
    await tester.pump();
    await adapter.started.future;
    await tester.pump();

    expect(find.widgetWithIcon(IconButton, Icons.stop), findsOneWidget);
    final PlayController controller = ProviderScope.containerOf(
      tester.element(find.byType(PlayPage)),
    ).read(playControllerProvider('story-widget').notifier);
    expect(controller.state.busy, isTrue);

    await tester.tap(find.widgetWithIcon(IconButton, Icons.stop));
    await tester.pump();
    expect(controller.state.busy, isFalse);
    expect(find.widgetWithIcon(IconButton, Icons.stop), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('超长流式文本作为 ListView 内条目渲染，不撑破布局且可取消', (WidgetTester tester) async {
    final String longText =
        List<String>.generate(160, (int i) => '很长的流式段落 $i：雨点敲在铁皮棚上，没有尽头。').join('\n\n');
    final _HangingStreamAdapter adapter = _HangingStreamAdapter(longText);
    final AppRuntime rt = await _runtimeWithAdapter(adapter);
    addTearDown(rt.close);
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
        child: const MaterialApp(
          home: PlayPage(storyId: 'story-widget'),
        ),
      ),
    );
    await tester.pump(const Duration(milliseconds: 200));
    await tester.pump(const Duration(milliseconds: 100));

    await tester.enterText(find.byType(TextField).first, '开始长回复');
    await tester.tap(find.widgetWithIcon(IconButton, Icons.arrow_upward));
    await tester.pump();
    await adapter.started.future;
    await tester.pump(const Duration(milliseconds: 180));

    final Finder streamText = find.textContaining('很长的流式段落 159');
    expect(streamText, findsWidgets);
    expect(
      find.ancestor(of: streamText, matching: find.byType(ListView)),
      findsWidgets,
      reason: '流式占位必须在 ListView.builder 内，而不是无高度上限的外部兄弟节点',
    );
    expect(tester.takeException(), isNull);
    expect(find.widgetWithIcon(IconButton, Icons.stop), findsOneWidget);

    await tester.tap(find.widgetWithIcon(IconButton, Icons.stop));
    await tester.pump();
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
