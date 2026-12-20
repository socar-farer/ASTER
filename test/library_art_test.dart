// 不变式（库级出图与 AI 自动配画面）：
// 1. 不依附故事的图片用 kLibraryScope 授权，成功后不入消息、只入资源库；
// 2. 库级任务若要求 appendMessage 必须明确失败，而不是悄悄丢掉；
// 3. AI 写画面返回的 JSON 能解析成结构化字段，提示词由应用统一追加画风；
// 4. 模型输出无法解析时明确失败，不把乱码当成画面描述；
// 5. v4 迁移后旧授权一行不丢，库级授权可读写，删故事仍会清掉故事级授权。
import 'dart:io';
import 'dart:typed_data';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/domain/asset.dart';
import 'package:aster_rp/core/domain/image_task.dart';
import 'package:aster_rp/core/domain/message.dart';
import 'package:aster_rp/core/domain/provider.dart';
import 'package:aster_rp/core/domain/story.dart';
import 'package:aster_rp/core/domain/world.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/persistence/schema.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/art_direction.dart';
import 'package:aster_rp/core/services/auto_image_prompt_service.dart';
import 'package:aster_rp/core/services/image_task_service.dart';
import 'package:aster_rp/core/services/story_session.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
import 'package:aster_rp/data/secrets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart';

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

Uint8List _png(int width, int height) {
  final Uint8List bytes = Uint8List(33);
  const List<int> signature = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
  for (int i = 0; i < signature.length; i += 1) {
    bytes[i] = signature[i];
  }
  bytes[12] = 0x49;
  bytes[13] = 0x48;
  bytes[14] = 0x44;
  bytes[15] = 0x52;
  bytes[16] = (width >> 24) & 0xFF;
  bytes[17] = (width >> 16) & 0xFF;
  bytes[18] = (width >> 8) & 0xFF;
  bytes[19] = width & 0xFF;
  bytes[20] = (height >> 24) & 0xFF;
  bytes[21] = (height >> 16) & 0xFF;
  bytes[22] = (height >> 8) & 0xFF;
  bytes[23] = height & 0xFF;
  for (int i = 24; i < bytes.length; i += 1) {
    bytes[i] = i & 0xFF;
  }
  return bytes;
}

class _FakeImageAdapter extends ImageAdapter {
  ImageRequest? lastRequest;

  @override
  Stream<ImageJobStatus> generate({
    required String prompt,
    required String negativePrompt,
    String? seed,
  }) =>
      generateRequest(ImageRequest(
        mode: ImageMode.text2img,
        prompt: prompt,
        negativePrompt: negativePrompt,
      ));

  @override
  Stream<ImageJobStatus> generateRequest(ImageRequest request) async* {
    lastRequest = request;
    yield ImageJobStatus(ImageJobState.done, bytes: _png(64, 64), progress: 1);
  }

  @override
  Future<bool> ping() async => true;
}

/// Returns a fixed completion, so the prompt service can be exercised without
/// a provider. The reply is mutable so one runtime can serve several cases.
class _FakeTextAdapter implements TextAdapter {
  _FakeTextAdapter(this.reply);

  String reply;
  GenerationRequest? lastRequest;

  @override
  Stream<GenerationChunk> stream(GenerationRequest request) async* {
    yield GenerationChunk(delta: reply, done: true, finishReason: 'stop');
  }

  @override
  Future<GenerationResult> complete(GenerationRequest request) async {
    lastRequest = request;
    return GenerationResult(
      text: reply,
      usage: const TokenUsage(promptTokens: 10, completionTokens: 10),
      finishReason: 'stop',
      model: request.model,
    );
  }

  @override
  Future<bool> ping() async => true;

  @override
  void cancelCurrent() {}

}

