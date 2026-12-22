// 补全项回归：确定性派生工件精确输入缓存、每日 token 预算护栏、状态栏列表 chips 编辑。
import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/style.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/auto_image_prompt_service.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/core/services/style_extractor.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/status_bar.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ids {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 12, 6, 9);

class _Adapter implements TextAdapter {
  String completeText = '';
  String streamText = '雨夜的码头很安静。';
  int completeCalls = 0;
  int streamCalls = 0;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    streamCalls += 1;
    yield GenerationChunk(delta: streamText);
    yield const GenerationChunk(
      done: true,
      finishReason: 'stop',
      usage: TokenUsage(promptTokens: 80, completionTokens: 20),
    );
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    completeCalls += 1;
    return GenerationResult(
      text: completeText,
      finishReason: 'stop',
      model: request.model,
      usage: const TokenUsage(promptTokens: 80, completionTokens: 20),
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _H {
  _H(this.db, this.rt, this.adapter, this.worldId, this.storyId, this.branchId, this.providerId,
      this.characterId);
  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final String worldId;
  final String storyId;
  final String branchId;
  final String providerId;
  final String characterId;
}

_H _build({StorySettings settings = const StorySettings()}) {
  final AppDatabase db = AppDatabase.inMemory();
  final _Adapter adapter = _Adapter();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: FixedClock(_t0),
    secrets: MemorySecretStore(),
    newId: _Ids().call,
    textAdapterOverride: (ProviderProfile _) => adapter,
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜码头',
    setting: '1927 年港城',
    rules: '',
    tone: '冷硬',
    createdAt: _t0,
    updatedAt: _t0,
  ));
  final String personaId = rt.newId();
  rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '沈默'));
  final String characterId = rt.newId();
  rt.worlds.upsertCharacter(Character(
    id: characterId,
    worldId: worldId,
    name: 'Linhe',
    role: '警探',
    aliases: const <String>['ahe'],
  ));
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: personaId,
      activeBranchId: branchId,
      createdAt: _t0,
      updatedAt: _t0,
      settings: settings,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _t0),
  );
  rt.states.insertSnapshot(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    version: 0,
    seq: 0,
    state: StoryState(<String, Object?>{
      'scene': <String, Object?>{'location': '码头'},
    }),
    createdAt: _t0,
  );
  final String providerId = rt.newId();
  rt.providers.upsert(
    ProviderProfile(
      id: providerId,
      name: 'fake',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'https://example.invalid/v1',
      defaultModel: 'fake-1',
      contextWindow: 16000,
      enabled: true,
      createdAt: _t0,
      updatedAt: _t0,
    ),
    at: _t0,
  );
  rt.stories.updateSettings(
    storyId,
    rt.stories.byId(storyId)!.settings.copyWith(
      providerId: providerId,
      modelId: 'fake-1',
      summarizeEveryTurns: 0,
    ),
  );
  for (final DataCategory c in <DataCategory>[DataCategory.chat, DataCategory.memory]) {
    rt.auth.setGrant(storyId: storyId, providerId: providerId, category: c, allowed: true, at: _t0);
  }
  return _H(db, rt, adapter, worldId, storyId, branchId, providerId, characterId);
}

