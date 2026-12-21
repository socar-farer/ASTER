// 不变式（AI 创作工坊）：
// 1. 模型回复里的 ```draft 机器块绝不能漏进聊天正文，坏 JSON 也不能让会话崩掉；
// 2. 用户手动锁定的字段，模型更新永远不能覆盖；
// 3. 保存必须写进真实的 worlds / characters / lore_entries 表，重复保存更新同一行；
// 4. 会话存库后能原样恢复（对话、草稿、锁、已保存 id）；
// 5. 出站请求和其他功能一样先授权、留审计。
import 'package:test/test.dart';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/workshop.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/schema.dart' show kLibraryScope;
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/creation_studio.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';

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

class _FakeTextAdapter implements TextAdapter {
  _FakeTextAdapter(this.reply);

  String reply;
  final List<GenerationRequest> requests = <GenerationRequest>[];
  int cancels = 0;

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
  void cancelCurrent() => cancels++;
}

final DateTime _now = DateTime.utc(2026, 12, 4, 12);

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late _FakeTextAdapter adapter;
  late CreationStudio studio;
  late String providerId;

  setUp(() {
    db = AppDatabase.inMemory();
    adapter = _FakeTextAdapter('你好');
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      textAdapterOverride: (ProviderProfile _) => adapter,
    );
    studio = CreationStudio(rt);
    providerId = rt.newId();
    rt.providers.upsert(
      ProviderProfile(
        id: providerId,
        name: 'fake',
        kind: ProviderKind.openAiCompatible,
        baseUrl: 'https://example.invalid/v1',
        defaultModel: 'fake-1',
        createdAt: _now,
        updatedAt: _now,
      ),
      at: _now,
    );
  });

  tearDown(() => db.close());

  group('回复解析', () {
    test('draft 块被剥离，更新被解出', () {
      const String raw = '她叫阿沅，是个船医。\n```draft\n'
          '{"character":{"name":"阿沅","role":"船医"}}\n```';
      final ({String visible, Map<String, Object?>? update}) parsed = studio.parseReply(raw);
      expect(parsed.visible, '她叫阿沅，是个船医。');
      expect(parsed.update, isNotNull);
      expect((parsed.update!['character']! as Map)['name'], '阿沅');
    });

    test('坏 JSON 不崩：正文保留，更新为空', () {
      const String raw = '继续聊。\n```draft\n{broken json\n```';
      final ({String visible, Map<String, Object?>? update}) parsed = studio.parseReply(raw);
      expect(parsed.visible, '继续聊。');
      expect(parsed.update, isNull);
    });

    test('被 maxTokens 截断的未闭合块也能尽力解出', () {
      const String raw = '好的。\n```draft\n{"character":{"name":"阿沅"}}';
      final ({String visible, Map<String, Object?>? update}) parsed = studio.parseReply(raw);
      expect(parsed.visible, '好的。');
      expect((parsed.update!['character']! as Map)['name'], '阿沅');
    });

    test('流式期间机器块与半个围栏都不外露', () {
      expect(CreationStudio.visibleDuringStream('她叫阿沅。```draft\n{"a":1}'), '她叫阿沅。');
      expect(CreationStudio.visibleDuringStream('她叫阿沅。```dra'), '她叫阿沅。');
      expect(CreationStudio.visibleDuringStream('她叫阿沅。`'), '她叫阿沅。');
      expect(CreationStudio.visibleDuringStream('她叫阿沅。'), '她叫阿沅。');
    });
  });

  group('草稿合并', () {
    test('标量更新生效，锁定字段不被覆盖', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.character);
      s = studio.mergeDraft(s, <String, Object?>{
        'character': <String, Object?>{'name': '阿沅', 'persona': '冷静的船医'},
      });
      expect(s.character!.name, '阿沅');
      expect(s.draftRevision, 1);
      expect(s.dirty, isTrue);

      // 用户手动改了人设并加锁。
      s = s.copyWith(
        character: s.character!.copyWith(persona: '我亲手写的人设'),
        locked: <String>{'c.persona'},
      );
      final WorkshopSession merged = studio.mergeDraft(s, <String, Object?>{
        'character': <String, Object?>{'persona': 'AI 想覆盖', 'background': '渔村出身'},
      });
      expect(merged.character!.persona, '我亲手写的人设');
      expect(merged.character!.background, '渔村出身');
    });

    test('列表整体替换；锁定列表不动', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.character);
      s = studio.mergeDraft(s, <String, Object?>{
        'character': <String, Object?>{
          'goals': <String>['找到失踪的哥哥'],
          'speechExamples': <String>['“海不骗人。”'],
        },
      });
      expect(s.character!.goals, <String>['找到失踪的哥哥']);
      s = s.copyWith(locked: <String>{'c.goals'});
      final WorkshopSession merged = studio.mergeDraft(s, <String, Object?>{
        'character': <String, Object?>{'goals': <String>['AI 的新目标']},
      });
      expect(merged.character!.goals, <String>['找到失踪的哥哥']);
    });

    test('lore 按标题更新或新增，锁定条目保留原文', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
      s = studio.mergeDraft(s, <String, Object?>{
        'lore': <Map<String, Object?>>[
          <String, Object?>{'title': '魔导局', 'content': '管理法师的官僚机构', 'keys': <String>['魔导局']},
        ],
      });
      expect(s.world!.lore, hasLength(1));
      final String loreId = s.world!.lore.first.id;
      expect(loreId, isNotEmpty);

      s = s.copyWith(
        world: s.world!.copyWith(lore: <LoreDraft>[
          s.world!.lore.first.copyWith(content: '我改过的内容'),
        ]),
        locked: <String>{'lore.$loreId'},
      );
      final WorkshopSession merged = studio.mergeDraft(s, <String, Object?>{
        'lore': <Map<String, Object?>>[
          <String, Object?>{'title': '魔导局', 'content': 'AI 想覆盖'},
          <String, Object?>{'title': '灯塔', 'content': '夜航的地标'},
        ],
      });
      expect(merged.world!.lore, hasLength(2));
      expect(merged.world!.lore.first.content, '我改过的内容');
      expect(merged.world!.lore.first.id, loreId, reason: '同标题必须复用原 id，保存才不会重复建行');
      expect(merged.world!.lore.last.title, '灯塔');
    });

    test('世界模式下角色更新被忽略，角色模式下世界更新被忽略', () {
      WorkshopSession w = studio.startSession(mode: WorkshopMode.world);
      w = studio.mergeDraft(w, <String, Object?>{
        'character': <String, Object?>{'name': '不该出现'},
      });
      expect(w.character, isNull);

      WorkshopSession c = studio.startSession(mode: WorkshopMode.character);
      c = studio.mergeDraft(c, <String, Object?>{
        'world': <String, Object?>{'title': '不该出现'},
      });
      expect(c.world, isNull);
    });

    test('seeds 提案被收下', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
      s = studio.mergeDraft(s, <String, Object?>{
        'seeds': <Map<String, Object?>>[
          <String, Object?>{'name': '阿沅', 'role': '船医', 'hook': '在找失踪的哥哥'},
          <String, Object?>{'name': '', 'role': '无名的会被丢弃'},
        ],
      });
      expect(s.seeds, hasLength(1));
      expect(s.seeds.first.name, '阿沅');
    });
  });

  group('保存', () {
    test('世界 + 世界书写入真实表；重复保存更新同一行', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'title': '雾港', 'premise': '雨夜的港口'},
        'lore': <Map<String, Object?>>[
          <String, Object?>{'title': '灯塔', 'content': '夜航的地标', 'keys': <String>['灯塔']},
        ],
      });
      s = studio.saveWorld(s);
      final String worldId = s.savedWorldId!;
      expect(rt.worlds.byId(worldId)!.title, '雾港');
      expect(rt.worlds.lore(worldId), hasLength(1));
      expect(s.dirty, isFalse);

      // 改标题再存：同一行被更新，不新建。
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'title': '雾港（改）'},
      });
      s = studio.saveWorld(s);
      expect(s.savedWorldId, worldId);
      expect(rt.worlds.list(), hasLength(1));
      expect(rt.worlds.byId(worldId)!.title, '雾港（改）');
    });

    test('草稿里删掉的条目在再次保存时同步删除', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.world);
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'title': '雾港'},
        'lore': <Map<String, Object?>>[
          <String, Object?>{'title': '灯塔', 'content': '夜航的地标'},
          <String, Object?>{'title': '船帮', 'content': '码头的话事人'},
        ],
      });
      s = studio.saveWorld(s);
      expect(rt.worlds.lore(s.savedWorldId!), hasLength(2));
      s = s.copyWith(
        world: s.world!.copyWith(lore: s.world!.lore.take(1).toList(growable: false)),
      );
      s = studio.saveWorld(s);
      final List<LoreEntry> lore = rt.worlds.lore(s.savedWorldId!);
      expect(lore, hasLength(1));
      expect(lore.first.title, '灯塔');
    });

    test('角色全字段写入；没有名字时拒绝保存', () {
      final String worldId = rt.newId();
      rt.worlds.upsert(World(
        id: worldId,
        title: '雾港',
        premise: '',
        setting: '',
        rules: '',
        tone: '',
        createdAt: _now,
        updatedAt: _now,
      ));
      WorkshopSession s = studio.startSession(mode: WorkshopMode.character, worldId: worldId);
      expect(() => studio.saveCharacter(s, worldId: worldId), throwsA(isA<AppException>()));

      s = studio.mergeDraft(s, <String, Object?>{
        'character': <String, Object?>{
          'name': '阿沅',
          'role': '船医',
          'persona': '冷静',
          'speechStyle': '短句',
          'appearance': '灰眼睛',
          'background': '渔村',
          'goals': <String>['找哥哥'],
          'forbidden': <String>['不撒谎'],
          'speechExamples': <String>['“海不骗人。”', '“上药，别动。”'],
        },
      });
      s = studio.saveCharacter(s, worldId: worldId);
      final Character saved = rt.worlds.characterById(s.savedCharacterId!)!;
      expect(saved.name, '阿沅');
      expect(saved.speechExamples, hasLength(2));
      expect(saved.goals, <String>['找哥哥']);
      expect(s.dirty, isFalse);

      // 再存一次更新同一行。
      s = studio.mergeDraft(s, <String, Object?>{
        'character': <String, Object?>{'role': '船医兼领航员'},
      });
      s = studio.saveCharacter(s, worldId: worldId);
      expect(rt.worlds.characters(worldId), hasLength(1));
      expect(rt.worlds.characterById(s.savedCharacterId!)!.role, '船医兼领航员');
    });

    test('一体化：世界保存后仍算未完成，进入角色阶段并保存后才算完成', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.combined);
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'title': '雾港'},
        'seeds': <Map<String, Object?>>[
          <String, Object?>{'name': '阿沅', 'role': '船医', 'hook': '找哥哥'},
        ],
      });
      s = studio.saveWorld(s);
      expect(s.dirty, isTrue, reason: '角色还没创作，会话不能算完成');

      s = studio.startCharacterPhase(s, seed: s.seeds.first);
      expect(s.phase, WorkshopPhase.character);
      expect(s.character!.name, '阿沅');
      expect(s.savedCharacterId, isNull);
      expect(s.worldId, s.savedWorldId);

      s = studio.saveCharacter(s, worldId: s.savedWorldId!);
      expect(s.dirty, isFalse);

      // “再创作一个”清空已保存角色 id，但保留世界。
      final WorkshopSession next = studio.startCharacterPhase(s);
      expect(next.savedCharacterId, isNull);
      expect(next.savedWorldId, s.savedWorldId);
      expect(next.character!.isEmpty, isTrue);
    });
  });

  group('会话持久化', () {
    test('存库后原样恢复：对话、草稿、锁、已保存 id', () {
      WorkshopSession s = studio.startSession(mode: WorkshopMode.combined);
      s = studio.mergeDraft(s, <String, Object?>{
        'world': <String, Object?>{'title': '雾港'},
      });
      s = s.copyWith(
        messages: <WorkshopMessage>[
          WorkshopMessage(role: 'user', content: '来个港口世界', at: _now),
          WorkshopMessage(role: 'assistant', content: '什么年代？', at: _now),
        ],
        locked: <String>{'w.title'},
        savedWorldId: 'w_saved',
        savedLoreIds: <String>['l1'],
        providerId: providerId,
        modelId: 'm1',
      );
      studio.dao.save(s);
      final WorkshopSession? restored = studio.dao.load();
      expect(restored, isNotNull);
      expect(restored!.mode, WorkshopMode.combined);
      expect(restored.messages, hasLength(2));
      expect(restored.world!.title, '雾港');
      expect(restored.locked, <String>{'w.title'});
      expect(restored.savedWorldId, 'w_saved');
      expect(restored.savedLoreIds, <String>['l1']);
      expect(restored.modelId, 'm1');
      expect(restored.draftRevision, s.draftRevision);

      studio.dao.clear();
      expect(studio.dao.load(), isNull);
    });
  });

  group('出站与提示词', () {
    test('streamReply 走真实适配器 seam，并留下库级审计', () async {
      adapter.reply = '她叫什么？';
      final WorkshopSession s = studio.startSession(mode: WorkshopMode.character);
      final List<GenerationChunk> chunks = await studio.streamReply(s).toList();
      expect(chunks.first.delta, '她叫什么？');
      expect(adapter.requests, hasLength(1));
      final List<Map<String, Object?>> audit = db.query(
        'SELECT * FROM outbound_audit WHERE story_id = ?',
        <Object?>[kLibraryScope],
      );
      expect(audit, hasLength(1));
      expect(audit.first['provider_id'], providerId);
    });

    test('严格隐私模式下未授权即拒绝', () {
      db.setMeta('privacy.strict', '1');
      final AppRuntime strict = AppRuntime.fromDatabase(
        db,
        clock: _FixedClock(_now),
        secrets: MemorySecretStore(),
        newId: _SeqIds().call,
        textAdapterOverride: (ProviderProfile _) => adapter,
      );
      final CreationStudio strictStudio = CreationStudio(strict);
      final WorkshopSession s = strictStudio.startSession(mode: WorkshopMode.character);
      expect(
        () => strictStudio.streamReply(s),
        throwsA(isA<AuthorizationException>()),
      );
    });

    test('提示词包含锁定清单与目标世界上下文', () {
      final String worldId = rt.newId();
      rt.worlds.upsert(World(
        id: worldId,
        title: '雾港',
        premise: '雨夜的港口',
        setting: '1927',
        rules: '没有无线电',
        tone: '潮湿',
        createdAt: _now,
        updatedAt: _now,
      ));
      WorkshopSession s = studio.startSession(mode: WorkshopMode.character, worldId: worldId);
      s = s.copyWith(locked: <String>{'c.name'});
      final String prompt = studio.buildSystemPrompt(s);
      expect(prompt, contains('c.name'));
      expect(prompt, contains('雾港'));
      expect(prompt, contains('没有无线电'));
      expect(prompt, contains('帮我想'));
    });

    test('cancel 透传到适配器', () {
      final WorkshopSession s = studio.startSession(mode: WorkshopMode.character);
      studio.cancel(s);
      expect(adapter.cancels, 1);
    });
  });
}