import 'dart:async';
import 'dart:convert';

import '../domain/asset.dart';
import '../domain/image_task.dart';
import '../domain/message.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../failures.dart';
import '../persistence/schema.dart' show kLibraryScope;
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'art_service.dart';
import 'authorization.dart' show sanitizeDestination;
import 'story_session.dart';

/// Orchestrates one illustration job from draft to committed message.
///
/// The old flow wrote the file, then the message, then the image row with three
/// separate failure points. Here the stages are explicit and every failure has
/// a compensating action:
///
///   1. validate story / branch / provider / capability / authorization,
///   2. audit the real request,
///   3. stream the adapter (cancellable, late bytes dropped),
///   4. stage bytes to a temp file and probe the header,
///   5. commit message + asset row + task row in one SQLite transaction,
///   6. delete the staged file if step 5 throws.
class ImageTaskService {
  ImageTaskService(this.runtime);

  final AppRuntime runtime;

  final Set<String> _cancelled = <String>{};
  final Set<String> _running = <String>{};
  final Map<String, ImageAdapter> _active = <String, ImageAdapter>{};

  ImageTask createDraft({
    required ImageMode mode,
    required String prompt,
    String negativePrompt = '',
    String? storyId,
    String? branchId,
    String? providerId,
    ImageRequest? request,
  }) {
    final DateTime now = runtime.clock.nowUtc();
    return ImageTask(
      id: runtime.newId(),
      storyId: storyId,
      branchId: branchId,
      providerId: providerId,
      mode: mode,
      state: ImageTaskState.draft,
      prompt: prompt,
      negativePrompt: negativePrompt,
      requestJson: jsonEncode((request ?? ImageRequest(mode: mode, prompt: prompt)).toJson()),
      createdAt: now,
      updatedAt: now,
    );
  }

  void persistDraft(ImageTask task) {
    if (runtime.imageTasks.byId(task.id) == null) {
      runtime.imageTasks.insert(task);
    } else {
      runtime.imageTasks.update(task);
    }
  }

  /// Cancel is local-first: the adapter's HTTP call is aborted when it supports
  /// it, and the task is marked so late bytes are never committed.
  void cancel(String taskId) {
    _cancelled.add(taskId);
    _active[taskId]?.cancelCurrent();
    final ImageTask? task = runtime.imageTasks.byId(taskId);
    if (task != null && !task.isTerminal) {
      runtime.imageTasks.update(task.copyWith(
        state: ImageTaskState.cancelling,
        updatedAt: runtime.clock.nowUtc(),
      ));
    }
  }

  bool isCancelled(String taskId) => _cancelled.contains(taskId);

  /// Marks jobs that cannot survive a restart and removes half-written files.
  int recoverOnStartup(String imageDir) {
    final int interrupted = runtime.imageTasks.markInterrupted(runtime.clock.nowUtc());
    runtime.artService.cleanTempFiles(imageDir);
    return interrupted;
  }

