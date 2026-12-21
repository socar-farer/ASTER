import 'dart:convert';

import 'common.dart';
import 'asset.dart';

/// Lifecycle of one illustration job.
///
/// Deliberately explicit: a task that cannot continue after a restart becomes
/// [interrupted] instead of spinning forever, and a cancelled task that still
/// receives bytes from the network is never written to the library.
enum ImageTaskState {
  draft,
  pendingConfirm,
  queued,
  running,
  success,
  failed,
  cancelling,
  cancelled,
  interrupted,
}

ImageTaskState imageTaskStateFrom(String? raw) => ImageTaskState.values.firstWhere(
      (ImageTaskState s) => s.name == raw,
      orElse: () => ImageTaskState.draft,
    );

class ImageTask {
  const ImageTask({
    required this.id,
    required this.mode,
    required this.state,
    required this.createdAt,
    required this.updatedAt,
    this.storyId,
    this.branchId,
    this.providerId,
    this.prompt = '',
    this.negativePrompt = '',
    this.requestJson = '{}',
    this.errorKind,
    this.errorMessage,
    this.assetId,
    this.messageId,
    this.attempts = 0,
  });

  final String id;

  /// Null only for library-level generation with no story context.
  final String? storyId;
  final String? branchId;
  final String? providerId;
  final ImageMode mode;
  final ImageTaskState state;
  final String prompt;
  final String negativePrompt;

  /// Serialized [ImageRequest] without bytes; references are re-read from the
  /// asset index before a retry.
  final String requestJson;

  final String? errorKind;
  final String? errorMessage;
  final String? assetId;
  final String? messageId;
  final int attempts;
  final DateTime createdAt;
  final DateTime updatedAt;

  bool get isTerminal => state == ImageTaskState.success ||
      state == ImageTaskState.failed ||
      state == ImageTaskState.cancelled ||
      state == ImageTaskState.interrupted;

  bool get canRetry =>
      state == ImageTaskState.failed ||
      state == ImageTaskState.cancelled ||
      state == ImageTaskState.interrupted;

  ImageTask copyWith({
    ImageTaskState? state,
    String? prompt,
    String? negativePrompt,
    String? requestJson,
    String? errorKind,
    String? errorMessage,
    String? assetId,
    String? messageId,
    int? attempts,
    DateTime? updatedAt,
    bool clearError = false,
  }) =>
      ImageTask(
        id: id,
        storyId: storyId,
        branchId: branchId,
        providerId: providerId,
        mode: mode,
        state: state ?? this.state,
        prompt: prompt ?? this.prompt,
        negativePrompt: negativePrompt ?? this.negativePrompt,
        requestJson: requestJson ?? this.requestJson,
        errorKind: clearError ? null : (errorKind ?? this.errorKind),
        errorMessage: clearError ? null : (errorMessage ?? this.errorMessage),
        assetId: assetId ?? this.assetId,
        messageId: messageId ?? this.messageId,
        attempts: attempts ?? this.attempts,
        createdAt: createdAt,
        updatedAt: updatedAt ?? this.updatedAt,
      );

  static ImageTask fromRow(Row r) => ImageTask(
        id: r['id']! as String,
        storyId: strOrNull(r['story_id']),
        branchId: strOrNull(r['branch_id']),
        providerId: strOrNull(r['provider_id']),
        mode: imageModeFrom(r['mode'] as String?),
        state: imageTaskStateFrom(r['state'] as String?),
        prompt: (r['prompt'] as String?) ?? '',
        negativePrompt: (r['negative_prompt'] as String?) ?? '',
        requestJson: (r['request'] as String?) ?? '{}',
        errorKind: strOrNull(r['error_kind']),
        errorMessage: strOrNull(r['error_message']),
        assetId: strOrNull(r['asset_id']),
        messageId: strOrNull(r['message_id']),
        attempts: intOr(r['attempts'], 0),
        createdAt: dtOf(r['created_at'] as int?),
        updatedAt: dtOf(r['updated_at'] as int?),
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'story_id': storyId,
        'branch_id': branchId,
        'provider_id': providerId,
        'mode': mode.name,
        'state': state.name,
        'request': requestJson,
        'prompt': prompt,
        'negative_prompt': negativePrompt,
        'error_kind': errorKind,
        'error_message': errorMessage,
        'asset_id': assetId,
        'message_id': messageId,
        'attempts': attempts,
        'created_at': msOf(createdAt),
        'updated_at': msOf(updatedAt),
      };

  Map<String, Object?> requestMap() {
    try {
      final Object? decoded = jsonDecode(requestJson);
      if (decoded is Map) {
        return decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
      }
    } on FormatException {
      return <String, Object?>{};
    }
    return <String, Object?>{};
  }
}
