import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import '../clock.dart';
import '../context/context_compiler.dart';
import '../domain/action.dart';
import '../domain/provider.dart';
import '../domain/state_patch.dart';
import '../domain/story.dart';
import '../failures.dart';
import '../ids.dart' as ids;
import '../logger.dart';
import '../persistence/art_dao.dart';
import '../persistence/auxiliary_dao.dart';
import '../persistence/beat_dao.dart';
import '../persistence/character_proposals_dao.dart';
import '../persistence/database.dart';
import '../persistence/image_tasks_dao.dart';
import '../persistence/memory_dao.dart';
import '../persistence/messages_dao.dart';
import '../persistence/swipes_dao.dart';
import '../persistence/misc_dao.dart';
import '../persistence/narrative_dao.dart';
import '../persistence/outline_dao.dart';
import '../persistence/plugins_dao.dart';
import '../persistence/presets_dao.dart';
import '../persistence/progress_dao.dart';
import '../persistence/providers_dao.dart';
import '../persistence/state_dao.dart';
import '../persistence/stories_dao.dart';
import '../persistence/turns_dao.dart';
import '../persistence/worlds_dao.dart';
import '../persistence/writers.dart';
import '../text/regex_pipeline.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/anthropic.dart';
import '../../data/adapters/comfyui.dart';
import '../../data/adapters/gemini.dart';
import '../../data/adapters/openai_compatible.dart';
import '../../data/adapters/openai_images.dart';
import '../../data/adapters/stability.dart';
import '../../data/adapters/text_generation.dart';
import '../../data/adapters/volcano_image.dart';
import '../../data/secrets.dart';
import 'art_service.dart';
import 'authorization.dart';
import 'auto_image_prompt_service.dart';
import 'image_task_service.dart';
import 'model_router.dart';
import 'narrative_critic.dart';
import 'narrative_director.dart';
import 'outline_service.dart';
import 'plugin_manager.dart';

/// Wires every DAO and service together once.
///
/// This is deliberately a plain class rather than a bag of Riverpod providers:
/// the orchestration logic ([StorySession]) should be testable with `dart test`
/// and no widget tree, and a riverpod provider can simply hold one AppRuntime.
class AppRuntime {
  AppRuntime({
    required this.db,
    required this.worlds,
    required this.stories,
    required this.messages,
    required this.states,
    required this.swipes,
    required this.presets,
    required this.turns,
    required this.memory,
    required this.knowledge,
    required this.castProposals,
    required this.narrative,
    required this.outlines,
    required this.providers,
    required this.styles,
    required this.regexes,
    required this.images,
    required this.art,
    required this.plugins,
    required this.imageTasks,
    required this.derived,
    required this.beats,
    required this.progress,
    required this.auxiliary,
    required this.settings,
    required this.auth,
    required this.compiler,
    required this.patchEngine,
    required this.regexPipeline,
    required this.clock,
    required this.log,
    required this.secrets,
    required this.newId,
    required this.pluginRoot,
    this.textAdapterOverride,
    this.imageAdapterOverride,
  });

  final AppDatabase db;
  final WorldDao worlds;
  final StoryDao stories;
  final MessageDao messages;
  final StateDao states;
  final SwipeDao swipes;
  final PresetDao presets;
  final TurnDao turns;
  final MemoryDao memory;
  final KnowledgeDao knowledge;
  final CharacterProposalDao castProposals;
  final NarrativeDao narrative;
  final OutlineDao outlines;
  final ProviderDao providers;
  final StyleDao styles;
  final RegexDao regexes;

  /// Legacy generated-image writer. New code goes through [art]; the table is
  /// the same, so both see one library.
  final ImageDao images;

  /// Unified art index (built on the same `images` table).
  final ArtAssetDao art;

  final PluginDao plugins;
  final ImageTaskDao imageTasks;
  final DerivedDao derived;
  final BeatDao beats;
  final ProgressDao progress;
  final AuxiliaryDao auxiliary;
  final SettingsDao settings;
  final AuthorizationService auth;
  final ContextCompiler compiler;
  final PatchEngine patchEngine;
  final RegexPipeline regexPipeline;
  final Clock clock;
  final AppLog log;
  final SecretStore secrets;

  /// Root for installed plugins (`<root>/plugins/<id>/`).
  final String pluginRoot;

  late final ArtService artService = ArtService(this);
  late final ImageTaskService imageTaskService = ImageTaskService(this);
  late final AutoImagePromptService autoImagePromptService = AutoImagePromptService(this);
  late final PluginManager pluginManager = PluginManager(this, rootDir: pluginRoot);
  late final OutlineService outlineService = OutlineService(this);
  late final ModelRouter modelRouter = ModelRouter(this);
  late final NarrativeCritic critic = NarrativeCritic(this);
  late final NarrativeDirector director = NarrativeDirector(this);
  late final ActionRegistry actionRegistry = ActionRegistry();

