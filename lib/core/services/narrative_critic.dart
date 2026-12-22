import 'dart:convert';

import '../context/character_state.dart';
import '../domain/memory.dart';
import '../domain/provider.dart';
import '../domain/state_patch.dart';
import '../domain/story.dart';
import '../domain/world.dart';
import '../json_x.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;
import 'model_router.dart';
import 'story_session.dart';

/// One continuity/OOC finding. Advisory only: never rewrites prose, never
/// blocks a commit.
class CriticIssue {
  const CriticIssue({
    required this.severity,
    required this.code,
    required this.message,
    this.characterId,
    this.messageId,
    this.evidence = '',
    this.suggestion = '',
    this.source = 'deterministic',
  });

  final String severity;
  final String code;
  final String message;
  final String? characterId;
  final String? messageId;
  final String evidence;
  final String suggestion;
  final String source;

  bool get isError => severity == 'error';

  Map<String, Object?> toJson() => <String, Object?>{
        'severity': severity,
        'code': code,
        'message': message,
        if (characterId != null) 'characterId': characterId,
        if (messageId != null) 'messageId': messageId,
        if (evidence.isNotEmpty) 'evidence': evidence,
        if (suggestion.isNotEmpty) 'suggestion': suggestion,
        'source': source,
      };

  static CriticIssue? fromJson(Object? raw, {String source = 'llm'}) {
    if (raw is! Map) return null;
    final String code = ((raw['code'] ?? '') as Object).toString().trim();
    final String message = ((raw['message'] ?? '') as Object).toString().trim();
    if (code.isEmpty && message.isEmpty) return null;
    final String sevRaw = ((raw['severity'] ?? 'warning') as Object).toString().toLowerCase();
    final String severity = sevRaw == 'error' || sevRaw == 'high'
        ? 'error'
        : (sevRaw == 'info' || sevRaw == 'low' ? 'info' : 'warning');
    return CriticIssue(
      severity: severity,
      code: code.isEmpty ? 'continuity' : code,
      message: message.isEmpty ? code : message,
      characterId: raw['characterId']?.toString(),
      messageId: raw['messageId']?.toString(),
      evidence: ((raw['evidence'] ?? '') as Object).toString().trim(),
      suggestion: ((raw['suggestion'] ?? '') as Object).toString().trim(),
      source: ((raw['source'] ?? '') as Object).toString().trim().isEmpty
          ? source
          : ((raw['source']) as Object).toString().trim(),
    );
  }
}

/// Continuity reviewer with two tiers:
///
/// * Deterministic checks (always on, zero model calls, zero I/O beyond the
///   session's in-memory state): unknown character state paths, alias/name
///   collisions, unknown speakers, secret knowledge leaking across characters.
/// * Optional LLM review (`StorySettings.enableCritic`): one utility-model call,
///   only when a usable utility provider exists and the chat grant allows it.
///   Failures are swallowed; it can only add advisory issues.
class NarrativeCritic {
  NarrativeCritic(this.runtime);

  final AppRuntime runtime;

  static const int maxLlmIssues = 12;

  /// Pure-ish deterministic pass over the session snapshot.
  List<CriticIssue> deterministicIssues({
    required StorySession session,
    required String prose,
    Character? speaker,
    String? messageId,
    PatchValidation? patchValidation,
  }) {
    final List<CriticIssue> out = <CriticIssue>[];
    final List<Character> cast = session.cast;
    final String storyId = session.story.id;

    // 1. State paths naming an actor that does not exist in the cast.
    final Set<String> reportedKeys = <String>{};
    for (final String path in session.state.leafPaths()) {
      if (!path.startsWith('characters.')) continue;
      final Character? match = CharacterStateResolver.characterForPath(path, cast);
      if (match != null) continue;
      final List<String> parts = path.split('.');
      final String key = parts.length > 1 ? parts[1] : path;
      if (!reportedKeys.add(key)) continue;
      out.add(CriticIssue(
        severity: 'warning',
        code: 'unknown_character_path',
        message: '状态路径引用了不在角色表中的角色：$key',
        evidence: path,
        suggestion: '确认是否应使用 characters.<角色ID> 规范路径，或把该角色加入角色卡',
      ));
    }

    // 2. Duplicate names/aliases across the cast.
    final Map<String, List<Character>> byName = <String, List<Character>>{};
    void claim(String raw, Character c) {
      final String key = raw.trim().toLowerCase();
      if (key.isEmpty) return;
      final List<Character> list = byName.putIfAbsent(key, () => <Character>[]);
      if (!list.any((Character e) => e.id == c.id)) list.add(c);
    }

    for (final Character c in cast) {
      if (c.isNarrator) continue;
      claim(c.name, c);
      for (final String a in c.aliases) {
        claim(a, c);
      }
    }
    for (final MapEntry<String, List<Character>> e in byName.entries) {
      if (e.value.length < 2) continue;
      out.add(CriticIssue(
        severity: 'warning',
        code: 'alias_conflict',
        message: '角色名/别名「${e.key}」同时指向多个角色：'
            '${e.value.map((Character c) => c.name).join('、')}',
        evidence: e.key,
        suggestion: '在角色卡里消除重名/别名，避免模型与状态路径混淆',
      ));
    }

    // 3. Active speaker not in cast.
    if (speaker != null && !cast.any((Character c) => c.id == speaker.id)) {
      out.add(CriticIssue(
        severity: 'warning',
        code: 'unknown_speaker',
        message: '本回合发言者不在角色表中：${speaker.name}',
        characterId: speaker.id,
        messageId: messageId,
        suggestion: '检查分支/群聊调度是否引用了已删除角色',
      ));
    }

    // 4. Secret knowledge of another character appearing in prose.
    if (speaker != null && prose.trim().isNotEmpty) {
      final List<KnowledgeEntry> knowledge = runtime.knowledge.forCharacter(storyId, speaker.id);
      final Set<String> speakerStatements =
          knowledge.map((KnowledgeEntry k) => k.statement.trim()).toSet();
      for (final KnowledgeEntry k in runtime.knowledge.forStory(storyId)) {
        if (k.characterId == speaker.id) continue;
        if (!k.secret) continue;
        final String statement = k.statement.trim();
        if (statement.length < 6) continue;
        if (speakerStatements.contains(statement)) continue;
        if (!prose.contains(statement)) continue;
        out.add(CriticIssue(
          severity: 'warning',
          code: 'knowledge_leak',
          message: '当前发言者可能知道了其他角色的秘密：${k.subject}',
          characterId: speaker.id,
          messageId: messageId,
          evidence: statement,
          suggestion: '确认该角色是否有合理渠道得知此信息，否则改写为不知情',
        ));
      }
    }

    // 5. Patch validation warnings surfaced to the same diagnostic channel.
    if (patchValidation != null) {
      for (final PatchIssue issue in patchValidation.issues) {
        if (issue.code == 'locked_fact' || issue.code == 'evidence_unverified' || issue.code == 'type_conflict') {
          out.add(CriticIssue(
            severity: issue.isError ? 'error' : 'warning',
            code: issue.code,
            message: issue.message,
            messageId: messageId,
            evidence: issue.path ?? '',
            suggestion: '检查本回合状态补丁是否与锁定事实/正文一致',
          ));
        }
      }
    }
    return out;
  }

