import '../domain/common.dart';
import '../domain/outline.dart';
import '../domain/story.dart';
import '../domain/story_state.dart';
import '../domain/world.dart';

/// Immutable view of "where the story stands right now" for one turn.
///
/// Pure data: it can be built from a session or hand-constructed in tests, and
/// nothing here performs I/O or calls a model.
class SceneSnapshot {
  const SceneSnapshot({
    required this.storyId,
    required this.branchId,
    required this.stateRevision,
    this.scene = const <String, Object?>{},
    this.present = const <Character>[],
    this.away = const <Character>[],
    this.activeSpeaker,
    this.lastSpeaker,
    this.outlineCurrentTitle = '',
    this.outlineCurrentDetail = '',
    this.outlineTotal = 0,
    this.outlineDone = 0,
    this.hasWorldOutline = false,
    this.pacing = 5,
    this.replyCount = 0,
    this.threadsDigest = '',
    this.phase = 'opening',
    this.awayCharacterIds = const <String>{},
  });

  final String storyId;
  final String branchId;
  final int stateRevision;
  final Map<String, Object?> scene;
  final List<Character> present;
  final List<Character> away;
  final Character? activeSpeaker;
  final String? lastSpeaker;
  final String outlineCurrentTitle;
  final String outlineCurrentDetail;
  final int outlineTotal;
  final int outlineDone;
  final bool hasWorldOutline;
  final int pacing;
  final int replyCount;
  final String threadsDigest;
  final String phase;
  final Set<String> awayCharacterIds;

  bool get hasStoryOutline => outlineTotal > 0;

  List<String> get presentIds => present.map((Character c) => c.id).toList(growable: false);

  Map<String, Object?> toJson() => <String, Object?>{
        'storyId': storyId,
        'branchId': branchId,
        'stateRevision': stateRevision,
        'scene': scene,
        'present': presentIds,
        'away': away.map((Character c) => c.id).toList(growable: false),
        'activeSpeaker': activeSpeaker?.id,
        'lastSpeaker': lastSpeaker,
        'outlineCurrentTitle': outlineCurrentTitle,
        'outlineTotal': outlineTotal,
        'outlineDone': outlineDone,
        'hasWorldOutline': hasWorldOutline,
        'pacing': pacing,
        'replyCount': replyCount,
        'phase': phase,
      };
}

/// What the scene wants this beat to accomplish. Produced deterministically by
/// default; an optional LLM planner may fill the same shape later.
class ScenePlan {
  const ScenePlan({
    required this.goal,
    required this.beat,
    this.allowedSpeakerIds = const <String>[],
    this.maxSpeakers = 3,
    this.advanceOutline = false,
    this.sceneSwitchSuggested = false,
    this.notes = const <String>[],
    this.deterministic = true,
  });

  final String goal;
  final String beat;
  final List<String> allowedSpeakerIds;
  final int maxSpeakers;
  final bool advanceOutline;
  final bool sceneSwitchSuggested;
  final List<String> notes;
  final bool deterministic;

  Map<String, Object?> toJson() => <String, Object?>{
        'goal': goal,
        'beat': beat,
        'allowedSpeakerIds': allowedSpeakerIds,
        'maxSpeakers': maxSpeakers,
        'advanceOutline': advanceOutline,
        'sceneSwitchSuggested': sceneSwitchSuggested,
        'notes': notes,
        'deterministic': deterministic,
      };
}

/// Which context categories and model tasks a turn will use, plus budget and
/// degradation policy. Pure value so tests can assert on routing decisions.
class TurnPlan {
  const TurnPlan({
    required this.speakerIds,
    required this.contextCategories,
    required this.modelTasks,
    required this.contextBudget,
    required this.outputBudget,
    required this.reservedOutput,
    this.degradeStrategy = const <String>[],
    this.notes = const <String>[],
  });

  final List<String> speakerIds;
  final List<String> contextCategories;
  final List<String> modelTasks;
  final int contextBudget;
  final int outputBudget;
  final int reservedOutput;
  final List<String> degradeStrategy;
  final List<String> notes;

  Map<String, Object?> toJson() => <String, Object?>{
        'speakerIds': speakerIds,
        'contextCategories': contextCategories,
        'modelTasks': modelTasks,
        'contextBudget': contextBudget,
        'outputBudget': outputBudget,
        'reservedOutput': reservedOutput,
        'degradeStrategy': degradeStrategy,
        'notes': notes,
      };
}

/// Deterministic scene/pacing logic shared by the compiler, group chat and the
/// play controller. No model calls happen here.
class SceneManager {
  const SceneManager._();

  static String phaseFor(
    int replyCount, {
    bool hasStoryOutline = false,
    bool hasWorldOutline = false,
  }) {
    if (hasStoryOutline) return 'outline';
    final int turn = replyCount < 0 ? 0 : replyCount;
    if (turn <= 1) return 'opening';
    if (turn <= 8) return 'developing';
    if (turn <= 20) return 'deepening';
    return hasWorldOutline ? 'world_next_chapter' : 'next_chapter';
  }

