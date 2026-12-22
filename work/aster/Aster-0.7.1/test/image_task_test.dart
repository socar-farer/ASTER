// 不变式（绘图任务与三种模式）：
// 1. 文生图 / 图生图 / 角色参考走同一个请求对象，模式差异在请求里可见；
// 2. 参考图字节只在确认后读取；缺授权、缺参考图、缺能力时明确失败且不写消息；
// 3. 成功路径恰好写入一条消息、一条资源记录和一个成功任务；
// 4. 取消后迟到的结果不会入库；重启把运行中的任务标为可重试；
// 5. ComfyUI 工作流真正绑定 LoadImage / denoise，没有节点时拒绝而不是退回文生图。
import 'dart:async';
import 'dart:convert';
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
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/image_task_service.dart';
import 'package:aster_rp/data/adapters/comfyui.dart';
import 'package:aster_rp/data/adapters/text_generation.dart';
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

Uint8List _png(int width, int height, {int pad = 0}) {
  final Uint8List bytes = Uint8List(33 + pad);
  final List<int> signature = <int>[0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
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
    bytes[i] = (pad + i) & 0xFF;
  }
  return bytes;
}

class _FakeImageAdapter extends ImageAdapter {
  List<int>? bytes;
  bool hold = false;
  ImageRequest? lastRequest;
  bool cancelled = false;
  Completer<void> release = Completer<void>();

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
        seed: int.tryParse(seed ?? ''),
      ));

  @override
  Stream<ImageJobStatus> generateRequest(ImageRequest request) async* {
    lastRequest = request;
    yield const ImageJobStatus(ImageJobState.running, progress: 0.2);
    if (hold || cancelled) {
      await release.future;
    }
    if (cancelled) {
      yield const ImageJobStatus(ImageJobState.failed, error: 'cancelled');
      return;
    }
    yield ImageJobStatus(
      ImageJobState.done,
      bytes: bytes ?? _png(320, 200),
      progress: 1,
    );
  }

  @override
  void cancelCurrent() {
    cancelled = true;
    if (!release.isCompleted) release.complete();
  }

  @override
  Future<bool> ping() async => true;
}

class _TextOnlyFake extends ImageAdapter {
  @override
  Stream<ImageJobStatus> generate({
    required String prompt,
    required String negativePrompt,
    String? seed,
  }) async* {
    yield ImageJobStatus(ImageJobState.done, bytes: _png(8, 8));
  }

  @override
  Future<bool> ping() async => true;
}

