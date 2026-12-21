// 不变式（角色长期记忆跨故事继承）：
// 1. 角色共享记忆跟随稳定角色 ID，在另一故事的 sharedRecall 中可见；
// 2. 故事私有记忆永远不会被另一个故事读到；
// 3. 同名但未关联的角色不串记忆；显式关联后历史共享记忆仍然可见；
// 4. 每个故事可以停用继承或单条排除，且不删除全局记录；
// 5. 分支编辑只把共享记忆标记为待确认，不改写内容；删除来源故事不删除共享记忆；
// 6. 同一事实的冲突不会被静默覆盖，冲突记录不进入提示词，用户可显式保留一版。
import 'dart:io';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/memory_service.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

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

class _Harness {
  _Harness(this.db, this.rt, this.memory);

  final AppDatabase db;
  final AppRuntime rt;
  final MemoryService memory;
}

final DateTime _now = DateTime.utc(2026, 11, 26, 10);

_Harness _build() {
  final AppDatabase db = AppDatabase.inMemory();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: _FixedClock(_now),
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    pluginRoot: p.join(Directory.systemTemp.path, 'aster_memory_test_plugins'),
  );
  return _Harness(db, rt, MemoryService(rt));
}

String _world(AppRuntime rt, String title) {
  final String id = rt.newId();
  rt.worlds.upsert(World(
    id: id,
    title: title,
    premise: '',
    setting: '',
    rules: '',
    tone: '',
    createdAt: _now,
    updatedAt: _now,
  ));
  rt.worlds.upsertPersona(Persona(id: rt.newId(), worldId: id, name: '我'));
  return id;
}

String _character(AppRuntime rt, String worldId, String name) {
  final String id = rt.newId();
  rt.worlds.upsertCharacter(Character(id: id, worldId: worldId, name: name));
  return id;
}

({String storyId, String branchId}) _story(AppRuntime rt, String worldId, String title) {
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: title,
      personaId: rt.worlds.personas(worldId).first.id,
      activeBranchId: branchId,
      createdAt: _now,
      updatedAt: _now,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
  );
  return (storyId: storyId, branchId: branchId);
}