  Future<ImageTask> run({
    required ImageTask task,
    required ImageRequest request,
    required ProviderProfile provider,
    required String imageDir,
    required String worldId,
    String? characterId,
    bool appendMessage = true,
    void Function(ImageTaskState state, double progress, ImageTask task)? onProgress,
  }) async {
    if (_running.contains(task.id)) {
      throw AppException(FailureKind.requestConflict, '这个绘图任务已经在运行');
    }
    _running.add(task.id);
    _cancelled.remove(task.id);
    final DateTime started = runtime.clock.nowUtc();
    ImageTask current = task.copyWith(
      state: ImageTaskState.queued,
      prompt: request.prompt,
      negativePrompt: request.negativePrompt,
      requestJson: jsonEncode(request.toJson()),
      attempts: task.attempts + 1,
      updatedAt: started,
      clearError: true,
    );
    if (runtime.imageTasks.byId(task.id) == null) {
      runtime.imageTasks.insert(current);
    } else {
      runtime.imageTasks.update(current);
    }
    onProgress?.call(ImageTaskState.queued, 0, current);

    try {
      // A library-scope task (portrait / cover from an editor screen) has no
      // story: it is authorised under [kLibraryScope] and never appends a
      // message. Everything else still needs a real story and branch.
      final bool libraryScope = task.storyId == null;
      final Story? story = libraryScope ? null : runtime.stories.byId(task.storyId!);
      if (!libraryScope && story == null) {
        throw AppException(FailureKind.storage, '故事不存在，无法生成插图');
      }
      final Branch? branch = libraryScope
          ? null
          : (task.branchId == null
              ? runtime.stories.activeBranch(story!)
              : runtime.stories.branchById(task.branchId!));
      if (!libraryScope && branch == null) {
        throw AppException(FailureKind.storage, '故事没有可用分支');
      }
      // A library-scope picture can never be appended to a transcript, so a
      // caller asking for both is a bug rather than a silently ignored option.
      if (libraryScope && appendMessage) {
        throw AppException(
          FailureKind.badRequest,
          '不依附故事的图片不能插入对话，请把 appendMessage 设为 false',
        );
      }
      if (!provider.enabled) {
        throw AppException(FailureKind.notConfigured, '接口 “${provider.name}” 已停用');
      }
      if (!provider.kind.isImageKind || !provider.capabilities.imageGeneration) {
        throw AppException(FailureKind.notConfigured, '接口 “${provider.name}” 不是可用的绘图接口');
      }
      final _CapabilityCheck check = _checkCapabilities(request, provider);
      if (check.error != null) {
        throw AppException(FailureKind.badRequest, check.error!);
      }

      final String authScope = story?.id ?? kLibraryScope;

      // Re-check authorization right before sending; the preview may have been
      // open while the user revoked a grant.
      runtime.auth.assertAllowed(
        storyId: authScope,
        providerId: provider.id,
        category: DataCategory.imagePrompt,
      );
      if (request.references.isNotEmpty) {
        runtime.auth.assertAllowed(
          storyId: authScope,
          providerId: provider.id,
          category: DataCategory.imageInput,
        );
      }

      // Reference bytes are re-read from the library, never trusted from the
      // caller: a file that disappeared after the preview must fail here, and
      // no stale byte array can be sent under a grant the user just revoked.
      ImageRequest effective = request;
      if (request.refAssetIds.isNotEmpty) {
        final List<ArtAsset> assets = await runtime.artService.loadReferences(request.refAssetIds);
        final List<ImageReference> refs = <ImageReference>[];
        for (final ArtAsset asset in assets) {
          refs.add(ImageReference(
            assetId: asset.id,
            path: asset.localPath,
            bytes: await runtime.artService.readBytes(asset),
            mime: asset.mime.isEmpty ? 'image/png' : asset.mime,
            width: asset.width,
            height: asset.height,
          ));
        }
        effective = request.copyWith(references: refs);
      }
      final _CapabilityCheck refCheck = _checkCapabilities(effective, provider);
      if (refCheck.error != null) {
        throw AppException(FailureKind.badRequest, refCheck.error!);
      }

      runtime.auth.record(
        id: runtime.newId(),
        storyId: authScope,
        providerId: provider.id,
        category: DataCategory.imagePrompt,
        destination: sanitizeDestination(provider.baseUrl),
        model: provider.defaultModel,
        estimatedTokens: const TokenEstimator().estimate(request.prompt),
        at: runtime.clock.nowUtc(),
      );
      if (effective.references.isNotEmpty) {
        runtime.auth.record(
          id: runtime.newId(),
          storyId: authScope,
          providerId: provider.id,
          category: DataCategory.imageInput,
          destination: sanitizeDestination(provider.baseUrl),
          model: provider.defaultModel,
          estimatedTokens: 0,
          at: runtime.clock.nowUtc(),
        );
      }

      final ImageAdapter adapter = runtime.imageAdapter(provider);
      _active[task.id] = adapter;
      current = current.copyWith(state: ImageTaskState.running, updatedAt: runtime.clock.nowUtc());
      runtime.imageTasks.update(current);
      onProgress?.call(ImageTaskState.running, 0, current);

      List<int>? bytes;
      double progress = 0;
      await for (final ImageJobStatus status in adapter.generateRequest(effective)) {
        if (_cancelled.contains(task.id)) {
          break;
        }
        if (status.state == ImageJobState.failed) {
          throw AppException(_classify(status.error), status.error ?? '绘图失败');
        }
        if (status.state == ImageJobState.done) {
          bytes = status.bytes;
          progress = 1;
          break;
        }
        progress = status.progress;
        onProgress?.call(ImageTaskState.running, progress, current);
      }

      if (_cancelled.contains(task.id)) {
        final ImageTask cancelled = current.copyWith(
          state: ImageTaskState.cancelled,
          errorKind: 'cancelled',
          errorMessage: '已取消（远端请求已尝试中止）',
          updatedAt: runtime.clock.nowUtc(),
        );
        runtime.imageTasks.update(cancelled);
        onProgress?.call(ImageTaskState.cancelled, 0, cancelled);
        return cancelled;
      }
      if (bytes == null || bytes.isEmpty) {
        throw AppException(FailureKind.invalidOutput, '绘图接口没有返回图片数据');
      }

      final StagedArt staged = await runtime.artService.stageBytes(
        bytes: bytes,
        targetDir: imageDir,
        preferredId: runtime.newId(),
      );
      if (_cancelled.contains(task.id)) {
        runtime.artService.discardStaged(staged);
        final ImageTask cancelled = current.copyWith(
          state: ImageTaskState.cancelled,
          errorKind: 'cancelled',
          errorMessage: '已取消',
          updatedAt: runtime.clock.nowUtc(),
        );
        runtime.imageTasks.update(cancelled);
        return cancelled;
      }

      final DateTime now = runtime.clock.nowUtc();
      Message? message;
      ArtAsset? asset;
      try {
        runtime.db.write(() {
          if (appendMessage) {
            final StorySession session = StorySession(runtime, story: story!)..load();
            message = session.appendImage(
              imagePaths: <String>[staged.path],
              caption: request.prompt,
              characterId: characterId,
            );
          }
          asset = ArtAsset(
            id: staged.id,
            localPath: staged.path,
            createdAt: now,
            // A library-scope picture keeps no story, but still files itself
            // under the world it was made for.
            storyId: story?.id,
            worldId: story?.worldId ?? worldId,
            characterId: characterId,
            messageId: message?.id,
            contentHash: staged.hash,
            mime: staged.probe.mime,
            width: staged.probe.width,
            height: staged.probe.height,
            byteSize: staged.byteSize,
            source: ArtSource.generated,
            prompt: request.prompt,
            negativePrompt: request.negativePrompt,
            providerId: provider.id,
            model: provider.defaultModel,
            mode: request.mode,
            seed: request.seed,
            refAssetIds: request.refAssetIds,
            tags: const <String>['generated'],
            updatedAt: now,
          );
          runtime.art.insert(asset!);
          current = current.copyWith(
            state: ImageTaskState.success,
            assetId: asset!.id,
            messageId: message?.id,
            updatedAt: now,
            clearError: true,
          );
          runtime.imageTasks.update(current);
        });
      } on Object {
        // The transaction rolled back; the file must go with it.
        runtime.artService.discardStaged(staged);
        rethrow;
      }

      onProgress?.call(ImageTaskState.success, 1, current);
      return current;
    } on Object catch (error) {
      if (_cancelled.contains(task.id) && error is! StorageException) {
        final ImageTask cancelled = current.copyWith(
          state: ImageTaskState.cancelled,
          errorKind: 'cancelled',
          errorMessage: '已取消',
          updatedAt: runtime.clock.nowUtc(),
        );
        runtime.imageTasks.update(cancelled);
        return cancelled;
      }
      // An [AppException] already carries the authoritative kind, so it is used
      // as-is. Re-deriving it from the message text used to misfile failures:
      // a `badRequest` whose wording matched no keyword fell through to
      // `server`, which is what the retry/UI affordances key off. Text matching
      // is only a fallback for errors that did not come from this app.
      final FailureKind kind =
          error is AppException ? error.kind : _classify('$error');
      final String message = error is AppException ? error.message : '$error';
      final ImageTask failed = current.copyWith(
        state: ImageTaskState.failed,
        errorKind: kind.name,
        errorMessage: message,
        updatedAt: runtime.clock.nowUtc(),
      );
      runtime.imageTasks.update(failed);
      onProgress?.call(ImageTaskState.failed, 0, failed);
      return failed;
    } finally {
      _running.remove(task.id);
      _active.remove(task.id);
      _cancelled.remove(task.id);
    }
  }

