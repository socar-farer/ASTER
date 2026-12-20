// 不变式（工坊 · 创作大纲 / 世界大纲模板）：
// 1. 第四模式 outline：会话绑定既有故事，草稿只有大纲文本，开场白点名故事；
// 2. outline 更新是整体替换，锁定 'o.text' 后模型永远改不动；
// 3. saveOutline 写进目标故事的 story_outlines / outline_nodes（规则拆分）；
// 4. 世界模式可带 outline 模板：存进 World.extra，新故事创建时自动带上并拆分；
// 5. 会话 JSON 往返保留 outline / storyId / savedOutline。
import 'package:test/test.dart';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/workshop.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/creation_studio.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/features/home/story_creation.dart';

class _SeqIds {
  int _n = 0;
  String call() => 'id_${(++_n).toString().padLeft(5, '0')}';
}

class _FixedClock implements Clock {
  _FixedClock(this._now);
  final DateTime _now;
  @override
  DateTime nowUtc() => _now;
  @override
  int nowMs() => _now.millisecondsSinceEpoch;
}

class _FakeAdapter implements TextAdapter {
  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    yield const GenerationChunk(delta: '好的');
    yield const GenerationChunk(done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async =>
      GenerationResult(text: '好的', usage: const TokenUsage());

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}
}

final DateTime _now = DateTime.utc(2026, 12, 4, 12);

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late CreationStudio studio;
  late String worldId;
  late String storyId;

  setUp(() {
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      textAdapterOverride: (ProviderProfile _) => _FakeAdapter(),
    );
    studio = CreationStudio(rt);
    worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '雨夜码头',
      setting: '1927',
      rules: '无超自然',
      tone: '克制',
      createdAt: _now,
      updatedAt: _now,
    ));
    storyId = rt.newId();
    final String branchId = rt.newId();
    rt.stories.create(
      Story(
        id: storyId,
        worldId: worldId,
        title: '第三个雨夜',
        personaId: rt.newId(),
        activeBranchId: branchId,
        createdAt: _now,
        updatedAt: _now,
      ),
      Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
    );
  });

  tearDown(() => db.close());

  group('outline 模式会话', () {
    test('startSession：phase=outline，无角色/世界草稿，预填已有大纲文本', () {
      rt.outlineService.setText(storyId, '1. 旧大纲');
      final WorkshopSession s = studio.startSession(
        mode: WorkshopMode.outline,
        storyId: storyId,
      );
      expect(s.phase, WorkshopPhase.outline);
      expect(s.character, isNull);
      expect(s.world, isNull);
      expect(s.outline, '1. 旧大纲');
      expect(s.storyId, storyId);
      expect(studio.kickoffText(s), contains('第三个雨夜'));
    });

    test('mergeDraft：outline 整体替换并 bump draftRevision；锁定后模型改不动', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.outline, storyId: storyId);
      s = studio.mergeDraft(s, <String, Object?>{'outline': '1. 开端\n2. 结局'});
      expect(s.outline, '1. 开端\n2. 结局');
      expect(s.draftRevision, 1);
      expect(s.dirty, isTrue);
      s = s.copyWith(locked: <String>{'o.text'});
      final WorkshopSession after =
          studio.mergeDraft(s, <String, Object?>{'outline': '模型想改的内容'});
      expect(after.outline, '1. 开端\n2. 结局', reason: '锁定的大纲不能被模型覆盖');
      expect(after.draftRevision, s.draftRevision);
    });

    test('saveOutline：写入目标故事并按规则拆分；空文本 / 缺故事被拒', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.outline, storyId: storyId);
      expect(
        () => studio.saveOutline(s),
        throwsA(isA<AppException>().having((AppException e) => e.kind, 'kind', FailureKind.badRequest)),
      );
      s = studio.mergeDraft(s, <String, Object?>{'outline': '1. 开端：命案\n2. 调查：走访\n3. 结局：自首'});
      final WorkshopSession saved = studio.saveOutline(s);
      expect(saved.savedOutline, isTrue);
      expect(saved.dirty, isFalse);
      expect(rt.outlineService.outline(storyId)!.text, contains('开端'));
      final List<OutlineNode> nodes = rt.outlineService.nodes(storyId);
      expect(nodes.length, 3);
      expect(nodes.first.title, '开端：命案');
      expect(saved.savedAnything, isTrue);

      final WorkshopSession orphan =
          studio.startSession(mode: WorkshopMode.outline, storyId: 'missing');
      expect(
        () => studio.saveOutline(orphan.copyWith(outline: '1. 内容')),
        throwsA(isA<AppException>()),
      );
    });

    test('会话 JSON 往返保留 outline / storyId / savedOutline', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.outline, storyId: storyId);
      s = studio.mergeDraft(s, <String, Object?>{'outline': '1. 开端\n2. 结局'});
      s = studio.saveOutline(s);
      final WorkshopSession restored = WorkshopSession.fromJson(s.toJson());
      expect(restored.mode, WorkshopMode.outline);
      expect(restored.storyId, storyId);
      expect(restored.outline, s.outline);
      expect(restored.savedOutline, isTrue);
    });
  });

  group('世界大纲模板', () {
    test('saveWorld 把 outline 模板存进 extra；新故事自动带上并拆分', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{
          'title': '雾港',
          'premise': '雨夜码头',
          'outline': '1. 开局：命案\n2. 收束：真相',
        },
      });
      final WorkshopSession saved = studio.saveWorld(s);
      final World w = rt.worlds.byId(saved.savedWorldId!)!;
      expect(w.extra['outlineTemplate'], '1. 开局：命案\n2. 收束：真相');

      final String? newStoryId = createStoryWithRuntime(rt, worldId: w.id, title: '新故事');
      expect(newStoryId, isNotNull);
      expect(rt.outlineService.outline(newStoryId!)?.text, contains('开局'));
      expect(rt.outlineService.nodes(newStoryId).length, 2,
          reason: '模板带来的大纲必须已拆成可推进的节点');
    });

    test('无模板的世界：新故事不带大纲（老行为不变）', () {
      final String? newStoryId = createStoryWithRuntime(rt, worldId: worldId, title: '普通故事');
      expect(newStoryId, isNotNull);
      expect(rt.outlineService.outline(newStoryId!), isNull);
      expect(rt.outlineService.nodes(newStoryId), isEmpty);
      expect(rt.outlineService.digest(newStoryId), '');
    });

    test('world 模式锁定 w.outline 后模型改不动模板', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'title': 'w', 'outline': '用户手写的模板'},
      });
      s = s.copyWith(locked: <String>{'w.outline'});
      final WorkshopSession after = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'outline': '模型改的模板'},
      });
      expect(after.world!.outline, '用户手写的模板');
    });
  });
}