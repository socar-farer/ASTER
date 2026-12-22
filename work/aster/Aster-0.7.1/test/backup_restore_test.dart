// 不变式（备份与恢复 v3）：
// 1. `.astb` 仍是同一个加密容器，payload 版本前进但旧容器仍可解密；
// 2. 导出包含共享记忆、资源元数据、故事封面和插件配置；选择“包含图片”时附带字节；
// 3. 恢复到空库后重映射 ID / 路径 / 引用：共享记忆归属到新角色，图片字节哈希一致；
// 4. 不包含图片时资源被标记缺失而不是假装存在；
// 5. 插件包不进入备份，恢复后不会自动安装或启用。
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/asset.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/memory.dart';
import 'package:aster_rp/core/domain/outline.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/backup_restore_service.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/core/services/memory_service.dart';
import 'package:aster_rp/core/services/outline_service.dart';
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

Uint8List _png(int w, int h, {int pad = 0}) {
  final Uint8List bytes = Uint8List(33 + pad);
  final List<int> sig = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  for (int i = 0; i < sig.length; i += 1) {
    bytes[i] = sig[i];
  }
  bytes[12] = 0x49;
  bytes[13] = 0x48;
  bytes[14] = 0x44;
  bytes[15] = 0x52;
  bytes[16] = (w >> 24) & 0xFF;
  bytes[17] = (w >> 16) & 0xFF;
  bytes[18] = (w >> 8) & 0xFF;
  bytes[19] = w & 0xFF;
  bytes[20] = (h >> 24) & 0xFF;
  bytes[21] = (h >> 16) & 0xFF;
  bytes[22] = (h >> 8) & 0xFF;
  bytes[23] = h & 0xFF;
  for (int i = 24; i < bytes.length; i += 1) {
    bytes[i] = (pad + i) & 0xFF;
  }
  return bytes;
}

final DateTime _now = DateTime.utc(2026, 11, 26, 22);

class _Source {
  _Source(this.db, this.rt, this.storyId, this.characterId, this.assetId);

  final AppDatabase db;
  final AppRuntime rt;
  final String storyId;
  final String characterId;
  final String assetId;
}

Future<_Source> _source(String dir) async {
  final AppDatabase db = AppDatabase.inMemory();
  final AppRuntime rt = AppRuntime.fromDatabase(
    db,
    clock: _FixedClock(_now),
    secrets: MemorySecretStore(),
    newId: _SeqIds().call,
    pluginRoot: p.join(dir, 'plugins'),
  );
  final String worldId = rt.newId();
  rt.worlds.upsert(World(
    id: worldId,
    title: '雾港',
    premise: '雨夜的码头',
    setting: '1927 年',
    rules: '没有超自然力量',
    tone: '冷硬',
    createdAt: _now,
    updatedAt: _now,
  ));
  rt.worlds.upsertPersona(Persona(id: rt.newId(), worldId: worldId, name: '我'));
  final String characterId = rt.newId();
  rt.worlds.upsertCharacter(Character(
    id: characterId,
    worldId: worldId,
    name: '林合',
    role: '警探',
    persona: '寡言',
  ));
  final String storyId = rt.newId();
  final String branchId = rt.newId();
  rt.stories.create(
    Story(
      id: storyId,
      worldId: worldId,
      title: '第三个雨夜',
      personaId: rt.worlds.personas(worldId).first.id,
      activeBranchId: branchId,
      createdAt: _now,
      updatedAt: _now,
    ),
    Branch(id: branchId, storyId: storyId, name: '主线', isMain: true, createdAt: _now),
  );
  final ArtAsset asset = await rt.artService.save(
    bytes: _png(832, 480, pad: 5),
    targetDir: p.join(dir, 'source-images'),
    source: ArtSource.generated,
    worldId: worldId,
    storyId: storyId,
    prompt: '雨夜的码头',
    providerId: 'p1',
    mode: ImageMode.text2img,
  );
  rt.artService.setReference(
    assetId: asset.id,
    kind: ArtRefKind.storyCover,
    ownerId: storyId,
  );
  final Story story = rt.stories.byId(storyId)!;
  rt.stories.update(story.copyWith(coverPath: asset.localPath, updatedAt: _now));
  rt.messages.insert(Message(
    id: rt.newId(),
    storyId: storyId,
    branchId: branchId,
    seq: 1,
    role: MessageRole.narrator,
    content: '雨里能看见码头边的灯',
    imagePaths: <String>[asset.localPath],
    createdAt: _now,
  ));
  MemoryService(rt).remember(
    storyId: storyId,
    branchId: branchId,
    layer: MemoryLayer.scene,
    cognition: CognitionLayer.objective,
    content: '林合在码头等了一夜。',
  );
  MemoryService(rt).rememberShared(
    ownerCharacterId: characterId,
    content: '林合左眼有旧伤。',
    sourceStoryId: storyId,
    sourceBranchId: branchId,
  );
  return _Source(db, rt, storyId, characterId, asset.id);
}