  /// Id source, injectable so tests get deterministic ids.
  final String Function() newId;

  /// Test/demo seams. When set, these replace the real network adapters, which
  /// is how the whole turn pipeline (compile -> stream -> precheck -> commit)
  /// can be exercised without a provider.
  final TextAdapter Function(ProviderProfile profile)? textAdapterOverride;
  final ImageAdapter Function(ProviderProfile profile)? imageAdapterOverride;

  /// Opens (and migrates) the database and builds the runtime.
  static Future<AppRuntime> open({
    required String dbPath,
    Clock clock = const SystemClock(),
    AppLog? log,
    SecretStore? secrets,
    String Function()? newId,
    TokenEstimatorLike? estimator,
    TextAdapter Function(ProviderProfile profile)? textAdapterOverride,
    ImageAdapter Function(ProviderProfile profile)? imageAdapterOverride,
    String? pluginRoot,
  }) async {
    final AppLog logger = log ?? AppLog();
    final AppDatabase db = AppDatabase.open(dbPath, log: logger);
    return fromDatabase(
      db,
      clock: clock,
      log: logger,
      secrets: secrets ?? FlutterSecretStore(),
      newId: newId,
      estimator: estimator,
      textAdapterOverride: textAdapterOverride,
      imageAdapterOverride: imageAdapterOverride,
      pluginRoot: pluginRoot ?? p.dirname(dbPath),
    );
  }

  /// Builds a runtime on an already-open database (tests pass an in-memory one).
  static AppRuntime fromDatabase(
    AppDatabase db, {
    Clock clock = const SystemClock(),
    AppLog? log,
    SecretStore? secrets,
    String Function()? newId,
    TokenEstimatorLike? estimator,
    TextAdapter Function(ProviderProfile profile)? textAdapterOverride,
    ImageAdapter Function(ProviderProfile profile)? imageAdapterOverride,
    String? pluginRoot,
  }) {
    final AppLog logger = log ?? AppLog();
    final MessageDao messageDao = MessageDao(db);
    final StateDao stateDao = StateDao(db);
    final ProviderDao providerDao = ProviderDao(db);
    final String Function() id = newId ?? ids.newId;
    final ContextCompiler compiler =
        ContextCompiler(estimator: estimator?.estimator ?? const TokenEstimator());

    return AppRuntime(
      db: db,
      worlds: WorldDao(db),
      stories: StoryDao(db),
      messages: messageDao,
      states: stateDao,
      swipes: SwipeDao(db),
      presets: PresetDao(db),
      turns: TurnDao(db, MessageDaoWriter(messageDao), StateDaoWriter(stateDao)),
      memory: MemoryDao(db),
      knowledge: KnowledgeDao(db),
      castProposals: CharacterProposalDao(db),
      narrative: NarrativeDao(db),
      outlines: OutlineDao(db),
      providers: providerDao,
      styles: StyleDao(db),
      regexes: RegexDao(db),
      images: ImageDao(db),
      art: ArtAssetDao(db),
      plugins: PluginDao(db),
      imageTasks: ImageTaskDao(db),
      derived: DerivedDao(db),
      beats: BeatDao(db),
      progress: ProgressDao(db),
      auxiliary: AuxiliaryDao(db),
      settings: SettingsDao(db),
      auth: AuthorizationService(
        providerDao,
        // "Advanced privacy" opt-in: when on, nothing leaves the device without
        // an explicit per-category grant.
        strictByDefault: () =>
            db.queryOne('SELECT value FROM app_meta WHERE key = ?', <Object?>['privacy.strict'])?[
                'value'] ==
            '1',
      ),
      compiler: compiler,
      patchEngine: const PatchEngine(),
      regexPipeline: const RegexPipeline(),
      clock: clock,
      log: logger,
      secrets: secrets ?? FlutterSecretStore(),
      newId: id,
      pluginRoot: pluginRoot ?? p.join(Directory.systemTemp.path, 'aster_plugins'),
      textAdapterOverride: textAdapterOverride,
      imageAdapterOverride: imageAdapterOverride,
    );
  }

  /// Adapters cached per provider configuration so the underlying Dio
  /// connection pool (and TLS session) is reused across turns instead of being
  /// rebuilt on every send. The key is the full profile row minus the ping
  /// bookkeeping, so any real config change (URL, key ref, timeouts, headers)
  /// transparently builds a fresh adapter.
  final Map<String, TextAdapter> _textAdapterCache = <String, TextAdapter>{};

  static String _adapterKey(ProviderProfile profile) {
    final Map<String, Object?> row = profile.toRow()
      ..remove('last_checked_at')
      ..remove('last_check_ok');
    return jsonEncode(row);
  }

