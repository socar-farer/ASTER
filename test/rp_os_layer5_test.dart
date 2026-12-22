// RP-OS 第五层：状态栏分组/简化/类型化编辑、待确认卡片、诊断面板、大纲指导 UI、流式清洗。
import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/cast_proposal.dart';
import 'package:aster_rp/core/domain/narrative_segments.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/state_patch.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/story_state.dart';
import 'package:aster_rp/core/domain/turn.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/outline_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/outline_sheet.dart';
import 'package:aster_rp/features/play/play_page.dart'
    show PendingCastCard, PendingPatchCard;
import 'package:aster_rp/features/play/status_bar.dart';
import 'package:aster_rp/features/play/turn_diagnostics_sheet.dart';
import 'package:aster_rp/l10n/strings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

class _Ids {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

final DateTime _t0 = DateTime.utc(2026, 12, 5, 9);

class _Adapter implements TextAdapter {
  _Adapter({this.text = '雨夜。'});
  String text;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    yield GenerationChunk(delta: text);
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async =>
      GenerationResult(
        text: text,
        finishReason: 'stop',
        model: request.model,
        usage: const TokenUsage(promptTokens: 10, completionTokens: 5),
      );

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

class _H {
  _H(this.db, this.rt, this.adapter, this.worldId, this.storyId, this.branchId, this.characterId);
  final AppDatabase db;
  final AppRuntime rt;
  final _Adapter adapter;
  final String worldId;
  final String storyId;
  final String branchId;
  final String characterId;
}

_H _build({
  StorySettings settings = const StorySettings(),
  StoryState? state,
  _Adapter? adapter,
  String worldOutline = '',
}) {
  final AppDatabase db = AppDatabase.inMemory();
  final _Adapter a = adapter ?? _Adapter();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: FixedClock(_t0),
    secrets: MemorySecretStore(),
    newId: _Ids().call,
    textAdapterOverride: (ProviderProfile _) => a,
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜码头',
    setting: '1927 年',
    rules: '没有超自然力量',
    tone: '冷硬',
    createdAt: _t0,
    updatedAt: _t0,
    extra: worldOutline.isEmpty
        ? const <String, Object?>{}
        : <String, Object?>{'outlineTemplate': worldOutline},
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
    state: state ??
        StoryState(<String, Object?>{
          'scene': <String, Object?>{
            'location': '码头',
            'raining': true,
            'gold': 7,
          },
          'characters': <String, Object?>{
            'ahe': <String, Object?>{'mood': '警惕'},
            characterId: <String, Object?>{'affection': 42},
          },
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
  rt.auth.setGrant(
    storyId: storyId,
    providerId: providerId,
    category: DataCategory.chat,
    allowed: true,
    at: _t0,
  );
  return _H(db, rt, a, worldId, storyId, branchId, characterId);
}

void _bigView(WidgetTester tester) {
  tester.view.physicalSize = const Size(1080, 2400);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
}

void main() {
  group('StatusBarItem 展示元数据', () {
    test('新字段 JSON 往返；旧 JSON 完全兼容；未知 display 回落 auto', () {
      const StatusBarItem item = StatusBarItem(
        label: '好感',
        path: 'characters.{characterId}.affection',
        characterId: 'c1',
        display: StatusBarDisplay.progress,
        min: 0,
        max: 100,
        step: 1,
        options: <String>['a', 'b'],
        pinned: true,
      );
      final StatusBarItem back = StatusBarItem.fromJson(item.toJson())!;
      expect(back, item);
      expect(back.display, StatusBarDisplay.progress);
      expect(back.min, 0);
      expect(back.max, 100);
      expect(back.step, 1);
      expect(back.options, <String>['a', 'b']);
      expect(back.pinned, isTrue);

      final StatusBarItem legacy = StatusBarItem.fromJson(<String, Object?>{
        'label': '地点',
        'path': 'scene.location',
      })!;
      expect(legacy.display, StatusBarDisplay.auto);
      expect(legacy.min, isNull);
      expect(legacy.options, isEmpty);
      expect(legacy.pinned, isFalse);
      final StatusBarItem unknown = StatusBarItem.fromJson(<String, Object?>{
        'label': 'x',
        'path': 'scene.x',
        'display': 'future',
      })!;
      expect(unknown.display, StatusBarDisplay.auto);
    });
  });

  group('StatusBarView 分组、旁白展示与类型化编辑', () {
    testWidgets('旁白回合仍展示角色绑定字段、别名路径解析、布尔中文本地化', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build(
        settings: const StorySettings(
          statusBarItemsCustomized: true,
          statusBarItems: <StatusBarItem>[
            StatusBarItem(label: '地点', path: 'scene.location'),
            StatusBarItem(label: '下雨', path: 'scene.raining', display: StatusBarDisplay.boolean),
            StatusBarItem(
              label: '好感',
              path: 'characters.{characterId}.affection',
              characterId: 'c1',
              display: StatusBarDisplay.progress,
              min: 0,
              max: 100,
              step: 1,
            ),
            StatusBarItem(
              label: '情绪',
              path: 'characters.{characterId}.mood',
              characterId: 'c1',
            ),
            StatusBarItem(label: '金币', path: 'scene.gold', display: StatusBarDisplay.number),
          ],
        ),
      );
      addTearDown(() {
        h.rt.close();
        h.db.close();
      });
      // characterId 在测试里由 fixture 生成，重写设置使其匹配真实 id。
      final Story story = h.rt.stories.byId(h.storyId)!;
      h.rt.stories.updateSettings(
        h.storyId,
        story.settings.copyWith(statusBarItems: <StatusBarItem>[
          const StatusBarItem(label: '地点', path: 'scene.location'),
          const StatusBarItem(label: '下雨', path: 'scene.raining', display: StatusBarDisplay.boolean),
          StatusBarItem(
            label: '好感',
            path: 'characters.{characterId}.affection',
            characterId: h.characterId,
            display: StatusBarDisplay.progress,
            min: 0,
            max: 100,
            step: 1,
          ),
          StatusBarItem(
            label: '情绪',
            path: 'characters.{characterId}.mood',
            characterId: h.characterId,
          ),
          const StatusBarItem(label: '金币', path: 'scene.gold', display: StatusBarDisplay.number),
        ]),
      );
      final StoryState state = h.rt.states.latest(h.branchId)!;
      String? editedPath;
      Object? editedValue;
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(
              body: StatusBarView(
                storyId: h.storyId,
                state: state,
                strings: AppStrings.zh,
                onEditValue: (String path, Object? value) {
                  editedPath = path;
                  editedValue = value;
                },
                onManage: () {},
              ),
            ),
          ),
        ),
      );
      expect(find.text('地点'), findsOneWidget);
      expect(find.text('码头'), findsOneWidget);
      expect(find.text('是'), findsOneWidget, reason: '布尔值必须走本地化，不能硬编码');
      expect(find.text('Linhe'), findsWidgets);
      expect(find.text('好感'), findsOneWidget);
      expect(find.text('情绪'), findsOneWidget);
      expect(find.text('警惕'), findsOneWidget, reason: '别名路径 characters.ahe.mood 应被解析');
      expect(find.text('金币'), findsOneWidget);
      expect(find.text('7'), findsOneWidget);

      // 布尔编辑：开关
      await tester.tap(find.text('是'));
      await tester.pumpAndSettle();
      expect(find.byType(SwitchListTile), findsOneWidget);
      await tester.tap(find.byType(SwitchListTile));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(editedPath, 'scene.raining');
      expect(editedValue, isFalse);

      // 数字编辑：保留 int 类型
      await tester.tap(find.text('7'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '42');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(editedPath, 'scene.gold');
      expect(editedValue, 42);
      expect(editedValue, isA<int>());
      expect(tester.takeException(), isNull);
    });

    testWidgets('英文布尔显示 Yes/No；超过 5 个字段折叠为 +N；固定字段置顶', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build(
        state: StoryState(<String, Object?>{
          'scene': <String, Object?>{'raining': true},
        }),
      );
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
            StatusBarItem(label: 'F1', path: 'scene.f1'),
            StatusBarItem(label: 'F2', path: 'scene.f2'),
            StatusBarItem(label: 'F3', path: 'scene.f3'),
            StatusBarItem(label: 'F4', path: 'scene.f4'),
            StatusBarItem(label: 'F5', path: 'scene.f5'),
            StatusBarItem(label: 'F6', path: 'scene.f6'),
            StatusBarItem(label: 'Pinned', path: 'scene.raining', display: StatusBarDisplay.boolean, pinned: true),
          ],
        ),
      );
      final StoryState state = h.rt.states.latest(h.branchId)!;
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(
              body: StatusBarView(
                storyId: h.storyId,
                state: state,
                strings: AppStrings.en,
                onEditValue: (String path, Object? value) {},
                onManage: () {},
              ),
            ),
          ),
        ),
      );
      expect(find.text('Pinned'), findsOneWidget, reason: '固定字段置顶并保留在可见前 5 个');
      expect(find.text('Yes'), findsOneWidget);
      expect(find.text('F5'), findsNothing);
      expect(find.text('+2'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('已提交状态值变化触发一次性高亮动画；初始渲染不高亮', (WidgetTester tester) async {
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
            StatusBarItem(label: '地点', path: 'scene.location'),
          ],
        ),
      );
      Widget wrap(StoryState state) => ProviderScope(
            overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
            child: MaterialApp(
              home: Scaffold(
                body: StatusBarView(
                  storyId: h.storyId,
                  state: state,
                  strings: AppStrings.zh,
                  onEditValue: (String path, Object? value) {},
                  onManage: () {},
                ),
              ),
            ),
          );
      await tester.pumpWidget(wrap(StoryState(<String, Object?>{
        'scene': <String, Object?>{'location': '码头'},
      })));
      expect(find.text('码头'), findsOneWidget);
      expect(find.byType(TweenAnimationBuilder<double>), findsNothing);

      await tester.pumpWidget(wrap(StoryState(<String, Object?>{
        'scene': <String, Object?>{'location': '仓库'},
      })));
      expect(find.text('仓库'), findsOneWidget);
      expect(find.byType(TweenAnimationBuilder<double>), findsOneWidget,
          reason: '已提交状态变化应触发轻量高亮');
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('选项字段用 ChoiceChip 类型化编辑', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build(
        state: StoryState(<String, Object?>{
          'scene': <String, Object?>{'mood': '平静'},
        }),
      );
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
            StatusBarItem(
              label: '气氛',
              path: 'scene.mood',
              display: StatusBarDisplay.choice,
              options: <String>['平静', '紧张', '危险'],
            ),
          ],
        ),
      );
      final StoryState state = h.rt.states.latest(h.branchId)!;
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
      await tester.tap(find.text('平静'));
      await tester.pumpAndSettle();
      expect(find.byType(ChoiceChip), findsNWidgets(3));
      await tester.tap(find.text('危险'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(edited, '危险');
      expect(tester.takeException(), isNull);
    });
  });

  group('StatusBarSheet 预设与分组', () {
    testWidgets('基础场景/关系与状态预设只添加配置，不写状态初始值；角色字段带模板与元数据', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build();
      addTearDown(() {
        h.rt.close();
        h.db.close();
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(body: StatusBarSheet(storyId: h.storyId)),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('基础场景'));
      await tester.pumpAndSettle();
      StorySettings settings = h.rt.stories.byId(h.storyId)!.settings;
      expect(settings.statusBarItems.map((StatusBarItem e) => e.path),
          containsAll(<String>['scene.location', 'scene.time', 'scene.weather']));
      final StoryState before = h.rt.states.latest(h.branchId)!;

      await tester.tap(find.text('关系与状态'));
      await tester.pumpAndSettle();
      settings = h.rt.stories.byId(h.storyId)!.settings;
      final StatusBarItem affection = settings.statusBarItems.firstWhere(
        (StatusBarItem e) => e.path == 'characters.{characterId}.affection',
      );
      expect(affection.characterId, h.characterId);
      expect(affection.display, StatusBarDisplay.progress);
      expect(affection.min, 0);
      expect(affection.max, 100);
      final StoryState after = h.rt.states.latest(h.branchId)!;
      expect(after.read('characters.${h.characterId}.trust'), isNull,
          reason: '预设只添加配置，不自动写状态初始值');
      expect(after.read('scene.location'), before.read('scene.location'));
      expect(after.read('characters.${h.characterId}.affection'),
          before.read('characters.${h.characterId}.affection'),
          reason: '预设不得改写已有状态');
      expect(tester.takeException(), isNull);
    });

    testWidgets('状态栏管理器允许直接编辑值并调整字段顺序', (WidgetTester tester) async {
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
            StatusBarItem(label: '地点', path: 'scene.location'),
            StatusBarItem(label: '金币', path: 'scene.gold', display: StatusBarDisplay.number),
          ],
        ),
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(body: StatusBarSheet(storyId: h.storyId)),
          ),
        ),
      );
      await tester.pumpAndSettle();

      // 直接编辑字段值：写回故事状态快照。
      await tester.tap(find.byIcon(Icons.edit_note).first);
      await tester.pumpAndSettle();
      expect(find.text('编辑「地点」'), findsOneWidget);
      await tester.enterText(find.byType(TextField), '栈桥');
      await tester.tap(find.text('保存'));
      await tester.pumpAndSettle();
      expect(h.rt.states.latest(h.branchId)!.readString('scene.location'), '栈桥');

      // 通过更多菜单调整顺序。
      await tester.tap(find.byIcon(Icons.more_vert).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('下移'));
      await tester.pumpAndSettle();
      final List<StatusBarItem> ordered =
          h.rt.stories.byId(h.storyId)!.settings.statusBarItems;
      expect(ordered.map((StatusBarItem e) => e.path).toList(),
          <String>['scene.gold', 'scene.location']);
      expect(tester.takeException(), isNull);
    });
  });

  group('待确认卡片', () {
    testWidgets('补丁确认卡展示分组旧值→新值（set/increment/remove）与原因', (WidgetTester tester) async {
      _bigView(tester);
      final StoryState state = StoryState(<String, Object?>{
        'scene': <String, Object?>{
          'weather': '晴',
          'gold': 5,
          'fog': '浓',
        },
      });
      final Turn turn = Turn(
        id: 't1',
        storyId: 's',
        branchId: 'b',
        baseVersion: 0,
        createdAt: _t0,
        updatedAt: _t0,
        patch: const StatePatch(ops: <PatchOp>[
          PatchOp(kind: PatchKind.set, path: 'scene.weather', value: '雨', reason: '开始下雨', evidence: '雨'),
          PatchOp(kind: PatchKind.increment, path: 'scene.gold', value: 2, reason: '捡到金币'),
          PatchOp(kind: PatchKind.remove, path: 'scene.fog', reason: '雾散了'),
        ]),
      );
      bool applied = false;
      bool discarded = false;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PendingPatchCard(
            strings: AppStrings.zh,
            proposal: 'set scene.weather = 雨',
            turn: turn,
            state: state,
            onApply: () async => applied = true,
            onDiscard: () => discarded = true,
          ),
        ),
      ));
      expect(find.text('状态变更预览'), findsNothing);
      expect(find.textContaining('晴 → 雨'), findsOneWidget);
      expect(find.textContaining('5 → 7'), findsOneWidget);
      expect(find.textContaining('浓 → 删除'), findsOneWidget);
      expect(find.textContaining('开始下雨'), findsOneWidget);
      expect(find.text('场景'), findsOneWidget);
      await tester.tap(find.text('写入'));
      await tester.pumpAndSettle();
      expect(applied, isTrue);
      await tester.tap(find.text('丢弃'));
      await tester.pumpAndSettle();
      expect(discarded, isTrue);
      expect(tester.takeException(), isNull);
    });

    testWidgets('角色提议卡展示信息并支持加入/拒绝/编辑', (WidgetTester tester) async {
      _bigView(tester);
      final CastProposal proposal = CastProposal(
        id: 'p1',
        storyId: 's',
        createdAt: _t0,
        draft: const CastProposalDraft(
          name: '周沉',
          role: '船工',
          persona: '沉默寡言的新船工',
          importance: 2,
          evidence: '新来的船工周沉推开了门',
          reason: '可能长期出场',
        ),
      );
      CastProposalDraft? accepted;
      bool dismissed = false;
      await tester.pumpWidget(MaterialApp(
        home: Scaffold(
          body: PendingCastCard(
            strings: AppStrings.zh,
            proposal: proposal,
            onAccept: (CastProposalDraft d) => accepted = d,
            onDismiss: () => dismissed = true,
          ),
        ),
      ));
      expect(find.text('剧情里出现了新角色，要加入角色卡吗？'), findsOneWidget);
      expect(find.textContaining('周沉'), findsWidgets);
      expect(find.textContaining('沉默寡言的新船工'), findsOneWidget);
      expect(find.textContaining('新来的船工周沉推开了门'), findsOneWidget);
      await tester.tap(find.text('加入角色卡'));
      await tester.pumpAndSettle();
      expect(accepted?.name, '周沉');
      await tester.tap(find.text('暂不添加'));
      await tester.pumpAndSettle();
      expect(dismissed, isTrue);
      // 编辑对话框
      await tester.tap(find.text('编辑字段'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  });

  group('诊断面板、大纲指导与流式清洗', () {
    testWidgets('本轮诊断只读展示预算/耗时/补丁/记忆/角色提议/检查', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build(
        adapter: _Adapter(
          text: '雨夜。\n```state\n{"ops":[{"kind":"set","path":"scene.weather","value":"雨","reason":"下雨","evidence":"雨夜"}]}\n```',
        ),
      );
      addTearDown(() {
        h.rt.close();
        h.db.close();
      });
      final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
      await session.send('我推开门。').drain<void>();
      final Turn turn = h.rt.turns.recent(h.branchId, limit: 1).single;
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(
              body: TurnDiagnosticsSheet(storyId: h.storyId, turn: turn),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('本轮诊断（只读）'), findsOneWidget);
      expect(find.textContaining('上下文：'), findsOneWidget);
      expect(find.textContaining('耗时：'), findsOneWidget);
      expect(find.textContaining('scene.weather'), findsWidgets);
      expect(find.text('记忆召回'), findsOneWidget);
      expect(find.text('世界书'), findsOneWidget);
      expect(find.text('状态补丁'), findsOneWidget);
      expect(find.text('Action 契约结果'), findsOneWidget);
      expect(find.textContaining('state.patch'), findsOneWidget);
      expect(find.text('角色提议'), findsOneWidget);
      expect(find.text('连续性检查'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    testWidgets('诊断面板展示补丁校验问题（缺证据等警告）', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build(
        adapter: _Adapter(
          text: '雨夜。\n```state\n{"ops":[{"kind":"set","path":"scene.weather","value":"雨","reason":"下雨"}]}\n```',
        ),
      );
      addTearDown(() {
        h.rt.close();
        h.db.close();
      });
      final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
      await session.send('我推开门。').drain<void>();
      final Turn turn = h.rt.turns.recent(h.branchId, limit: 1).single;
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(
              body: TurnDiagnosticsSheet(storyId: h.storyId, turn: turn),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('补丁校验问题'), findsOneWidget);
      expect(find.textContaining('missing_evidence'), findsWidgets);
      expect(tester.takeException(), isNull);
    });

    testWidgets('大纲面板显示世界大纲指导卡与生成入口', (WidgetTester tester) async {
      _bigView(tester);
      final _H h = _build(worldOutline: '第一阶段：雨夜命案；第二阶段：真相浮现。');
      addTearDown(() {
        h.rt.close();
        h.db.close();
      });
      await tester.pumpWidget(
        ProviderScope(
          overrides: <Override>[runtimeProvider.overrideWithValue(h.rt)],
          child: MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (BuildContext context) => Center(
                  child: TextButton(
                    onPressed: () => showOutlineSheet(context, storyId: h.storyId),
                    child: const Text('open-outline'),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open-outline'));
      await tester.pumpAndSettle();
      expect(find.text('世界大纲指导'), findsWidgets);
      expect(find.text('按世界大纲生成故事大纲'), findsOneWidget);
      expect(find.textContaining('修改世界大纲不会自动覆盖已有故事大纲'), findsOneWidget);
      expect(tester.takeException(), isNull);
    });

    test('流式清洗：cast 块（含未闭合围栏）绝不泄漏；sanitizeProse 一致', () {
      const String full = '正文开头。\n```cast\n{"create":[{"name":"周沉","evidence":"正文"}]}\n```\n正文结尾。';
      expect(sanitizeProse(full), '正文开头。\n\n正文结尾。');
      final StreamSanitizer sanitizer = StreamSanitizer();
      final StringBuffer visible = StringBuffer();
      const List<String> chunks = <String>[
        '正文',
        '开头。\n``',
        '`cast\n{"create":[{"na',
        'me":"周沉","evidence":"正文"}]}\n``',
        '`\n正文',
        '结尾。',
      ];
      for (final String c in chunks) {
        visible.write(sanitizer.push(c));
      }
      visible.write(sanitizer.flush());
      expect(visible.toString(), isNot(contains('```')));
      expect(visible.toString(), isNot(contains('周沉')));
      expect(visible.toString(), contains('正文开头。'));
      expect(visible.toString(), contains('正文结尾。'));

      final StreamSanitizer unterminated = StreamSanitizer();
      final String partial = unterminated.push('正文。\n```cast\n{"create":');
      expect(partial, '正文。\n');
      expect(unterminated.flush(), isNot(contains('cast')));
    });

    test('阶段事件只暴露粗粒度阶段，不携带思维链', () async {
      final _H h = _build(adapter: _Adapter(text: '雨夜。'));
      addTearDown(() {
        h.rt.close();
        h.db.close();
      });
      final StorySession session = StorySession(h.rt, story: h.rt.stories.byId(h.storyId)!)..load();
      final List<TurnEvent> events = await session.send('我推开门。').toList();
      final List<TurnStageEvent> stages = events.whereType<TurnStageEvent>().toList();
      expect(stages.map((TurnStageEvent e) => e.stage),
          containsAll(<TurnStage>[TurnStage.generating, TurnStage.validating, TurnStage.committing]));
      expect(events.whereType<TurnReasoningDelta>(), isEmpty);
      final int firstDelta = events.indexWhere((TurnEvent e) => e is TurnDelta);
      final int firstStage = events.indexWhere((TurnEvent e) => e is TurnStageEvent);
      expect(firstStage, lessThan(firstDelta));
    });
  });

  test('世界大纲/节点 worldRef 在大纲面板节点标记中可见（模型数据层）', () {
    final _H h = _build(worldOutline: '第一阶段：雨夜命案');
    addTearDown(() {
      h.rt.close();
      h.db.close();
    });
    h.rt.outlineService.replaceNodesFromPlan(h.storyId, const <OutlinePlanNode>[
      OutlinePlanNode(title: '雨夜命案', detail: '尸体', worldRef: '第一阶段'),
    ]);
    final OutlineNode node = h.rt.outlineService.nodes(h.storyId).single;
    expect(node.worldRef, '第一阶段');
    expect(node.source, kOutlineSourceWorld);
  });
}