void main() {
  late _Harness h;

  setUp(() {
    h = _build();
  });

  tearDown(() {
    h.db.close();
  });

  test('共享记忆在同一角色的另一个故事里可见，故事私有记忆不可见', () {
    final String world = _world(h.rt, '雾港');
    final String linhe = _character(h.rt, world, '林合');
    final a = _story(h.rt, world, '故事 A');
    final b = _story(h.rt, world, '故事 B');

    final MemoryRecord shared = h.memory.rememberShared(
      ownerCharacterId: linhe,
      content: '林合左眼在一次旧案中受伤，视力很差。',
      sourceStoryId: a.storyId,
      sourceBranchId: a.branchId,
    );
    h.memory.remember(
      storyId: a.storyId,
      branchId: a.branchId,
      layer: MemoryLayer.scene,
      cognition: CognitionLayer.objective,
      content: 'A 的私有场景：码头仓库起火。',
    );

    final Story storyB = h.rt.stories.byId(b.storyId)!;
    final List<MemoryRecord> visible = h.memory.sharedRecall(
      story: storyB,
      currentSeq: 1,
      cast: h.rt.worlds.characters(world),
    );
    expect(visible.map((MemoryRecord m) => m.id), contains(shared.id));
    expect(visible.any((MemoryRecord m) => m.content.contains('码头仓库起火')), isFalse);

    final List<MemoryRecord> storyBMemories = h.rt.memory.all(b.storyId);
    expect(storyBMemories, isEmpty, reason: '共享记录不应伪装成 B 的故事记忆');
  });

  test('同名但不同 ID 的角色不串记忆；显式关联后才共享', () {
    final String worldA = _world(h.rt, '世界甲');
    final String worldB = _world(h.rt, '世界乙');
    final String linheA = _character(h.rt, worldA, '林合');
    final String linheB = _character(h.rt, worldB, '林合');
    final a = _story(h.rt, worldA, 'A');
    final b = _story(h.rt, worldB, 'B');

    h.memory.rememberShared(
      ownerCharacterId: linheA,
      content: '林合怕水。',
      sourceStoryId: a.storyId,
    );

    final Story storyB = h.rt.stories.byId(b.storyId)!;
    expect(
      h.memory.sharedRecall(
        story: storyB,
        currentSeq: 1,
        cast: h.rt.worlds.characters(worldB),
      ),
      isEmpty,
      reason: '同名不会自动合并',
    );

    h.rt.worlds.linkIdentity(<String>[linheA, linheB], 'identity.linhe', _now);
    expect(
      h.memory.sharedRecall(
        story: storyB,
        currentSeq: 1,
        cast: h.rt.worlds.characters(worldB),
      ).map((MemoryRecord m) => m.content),
      contains('林合怕水。'),
      reason: '显式关联后，关联前写入的记忆也要迁移到全局身份',
    );
  });

  test('故事可以停用继承或单条排除，且不删除全局记录', () {
    final String world = _world(h.rt, '雾港');
    final String linhe = _character(h.rt, world, '林合');
    final a = _story(h.rt, world, 'A');
    final b = _story(h.rt, world, 'B');
    final MemoryRecord shared = h.memory.rememberShared(
      ownerCharacterId: linhe,
      content: '林合随身带一把旧钥匙。',
      sourceStoryId: a.storyId,
    );
    final Story storyB = h.rt.stories.byId(b.storyId)!;
    List<MemoryRecord> recall() => h.memory.sharedRecall(
          story: storyB,
          currentSeq: 1,
          cast: h.rt.worlds.characters(world),
        );

    expect(recall(), hasLength(1));
    h.memory.excludeShared(b.storyId, shared.id);
    expect(recall(), isEmpty);
    expect(h.rt.memory.byId(shared.id), isNotNull, reason: '排除只是本故事视角');

    h.memory.includeShared(b.storyId, shared.id);
    expect(recall(), hasLength(1));

    h.memory.setInheritsShared(b.storyId, false);
    expect(recall(), isEmpty);
    expect(h.rt.memory.byId(shared.id), isNotNull);
    h.memory.setInheritsShared(b.storyId, true);
    expect(recall(), hasLength(1));
  });

  test('分支编辑把共享记忆标记为待确认，内容不被回滚；删除来源故事仍保留', () {
    final String world = _world(h.rt, '雾港');
    final String linhe = _character(h.rt, world, '林合');
    final a = _story(h.rt, world, 'A');
    final b = _story(h.rt, world, 'B');
    final MemoryRecord shared = h.memory.rememberShared(
      ownerCharacterId: linhe,
      content: '林合答应不再碰那批货。',
      sourceStoryId: a.storyId,
      sourceBranchId: a.branchId,
    );
    // give the fact a seq window so invalidation can reach it.
    h.rt.memory.update(shared.copyWith(updatedAt: _now));
    h.rt.db.db.execute(
      'UPDATE memory_records SET from_seq = 1, to_seq = 3 WHERE id = ?',
      <Object?>[shared.id],
    );

    h.rt.memory.invalidateRange(a.storyId, 2, 2);
    final MemoryRecord afterEdit = h.rt.memory.byId(shared.id)!;
    expect(afterEdit.content, shared.content, reason: '分支变化不能静默改写共享事实');
    expect(afterEdit.status, MemoryStatus.pending, reason: '应提示可能过期，而不是继续当正史');

    h.rt.stories.deleteCascade(a.storyId);
    final MemoryRecord? survivor = h.rt.memory.byId(shared.id);
    expect(survivor, isNotNull, reason: '删除来源故事不能删除仍被其他故事使用的共享记忆');
    expect(survivor!.sourceStoryId, isNull, reason: '来源列应置空而不是悬空外键');

    final Story storyB = h.rt.stories.byId(b.storyId)!;
    expect(
      h.memory.sharedRecall(
        story: storyB,
        currentSeq: 2,
        cast: h.rt.worlds.characters(world),
      ).map((MemoryRecord m) => m.id),
      contains(shared.id),
    );
  });

  test('同一事实的冲突不会覆盖，冲突记录不进提示词，可显式保留一版', () {
    final String world = _world(h.rt, '雾港');
    final String linhe = _character(h.rt, world, '林合');
    final a = _story(h.rt, world, 'A');
    final b = _story(h.rt, world, 'B');

    final MemoryRecord first = h.memory.rememberShared(
      ownerCharacterId: linhe,
      content: '林合是左撇子。',
      conflictKey: 'linhe.handedness',
      sourceStoryId: a.storyId,
    );
    final MemoryRecord second = h.memory.rememberShared(
      ownerCharacterId: linhe,
      content: '林合是右撇子。',
      conflictKey: 'linhe.handedness',
      sourceStoryId: b.storyId,
    );
    expect(second.status, MemoryStatus.conflict);
    expect(h.rt.memory.byId(first.id)!.status, MemoryStatus.conflict);
    expect(h.rt.memory.byId(first.id)!.content, '林合是左撇子。', reason: '后写不得覆盖前一条');

    final Story storyB = h.rt.stories.byId(b.storyId)!;
    expect(
      h.memory.sharedRecall(
        story: storyB,
        currentSeq: 1,
        cast: h.rt.worlds.characters(world),
      ),
      isEmpty,
      reason: '未解决的冲突不能被当作正史注入',
    );

    h.memory.resolveConflict(
      keep: second,
      discard: <MemoryRecord>[first],
    );
    expect(h.rt.memory.byId(first.id), isNull);
    expect(h.rt.memory.byId(second.id)!.status, MemoryStatus.active);
    expect(
      h.memory.sharedRecall(
        story: storyB,
        currentSeq: 1,
        cast: h.rt.worlds.characters(world),
      ).map((MemoryRecord m) => m.content),
      contains('林合是右撇子。'),
    );
  });

  test('故事记忆可以显式提升为角色记忆，并记录来源', () {
    final String world = _world(h.rt, '雾港');
    final String linhe = _character(h.rt, world, '林合');
    final a = _story(h.rt, world, 'A');
    final MemoryRecord private = h.memory.remember(
      storyId: a.storyId,
      branchId: a.branchId,
      layer: MemoryLayer.canon,
      cognition: CognitionLayer.objective,
      content: '林合的真名不在警局档案里。',
    );

    final MemoryRecord shared = h.memory.promoteToShared(private, ownerCharacterId: linhe);
    expect(shared.isShared, isTrue);
    expect(shared.sourceStoryId, a.storyId);
    expect(shared.sourceBranchId, a.branchId);
    expect(h.rt.memory.byId(private.id), isNotNull, reason: '提升不删除来源故事私有记录');
    expect(h.rt.memory.sharedCount(linhe), 1);
  });

  test('MemoryRecord 序列化往返保留作用域、来源、状态与冲突键', () {
    final MemoryRecord record = MemoryRecord(
      id: 'm1',
      layer: MemoryLayer.canon,
      cognition: CognitionLayer.character,
      characterId: 'c1',
      content: '同一个事实',
      importance: 5,
      pinned: true,
      createdAt: _now,
      scope: MemoryScope.character,
      ownerCharacterId: 'identity.x',
      sourceStoryId: 's1',
      sourceBranchId: 'b1',
      status: MemoryStatus.pending,
      conflictKey: 'fact.key',
      updatedAt: _now,
    );
    final MemoryRecord back = MemoryRecord.fromRow(record.toRow());
    expect(back.scope, MemoryScope.character);
    expect(back.ownerCharacterId, 'identity.x');
    expect(back.sourceStoryId, 's1');
    expect(back.sourceBranchId, 'b1');
    expect(back.status, MemoryStatus.pending);
    expect(back.conflictKey, 'fact.key');
    expect(back.contentHash, record.contentHash);
  });
}