  _CapabilityCheck _checkCapabilities(ImageRequest request, ProviderProfile provider) {
    final ProviderCapabilities caps = provider.capabilities;
    if (!caps.sizeControl && (request.width > 0 || request.height > 0)) {
      // Not an error: the adapter simply ignores it, and the preview already
      // labels it "not sent".
    }
    if (request.mode == ImageMode.text2img) return const _CapabilityCheck(null);
    if (!caps.imageToImage) {
      return const _CapabilityCheck('这个接口没有声明图生图能力，请改用 ComfyUI 或文生图');
    }
    if (request.mode == ImageMode.characterRef && !caps.characterReference) {
      return const _CapabilityCheck('这个接口没有声明角色参考能力');
    }
    final int max = caps.maxReferenceImages;
    if (request.references.isEmpty) {
      return const _CapabilityCheck('图生图/角色参考至少需要一张参考图');
    }
    if (max <= 0) {
      return const _CapabilityCheck('这个接口最多支持 0 张参考图');
    }
    if (request.references.length > max) {
      return _CapabilityCheck('参考图最多 $max 张');
    }
    for (final ImageReference ref in request.references) {
      if (ref.bytes.isEmpty) {
        return const _CapabilityCheck('参考图内容为空');
      }
      if (ref.bytes.length > 10 * 1024 * 1024) {
        return const _CapabilityCheck('单张参考图超过 10MB');
      }
      if (!ref.mime.startsWith('image/')) {
        return _CapabilityCheck('参考图格式不受支持：${ref.mime}');
      }
    }
    final int totalBytes = request.references.fold<int>(
      0,
      (int sum, ImageReference ref) => sum + ref.bytes.length,
    );
    if (totalBytes > 25 * 1024 * 1024) {
      return const _CapabilityCheck('参考图总大小超过 25MB');
    }
    return const _CapabilityCheck(null);
  }

  FailureKind _classify(String? message) {
    final String text = message ?? '';
    if (text.contains('没有允许') || text.contains('授权')) return FailureKind.unauthorized;
    if (text.contains('429') || text.contains('限流')) return FailureKind.rateLimited;
    if (text.contains('超时') || text.toLowerCase().contains('timeout')) return FailureKind.timeout;
    if (text.contains('无法连接') || text.contains('network')) return FailureKind.network;
    if (RegExp(r'HTTP 5\d\d').hasMatch(text)) return FailureKind.server;
    if (text.contains('HTTP 4') || text.contains('参数')) return FailureKind.badRequest;
    if (text.contains('图片数据无效') || text.contains('没有返回图片')) return FailureKind.malformed;
    if (text.contains('停用') || text.contains('不支持') || text.contains('没有声明')) {
      return FailureKind.notConfigured;
    }
    return FailureKind.server;
  }
}

class _CapabilityCheck {
  const _CapabilityCheck(this.error);

  final String? error;
}