final DateTime _now = DateTime.utc(2026, 12, 4, 12);

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late _FakeImageAdapter imageAdapter;
  late _FakeTextAdapter textAdapter;
  late ProviderProfile imageProvider;
  late ProviderProfile textProvider;
  late String worldId;
  late String storyId;
  late String branchId;
  late Directory temp;
  late ImageTaskService service;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_library_art_');
    db = AppDatabase.inMemory();
    imageAdapter = _FakeImageAdapter();
    // The reply is swapped per test; the seam reads the field at call time so
    // one runtime can serve every case.
    textAdapter = _FakeTextAdapter('{}');
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'plugins'),
      imageAdapterOverride: (ProviderProfile _) => imageAdapter,
      textAdapterOverride: (ProviderProfile _) => textAdapter,
    );
    service = rt.imageTaskService;
    worldId = rt.newId();
    rt.worlds.upsert(World(
      id: worldId,
      title: '雾港',
      premise: '雨夜的港口',
      setting: '1927 华南通商口岸',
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
    imageProvider = ProviderProfile(
      id: 'provider-img',
      name: '假绘图',
      kind: ProviderKind.comfyUi,
      baseUrl: 'http://127.0.0.1:8188',
      createdAt: _now,
      updatedAt: _now,
      capabilities: ProviderCapabilities.forKind(ProviderKind.comfyUi),
    );
    textProvider = ProviderProfile(
      id: 'provider-text',
      name: '假文字',
      kind: ProviderKind.openAiCompatible,
      baseUrl: 'http://127.0.0.1:1234',
      createdAt: _now,
      updatedAt: _now,
      capabilities: const ProviderCapabilities(text: true),
    );
    rt.providers.upsert(imageProvider, at: _now);
    rt.providers.upsert(textProvider, at: _now);
  });

  tearDown(() {
    db.close();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  void grantLibrary() {
    rt.auth.setGrant(
      storyId: kLibraryScope,
      providerId: imageProvider.id,
      category: DataCategory.imagePrompt,
      allowed: true,
      at: _now,
    );
  }

  /// Seeds one player line so the prompt service has a scene to describe.
  void seedUserLine(String content) {
    rt.messages.insert(Message(
      id: rt.newId(),
      storyId: storyId,
      branchId: branchId,
      seq: rt.messages.nextSeq(branchId),
      role: MessageRole.user,
      content: content,
      createdAt: _now,
    ));
  }

  test('库级出图：成功入库但不写消息，资源归属世界', () async {
    grantLibrary();
    const ImageRequest request = ImageRequest(
      mode: ImageMode.text2img,
      prompt: '林合的半身像',
      negativePrompt: '文字',
      width: 1024,
      height: 1024,
    );
    final ImageTask task = service.createDraft(
      mode: ImageMode.text2img,
      prompt: request.prompt,
      negativePrompt: request.negativePrompt,
      providerId: imageProvider.id,
      request: request,
    );
    service.persistDraft(task);

    final ImageTask result = await service.run(
      task: task,
      request: request,
      provider: imageProvider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
      appendMessage: false,
    );

    expect(result.state, ImageTaskState.success);
    expect(result.messageId, isNull);
    final ArtAsset? asset = rt.art.byId(result.assetId!);
    expect(asset, isNotNull);
    expect(asset!.storyId, isNull, reason: '库级图片不依附任何故事');
    expect(asset.worldId, worldId, reason: '但仍归档到世界');
    expect(File(asset.localPath).existsSync(), isTrue);
    expect(rt.messages.countInBranch(branchId), 0, reason: '不能往对话里插图');
  });

  test('库级出图未授权：失败且不留下文件或资源', () async {
    const ImageRequest request = ImageRequest(
      mode: ImageMode.text2img,
      prompt: '未授权的封面',
    );
    final ImageTask task = service.createDraft(
      mode: ImageMode.text2img,
      prompt: request.prompt,
      providerId: imageProvider.id,
      request: request,
    );
    service.persistDraft(task);

    final ImageTask result = await service.run(
      task: task,
      request: request,
      provider: imageProvider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
      appendMessage: false,
    );

    expect(result.state, ImageTaskState.failed);
    expect(result.errorKind, FailureKind.unauthorized.name);
    expect(rt.art.page(const ArtFilter(limit: 50)), isEmpty);
  });

  test('库级出图要求 appendMessage 时明确失败，而不是悄悄丢弃', () async {
    grantLibrary();
    const ImageRequest request = ImageRequest(
      mode: ImageMode.text2img,
      prompt: '封面',
    );
    final ImageTask task = service.createDraft(
      mode: ImageMode.text2img,
      prompt: request.prompt,
      providerId: imageProvider.id,
      request: request,
    );
    service.persistDraft(task);

    final ImageTask result = await service.run(
      task: task,
      request: request,
      provider: imageProvider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
      // Default is true; a library-scope task has no transcript to append to.
    );

    expect(result.state, ImageTaskState.failed);
    expect(result.errorKind, FailureKind.badRequest.name);
    expect(rt.art.page(const ArtFilter(limit: 50)), isEmpty);
  });

  test('AI 写画面：解析 JSON 并由应用统一追加画风与负面词', () async {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: textProvider.id,
      category: DataCategory.chat,
      allowed: true,
      at: _now,
    );
    final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!)..load();
    seedUserLine('我推开门');

    textAdapter.reply = '```json\n'
        '{"scene":"雨夜的码头，煤气灯下站着一个穿风衣的男人","subject":"林合",'
        '"mood":"压抑","character":"林合"}\n```';
    final AutoImageDraft draft = await rt.autoImagePromptService.draft(session: session);

    expect(draft.scene, contains('码头'));
    expect(draft.subject, '林合');
    expect(draft.mood, '压抑');
    expect(draft.characterName, '林合');
    // The model must not be able to inject its own style words: the framing
    // clause and the shared style come from the app.
    expect(draft.prompt, contains(kArtStyle));
    expect(draft.prompt, contains(ArtFrame.portrait.clause));
    expect(draft.negativePrompt, kArtNegative);
    // A named character makes this a portrait rather than a banner.
    expect(draft.frame, ArtFrame.portrait);
  });
  test('AI 写画面：模型输出无法解析时明确失败', () async {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: textProvider.id,
      category: DataCategory.chat,
      allowed: true,
      at: _now,
    );
    final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!)..load();
    seedUserLine('我推开门');

    textAdapter.reply = '抱歉，我无法完成这个请求。';
    await expectLater(
      rt.autoImagePromptService.draft(session: session),
      throwsA(isA<AppException>()),
    );
  });

  test('AI 写画面：没有剧情时明确失败，不发无意义的请求', () async {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: textProvider.id,
      category: DataCategory.chat,
      allowed: true,
      at: _now,
    );
    final StorySession session = StorySession(rt, story: rt.stories.byId(storyId)!)..load();
    textAdapter.reply = '{"scene":"x"}';
    await expectLater(
      rt.autoImagePromptService.draft(session: session),
      throwsA(isA<AppException>()),
    );
    expect(textAdapter.lastRequest, isNull, reason: '空剧情不应该发出请求');
  });

  test('v4 迁移：旧授权保留、库级授权可读写、删故事清掉故事级授权', () {
    final Directory dir = Directory.systemTemp.createTempSync('aster_v4_');
    final String path = '${dir.path}${Platform.pathSeparator}v3.db';
    final Database raw = sqlite3.open(path);
    try {
      for (final Migration m in kMigrations.where((Migration m) => m.version <= 3)) {
        for (final String statement in m.statements) {
          raw.execute(statement);
        }
      }
      raw.execute('PRAGMA user_version = 3');
      raw.execute(
        'INSERT INTO worlds(id, title, created_at, updated_at) '
        "VALUES('world-1', '雾港', 1, 1)",
      );
      raw.execute(
        'INSERT INTO stories(id, world_id, title, created_at, updated_at) '
        "VALUES('story-1', 'world-1', '第三个雨夜', 1, 1)",
      );
      raw.execute(
        'INSERT INTO branches(id, story_id, name, created_at) '
        "VALUES('branch-1', 'story-1', '主线', 1)",
      );
      raw.execute(
        'INSERT INTO providers(id, name, kind, base_url, created_at, updated_at) '
        "VALUES('p1', '绘图', 'comfyUi', 'http://127.0.0.1:8188', 1, 1)",
      );
      raw.execute(
        'INSERT INTO provider_grants(story_id, provider_id, category, allowed, updated_at) '
        "VALUES('story-1', 'p1', 'imagePrompt', 1, 1)",
      );
    } finally {
      raw.dispose();
    }

    final AppDatabase migrated = AppDatabase.open(path);
    try {
      expect(migrated.db.userVersion, kSchemaVersion);
      // The pre-existing story grant survived the table rebuild.
      expect(
        migrated.queryOne(
          "SELECT allowed FROM provider_grants WHERE story_id = 'story-1' "
          "AND provider_id = 'p1' AND category = 'imagePrompt'",
        ),
        isNotNull,
      );
      // A library-scope grant can now be written, which the old FK forbade.
      migrated.db.execute(
        'INSERT INTO provider_grants(story_id, provider_id, category, allowed, updated_at) '
        "VALUES('$kLibraryScope', 'p1', 'imagePrompt', 1, 1)",
      );
      expect(
        migrated.queryOne(
          "SELECT allowed FROM provider_grants WHERE story_id = '$kLibraryScope'",
        ),
        isNotNull,
      );
    } finally {
      migrated.close();
    }

    // Reopening must not re-run migrations.
    final AppDatabase reopened = AppDatabase.open(path);
    try {
      expect(reopened.db.userVersion, kSchemaVersion);
    } finally {
      reopened.close();
      dir.deleteSync(recursive: true);
    }
  });

  test('删故事仍会清掉故事级授权，但保留库级授权', () {
    final AppRuntime runtime = AppRuntime.fromDatabase(
      AppDatabase.inMemory(),
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'plugins2'),
    );
    try {
      // The provider row must exist before a grant can reference it.
      runtime.providers.upsert(imageProvider, at: _now);
      final String w = runtime.newId();
      runtime.worlds.upsert(World(
        id: w,
        title: '雾港',
        premise: '',
        setting: '',
        rules: '',
        tone: '',
        createdAt: _now,
        updatedAt: _now,
      ));
      runtime.worlds.upsertPersona(Persona(id: runtime.newId(), worldId: w, name: '我'));
      final String s = runtime.newId();
      final String b = runtime.newId();
      runtime.stories.create(
        Story(
          id: s,
          worldId: w,
          title: '故事',
          personaId: runtime.worlds.personas(w).first.id,
          activeBranchId: b,
          createdAt: _now,
          updatedAt: _now,
        ),
        Branch(id: b, storyId: s, name: '主线', isMain: true, createdAt: _now),
      );
      runtime.auth.setGrant(
        storyId: s,
        providerId: imageProvider.id,
        category: DataCategory.imagePrompt,
        allowed: true,
        at: _now,
      );
      runtime.auth.setGrant(
        storyId: kLibraryScope,
        providerId: imageProvider.id,
        category: DataCategory.imagePrompt,
        allowed: true,
        at: _now,
      );

      runtime.stories.deleteCascade(s);

      expect(runtime.auth.isAllowed(s, imageProvider.id, DataCategory.imagePrompt), isFalse);
      expect(
        runtime.auth.isAllowed(kLibraryScope, imageProvider.id, DataCategory.imagePrompt),
        isTrue,
        reason: '库级授权不属于任何故事，删故事不能带走它',
      );
    } finally {
      runtime.close();
    }
  });
}
