import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../core/domain/provider.dart';
import '../core/domain/story.dart';
import '../core/domain/world.dart';
import '../core/services/app_runtime.dart';
import '../core/services/authorization.dart';
import '../core/services/backup_service.dart';
import '../core/services/memory_service.dart';
import '../core/services/suggestions.dart';
import '../l10n/strings.dart';

/// Injected in `main()` after the database is open; the app cannot start without
/// it, so a missing value is a programming error rather than a recoverable state.
final Provider<AppRuntime> runtimeProvider = Provider<AppRuntime>(
  (Ref ref) => throw StateError('AppRuntime was not bootstrapped'),
);

final StateProvider<String> localeProvider = StateProvider<String>((Ref ref) {
  final String? saved = ref.watch(runtimeProvider).settings.get('ui.locale');
  return saved == 'en' ? 'en' : 'zh';
});

final Provider<AppStrings> stringsProvider = Provider<AppStrings>(
  (Ref ref) => AppStrings.of(ref.watch(localeProvider)),
);

final FutureProvider<List<Story>> storiesProvider = FutureProvider<List<Story>>(
  (Ref ref) async {
    // Re-query whenever data changes (workshop saves, imports, restores...);
    // without this the cached list never shows newly created rows.
    ref.watch(dataRevisionProvider);
    return ref.watch(runtimeProvider).stories.recent(limit: 200);
  },
);

final FutureProvider<List<World>> worldsProvider = FutureProvider<List<World>>(
  (Ref ref) async {
    ref.watch(dataRevisionProvider);
    return ref.watch(runtimeProvider).worlds.list(limit: 2000);
  },
);

final FutureProvider<List<ProviderProfile>> providersProvider =
    FutureProvider<List<ProviderProfile>>(
  (Ref ref) async => ref.watch(runtimeProvider).providers.all(),
);

final Provider<BackupService> backupServiceProvider = Provider<BackupService>(
  (Ref ref) => BackupService(ref.watch(runtimeProvider)),
);

final Provider<MemoryService> memoryServiceProvider = Provider<MemoryService>(
  (Ref ref) => MemoryService(ref.watch(runtimeProvider)),
);

final Provider<SuggestionService> suggestionServiceProvider = Provider<SuggestionService>(
  (Ref ref) => SuggestionService(ref.watch(runtimeProvider)),
);

final Provider<AuthorizationService> authorizationProvider = Provider<AuthorizationService>(
  (Ref ref) => ref.watch(runtimeProvider).auth,
);

/// Bumped whenever the story list or a story's content changes, so list pages
/// refresh without polling.
final StateProvider<int> dataRevisionProvider = StateProvider<int>((Ref ref) => 0);

void invalidateData(WidgetRef ref) => ref.read(dataRevisionProvider.notifier).state++;
