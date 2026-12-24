import '../domain/provider.dart';
import '../domain/turn.dart';
import '../domain/world.dart';
import '../persistence/turns_dao.dart';
import 'scene_manager.dart';
import 'story_session.dart';
import 'turn_run_guard.dart';

/// Thin facade that makes the existing turn pipeline explicit and scriptable.
///
/// The real work still lives in [StorySession], [ContextCompiler] and
/// [TurnDao]; this class only names the stages and exposes scene/plan helpers so
/// UI and tests can share one orchestration entry point without a second
/// parallel system.
class TurnOrchestrator {
  TurnOrchestrator(this.session);

  final StorySession session;

  /// Canonical stage order: prepare -> compile -> generate -> extract ->
  /// validate -> confirm -> commit -> derive.
  static const List<String> stages = <String>[
    'prepare',
    'compile',
    'generate',
    'extract',
    'validate',
    'confirm',
    'commit',
    'derive',
  ];

  Stream<TurnEvent> send(
    String input, {
    List<String> imagePaths = const <String>[],
    Character? speaker,
    bool persistInput = true,
    String? requestId,
    String? directorNote,
    String? excludeMessageId,
    bool inputAlreadyFiltered = false,
    ScenePlan? scenePlan,
    TurnRunGuard? runGuard,
    String? beatId,
    bool deferPostCommit = false,
  }) =>
      session.send(
        input,
        imagePaths: imagePaths,
        speaker: speaker,
        persistInput: persistInput,
        requestId: requestId,
        directorNote: directorNote,
        excludeMessageId: excludeMessageId,
        inputAlreadyFiltered: inputAlreadyFiltered,
        scenePlan: scenePlan,
        runGuard: runGuard,
        beatId: beatId,
        deferPostCommit: deferPostCommit,
      );

  Future<CommitOutcome> confirmPatch(Turn turn) => session.confirmPatch(turn);

  SceneSnapshot sceneSnapshot({Character? activeSpeaker}) => session.sceneSnapshot(
        activeSpeaker: activeSpeaker,
      );

  TurnPlan planTurn({
    required SceneSnapshot snapshot,
    List<String> speakerIds = const <String>[],
    int? contextBudget,
  }) {
    final ProviderProfile? utility = session.resolveUtilityProvider();
    return SceneManager.planTurn(
      snapshot: snapshot,
      settings: session.story.settings,
      speakerIds: speakerIds,
      contextBudget: contextBudget,
      useUtilityModel: utility != null,
      enableCritic: session.story.settings.enableCritic,
    );
  }
}
