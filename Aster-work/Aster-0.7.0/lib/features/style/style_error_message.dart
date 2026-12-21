import '../../core/failures.dart';
import '../../l10n/strings.dart';

/// Maps an [AppException] from any style-generation path to a localized,
/// user-facing message. Shared by the list page and the sample feeder so both
/// surfaces classify failures identically.
String styleErrorMessage(AppStrings s, AppException error) => switch (error.kind) {
      FailureKind.notConfigured => s['error.notConfigured'],
      FailureKind.auth => s['error.auth'],
      FailureKind.unauthorized => s['style.extractUnauthorized'],
      FailureKind.rateLimited => s['error.rateLimited'],
      FailureKind.network || FailureKind.timeout || FailureKind.server => s['error.network'],
      FailureKind.budgetExceeded => s['error.budget'],
      FailureKind.invalidOutput => s['style.extractInvalid'],
      _ => s.t('style.extractFailed', <String, Object?>{'error': error.message}),
    };