  /// Full review. Without `enableCritic` this is exactly [deterministicIssues]
  /// and makes zero model calls.
  Future<List<CriticIssue>> review({
    required StorySession session,
    required String prose,
    Character? speaker,
    String? messageId,
    PatchValidation? patchValidation,
    bool includeDeterministic = true,
  }) async {
    final List<CriticIssue> deterministic = includeDeterministic
        ? deterministicIssues(
            session: session,
            prose: prose,
            speaker: speaker,
            messageId: messageId,
            patchValidation: patchValidation,
          )
        : const <CriticIssue>[];
    final StorySettings settings = session.story.settings;
    if (!settings.enableCritic) return deterministic;
    final ModelRoute? route = runtime.modelRouter.route(
      settings,
      ModelTask.critic,
      maxTokens: 700,
      temperature: 0.1,
    );
    if (route == null) return deterministic;
    final ProviderProfile provider = route.provider;
    if (!runtime.auth.isAllowed(session.story.id, provider.id, DataCategory.chat)) {
      return deterministic;
    }
    const String instruction = '你是互动小说的连续性审稿人。只检查：角色 OOC/身份漂移、知识越界、'
        '与世界规则或锁定事实冲突、严重偏离当前大纲节点、与已确认记忆矛盾。'
        '不要改写正文，不要提出剧情走向建议。只输出 JSON：'
        '{"issues":[{"severity":"warning|error|info","code":"短代码","characterId":"可选",'
        '"evidence":"正文原句片段","message":"问题说明","suggestion":"可选修改建议"}]}。'
        '没有问题时输出 {"issues":[]}。';
    final String payload = <String>[
      '当前世界规则：${session.world.rules}',
      '当前世界大纲：${session.world.outline}',
      '在场角色：${session.cast.map((Character c) => '${c.name}(${c.id})').join('、')}',
      '本回合发言者：${speaker?.name ?? '旁白'}',
      '正文：\n${prose.length > 6000 ? prose.substring(0, 6000) : prose}',
    ].join('\n\n');
    final GenerationRequest request = runtime.modelRouter.buildRequest(
      route: route,
      messages: <ChatMessage>[
        const ChatMessage('system', instruction),
        ChatMessage('user', payload),
      ],
      maxTokens: 700,
      stream: false,
      temperature: 0.1,
    );
    try {
      runtime.auth.record(
        id: runtime.newId(),
        storyId: session.story.id,
        providerId: provider.id,
        category: DataCategory.chat,
        destination: sanitizeDestination(provider.baseUrl),
        model: route.model,
        estimatedTokens: const TokenEstimator().estimate(instruction + payload) + 700,
        at: runtime.clock.nowUtc(),
      );
      final GenerationResult result = await runtime.textAdapter(provider).complete(request);
      final String body = extractFencedBlock(result.text, tag: 'json') ?? result.text;
      final Object? decoded;
      try {
        decoded = jsonDecode(body.trim());
      } on FormatException {
        return deterministic;
      }
      final List<Object?> rawIssues;
      if (decoded is Map && decoded['issues'] is List) {
        rawIssues = decoded['issues']! as List<Object?>;
      } else if (decoded is List) {
        rawIssues = decoded;
      } else {
        return deterministic;
      }
      final List<CriticIssue> extra = <CriticIssue>[];
      for (final Object? raw in rawIssues) {
        final CriticIssue? issue = CriticIssue.fromJson(raw);
        if (issue != null) extra.add(issue);
        if (extra.length >= maxLlmIssues) break;
      }
      return <CriticIssue>[...deterministic, ...extra];
    } on Object catch (e) {
      runtime.log.warn('critic', 'optional critic skipped: $e');
      return deterministic;
    }
  }
}
