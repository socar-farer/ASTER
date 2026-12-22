import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/domain/asset.dart';
import '../../core/domain/provider.dart';
import 'image_support.dart';
import 'text_generation.dart';

/// Stability AI image adapter (`POST /stable-image/generate/{model}`).
///
/// `model` is the endpoint segment: `core`, `ultra` or `sd3`. The API answers
/// with raw image bytes, so the bytes are passed straight to the caller.
class StabilityAdapter extends ImageAdapter {
  StabilityAdapter({
    required this.profile,
    required SecretResolver secret,
    String? apiKey,
    Dio? dio,
  })  : _secret = secret,
        _apiKey = apiKey,
        _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: Duration(milliseconds: profile.timeoutMs),
              sendTimeout: const Duration(seconds: 30),
            ));

  final ProviderProfile profile;
  final Dio _dio;
  final SecretResolver _secret;
  String? _apiKey;
  CancelToken? _cancelToken;

  @override
  void cancelCurrent() {
    _cancelToken?.cancel('cancelled by user');
    _cancelToken = null;
  }

  String get _base => normalizeBaseUrl(profile.baseUrl);

  String get _model =>
      profile.defaultModel.trim().isEmpty ? 'core' : profile.defaultModel.trim();

  String get endpoint => _base.endsWith('/stable-image/generate')
      ? '$_base/$_model'
      : '$_base/stable-image/generate/$_model';

  /// `POST /stable-image/generate/{model}` with a source image, i.e. the same
  /// path as text-to-image but with the `image` field attached.
  ///
  /// Stability has no separate edit route: image-to-image is the same endpoint
  /// plus a source image and a `strength`. Keeping one URL means a user's
  /// existing base URL keeps working for both modes.
  String get img2imgEndpoint => endpoint;

  Future<String?> _key() async {
    if (_apiKey != null) return _apiKey;
    final String? ref = profile.secretRef;
    if (ref == null || ref.isEmpty) return null;
    _apiKey = await _secret(ref);
    return _apiKey;
  }

  Future<Map<String, String>> _headers() async {
    final String? key = await _key();
    return <String, String>{
      'accept': 'image/*',
      if (key != null && key.isNotEmpty) 'authorization': 'Bearer $key',
      ...profile.extraHeaders,
    };
  }

  /// Closest supported aspect ratio for the requested frame.
  String get _aspectRatio {
    final int w = profile.comfy.width;
    final int h = profile.comfy.height;
    if (w <= 0 || h <= 0) return '1:1';
    final double ratio = w / h;
    if (ratio > 1.5) return '16:9';
    if (ratio > 1.15) return '3:2';
    if (ratio < 0.66) return '9:16';
    if (ratio < 0.87) return '2:3';
    return '1:1';
  }

  @override
  Stream<ImageJobStatus> generate({
    required String prompt,
    required String negativePrompt,
    String? seed,
  }) async* {
    yield const ImageJobStatus(ImageJobState.running, progress: 0.05);
    _cancelToken = CancelToken();
    try {
      final Map<String, Object?> fields = <String, Object?>{
        'prompt': prompt,
        'output_format': 'png',
        'aspect_ratio': _aspectRatio,
      };
      // Stable Image Core rejects `negative_prompt`; Ultra and SD3 accept it.
      if (negativePrompt.trim().isNotEmpty && _model != 'core') {
        fields['negative_prompt'] = negativePrompt;
      }
      // Stable Image accepts an integer seed; omitting it keeps the provider's
      // random default.
      final int? parsedSeed = seed == null ? null : int.tryParse(seed);
      if (parsedSeed != null) fields['seed'] = parsedSeed;
      yield* _post(fields);
    } on DioException catch (e) {
      yield* _describeError(e);
    } catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.toString());
    }
  }

  /// Image-to-image: the same endpoint with the source image attached.
  ///
  /// Stability accepts exactly one source image, so a multi-reference request
  /// is rejected rather than quietly dropping the extras. `strength` maps onto
  /// the same 0..1 scale the studio slider uses.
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
    if (request.references.length > 1) {
      yield const ImageJobStatus(
        ImageJobState.failed,
        error: 'Stability 图生图只支持一张参考图，请只保留一张',
      );
      return;
    }
    yield const ImageJobStatus(ImageJobState.running, progress: 0.05);
    _cancelToken = CancelToken();
    try {
      final ImageReference ref = request.references.first;
      final Map<String, Object?> fields = <String, Object?>{
        'prompt': request.prompt,
        'output_format': 'png',
        'image': MultipartFile.fromBytes(ref.bytes, filename: ref.fileName),
        'strength': request.strength.clamp(0.0, 1.0),
      };
      if (request.negativePrompt.trim().isNotEmpty && _model != 'core') {
        fields['negative_prompt'] = request.negativePrompt;
      }
      final int? parsedSeed = request.seed;
      if (parsedSeed != null) fields['seed'] = parsedSeed;
      yield* _post(fields);
    } on DioException catch (e) {
      yield* _describeError(e);
    } catch (e) {
      yield ImageJobStatus(ImageJobState.failed, error: e.toString());
    }
  }

  /// Posts the form and yields the terminal status.
  ///
  /// Both modes answer with raw image bytes, so the response handling is shared.
  Stream<ImageJobStatus> _post(Map<String, Object?> fields) async* {
    final Response<List<int>> res = await _dio.post<List<int>>(
      img2imgEndpoint,
      data: FormData.fromMap(fields),
      options: Options(
        headers: await _headers(),
        responseType: ResponseType.bytes,
        validateStatus: (int? code) => code != null && code < 500,
      ),
      cancelToken: _cancelToken,
    );
    if (res.statusCode != 200) {
      final String body = _bodyText(res.data);
      yield ImageJobStatus(
        ImageJobState.failed,
        error: 'Stability 返回 HTTP ${res.statusCode}：${providerError(body, '请求失败')}',
      );
      return;
    }
    final List<int>? bytes = res.data;
    if (bytes == null || bytes.isEmpty) {
      yield const ImageJobStatus(ImageJobState.failed, error: '接口没有返回图片数据');
      return;
    }
    yield ImageJobStatus(ImageJobState.done, bytes: bytes, progress: 1);
  }

  Stream<ImageJobStatus> _describeError(DioException e) async* {
    final int? status = e.response?.statusCode;
    if (status != null) {
      yield ImageJobStatus(
        ImageJobState.failed,
        error: 'Stability 返回 HTTP $status：'
            '${providerError(_bodyText(e.response?.data), e.message ?? '请求失败')}',
      );
    } else {
      yield ImageJobStatus(
        ImageJobState.failed,
        error: '无法连接 Stability（$_base）：${e.message}',
      );
    }
  }

  String _bodyText(Object? data) {
    if (data is List<int>) {
      try {
        return utf8.decode(data);
      } on FormatException {
        return '';
      }
    }
    return data?.toString() ?? '';
  }

  @override
  Future<bool> ping() async {
    try {
      final Response<Object?> res = await _dio.get<Object?>(
        '$_base/user/account',
        options: Options(
          headers: <String, String>{
            ...await _headers(),
            'accept': 'application/json',
          },
          validateStatus: (int? code) => code != null && code < 500,
        ),
      );
      return (res.statusCode ?? 0) >= 200 && (res.statusCode ?? 0) < 300;
    } on DioException {
      return false;
    }
  }
}