  /// Builds a text adapter for a profile, resolving its key from the keychain.
  ///
  /// Each wire protocol gets its own adapter: Claude needs `x-api-key` plus a
  /// version header and its own SSE shapes, Gemini needs `systemInstruction` and
  /// `alt=sse`. Only "OpenAI compatible" covers the long tail of local servers.
  TextAdapter textAdapter(ProviderProfile profile) {
    final TextAdapter Function(ProviderProfile)? override = textAdapterOverride;
    if (override != null) return override(profile);
    final String key = _adapterKey(profile);
    final TextAdapter? cached = _textAdapterCache[key];
    if (cached != null) return cached;
    final TextAdapter adapter = _buildTextAdapter(profile);
    if (_textAdapterCache.length >= 16) {
      _textAdapterCache.remove(_textAdapterCache.keys.first);
    }
    _textAdapterCache[key] = adapter;
    return adapter;
  }

  TextAdapter _buildTextAdapter(ProviderProfile profile) {
    switch (profile.kind) {
      case ProviderKind.anthropic:
        return AnthropicAdapter(profile: profile, secret: secrets.read);
      case ProviderKind.gemini:
        return GeminiAdapter(profile: profile, secret: secrets.read);
      case ProviderKind.openAiCompatible:
        return OpenAiCompatibleAdapter(profile: profile, secret: secrets.read);
      case ProviderKind.comfyUi:
      case ProviderKind.openAiImage:
      case ProviderKind.stability:
      case ProviderKind.volcanoArk:
        // Image-only providers never reach the text path. Failing loudly beats
        // silently talking to an image endpoint with a chat payload.
        throw AppException(
          FailureKind.notConfigured,
          '接口 “${profile.name}” 是绘图接口，不能用于文字对话',
        );
    }
  }

  /// Builds an image adapter for whichever image protocol the profile uses.
  ImageAdapter imageAdapter(ProviderProfile profile) {
    final ImageAdapter Function(ProviderProfile)? override = imageAdapterOverride;
    if (override != null) return override(profile);
    switch (profile.kind) {
      case ProviderKind.openAiImage:
        return OpenAiImagesAdapter(profile: profile, secret: secrets.read);
      case ProviderKind.stability:
        return StabilityAdapter(profile: profile, secret: secrets.read);
      case ProviderKind.volcanoArk:
        return VolcanoArkImageAdapter(profile: profile, secret: secrets.read);
      case ProviderKind.comfyUi:
        return ComfyUiAdapter(profile: profile, config: profile.comfy);
      case ProviderKind.openAiCompatible:
      case ProviderKind.anthropic:
      case ProviderKind.gemini:
        // A text gateway is not an implicit ComfyUI server.
        throw AppException(
          FailureKind.notConfigured,
          '接口 “${profile.name}” 是文字接口，不能用于绘图',
        );
    }
  }

  /// Provider used for text for a story, falling back to the first enabled one.
  ProviderProfile requireTextProvider(StorySettings settings) {
    ProviderProfile? chosen;
    if (settings.providerId != null) {
      final ProviderProfile? bound = providers.byId(settings.providerId!);
      // A disabled or image-only binding must fall back like an unset one,
      // instead of sending the turn to a provider the player switched off.
      if (bound != null && bound.enabled && bound.kind.isTextKind && bound.capabilities.text) {
        chosen = bound;
      }
    }
    if (chosen == null) {
      for (final ProviderProfile p in providers.all(enabledOnly: true)) {
        if (p.kind.isTextKind && p.capabilities.text) {
          chosen = p;
          break;
        }
      }
    }
    if (chosen == null) {
      throw AppException(FailureKind.notConfigured, '还没有配置可用的文字接口，请先在设置里添加');
    }
    return chosen;
  }

  /// Default on-disk location for generated images.
  String imageDir(String documentsRoot) => p.join(documentsRoot, 'images');

  /// Full content wipe: database rows *and* the on-disk artifacts they pointed
  /// at. Deleting only the rows would leave generated pictures and installed
  /// plugin files readable on the filesystem, which breaks the privacy promise
  /// the reset action makes.
  Future<void> resetContent({required String documentsRoot}) async {
    db.resetContent();
    final Directory images = Directory(imageDir(documentsRoot));
    if (images.existsSync()) {
      try {
        await images.delete(recursive: true);
      } on FileSystemException catch (e) {
        log.warn('runtime', 'could not remove image dir: ${e.message}');
      }
    }
    final Directory plugins = Directory(p.join(pluginRoot, 'plugins'));
    if (plugins.existsSync()) {
      try {
        await plugins.delete(recursive: true);
      } on FileSystemException catch (e) {
        log.warn('runtime', 'could not remove plugin dir: ${e.message}');
      }
    }
  }

  Future<void> close() async {
    db.checkpoint();
    db.close();
  }
}

/// Indirection so tests can inject a deterministic estimator without importing
/// the concrete class in the runtime signature.
class TokenEstimatorLike {
  const TokenEstimatorLike(this.estimator);

  final TokenEstimator estimator;
}
