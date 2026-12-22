import 'dart:async';
import 'dart:convert';

import '../domain/story.dart';
import '../domain/provider.dart';
import '../domain/world.dart';
import '../json_x.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'model_router.dart';
import 'scene_manager.dart';

/// Optional LLM scene director for group chat.
///
/// Default off. When explicitly enabled in expert settings it makes one
/// utility-model call to produce a structured [ScenePlan]; any missing
/// provider, revoked grant, timeout or malformed JSON falls back to the
/// deterministic [SceneManager] plan without blocking the beat.
class NarrativeDirector {
  NarrativeDirector(this.runtime);

  final AppRuntime runtime;

  Future<ScenePlan> plan({
    required Story story,
    required SceneSnapshot snapshot,
    required ScenePlan deterministic,
    required String playerInput,
    String worldOutline = '',
    List<String>? speakerIds,
    int? speakerCount,
  }) async {
    final StorySettings settings = story.settings;
    if (!settings.enableDirector) return deterministic;
    final ModelRoute? route = runtime.modelRouter.route(
      settings,
      ModelTask.director,
      maxTokens: 500,
      temperature: 0.2,
    );
    if (route == null) return deterministic;
    final ProviderProfile provider = route.provider;
    if (!runtime.auth.isAllowed(story.id, provider.id, DataCategory.chat)) {
      return deterministic;
    }
    const String instruction = '你是互动小说的场景导演。只做本回合的调度决策，不改写正文、不替玩家做决定。'
        '只输出 JSON：{"goal":"本回合叙事目标","beat":"本回合节拍",'
        '"allowedSpeakerIds":["允许发言的角色ID"],"maxSpeakers":1-4,'
        '"advanceOutline":true|false,"sceneSwitchSuggested":true|false,"notes":["简短理由"]}。'
        'allowedSpeakerIds 只能从在场角色 ID 中选择；不确定时输出空数组。';
    final String payload = <String>[
      '故事：${story.title}',
      '阶段：${snapshot.phase}，节奏 ${snapshot.pacing}/10，已回复 ${snapshot.replyCount} 回合',
      '场景：${snapshot.scene.entries.map((MapEntry<String, Object?> e) => '${e.key}=${e.value}').join('，')}',
      '在场角色：${snapshot.present.map((Character c) => '${c.name}(${c.id},重要度${c.importance})').join('、')}',
      if (snapshot.away.isNotEmpty)
        '离场角色：${snapshot.away.map((Character c) => '${c.name}(${c.id})').join('、')}',
      if (snapshot.hasStoryOutline)
        '当前故事大纲节点：${snapshot.outlineCurrentTitle}（${snapshot.outlineDone}/${snapshot.outlineTotal}）',
      if (worldOutline.trim().isNotEmpty) '世界大纲：${worldOutline.trim()}',
      '确定性建议：${deterministic.goal} / ${deterministic.beat}',
      '玩家输入：$playerInput',
    ].join('\n');
    final GenerationRequest request = runtime.modelRouter.buildRequest(
      route: route,
      messages: <ChatMessage>[
        const ChatMessage('system', instruction),
        ChatMessage('user', payload),
      ],
      maxTokens: 500,
      stream: false,
      temperature: 0.2,
    );
    try {
      runtime.auth.record(
        id: runtime.newId(),
        storyId: story.id,
        providerId: provider.id,
        category: DataCategory.chat,
        destination: sanitizeDestination(provider.baseUrl),
        model: route.model,
        estimatedTokens: const TokenEstimator().estimate(instruction + payload) + 500,
        at: runtime.clock.nowUtc(),
      );
      // Bound the optional director so a slow utility model can never stall the
      // group beat; a timeout falls back to the deterministic plan.
      final GenerationResult result = await runtime
          .textAdapter(provider)
          .complete(request)
          .timeout(const Duration(seconds: 8));
      final ScenePlan? parsed = parsePlan(
        result.text,
        snapshot: snapshot,
        deterministic: deterministic,
        maxSpeakersCap: settings.groupMaxSpeakers.clamp(1, StorySettings.maxGroupSpeakersCap),
      );
      if (parsed == null) {
        runtime.log.warn('director', 'malformed director JSON; using deterministic plan');
        return deterministic;
      }
      return parsed;
    } on Object catch (e) {
      runtime.log.warn('director', 'optional director skipped: $e');
      return deterministic;
    }
  }

  /// Parses and clamps a structured director reply. Returns null on malformed
  /// JSON so the caller can fall back deterministically.
  static ScenePlan? parsePlan(
    String raw, {
    required SceneSnapshot snapshot,
    required ScenePlan deterministic,
    required int maxSpeakersCap,
  }) {
    String body = extractFencedBlock(raw, tag: 'json') ?? raw.trim();
    final int start = body.indexOf('{');
    final int end = body.lastIndexOf('}');
    if (start >= 0 && end > start) body = body.substring(start, end + 1);
    final Object? decoded;
    try {
      decoded = jsonDecode(body);
    } on FormatException {
      return null;
    }
    if (decoded is! Map) return null;
    final Map<String, Object?> j = decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
    String text(Object? v, String fallback) {
      final String s = v?.toString().trim() ?? '';
      return s.isEmpty ? fallback : s;
    }

    final Set<String> presentIds = snapshot.presentIds.toSet();
    final List<String> allowed = <String>[];
    if (j['allowedSpeakerIds'] is List) {
      for (final Object? e in j['allowedSpeakerIds']! as List) {
        final String id = e?.toString().trim() ?? '';
        if (presentIds.contains(id) && !allowed.contains(id)) allowed.add(id);
      }
    }
    final int cap = maxSpeakersCap.clamp(1, StorySettings.maxGroupSpeakersCap);
    int maxSpeakers = deterministic.maxSpeakers.clamp(1, cap);
    if (j['maxSpeakers'] is num) {
      maxSpeakers = (j['maxSpeakers']! as num).toInt().clamp(1, cap);
    }
    final List<String> notes = <String>[];
    if (j['notes'] is List) {
      for (final Object? e in j['notes']! as List) {
        final String n = e?.toString().trim() ?? '';
        if (n.isNotEmpty && !notes.contains(n)) notes.add(n);
        if (notes.length >= 4) break;
      }
    }
    return ScenePlan(
      goal: text(j['goal'], deterministic.goal),
      beat: text(j['beat'], deterministic.beat),
      allowedSpeakerIds: allowed.isEmpty ? deterministic.allowedSpeakerIds : allowed,
      maxSpeakers: maxSpeakers,
      advanceOutline: j['advanceOutline'] is bool
          ? j['advanceOutline']! as bool
          : deterministic.advanceOutline,
      sceneSwitchSuggested: j['sceneSwitchSuggested'] is bool
          ? j['sceneSwitchSuggested']! as bool
          : deterministic.sceneSwitchSuggested,
      notes: notes.isEmpty ? deterministic.notes : notes,
      deterministic: false,
    );
  }
}