void main() {
  late Directory temp;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_backup_');
  });

  tearDown(() {
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('包含图片的备份可自我恢复：路径重映射、共享记忆归属新角色、插件不自动安装', () async {
    final _Source src = await _source(temp.path);
    addTearDown(src.db.close);
    final String path = await BackupService(src.rt, appVersion: '0.3.0').writeEncryptedBackup(
      directory: p.join(temp.path, 'backups'),
      password: 'password123',
      storyId: src.storyId,
      includeImages: true,
    );
    expect(File(path).existsSync(), isTrue);

    final Map<String, Object?> payload =
        BackupService(src.rt).decryptBackup(await File(path).readAsBytes(), 'password123');
    expect(payload['formatVersion'], 2);
    expect(payload['includesImages'], isTrue);
    expect(payload['pluginConfigs'], isA<List<Object?>>());
    final List<Object?> stories = payload['stories']! as List<Object?>;
    final Map<String, Object?> bundle = stories.single! as Map<String, Object?>;
    expect((bundle['sharedMemories']! as List<Object?>), hasLength(1));
    final Map<String, Object?> assetJson =
        (bundle['assets']! as List<Object?>).single! as Map<String, Object?>;
    expect(assetJson['bytes'], isA<String>(), reason: '选择包含图片时必须写入字节');
    expect((bundle['story']! as Map<String, Object?>)['coverPath'], isNotNull);

    // Restore into a fresh, empty library.
    final AppDatabase db2 = AppDatabase.inMemory();
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'target-plugins'),
    );
    addTearDown(db2.close);
    late RestoreSummary summary;
    db2.write(() {
      summary = BackupRestoreService(rt2).restoreStories(
        <Map<String, Object?>>[bundle],
        imageDir: p.join(temp.path, 'restored-images'),
      );
    });
    expect(summary.stories, 1);
    expect(summary.assets, 1);
    expect(summary.sharedMemories, 1);
    expect(rt2.plugins.all(), isEmpty, reason: '插件包不进入备份，恢复后也不应自动安装');

    final Story restored = rt2.stories.recent(limit: 10).single;
    expect(restored.title, '第三个雨夜');
    final List<Message> messages =
        rt2.messages.tail(branchId: restored.activeBranchId!, limit: 10);
    expect(messages.single.content, '雨里能看见码头边的灯');
    expect(messages.single.imagePaths.single, isNot((assetJson['local_path'] as String?)));
    expect(File(messages.single.imagePaths.single).existsSync(), isTrue, reason: '恢复必须重写文件');
    expect(restored.coverPath, messages.single.imagePaths.single);

    final ArtAsset restoredAsset = rt2.art.page(const ArtFilter()).single;
    expect(restoredAsset.storyId, restored.id);
    expect(restoredAsset.worldId, restored.worldId);
    expect(restoredAsset.contentHash, assetJson['content_hash']);
    expect(restoredAsset.missing, isFalse);

    final Character restoredCharacter = rt2.worlds.characters(restored.worldId).single;
    final List<MemoryRecord> shared = rt2.memory.shared(ownerCharacterId: restoredCharacter.id);
    expect(shared.single.content, '林合左眼有旧伤。');
    expect(shared.single.sourceStoryId, restored.id, reason: '共享记忆指向恢复后的故事，而不是悬空 ID');
    expect(rt2.memory.all(restored.id).single.content, contains('码头等了一夜'));

    // An old-format (payload v1) backup still decrypts: only the container
    // version matters to the cipher.
    final Uint8List legacy = BackupService(src.rt).encryptBytes(
      Uint8List.fromList(utf8.encode(jsonEncode(<String, Object?>{'formatVersion': 1, 'stories': <Object?>[]}))),
      'password123',
    );
    expect(BackupService(src.rt).decryptBackup(legacy, 'password123')['formatVersion'], 1);
    expect(
      () => BackupService(src.rt).decryptBackup(legacy, 'wrong-password'),
      throwsA(isA<AppException>()),
    );
  });

  test('旧 formatVersion 1 payload（没有共享记忆/资源/任务字段）仍可恢复', () {
    final AppDatabase db = AppDatabase.inMemory();
    final AppRuntime rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'old-plugins'),
    );
    addTearDown(db.close);
    final Map<String, Object?> payload = <String, Object?>{
      'formatVersion': 1,
      'stories': <Object?>[
        <String, Object?>{
          'story': <String, Object?>{
            'title': '旧故事',
            'synopsis': '来自 0.2.0',
            'createdAt': _now.toIso8601String(),
          },
          'world': <String, Object?>{
            'title': '旧世界',
            'persona': <String, Object?>{'name': '我'},
            'characters': <Object?>[
              <String, Object?>{'name': '林合', 'persona': '寡言'},
            ],
          },
          'branch': <String, Object?>{'name': 'main'},
          'state': <String, Object?>{},
          'messages': <Object?>[
            <String, Object?>{
              'seq': 1,
              'role': 'narrator',
              'kind': 'text',
              'content': '旧消息',
            },
          ],
          'memories': <Object?>[
            <String, Object?>{'layer': 'scene', 'content': '旧记忆', 'importance': 3},
          ],
          'threads': <Object?>[],
        },
      ],
    };
    db.write(() {
      BackupRestoreService(rt).restoreStories(
        (payload['stories']! as List<Object?>).cast<Map<String, Object?>>(),
        imageDir: p.join(temp.path, 'old-images'),
      );
    });
    final Story restored = rt.stories.recent(limit: 10).single;
    expect(restored.title, '旧故事');
    expect(rt.messages.tail(branchId: restored.activeBranchId!, limit: 10).single.content, '旧消息');
    expect(rt.memory.all(restored.id).single.content, '旧记忆');
    expect(rt.art.count(const ArtFilter()), 0);
    expect(rt.memory.shared(), isEmpty);
  });

  test('不包含图片时恢复资源元数据但标记缺失，且不覆盖现有数据', () async {
    final _Source src = await _source(temp.path);
    addTearDown(src.db.close);
    final String path = await BackupService(src.rt).writeEncryptedBackup(
      directory: p.join(temp.path, 'backups'),
      password: 'password123',
      storyId: src.storyId,
    );
    final Map<String, Object?> payload =
        BackupService(src.rt).decryptBackup(await File(path).readAsBytes(), 'password123');
    expect(payload['includesImages'], isFalse);
    final Map<String, Object?> bundle =
        (payload['stories']! as List<Object?>).single! as Map<String, Object?>;
    expect(((bundle['assets']! as List<Object?>).single! as Map<String, Object?>).containsKey('bytes'),
        isFalse);
    // Simulate restoring on another device: the original file is not there.
    File(src.rt.art.byId(src.assetId)!.localPath).deleteSync();

    final AppDatabase db2 = AppDatabase.inMemory();
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'target-plugins'),
    );
    addTearDown(db2.close);
    db2.write(() {
      BackupRestoreService(rt2).restoreStories(
        <Map<String, Object?>>[bundle],
        imageDir: p.join(temp.path, 'restored-images-2'),
      );
    });
    final ArtAsset restored = rt2.art.page(const ArtFilter()).single;
    expect(restored.missing, isTrue, reason: '源文件不在本机时必须显示缺失，而不是假装可用');
    // Existing source library is untouched.
    expect(src.rt.art.byId(src.assetId), isNotNull);
    expect(src.rt.stories.recent(limit: 10).single.id, src.storyId);
  });

  test('大纲与节点进度随备份往返；无大纲的旧备份恢复不受影响', () async {
    final _Source src = await _source(temp.path);
    addTearDown(src.db.close);
    src.rt.outlineService.setText(src.storyId, '1. 开端\n2. 调查\n3. 结局');
    src.rt.outlineService
        .replaceNodes(src.storyId, OutlineService.splitText('1. 开端\n2. 调查\n3. 结局'));
    final List<OutlineNode> nodes = src.rt.outlineService.nodes(src.storyId);
    src.rt.outlineService.setStatus(nodes[0].id, OutlineNodeStatus.done, atSeq: 1);
    src.rt.outlineService.setStatus(nodes[1].id, OutlineNodeStatus.skipped);
    src.rt.outlineService.setEnabled(src.storyId, false);
    final World w = src.rt.worlds.byId(src.rt.stories.byId(src.storyId)!.worldId)!;
    src.rt.worlds.upsert(w.copyWith(extra: <String, Object?>{'outlineTemplate': '1. 模板'}));

    final StoryExport export = BackupService(src.rt).exportStory(src.storyId);
    final Map<String, Object?> bundle = export.toJson();
    expect(bundle['outline'], isNotNull, reason: '备份必须带大纲，否则换机恢复即丢数据');
    expect(export.toMarkdown(), contains('## 大纲'));
    expect(export.toMarkdown(), contains('[x] 1. 开端'));
    expect(export.toMarkdown(), contains('[跳过] 2. 调查'));
    expect(export.toPlainText(), contains('【大纲】'));

    final AppDatabase db2 = AppDatabase.inMemory();
    final AppRuntime rt2 = AppRuntime.fromDatabase(
      db2,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'target-plugins'),
    );
    addTearDown(db2.close);
    db2.write(() {
      BackupRestoreService(rt2).restoreStories(
        <Map<String, Object?>>[bundle],
        imageDir: p.join(temp.path, 'restored-images-outline'),
      );
    });
    final Story restored = rt2.stories.recent(limit: 10).single;
    final StoryOutline? outline = rt2.outlineService.outline(restored.id);
    expect(outline, isNotNull);
    expect(outline!.text, contains('开端'));
    expect(outline.enabled, isFalse, reason: '停用开关也要原样恢复');
    final List<OutlineNode> restoredNodes = rt2.outlineService.nodes(restored.id);
    expect(restoredNodes.length, 3);
    expect(restoredNodes[0].status, OutlineNodeStatus.done);
    expect(restoredNodes[0].completedSeq, 1, reason: '完成绑定的 seq 必须保留，撤销才能继续回滚');
    expect(restoredNodes[1].status, OutlineNodeStatus.skipped);
    expect(restoredNodes[2].status, OutlineNodeStatus.pending);
    expect(rt2.worlds.byId(restored.worldId)!.extra['outlineTemplate'], '1. 模板',
        reason: '世界的大纲模板也要随备份往返');

    // 旧备份没有 outline 键：恢复照常，不产生空大纲。
    bundle.remove('outline');
    final AppDatabase db3 = AppDatabase.inMemory();
    final AppRuntime rt3 = AppRuntime.fromDatabase(
      db3,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'target-plugins'),
    );
    addTearDown(db3.close);
    db3.write(() {
      BackupRestoreService(rt3).restoreStories(
        <Map<String, Object?>>[bundle],
        imageDir: p.join(temp.path, 'restored-images-legacy'),
      );
    });
    final Story legacy = rt3.stories.recent(limit: 10).single;
    expect(rt3.outlineService.outline(legacy.id), isNull);
    expect(rt3.outlineService.nodes(legacy.id), isEmpty);
    expect(rt3.outlineService.digest(legacy.id), '');
  });
}
