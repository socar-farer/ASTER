// 不变式（统一美术资源库）：
// 1. 生成图与相册导入图写入同一 `images` 索引，稳定 id、哈希、MIME 与真实宽高都有；
// 2. 内容哈希可去重，但用户仍可保留同内容的不同记录；
// 3. 按世界 / 来源 / 模式 / 搜索分页，移动世界只改元数据；
// 4. 引用（封面/头像/背景/参考图）可查，删除前必须解除或强制；
// 5. 文件缺失被标记而不是让 UI 崩溃；删除故事不删除已被保留的图片。
import 'dart:io';
import 'dart:typed_data';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/asset.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/art_service.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:aster_rp/core/failures.dart';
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

/// A PNG header with a real signature and IHDR dimensions. ArtService only
/// sniffs the header, exactly like a card avatar import does.
Uint8List _png(int width, int height, {int pad = 0}) {
  final Uint8List bytes = Uint8List(33 + pad);
  final List<int> signature = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  for (int i = 0; i < signature.length; i += 1) {
    bytes[i] = signature[i];
  }
  bytes[12] = 0x49; // I
  bytes[13] = 0x48; // H
  bytes[14] = 0x44; // D
  bytes[15] = 0x52; // R
  bytes[16] = (width >> 24) & 0xFF;
  bytes[17] = (width >> 16) & 0xFF;
  bytes[18] = (width >> 8) & 0xFF;
  bytes[19] = width & 0xFF;
  bytes[20] = (height >> 24) & 0xFF;
  bytes[21] = (height >> 16) & 0xFF;
  bytes[22] = (height >> 8) & 0xFF;
  bytes[23] = height & 0xFF;
  for (int i = 24; i < bytes.length; i += 1) {
    bytes[i] = pad + i;
  }
  return bytes;
}

