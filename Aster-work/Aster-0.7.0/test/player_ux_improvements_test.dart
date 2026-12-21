// 玩家体验回归：消息排除/软删除/修订恢复、分支切换与删除、草稿、阅读主题、
// 阅读外观面板与语言持久化。
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import 'package:aster_rp/app/providers.dart';
import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/play/branches_sheet.dart';
import 'package:aster_rp/features/play/play_controller.dart';
import 'package:aster_rp/features/play/reading_settings_sheet.dart';
import 'package:aster_rp/features/play/widgets/avg_reader.dart';

final DateTime _now = DateTime.utc(2026, 12, 1, 20);

void main() {
  late Directory temp;
  late AppDatabase db;
  late AppRuntime rt;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_ux_');
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(
      db,
      clock: FixedClock(_now),
      secrets: MemorySecretStore(),
      pluginRoot: p.join(temp.path, 'plugins'),
    );
  });

  tearDown(() {
    db.close();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  ({String storyId, String branchId, String worldId}) createStory() {
    final String worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '雨夜的码头',
      setting: '1927 年',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    ));
    final String personaId = rt.newId();
    rt.worlds.upsertPersona(Persona(id: personaId, worldId: worldId, name: '我'));
    final String storyId = rt.newId();
    final String branchId = rt.newId();
    rt.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: '第三个雨夜',
        personaId: personaId,
        activeBranchId: branchId,
        createdAt: _now,
        updatedAt: _now,
      ),
      Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
    );
    return (storyId: storyId, branchId: branchId, worldId: worldId);
  }

  Message addMessage(String storyId, String branchId, int seq, String content) {
    final Message m = Message(
      id: rt.newId(),
      storyId: storyId,
      branchId: branchId,
      seq: seq,
      role: MessageRole.narrator,
      content: content,
      createdAt: _now.add(Duration(seconds: seq)),
    );
    rt.messages.insert(m);
    return m;
  }

  test('软删除可恢复，且排除上下文不删除消息', () {
    final story = createStory();
    final Message first = addMessage(story.storyId, story.branchId, 1, '第一句');
    final Message second = addMessage(story.storyId, story.branchId, 2, '第二句');
    final StorySession session = StorySession(rt, story: rt.stories.byId(story.storyId)!)..load();

    session.deleteMessage(first.id);
    expect(session.recent().map((Message m) => m.seq), <int>[2]);
    expect(rt.messages.byId(first.id)!.deleted, isTrue);
    expect(rt.messages.deletedInBranch(story.branchId).map((Message m) => m.id),
        <String>[first.id]);
    expect(
      rt.messages.tail(branchId: story.branchId, promptOnly: true).map((Message m) => m.id),
      <String>[second.id],
    );

    session.restoreMessage(first.id);
    expect(session.recent().map((Message m) => m.seq), <int>[1, 2]);
    expect(rt.messages.deletedInBranch(story.branchId), isEmpty);
    expect(rt.messages.byId(first.id)!.deleted, isFalse);
    expect(rt.messages.byId(first.id)!.seq, 1, reason: '恢复后 seq 不变，后续消息无需重排');

    session.setMessageIncluded(second.id, include: false);
    expect(rt.messages.byId(second.id)!.includeInPrompt, isFalse);
    expect(session.recent().map((Message m) => m.seq), <int>[1, 2],
        reason: '排除上下文的消息仍留在可见对话里');
    expect(
      rt.messages.tail(branchId: story.branchId, promptOnly: true).map((Message m) => m.id),
      <String>[first.id],
    );

    session.setMessageIncluded(second.id, include: true);
    expect(rt.messages.byId(second.id)!.includeInPrompt, isTrue);
    expect(
      rt.messages.tail(branchId: story.branchId, promptOnly: true).map((Message m) => m.id),
      <String>[first.id, second.id],
    );
  });

  test('编辑写入修订记录，恢复旧版本也保留当前版本', () {
    final story = createStory();
    final Message m = addMessage(story.storyId, story.branchId, 1, '第一版');
    final StorySession session = StorySession(rt, story: rt.stories.byId(story.storyId)!)..load();

    session.editMessage(m.id, '第二版');
    expect(rt.messages.byId(m.id)!.content, '第二版');
    expect(session.revisions(m.id).map((MessageRevision r) => r.content), <String>['第一版']);

    session.editMessage(m.id, '第三版');
    expect(session.revisions(m.id).map((MessageRevision r) => r.content),
        <String>['第二版', '第一版']);

    final MessageRevision oldest = session.revisions(m.id).last;
    session.editMessage(m.id, oldest.content);
    expect(rt.messages.byId(m.id)!.content, '第一版');
    expect(session.revisions(m.id).length, 3, reason: '恢复旧版前会把当前版本也存成修订');
    expect(session.revisions(m.id).first.content, '第三版');
  });

  test('分支可重命名、切回主线并安全删除支线', () {
    final story = createStory();
    final Message opening = addMessage(story.storyId, story.branchId, 1, '开场');
    final StorySession session = StorySession(rt, story: rt.stories.byId(story.storyId)!)..load();

    final Branch fork = session.forkAt(opening.seq, '支线一');
    expect(rt.stories.byId(story.storyId)!.activeBranchId, fork.id);
    expect(rt.stories.branches(story.storyId).length, 2);

    rt.stories.renameBranch(fork.id, '雨夜支线');
    expect(rt.stories.branchById(fork.id)!.name, '雨夜支线');

    rt.stories.setActiveBranch(story.storyId, story.branchId);
    session.load();
    expect(session.branch.id, story.branchId);
    expect(session.recent().map((Message m) => m.content), contains('开场'));

    addMessage(story.storyId, fork.id, 2, '支线独有的句子');
    expect(rt.messages.search(story.storyId, '支线独有'), isNotEmpty);
    rt.stories.deleteBranch(story.storyId, fork.id);
    expect(rt.stories.branchById(fork.id), isNull);
    expect(rt.stories.branchById(story.branchId), isNotNull);
    expect(rt.messages.countInBranch(story.branchId), 1, reason: '删除支线不能动主线消息');
    expect(rt.messages.search(story.storyId, '支线独有'), isEmpty,
        reason: '删除分支后全文索引不能残留支线内容');
  });

  test('草稿按故事保存，空白输入会清掉键', () {
    final story = createStory();
    final ProviderContainer container = ProviderContainer(
      overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
    );
    addTearDown(container.dispose);
    final PlayController controller =
        container.read(playControllerProvider(story.storyId).notifier);

    expect(controller.draftText(), isEmpty);
    controller.saveDraft(text: '我推开档案室的门', director: '语气克制一点');
    expect(controller.draftText(), '我推开档案室的门');
    expect(controller.directorDraftText(), '语气克制一点');
    expect(rt.settings.get(storyDraftKey(story.storyId)), '我推开档案室的门');

    controller.saveDraft(text: '   ', director: '');
    expect(controller.draftText(), isEmpty);
    expect(controller.directorDraftText(), isEmpty);
    expect(rt.settings.get(storyDraftKey(story.storyId)), isNull);
    expect(rt.settings.get(storyDirectorDraftKey(story.storyId)), isNull);
  });

  test('阅读主题配色具备可读对比度，排版参数会被钳制', () {
    final ColorScheme base = ColorScheme.fromSeed(
      seedColor: const Color(0xFF7C9C8C),
      brightness: Brightness.dark,
    );
    expect(ReadingPalette.forTheme(ReadingPalette.defaultTheme, base), isNull);

    double contrast(Color a, Color b) {
      final double la = a.computeLuminance();
      final double lb = b.computeLuminance();
      final double hi = la > lb ? la : lb;
      final double lo = la > lb ? lb : la;
      return (hi + 0.05) / (lo + 0.05);
    }

    for (final int theme in <int>[
      ReadingPalette.sepiaTheme,
      ReadingPalette.greenTheme,
      ReadingPalette.nightTheme,
    ]) {
      final ReadingPalette palette = ReadingPalette.forTheme(theme, base)!;
      expect(contrast(palette.scheme.onSurface, palette.scheme.surface),
          greaterThanOrEqualTo(4.5),
          reason: '主题 $theme 的正文与背景必须可读');
      expect(contrast(palette.scheme.onSurfaceVariant, palette.scheme.surface),
          greaterThanOrEqualTo(4.0),
          reason: '主题 $theme 的次要文字也必须可读');
    }
    expect(ReadingPalette.forTheme(ReadingPalette.nightTheme, base)!.background,
        const Color(0xFF000000));

    final ReadingStyle style = ReadingStyle.fromSettings(const StorySettings(
      narrationFontScale: 99,
      narrationLineHeight: 99,
      narrationParagraphSpacing: 99,
    ));
    expect(style.fontScale, 1.6);
    expect(style.lineHeight, 2.6);
    expect(style.paragraphSpacing, 2.0);
  });

  test('语言偏好写入设置，新的容器读取同一个语言', () {
    rt.settings.set('ui.locale', 'en');
    final ProviderContainer container = ProviderContainer(
      overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
    );
    addTearDown(container.dispose);
    expect(container.read(localeProvider), 'en');
  });

  testWidgets('阅读外观面板：切换主题、拖动字号、恢复默认都能落库', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final story = createStory();
    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => Center(
                child: TextButton(
                  onPressed: () =>
                      showReadingSettingsSheet(context, storyId: story.storyId),
                  child: const Text('open-reading-sheet'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-reading-sheet'));
    await tester.pumpAndSettle();

    expect(find.text('阅读外观'), findsOneWidget);
    expect(find.byType(Slider), findsNWidgets(3));
    expect(find.text('羊皮纸'), findsOneWidget);

    await tester.tap(find.text('羊皮纸'));
    await tester.pumpAndSettle();
    expect(rt.stories.byId(story.storyId)!.settings.readingTheme,
        ReadingPalette.sepiaTheme);

    await tester.drag(find.byType(Slider).first, const Offset(240, 0));
    await tester.pumpAndSettle();
    expect(rt.stories.byId(story.storyId)!.settings.narrationFontScale,
        greaterThan(1.0));

    await tester.tap(find.text('恢复默认'));
    await tester.pumpAndSettle();
    final StorySettings reset = rt.stories.byId(story.storyId)!.settings;
    expect(reset.readingTheme, ReadingPalette.defaultTheme);
    expect(reset.narrationFontScale, 1.0);
    expect(reset.narrationLineHeight, 1.9);
    expect(tester.takeException(), isNull);
  });

  testWidgets('分支面板：列出主线与支线，点击可切回主线', (WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 2400);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    final story = createStory();
    final Message opening = addMessage(story.storyId, story.branchId, 1, '开场');
    final StorySession session = StorySession(rt, story: rt.stories.byId(story.storyId)!)..load();
    final Branch fork = session.forkAt(opening.seq, '支线一');
    expect(rt.stories.byId(story.storyId)!.activeBranchId, fork.id);

    await tester.pumpWidget(
      ProviderScope(
        overrides: <Override>[runtimeProvider.overrideWithValue(rt)],
        child: MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (BuildContext context) => Center(
                child: TextButton(
                  onPressed: () => showBranchesSheet(context, storyId: story.storyId),
                  child: const Text('open-branches'),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open-branches'));
    await tester.pumpAndSettle();

    expect(find.text('主线'), findsOneWidget);
    expect(find.text('支线一'), findsOneWidget);
    await tester.tap(find.text('主线'));
    await tester.pumpAndSettle();
    expect(rt.stories.byId(story.storyId)!.activeBranchId, story.branchId);
    expect(tester.takeException(), isNull);
  });
}