void _bigView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  test('出图提示词派生缓存：相同精确输入零外发/零审计，输入变化重新请求', () async {
    final _H h = _build();
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    h.rt.messages.insert(Message(
      id: h.rt.newId(),
      storyId: h.storyId,
      branchId: h.branchId,
      seq: 1,
      role: MessageRole.user,
      content: '我推开门。',
      createdAt: _t0,
    ));
    final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
    h.adapter.completeText = '```json\n'
        '{"scene":"雨夜的码头，煤气灯下站着一个人","subject":"Linhe","mood":"压抑","character":"Linhe"}\n```';
    final AutoImageDraft first = await h.rt.autoImagePromptService.draft(session: session);
    final AutoImageDraft second = await h.rt.autoImagePromptService.draft(session: session);
    expect(h.adapter.completeCalls, 1, reason: '相同精确输入应命中本地缓存');
    expect(second.prompt, first.prompt);
    expect(second.scene, first.scene);
    expect(second.frame, first.frame);
    final int audits = h.db.scalarInt(
      'SELECT count(*) FROM outbound_audit WHERE story_id = ?',
      <Object?>[h.storyId],
    );
    expect(audits, 1, reason: '缓存命中不得产生新的外发审计');

    // 焦点角色变化 -> 精确输入变化 -> 重新调用模型。
    await h.rt.autoImagePromptService.draft(session: session, focusCharacterId: h.characterId);
    expect(h.adapter.completeCalls, 2);
  });

  test('出图提示词任务路由：启用副模型时走副模型并记录真实 model 审计', () async {
    final _H h = _build();
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    final String utilityId = h.rt.newId();
    h.rt.providers.upsert(
      ProviderProfile(
        id: utilityId,
        name: 'image-prompt-utility',
        kind: ProviderKind.openAiCompatible,
        baseUrl: 'https://example.invalid/v1',
        defaultModel: 'util-1',
        contextWindow: 16000,
        enabled: true,
        createdAt: _t0,
        updatedAt: _t0,
      ),
      at: _t0,
    );
    h.rt.stories.updateSettings(
      h.storyId,
      h.rt.stories.byId(h.storyId)!.settings.copyWith(
            useUtilityModel: true,
            utilityProviderId: utilityId,
            utilityModelId: 'util-image-prompt',
          ),
    );
    h.rt.auth.setGrant(
      storyId: h.storyId,
      providerId: utilityId,
      category: DataCategory.chat,
      allowed: true,
      at: _t0,
    );
    h.rt.messages.insert(Message(
      id: h.rt.newId(),
      storyId: h.storyId,
      branchId: h.branchId,
      seq: 1,
      role: MessageRole.user,
      content: '我推开门。',
      createdAt: _t0,
    ));
    final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
    h.adapter.completeText = '{"scene":"雨夜码头","subject":"Linhe","mood":"冷","character":"Linhe"}';
    final AutoImageDraft draft = await h.rt.autoImagePromptService.draft(session: session);
    expect(draft.scene, '雨夜码头');
    expect(h.adapter.completeCalls, 1);
    final int utilAudits = h.db.scalarInt(
      'SELECT count(*) FROM outbound_audit WHERE story_id = ? AND model = ?',
      <Object?>[h.storyId, 'util-image-prompt'],
    );
    expect(utilAudits, 1, reason: '审计必须记录实际路由到的副模型');
  });

  test('文风提取派生缓存：相同样本/模型/名称零外发，换样本重新请求', () async {
    final _H h = _build();
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    h.adapter.completeText = '{"name":"冷雨","narrativeStyle":"短句，冷。","pov":"second"}';
    final StyleExtractor extractor = StyleExtractor(h.rt);
    final StyleProfile a = await extractor.extract(
      storyId: h.storyId,
      sampleText: '雨落在铁皮上，像有人敲门。',
      name: '冷雨',
    );
    final StyleProfile b = await extractor.extract(
      storyId: h.storyId,
      sampleText: '雨落在铁皮上，像有人敲门。',
      name: '冷雨',
    );
    expect(h.adapter.completeCalls, 1);
    expect(a.narrativeStyle, '短句，冷。');
    expect(b.narrativeStyle, a.narrativeStyle);
    expect(a.id, isNot(b.id), reason: '缓存只复用模型输出，仍生成独立草稿 id');
    final int audits = h.db.scalarInt(
      'SELECT count(*) FROM outbound_audit WHERE story_id = ?',
      <Object?>[h.storyId],
    );
    expect(audits, 1);
    await extractor.extract(
      storyId: h.storyId,
      sampleText: '另一段完全不同的范文。',
      name: '冷雨',
    );
    expect(h.adapter.completeCalls, 2);
  });

  test('大纲草稿派生缓存：相同固定输入命中缓存，零额外外发/审计；输入变化重新请求', () async {
    final _H h = _build();
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    final Story story = h.rt.stories.byId(h.storyId)!;
    h.adapter.completeText = '[{"title":"雨夜命案","detail":"码头尸体","worldRef":"第一阶段"}]';
    final List<OutlinePlanNode> first = await h.rt.outlineService.generateFromWorld(story);
    final List<OutlinePlanNode> second = await h.rt.outlineService.generateFromWorld(story);
    expect(h.adapter.completeCalls, 1, reason: '相同固定输入应命中本地缓存');
    expect(second.single.title, first.single.title);
    final int audits = h.db.scalarInt(
      'SELECT count(*) FROM outbound_audit WHERE story_id = ?',
      <Object?>[h.storyId],
    );
    expect(audits, 1);

    // 世界大纲变化 -> prompt 变化 -> 重新请求。
    h.rt.worlds.upsert(
      h.rt.worlds.byId(h.worldId)!.copyWith(outline: '第一阶段：新的世界主线'),
    );
    await h.rt.outlineService.generateFromWorld(h.rt.stories.byId(h.storyId)!);
    expect(h.adapter.completeCalls, 2);
  });

  test('故事每日 token 预算：达到上限后明确失败且不写入新玩家消息', () async {
    final _H h = _build(settings: const StorySettings(dailyTokenBudget: 100));
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
    final List<TurnEvent> first = await session.send('第一句。').toList();
    expect(first.last, isA<TurnCommitted>());
    final int used = h.db.scalarInt(
      'SELECT COALESCE(SUM(prompt_tokens + completion_tokens), 0) FROM turns WHERE story_id = ?',
      <Object?>[h.storyId],
    );
    expect(used, 100);

    final int usersBefore = h.db.scalarInt(
      'SELECT count(*) FROM messages WHERE story_id = ? AND role = ?',
      <Object?>[h.storyId, MessageRole.user.name],
    );
    final List<TurnEvent> second = await session.send('第二句。').toList();
    final TurnFailed failed = second.single as TurnFailed;
    expect(failed.error.kind, FailureKind.budgetExceeded);
    expect(h.adapter.streamCalls, 1, reason: '超预算不得发出模型请求');
    final int usersAfter = h.db.scalarInt(
      'SELECT count(*) FROM messages WHERE story_id = ? AND role = ?',
      <Object?>[h.storyId, MessageRole.user.name],
    );
    expect(usersAfter, usersBefore, reason: '预算拒绝时不得留下孤儿玩家消息');
  });

  testWidgets('状态栏列表字段使用 InputChip 编辑并保留列表类型', (WidgetTester tester) async {
    _bigView(tester);
    final _H h = _build();
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    final Story story = h.rt.stories.byId(h.storyId)!;
    h.rt.stories.updateSettings(
      h.storyId,
      story.settings.copyWith(
        statusBarItemsCustomized: true,
        statusBarItems: const <StatusBarItem>[
          StatusBarItem(label: '物品', path: 'scene.items'),
        ],
      ),
    );
    final StoryState state = StoryState(<String, Object?>{
      'scene': <String, Object?>{
        'items': <String>['伞', '灯'],
      },
    });
    Object? edited;
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
        child: MaterialApp(
          home: Scaffold(
            body: StatusBarView(
              storyId: h.storyId,
              state: state,
              strings: AppStrings.zh,
              onEditValue: (String path, Object? value) => edited = value,
              onManage: () {},
            ),
          ),
        ),
      ),
    );
    expect(find.text('伞、灯'), findsOneWidget);
    await tester.tap(find.text('伞、灯'));
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNWidgets(2));
    await tester.enterText(find.byType(TextField).last, '地图');
    await tester.tap(find.byIcon(Icons.add_circle_outline));
    await tester.pumpAndSettle();
    expect(find.byType(InputChip), findsNWidgets(3));
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(edited, <String>['伞', '灯', '地图']);
    expect(tester.takeException(), isNull);
  });
}