final DateTime _now = DateTime.utc(2026, 11, 26, 12);

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late ArtService art;
  late Directory temp;
  late String worldId;
  late String storyId;
  late String branchId;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_art_');
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'plugins'),
    );
    art = rt.artService;
    worldId = rt.newId();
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
    rt.worlds.upsertPersona(Persona(id: rt.newId(), worldId: worldId, name: '我'));
    storyId = rt.newId();
    branchId = rt.newId();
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
  });

  tearDown(() {
    db.close();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  test('保存生成图：文件落盘、哈希稳定、真实宽高与 MIME 正确', () async {
    final Uint8List bytes = _png(832, 480);
    final ArtAsset first = await art.save(
      bytes: bytes,
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.generated,
      worldId: worldId,
      storyId: storyId,
      prompt: '雨夜的码头',
      providerId: 'p1',
      mode: ImageMode.text2img,
      seed: 42,
    );
    expect(File(first.localPath).existsSync(), isTrue);
    expect(first.mime, 'image/png');
    expect(first.width, 832);
    expect(first.height, 480);
    expect(first.byteSize, bytes.length);
    expect(first.contentHash.length, 64);
    expect(first.worldId, worldId);
    expect(first.storyId, storyId);
    expect(first.seed, 42);

    final ArtAsset? byHash = rt.art.firstByHash(first.contentHash);
    expect(byHash?.id, first.id, reason: '同字节可去重');

    // Same bytes, explicitly kept as a separate record.
    final ArtAsset duplicate = await art.save(
      bytes: bytes,
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.generated,
      worldId: worldId,
      storyId: storyId,
      prompt: '同内容但保留独立记录',
    );
    expect(duplicate.id, isNot(first.id));
    expect(duplicate.contentHash, first.contentHash);
  });

  test('无效图片被拒绝且不留下索引或文件', () async {
    final Directory dir = Directory(p.join(temp.path, 'images'));
    await expectLater(
      art.save(
        bytes: <int>[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13],
        targetDir: dir.path,
        source: ArtSource.imported,
      ),
      throwsA(isA<AppException>()),
    );
    expect(rt.art.count(const ArtFilter()), 0);
  });

  test('按世界、来源、模式与搜索分页；移动世界只改元数据', () async {
    final ArtAsset a = await art.save(
      bytes: _png(64, 64, pad: 1),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.imported,
      worldId: worldId,
      storyId: storyId,
      prompt: '码头 雨伞',
      tags: const <String>['prop'],
    );
    final ArtAsset b = await art.save(
      bytes: _png(64, 64, pad: 2),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.generated,
      worldId: worldId,
      prompt: '林合的肖像',
      mode: ImageMode.characterRef,
    );
    final ArtAsset c = await art.save(
      bytes: _png(64, 64, pad: 3),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.imported,
      prompt: '未分类',
    );

    expect(rt.art.page(const ArtFilter(worldId: 'none')).length, 0);
    expect(rt.art.count(const ArtFilter(worldId: 'x')), 0);
    expect(rt.art.page(ArtFilter(worldId: worldId)).length, 2);
    expect(rt.art.page(const ArtFilter(onlyUnclassified: true)).single.id, c.id);
    expect(rt.art.page(const ArtFilter(source: ArtSource.generated)).single.id, b.id);
    expect(rt.art.page(const ArtFilter(mode: ImageMode.characterRef)).single.id, b.id);
    expect(rt.art.page(const ArtFilter(query: '雨伞')).single.id, a.id);
    expect(rt.art.page(const ArtFilter(limit: 1)).length, 1);
    expect(rt.art.page(const ArtFilter(limit: 1, offset: 1)).length, 1);

    final String otherWorld = rt.newId();
    rt.worlds.upsert(World(
      id: otherWorld,
      title: '另一个世界',
      premise: '',
      setting: '',
      rules: '',
      tone: '',
      createdAt: _now,
      updatedAt: _now,
    ));
    art.reclassify(a.id, worldId: otherWorld);
    final ArtAsset moved = rt.art.byId(a.id)!;
    expect(moved.worldId, otherWorld);
    expect(moved.localPath, a.localPath, reason: '移动分类不复制文件');
    expect(moved.storyId, storyId, reason: '历史来源不被改写');
  });

  test('引用检查阻止直接删除；强制删除后文件与索引一起消失', () async {
    final ArtAsset asset = await art.save(
      bytes: _png(32, 32),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.generated,
      worldId: worldId,
    );
    art.setReference(
      assetId: asset.id,
      kind: ArtRefKind.characterAvatar,
      ownerId: 'character-1',
    );
    expect(art.referencesOf(asset.id).single.kind, ArtRefKind.characterAvatar);

    await expectLater(
      art.deleteAsset(asset.id),
      throwsA(isA<AppException>()),
      reason: '仍被引用时必须先解除',
    );
    expect(rt.art.byId(asset.id), isNotNull);

    await art.deleteAsset(asset.id, force: true);
    expect(rt.art.byId(asset.id), isNull);
    expect(File(asset.localPath).existsSync(), isFalse);
  });

  test('被消息引用的图片也不能直接删除', () async {
    final ArtAsset asset = await art.save(
      bytes: _png(40, 40),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.generated,
      worldId: worldId,
      storyId: storyId,
    );
    rt.messages.insert(Message(
      id: rt.newId(),
      storyId: storyId,
      branchId: branchId,
      seq: 1,
      role: MessageRole.narrator,
      kind: MessageKind.image,
      content: '',
      imagePaths: <String>[asset.localPath],
      createdAt: _now,
    ));
    expect(rt.art.messageRefCount(asset.localPath), 1);
    await expectLater(
      art.deleteAsset(asset.id),
      throwsA(isA<AppException>()),
      reason: '消息里还显示这张图时，删除会留下破图',
    );
    await art.deleteAsset(asset.id, force: true);
    expect(rt.art.byId(asset.id), isNull);
  });

  test('缺文件被标记为 missing；删除故事保留图片并解除故事引用', () async {
    final ArtAsset asset = await art.save(
      bytes: _png(48, 48),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.generated,
      worldId: worldId,
      storyId: storyId,
    );
    art.setReference(
      assetId: asset.id,
      kind: ArtRefKind.storyCover,
      ownerId: storyId,
    );
    File(asset.localPath).deleteSync();
    expect(art.verifyFiles(), 1);
    expect(rt.art.byId(asset.id)!.missing, isTrue);

    rt.stories.deleteCascade(storyId);
    final ArtAsset? kept = rt.art.byId(asset.id);
    expect(kept, isNotNull, reason: '删除故事不能默认删除美术资源');
    expect(kept!.storyId, isNull);
    expect(kept.worldId, worldId, reason: '世界分类保留');
    expect(rt.art.refsForAsset(asset.id), isEmpty, reason: '故事自己的引用应清理');
  });

  test('启动清理只删除 .tmp 临时文件', () async {
    final Directory dir = Directory(p.join(temp.path, 'images'))
      ..createSync(recursive: true);
    final File tmp = File(p.join(dir.path, 'x.png.tmp'))..writeAsBytesSync(<int>[1]);
    final File keep = File(p.join(dir.path, 'x.png'))..writeAsBytesSync(<int>[1]);
    expect(art.cleanTempFiles(dir.path), 1);
    expect(tmp.existsSync(), isFalse);
    expect(keep.existsSync(), isTrue);
  });
}