  static SceneSnapshot snapshot({
    required Story story,
    required String branchId,
    required StoryState state,
    required List<Character> cast,
    Character? activeSpeaker,
    String? lastSpeaker,
    List<OutlineNode> outlineNodes = const <OutlineNode>[],
    bool hasWorldOutline = false,
    int replyCount = 0,
    String threadsDigest = '',
  }) {
    final Set<String> awayIds = story.settings.awayCharacterIds.toSet();
    final List<Character> present = <Character>[];
    final List<Character> away = <Character>[];
    for (final Character c in cast) {
      if (c.isNarrator) continue;
      if (c.status != EntityStatus.active) continue;
      if (awayIds.contains(c.id)) {
        away.add(c);
      } else {
        present.add(c);
      }
    }
    final Object? rawScene = state.read('scene');
    final Map<String, Object?> scene = rawScene is Map
        ? rawScene.map((Object? k, Object? v) => MapEntry(k.toString(), v))
        : (rawScene is String && rawScene.trim().isNotEmpty
            ? <String, Object?>{'description': rawScene.trim()}
            : const <String, Object?>{});
    final OutlineNode? current =
        outlineNodes.where((OutlineNode n) => n.status == OutlineNodeStatus.pending).firstOrNull;
    final int done = outlineNodes.where((OutlineNode n) => n.status == OutlineNodeStatus.done).length;
    return SceneSnapshot(
      storyId: story.id,
      branchId: branchId,
      stateRevision: state.revision,
      scene: scene,
      present: present,
      away: away,
      activeSpeaker: activeSpeaker,
      lastSpeaker: lastSpeaker,
      outlineCurrentTitle: current?.title ?? '',
      outlineCurrentDetail: current?.detail ?? '',
      outlineTotal: outlineNodes.length,
      outlineDone: done,
      hasWorldOutline: hasWorldOutline,
      pacing: story.settings.pacing,
      replyCount: replyCount,
      threadsDigest: threadsDigest,
      phase: phaseFor(
        replyCount,
        hasStoryOutline: outlineNodes.isNotEmpty,
        hasWorldOutline: hasWorldOutline,
      ),
      awayCharacterIds: awayIds,
    );
  }

  /// Deterministic director: chooses the beat's goal from phase/outline/pacing.
  static ScenePlan planScene(
    SceneSnapshot snapshot, {
    String playerInput = '',
    List<String>? speakerIds,
    int? speakerCount,
  }) {
    final String beat = switch (snapshot.phase) {
      'outline' => '推进当前故事大纲节点「${snapshot.outlineCurrentTitle}」',
      'opening' => '开场：给出具体场景与一个可行动目标',
      'developing' => '展开：让角色目标与玩家选择产生摩擦',
      'deepening' => '深化：提高代价或让旧线索反转',
      'world_next_chapter' => '推进世界大纲的下一阶段',
      _ => '推进新章：收束一个矛盾并开启新问题',
    };
    final bool overdue = snapshot.pacing >= 8;
    final List<String> notes = <String>[
      if (snapshot.present.isEmpty) '没有在场角色，回合由旁白推进',
      if (snapshot.away.isNotEmpty) '离场角色：${snapshot.away.map((Character c) => c.name).join('、')}',
      if (snapshot.hasWorldOutline && !snapshot.hasStoryOutline) '由世界大纲引导，无独立故事大纲',
    ];
    return ScenePlan(
      goal: snapshot.hasStoryOutline
          ? '完成当前节点：${snapshot.outlineCurrentTitle}'
          : (snapshot.hasWorldOutline ? '服从世界大纲推进剧情' : '以玩家选择为最高优先级推进剧情'),
      beat: beat,
      allowedSpeakerIds: speakerIds ?? snapshot.presentIds,
      maxSpeakers: speakerCount ?? speakerIds?.length ?? 3,
      advanceOutline: snapshot.hasStoryOutline || snapshot.hasWorldOutline || overdue,
      sceneSwitchSuggested: snapshot.phase == 'next_chapter' || snapshot.phase == 'world_next_chapter',
      notes: notes,
    );
  }

  static TurnPlan planTurn({
    required SceneSnapshot snapshot,
    required StorySettings settings,
    List<String> speakerIds = const <String>[],
    int? contextBudget,
    bool useUtilityModel = false,
    bool enableCritic = false,
  }) {
    final List<String> categories = <String>[
      'guardrails',
      'outputContract',
      'worldFacts',
      'stateSnapshot',
      'knowledge',
      'narrative',
      'memory',
      'lorebook',
      if (settings.allowModelStateWrites) 'stateContract',
    ];
    final List<String> tasks = <String>[
      'prose',
      if (useUtilityModel) 'utilityExtract',
      if (settings.summarizeEveryTurns > 0) 'summary',
      if (enableCritic) 'critic',
    ];
    return TurnPlan(
      speakerIds: speakerIds.isEmpty ? snapshot.presentIds : speakerIds,
      contextCategories: categories,
      modelTasks: tasks,
      contextBudget: contextBudget ?? settings.maxContextTokens,
      outputBudget: settings.maxOutputTokens,
      reservedOutput: settings.reservedOutputTokens,
      degradeStrategy: const <String>[
        'drop_optional_plugin_notes',
        'reduce_memory_recall',
        'drop_optional_lore_outline',
        'reduce_group_speakers',
        'lower_output_or_fallback_provider',
        'never_trim_player_input',
      ],
      notes: <String>[
        if (snapshot.hasWorldOutline) 'world outline present',
        if (settings.characterIntakeMode != CharacterIntakeMode.off)
          'cast intake: ${settings.characterIntakeMode.name}',
      ],
    );
  }
}

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull {
    final Iterator<E> it = iterator;
    return it.moveNext() ? it.current : null;
  }
}
