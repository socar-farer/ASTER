/// Error taxonomy shared by the domain, adapters and UI.
///
/// Every failure carries a stable [kind] so the UI can choose an action without
/// string matching, and so tests can assert the taxonomy rather than messages.
library;

enum FailureKind {
  /// Missing/invalid credentials. Not retryable without user action.
  auth,

  /// Provider rate limited or out of quota. Retryable with backoff.
  rateLimited,

  /// Network or socket problem. Retryable.
  network,

  /// Request exceeded the configured timeout. Retryable.
  timeout,

  /// Caller cancelled. Never retryable, never surfaced as an error dialog.
  cancelled,

  /// Provider rejected the request (bad params, context too long, ...).
  badRequest,

  /// Provider returned 5xx. Retryable.
  server,

  /// Provider reply could not be parsed into the expected shape.
  malformed,

  /// Content blocked by the provider's safety system.
  contentFiltered,

  /// Local persistence failure. Not retryable by re-sending.
  storage,

  /// A concurrent writer moved the branch head. Not retryable; reload.
  versionConflict,

  /// The same request id was reused with a different payload.
  requestConflict,

  /// Story x provider x category authorization missing or revoked.
  unauthorized,

  /// Token/cost budget would be exceeded.
  budgetExceeded,

  /// Model output failed structural validation (state patch schema).
  invalidOutput,

  /// Feature not configured (e.g. image provider missing).
  notConfigured,
}

class AppException implements Exception {
  AppException(this.kind, this.message, {this.cause, this.retryable});

  final FailureKind kind;
  final String message;
  final Object? cause;

  /// Explicit override; when null, [defaultRetryable] is used.
  final bool? retryable;

  bool get isRetryable => retryable ?? defaultRetryable(kind);

  static bool defaultRetryable(FailureKind k) => switch (k) {
        FailureKind.rateLimited ||
        FailureKind.network ||
        FailureKind.timeout ||
        FailureKind.server =>
          true,
        _ => false,
      };

  @override
  String toString() => 'AppException(${kind.name}): $message';
}

class ProviderException extends AppException {
  ProviderException(
    super.kind,
    super.message, {
    super.cause,
    super.retryable,
    this.statusCode,
    this.providerId,
  });

  final int? statusCode;
  final String? providerId;

  @override
  String toString() =>
      'ProviderException(${kind.name}, status=$statusCode, provider=$providerId): $message';
}

class AuthorizationException extends AppException {
  AuthorizationException(String message, {this.storyId, this.providerId, this.category})
      : super(FailureKind.unauthorized, message);

  final String? storyId;
  final String? providerId;
  final String? category;
}

class BudgetExceededException extends AppException {
  BudgetExceededException(String message, {this.estimated, this.limit})
      : super(FailureKind.budgetExceeded, message);

  final int? estimated;
  final int? limit;
}

class StorageException extends AppException {
  StorageException(String message, {super.cause})
      : super(FailureKind.storage, message);
}
