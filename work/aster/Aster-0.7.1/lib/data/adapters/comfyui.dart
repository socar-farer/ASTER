import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../../core/domain/asset.dart';
import '../../core/domain/provider.dart';
import '../../core/failures.dart';
import 'text_generation.dart';

/// ComfyUI image adapter.
///
/// Talks to the ComfyUI HTTP API directly rather than through a wrapper service:
/// the user points it at their own server, so the only stable contract is
/// `/prompt`, `/history/{id}` and `/view`. Progress is reported by polling the
/// queue, because ComfyUI has no server-sent events.
class ComfyUiAdapter extends ImageAdapter {
  ComfyUiAdapter({
    required this.profile,
    required this.config,
    Dio? dio,
    this.pollInterval = const Duration(milliseconds: 900),
    this.maxWait = const Duration(minutes: 5),
  }) : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 10),
              receiveTimeout: const Duration(seconds: 60),
              validateStatus: (int? c) => c != null && c < 500,
            ));

  final ProviderProfile profile;
  final ComfyConfig config;
  final Dio _dio;
  final Duration pollInterval;
  final Duration maxWait;
  CancelToken? _cancelToken;

  @override
  void cancelCurrent() {
    _cancelToken?.cancel('cancelled by user');
    _cancelToken = null;
  }

  String get _base {
    String b = config.serverUrl.trim();
    while (b.endsWith('/')) {
      b = b.substring(0, b.length - 1);
    }
    return b;
  }

  /// Replaces the prompt text inside the workflow JSON.
  ///
  /// Nodes are addressed by their `_meta.title` (what the user sees in the
  /// ComfyUI editor), which is stable across node-id reshuffles. When
  /// [referenceImages] is non-empty the `LoadImage` nodes are filled in order;
  /// a workflow without them refuses the request instead of silently generating
  /// from text only.
  String buildWorkflow({
    required String prompt,
    required String negativePrompt,
    String? seed,
    List<String> referenceImages = const <String>[],
    double? denoise,
    int? width,
    int? height,
  }) {
    final Object? decoded = jsonDecode(config.workflowJson);
    if (decoded is! Map<String, Object?>) {
      throw AppException(FailureKind.invalidOutput, 'ComfyUI 工作流不是有效的 JSON 对象');
    }
    final Map<String, Object?> workflow =
        jsonDecode(jsonEncode(decoded)) as Map<String, Object?>;

    bool positiveSet = false;
    bool negativeSet = false;
    int imagesBound = 0;
    int loadImageNodes = 0;

    for (final Object? node in workflow.values) {
      if (node is! Map) continue;
      final Map<Object?, Object?> n = node;
      final Object? meta = n['_meta'];
      final String? title = meta is Map ? meta['title'] as String? : null;
      final String? classType = n['class_type'] as String?;
      final Object? inputs = n['inputs'];
      if (inputs is! Map) continue;

      if (classType == 'LoadImage') {
        loadImageNodes += 1;
        if (imagesBound < referenceImages.length) {
          inputs['image'] = referenceImages[imagesBound];
          imagesBound += 1;
        }
        continue;
      }

      final bool isPositive = title == config.positiveNode ||
          (classType == 'CLIPTextEncode' && !positiveSet && title != config.negativeNode);
      if (isPositive && !positiveSet && title != config.negativeNode) {
        inputs['text'] = prompt;
        positiveSet = true;
        continue;
      }
      if (title == config.negativeNode) {
        inputs['text'] = negativePrompt;
        negativeSet = true;
        continue;
      }
      // Sampler knobs, when the node exposes them.
      if (classType == 'KSampler' || classType == 'KSamplerAdvanced') {
        inputs['steps'] = config.steps;
        inputs['cfg'] = config.cfg;
        if (seed != null) inputs['seed'] = int.tryParse(seed) ?? seed.hashCode & 0x7fffffff;
        if (denoise != null && refsSupport(workflow)) {
          inputs['denoise'] = denoise.clamp(0.0, 1.0);
        }
      }
      if (classType == 'EmptyLatentImage') {
        inputs['width'] = width ?? config.width;
        inputs['height'] = height ?? config.height;
        if (seed != null) inputs['batch_size'] = 1;
      }
    }
    if (referenceImages.isNotEmpty) {
      if (loadImageNodes == 0) {
        throw AppException(
          FailureKind.badRequest,
          '当前 ComfyUI 工作流没有 LoadImage 节点，无法进行图生图；'
          '请在设置里导入带 LoadImage 的工作流',
        );
      }
      if (imagesBound < referenceImages.length) {
        throw AppException(
          FailureKind.badRequest,
          '参考图数量（${referenceImages.length}）超过工作流可用的 LoadImage 节点数（$loadImageNodes）',
        );
      }
    }
    if (!positiveSet && !negativeSet) {
      throw AppException(
        FailureKind.invalidOutput,
        '工作流里找不到标题为 “${config.positiveNode}” / “${config.negativeNode}” 的提示词节点',
      );
    }
    return jsonEncode(<String, Object?>{'prompt': workflow, 'client_id': 'aster_rp'});
  }

  /// Whether the workflow has at least one LoadImage node, i.e. whether a
  /// denoise value would actually do anything.
  bool refsSupport(Map<String, Object?> workflow) {
    for (final Object? node in workflow.values) {
      if (node is Map && node['class_type'] == 'LoadImage') return true;
    }
    return false;
  }

  @override
  Stream<ImageJobStatus> generateRequest(ImageRequest request) async* {
    if (request.mode == ImageMode.text2img && request.references.isEmpty) {
      yield* generate(
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        seed: request.seed?.toString(),
      );
      return;
    }
    if (request.references.isEmpty) {
      yield const ImageJobStatus(ImageJobState.failed, error: '图生图缺少参考图');
      return;
    }
    if (config.workflowJson.trim().isEmpty) {
      yield const ImageJobStatus(ImageJobState.failed, error: '未配置 ComfyUI 工作流 JSON');
      return;
    }
    try {
      final List<String> uploaded = <String>[];
      for (int i = 0; i < request.references.length; i += 1) {
        yield ImageJobStatus(ImageJobState.running, progress: 0.05 + 0.1 * i);
        uploaded.add(await _upload(request.references[i]));
      }
      final String payload = buildWorkflow(
        prompt: request.prompt,
        negativePrompt: request.negativePrompt,
        seed: request.seed?.toString(),
        referenceImages: uploaded,
        denoise: request.strength,
        width: request.width > 0 ? request.width : null,
        height: request.height > 0 ? request.height : null,
      );
      yield* _run(payload);
    } on AppException catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.message);
    } on DioException catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: '上传参考图失败：${e.message}');
    }
  }

  Future<String> _upload(ImageReference ref) async {
    _cancelToken = CancelToken();
    final FormData form = FormData.fromMap(<String, Object?>{
      'image': MultipartFile.fromBytes(ref.bytes, filename: ref.fileName),
      'overwrite': 'true',
    });
    final Response<Object?> res = await _dio.post<Object?>(
      '$_base/upload/image',
      data: form,
      options: Options(
        validateStatus: (int? c) => c != null && c < 500,
      ),
    );
    final Object? data = res.data;
    if (res.statusCode == 200 && data is Map && data['name'] is String) {
      final String name = data['name']! as String;
      final String subfolder = (data['subfolder'] as String?) ?? '';
      return subfolder.isEmpty ? name : '$subfolder/$name';
    }
    throw AppException(FailureKind.server, 'ComfyUI 上传参考图失败（HTTP ${res.statusCode}）');
  }

  @override
  Stream<ImageJobStatus> generate({
    required String prompt,
    required String negativePrompt,
    String? seed,
  }) async* {
    if (config.workflowJson.trim().isEmpty) {
      yield const ImageJobStatus(ImageJobState.failed, error: '未配置 ComfyUI 工作流 JSON');
      return;
    }
    String payload;
    try {
      payload = buildWorkflow(prompt: prompt, negativePrompt: negativePrompt, seed: seed);
    } on AppException catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.message);
      return;
    }
    yield* _run(payload);
  }

  Stream<ImageJobStatus> _run(String payload) async* {
    String promptId;
    _cancelToken = CancelToken();
    try {
      final Response<Object?> res = await _dio.post<Object?>(
        '$_base/prompt',
        data: payload,
        options: Options(
          headers: <String, String>{'content-type': 'application/json'},
        ),
        cancelToken: _cancelToken,
      );
      final Object? data = res.data;
      if (data is! Map || data['prompt_id'] is! String) {
        yield ImageJobStatus(ImageJobState.failed, error: 'ComfyUI 未返回 prompt_id：$data');
        return;
      }
      promptId = data['prompt_id']! as String;
    } on DioException catch (e) {
      yield ImageJobStatus(ImageJobState.failed,
          error: '无法连接 ComfyUI（${config.serverUrl}）：${e.message}');
      return;
    }

    yield const ImageJobStatus(ImageJobState.queued);

    final DateTime deadline = DateTime.now().add(maxWait);
    while (DateTime.now().isBefore(deadline)) {
      await Future<void>.delayed(pollInterval);
      final ImageJobStatus? status = await _poll(promptId);
      if (status == null) continue;
      if (status.state == ImageJobState.done || status.state == ImageJobState.failed) {
        yield status;
        return;
      }
      yield status;
    }
    yield const ImageJobStatus(ImageJobState.failed, error: 'ComfyUI 出图超时（5 分钟）');
  }

  Future<ImageJobStatus?> _poll(String promptId) async {
    try {
      final Response<Object?> res = await _dio.get<Object?>(
        '$_base/history/$promptId',
        cancelToken: _cancelToken,
      );
      final Object? data = res.data;
      if (data is! Map) return null;
      final Object? entry = data[promptId];
      if (entry is! Map) return const ImageJobStatus(ImageJobState.running, progress: 0.3);
      final Object? outputs = entry['outputs'];
      if (outputs is! Map) {
        final Object? st = entry['status'];
        final String? msg = st is Map ? st['status_str'] as String? : null;
        if (msg == 'error') {
          return const ImageJobStatus(ImageJobState.failed, error: 'ComfyUI 执行失败，请查看其控制台');
        }
        return const ImageJobStatus(ImageJobState.running, progress: 0.6);
      }
      for (final Object? node in outputs.values) {
        if (node is! Map) continue;
        final Object? images = node['images'];
        if (images is! List || images.isEmpty) continue;
        final Object? first = images.first;
        if (first is! Map) continue;
        final String filename = first['filename'] as String? ?? '';
        if (filename.isEmpty) continue;
        final String subfolder = first['subfolder'] as String? ?? '';
        final String type = first['type'] as String? ?? 'output';
        final Response<List<int>> img = await _dio.get<List<int>>(
          '$_base/view',
          queryParameters: <String, Object?>{'filename': filename, 'subfolder': subfolder, 'type': type},
          options: Options(responseType: ResponseType.bytes),
          cancelToken: _cancelToken,
        );
        final List<int>? bytes = img.data;
        if (bytes == null || bytes.isEmpty) {
          return const ImageJobStatus(ImageJobState.failed, error: '图片下载失败');
        }
        return ImageJobStatus(ImageJobState.done, bytes: bytes, progress: 1);
      }
      return const ImageJobStatus(ImageJobState.running, progress: 0.9);
    } on DioException {
      return null;
    }
  }

  @override
  Future<bool> ping() async {
    try {
      final Response<Object?> res = await _dio.get<Object?>('$_base/system_stats');
      return (res.statusCode ?? 0) >= 200 && (res.statusCode ?? 0) < 300;
    } on DioException {
      return false;
    }
  }
}

/// Writes generated bytes to a file under [dir]; caller passes the target path.
Future<String> saveImageBytes(List<int> bytes, String path) async {
  final File f = File(path);
  await f.parent.create(recursive: true);
  await f.writeAsBytes(Uint8List.fromList(bytes), flush: true);
  return f.path;
}