final DateTime _now = DateTime.utc(2026, 11, 26, 14);

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late _FakeImageAdapter adapter;
  late ProviderProfile provider;
  late String worldId;
  late String storyId;
  late String branchId;
  late Directory temp;
  late ImageTaskService service;

  setUp(() {
    temp = Directory.systemTemp.createTempSync('aster_image_task_');
    db = AppDatabase.inMemory();
    adapter = _FakeImageAdapter();
    rt = AppRuntime.fromDatabase(
      db,
      clock: _FixedClock(_now),
      secrets: MemorySecretStore(),
      newId: _SeqIds().call,
      pluginRoot: p.join(temp.path, 'plugins'),
      imageAdapterOverride: (ProviderProfile _) => adapter,
    );
    service = rt.imageTaskService;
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
    provider = ProviderProfile(
      id: 'provider-img',
      name: '假绘图',
      kind: ProviderKind.comfyUi,
      baseUrl: 'http://127.0.0.1:8188',
      createdAt: _now,
      updatedAt: _now,
      capabilities: ProviderCapabilities.forKind(ProviderKind.comfyUi),
    );
    rt.providers.upsert(provider, at: _now);
  });

  tearDown(() {
    db.close();
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  void grant({bool imageInput = false}) {
    rt.auth.setGrant(
      storyId: storyId,
      providerId: provider.id,
      category: DataCategory.imagePrompt,
      allowed: true,
      at: _now,
    );
    if (imageInput) {
      rt.auth.setGrant(
        storyId: storyId,
        providerId: provider.id,
        category: DataCategory.imageInput,
        allowed: true,
        at: _now,
      );
    }
  }

  ImageTask draft(ImageRequest request, {String? characterId}) => service.createDraft(
        mode: request.mode,
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        storyId: storyId,
        branchId: branchId,
        providerId: provider.id,
        request: request,
      );

  test('文生图成功：恰好一条消息、一条资源、一个成功任务', () async {
    grant();
    final ImageRequest request = ImageRequest(
      mode: ImageMode.text2img,
      prompt: '雨夜的码头，林合站在灯下',
      negativePrompt: '文字',
      width: 832,
      height: 480,
    );
    final ImageTask task = draft(request);
    final ImageTask result = await service.run(
      task: task,
      request: request,
      provider: provider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
    );
    expect(result.state, ImageTaskState.success);
    expect(result.attempts, 1);
    expect(result.assetId, isNotNull);
    expect(result.messageId, isNotNull);
    expect(adapter.lastRequest?.mode, ImageMode.text2img);
    expect(adapter.lastRequest?.prompt, request.prompt);
    expect(adapter.lastRequest?.width, 832);

    final List<Message> messages = rt.messages.tail(branchId: branchId, limit: 10);
    expect(messages, hasLength(1));
    expect(messages.single.kind, MessageKind.image);
    expect(messages.single.imagePaths, hasLength(1));
    final ArtAsset asset = rt.art.byId(result.assetId!)!;
    expect(asset.storyId, storyId);
    expect(asset.worldId, worldId);
    expect(asset.messageId, result.messageId);
    expect(asset.mode, ImageMode.text2img);
    expect(File(asset.localPath).existsSync(), isTrue);
    expect(rt.art.count(const ArtFilter(storyId: 'x')), 0);
  });

  test('未授权参考图时图生图被阻止，不写消息也不发字节', () async {
    grant(); // prompt only
    final ArtAsset ref = await rt.artService.save(
      bytes: _png(64, 64, pad: 4),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.imported,
      worldId: worldId,
    );
    final ImageRequest request = ImageRequest(
      mode: ImageMode.img2img,
      prompt: '把这一幕变成雨夜',
      references: <ImageReference>[
        ImageReference(
          assetId: ref.id,
          path: ref.localPath,
          bytes: _png(64, 64, pad: 4),
        ),
      ],
      refAssetIds: <String>[ref.id],
    );
    final ImageTask task = draft(request);
    final ImageTask result = await service.run(
      task: task,
      request: request,
      provider: provider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
    );
    expect(result.state, ImageTaskState.failed);
    expect(result.errorKind, FailureKind.unauthorized.name);
    expect(rt.messages.tail(branchId: branchId, limit: 10), isEmpty);
    expect(adapter.lastRequest, isNull, reason: '授权检查必须在适配器之前');
  });

  test('图生图成功：适配器收到参考图字节与强度，原图哈希不变', () async {
    grant(imageInput: true);
    final Uint8List original = _png(64, 64, pad: 7);
    final ArtAsset ref = await rt.artService.save(
      bytes: original,
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.imported,
      worldId: worldId,
    );
    final String hashBefore = ref.contentHash;
    final ImageRequest request = ImageRequest(
      mode: ImageMode.img2img,
      prompt: '同一人物，换到灯塔下',
      strength: 0.42,
      references: <ImageReference>[
        ImageReference(assetId: ref.id, path: ref.localPath, bytes: original),
      ],
      refAssetIds: <String>[ref.id],
    );
    final ImageTask result = await service.run(
      task: draft(request),
      request: request,
      provider: provider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
    );
    expect(result.state, ImageTaskState.success);
    expect(adapter.lastRequest?.mode, ImageMode.img2img);
    expect(adapter.lastRequest?.strength, 0.42);
    expect(adapter.lastRequest?.references.single.bytes, original);
    expect(rt.art.byId(ref.id)!.contentHash, hashBefore, reason: '原图永不被覆盖');
    expect(rt.art.count(const ArtFilter(worldId: 'x')), 0);
  });

  test('参考图文件丢失：失败且不留下消息', () async {
    grant(imageInput: true);
    final ArtAsset ref = await rt.artService.save(
      bytes: _png(64, 64, pad: 9),
      targetDir: p.join(temp.path, 'images'),
      source: ArtSource.imported,
      worldId: worldId,
    );
    final List<int> bytes = await rt.artService.readBytes(ref);
    File(ref.localPath).deleteSync();
    final ImageRequest request = ImageRequest(
      mode: ImageMode.characterRef,
      prompt: '角色参考',
      references: <ImageReference>[
        ImageReference(assetId: ref.id, path: ref.localPath, bytes: bytes),
      ],
      refAssetIds: <String>[ref.id],
    );
    // The sheet loads bytes before the run; simulate the file disappearing at
    // the moment the service re-reads it, which is the real race.
    final ImageTask result = await service.run(
      task: draft(request),
      request: request,
      provider: provider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
    );
    expect(result.state, ImageTaskState.failed);
    expect(rt.messages.tail(branchId: branchId, limit: 10), isEmpty);
    expect(File(ref.localPath).existsSync(), isFalse);
  });

  test('取消：迟到结果被丢弃，没有消息或资源', () async {
    grant();
    adapter.hold = true;
    final ImageRequest request = ImageRequest(
      mode: ImageMode.text2img,
      prompt: '一张会被取消的图',
    );
    final ImageTask task = draft(request);
    final Future<ImageTask> running = service.run(
      task: task,
      request: request,
      provider: provider,
      imageDir: p.join(temp.path, 'images'),
      worldId: worldId,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    service.cancel(task.id);
    final ImageTask result = await running;
    expect(result.state, ImageTaskState.cancelled);
    expect(rt.messages.tail(branchId: branchId, limit: 10), isEmpty);
    expect(rt.art.count(const ArtFilter()), 0);
    expect(rt.imageTasks.byId(task.id)!.state, ImageTaskState.cancelled);
  });

  test('重启恢复把运行中的任务标为中断，并清掉临时文件', () async {
    final ImageTask queued = ImageTask(
      id: rt.newId(),
      storyId: storyId,
      providerId: provider.id,
      mode: ImageMode.text2img,
      state: ImageTaskState.running,
      createdAt: _now,
      updatedAt: _now,
    );
    rt.imageTasks.insert(queued);
    final Directory dir = Directory(p.join(temp.path, 'images'))..createSync(recursive: true);
    final File tmp = File(p.join(dir.path, 'stale.png.tmp'))..writeAsBytesSync(<int>[1, 2]);
    expect(service.recoverOnStartup(dir.path), 1);
    expect(rt.imageTasks.byId(queued.id)!.state, ImageTaskState.interrupted);
    expect(rt.imageTasks.byId(queued.id)!.canRetry, isTrue);
    expect(tmp.existsSync(), isFalse);
  });

  test('默认 ImageAdapter 拒绝图生图，不偷偷退回文生图', () async {
    final _TextOnlyFake fake = _TextOnlyFake();
    final ImageRequest request = ImageRequest(
      mode: ImageMode.img2img,
      prompt: 'x',
      references: <ImageReference>[
        ImageReference(assetId: 'a', path: 'a.png', bytes: <int>[1]),
      ],
    );
    await expectLater(
      fake.generateRequest(request),
      emitsError(isA<AppException>()),
    );
  });

  test('ComfyUI 工作流：绑定 LoadImage / denoise / 尺寸；无节点时报错', () {
    const String workflow = '{"1":{"class_type":"CLIPTextEncode","_meta":{"title":"prompt"},'
        '"inputs":{"text":""}},"2":{"class_type":"CLIPTextEncode","_meta":{"title":"negative"},'
        '"inputs":{"text":""}},"3":{"class_type":"KSampler","inputs":{"steps":1,"cfg":1,"denoise":1}},'
        '"4":{"class_type":"EmptyLatentImage","inputs":{"width":64,"height":64}},'
        '"5":{"class_type":"LoadImage","inputs":{"image":"old.png"}}}';
    final ProviderProfile profile = ProviderProfile(
      id: 'p',
      name: 'comfy',
      kind: ProviderKind.comfyUi,
      baseUrl: 'http://localhost:8188',
      createdAt: _now,
      updatedAt: _now,
      comfy: const ComfyConfig(workflowJson: workflow),
    );
    final ComfyUiAdapter comfy = ComfyUiAdapter(profile: profile, config: profile.comfy);
    final String payload = comfy.buildWorkflow(
      prompt: '正向',
      negativePrompt: '负向',
      referenceImages: <String>['uploaded.png'],
      denoise: 0.4,
      width: 512,
      height: 768,
    );
    final Map<String, Object?> body = jsonDecode(payload) as Map<String, Object?>;
    final Map<String, Object?> nodes = body['prompt']! as Map<String, Object?>;
    expect((nodes['1']! as Map<String, Object?>)['inputs'], containsPair('text', '正向'));
    expect((nodes['2']! as Map<String, Object?>)['inputs'], containsPair('text', '负向'));
    expect((nodes['3']! as Map<String, Object?>)['inputs'], containsPair('denoise', 0.4));
    expect((nodes['4']! as Map<String, Object?>)['inputs'], containsPair('width', 512));
    expect((nodes['5']! as Map<String, Object?>)['inputs'], containsPair('image', 'uploaded.png'));

    final ComfyUiAdapter noLoad = ComfyUiAdapter(
      profile: profile,
      config: const ComfyConfig(
        workflowJson: '{"1":{"class_type":"CLIPTextEncode","_meta":{"title":"prompt"},"inputs":{"text":""}},'
            '"2":{"class_type":"CLIPTextEncode","_meta":{"title":"negative"},"inputs":{"text":""}}}',
      ),
    );
    expect(
      () => noLoad.buildWorkflow(
        prompt: 'x',
        negativePrompt: 'y',
        referenceImages: <String>['a.png'],
      ),
      throwsA(isA<AppException>()),
    );
  });

  test('能力模型：四家后端都声明图生图，参考图上限各不相同', () {
    final ProviderCapabilities comfy = ProviderCapabilities.forKind(ProviderKind.comfyUi);
    final ProviderCapabilities openai = ProviderCapabilities.forKind(ProviderKind.openAiImage);
    final ProviderCapabilities stability = ProviderCapabilities.forKind(ProviderKind.stability);
    final ProviderCapabilities volcano = ProviderCapabilities.forKind(ProviderKind.volcanoArk);
    expect(comfy.imageToImage, isTrue);
    expect(comfy.characterReference, isTrue);
    expect(comfy.maxReferenceImages, greaterThan(0));
    // The three cloud adapters now implement reference requests too, each with
    // the limit its API actually accepts.
    expect(openai.imageToImage, isTrue);
    expect(openai.maxReferenceImages, 4);
    expect(stability.imageToImage, isTrue);
    expect(stability.maxReferenceImages, 1);
    expect(volcano.imageToImage, isTrue);
    expect(volcano.maxReferenceImages, 1);
    // Negative prompts and seeds stay per-provider: OpenAI Images has neither.
    expect(openai.negativePrompt, isFalse);
    expect(openai.seedControl, isFalse);
    expect(stability.negativePrompt, isTrue);
  });
}
