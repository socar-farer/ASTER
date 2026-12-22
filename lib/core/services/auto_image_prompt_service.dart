import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../domain/message.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../domain/world.dart';
import '../failures.dart';
import '../json_x.dart';
import '../text/token_estimator.dart';
import '../../data/adapters/text_generation.dart';
import 'app_runtime.dart';
import 'art_direction.dart';
import 'authorization.dart' show sanitizeDestination;
import 'model_router.dart';
import 'story_session.dart';

/// Writes an illustration prompt for the scene that was just narrated.
///
/// This is what `StorySettings.autoImagePrompt` switches on: instead of the
/// reader typing a scene description, the text model reads the latest exchange
/// and returns the structured fields the studio would have collected. It is a
/// one-shot completion, never a chat, and it returns a *draft* — nothing is
/// generated until [ImageTaskService] is handed the request, so the same
/// validation, authorisation and cancellation path applies as for a manual run.
///
/// The model is asked for JSON rather than prose because the prompt builder
/// needs `scene` / `subject` / `mood` separately: a single blob would force the
/// caller to guess where the subject ends and the framing clause begins.
class AutoImagePromptService {
  AutoImagePromptService(this.runtime);

  final AppRuntime runtime;

  /// Longest slice of transcript handed to the model, in characters.
  static const int maxTranscriptChars = 2400;

  /// Cap on each returned field, so a runaway model cannot blow up the prompt.
  static const int maxFieldChars = 400;

  /// One drafted illustration, ready to become an [ImageRequest].
  ///
  /// [frame] is chosen from the shape of the scene, not by the model: it decides
  /// which prompt clause and pixel size apply, and that is a UI concern.
  Future<AutoImageDraft> draft({
    required StorySession session,
    ArtFrame? frame,
    String? focusCharacterId,
  }) async {
    final Story story = session.story;
    final ModelRoute? route = runtime.modelRouter.route(
      story.settings,
      ModelTask.imagePrompt,
      maxTokens: 500,
      temperature: 0.6,
    );
    final ProviderProfile provider = route?.provider ?? runtime.requireTextProvider(story.settings);
    runtime.auth.assertAllowed(
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.chat,
    );

    final List<Message> recent = session.recent(limit: 6);
    final String transcript = _clip(
      recent.map((Message m) => '${_speakerLabel(session, m)}：${m.content}').join('\n'),
    );
    if (transcript.trim().isEmpty) {
      throw AppException(FailureKind.badRequest, '还没有可画的剧情，先进行一轮对话');
    }

    final Character? focus = focusCharacterId == null
        ? null
        : runtime.worlds.characterById(focusCharacterId);
    final String model = route?.model ?? (story.settings.modelId ?? provider.defaultModel);
    final String userContent = _buildUserContent(
      transcript: transcript,
      world: runtime.worlds.byId(story.worldId),
      focus: focus,
    );
    // Exact-input cache for this deterministic derived artifact: the same
    // transcript/world/focus/model always yields the same draft, so a repeat
    // request is served locally with zero outbound call and zero audit.
    final String cacheKey = 'cache.imagePrompt.${_cacheHash(<String>[
      'v1',
      provider.id,
      model,
      _instruction,
      userContent,
      frame?.name ?? '',
      focus?.id ?? '',
    ])}';
    final AutoImageDraft? cached = _readCachedDraft(cacheKey);
    if (cached != null) return cached;

    // The transcript is about to leave the device, so it is audited before the
    // call — a failed request must still leave a trace of what was shared.
    const TokenEstimator estimator = TokenEstimator();
    runtime.auth.record(
      id: runtime.newId(),
      storyId: story.id,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: sanitizeDestination(provider.baseUrl),
      model: model,
      estimatedTokens: estimator.estimate(_instruction) + estimator.estimate(userContent),
      at: runtime.clock.nowUtc(),
    );

    final GenerationResult result = await runtime.textAdapter(provider).complete(
      runtime.modelRouter.buildRequest(
        route: route ?? ModelRoute(task: ModelTask.imagePrompt, provider: provider, model: model),
        messages: <ChatMessage>[
          const ChatMessage('system', _instruction),
          ChatMessage('user', userContent),
        ],
        temperature: 0.6,
        maxTokens: 500,
        stream: false,
      ),
    );

    final Map<String, dynamic> json = _decodeObject(result.text.trim());
    final String scene = _field(json['scene']);
    if (scene.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '模型没有给出可画的画面描述');
    }
    final String subject = _field(json['subject']);
    final String mood = _field(json['mood']);
    final String? characterName = _field(json['character']).isEmpty
        ? null
        : _field(json['character']);

    // The framing clause and the pixel size stay a UI decision: the model only
    // describes *what* is in the picture, never which shape it should be.
    final ArtFrame chosen = frame ??
        (focus != null || characterName != null ? ArtFrame.portrait : ArtFrame.banner);

    final AutoImageDraft draft = AutoImageDraft(
      prompt: buildIllustrationPrompt(
        scene: scene,
        frame: chosen,
        subject: subject.isEmpty ? null : subject,
        mood: mood.isEmpty ? null : mood,
      ),
      negativePrompt: kArtNegative,
      scene: scene,
      subject: subject,
      mood: mood,
      frame: chosen,
      characterName: characterName,
    );
    try {
      runtime.settings.set(cacheKey, jsonEncode(draft.toJson()));
    } on Object {
      // Cache is best-effort; a failed write must never lose the draft.
    }
    return draft;
  }

  static String _cacheHash(List<String> parts) =>
      sha256.convert(utf8.encode(parts.join('\u0001'))).toString();

  AutoImageDraft? _readCachedDraft(String key) {
    final String? raw = runtime.settings.get(key);
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      return AutoImageDraft.fromJson(decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v)));
    } on Object {
      runtime.settings.remove(key);
      return null;
    }
  }

  String _speakerLabel(StorySession session, Message m) {
    if (m.characterId != null) {
      final Character? c = runtime.worlds.characterById(m.characterId!);
      if (c != null) return c.name;
    }
    return switch (m.role.name) {
      'user' => '玩家',
      'narrator' => '旁白',
      _ => '角色',
    };
  }

  String _buildUserContent({
    required String transcript,
    required World? world,
    required Character? focus,
  }) {
    final StringBuffer out = StringBuffer();
    if (world != null && world.setting.trim().isNotEmpty) {
      out.writeln('世界观：${world.setting.trim()}');
    }
    if (focus != null) {
      out.writeln('画面主体：${focus.name}'
          '${focus.appearance.trim().isEmpty ? '' : '（${focus.appearance.trim()}）'}');
    }
    out.writeln('最近剧情：');
    out.write(transcript);
    return out.toString();
  }

  /// Keeps the tail: the newest exchange is the scene that was just narrated.
  String _clip(String text) {
    final List<int> runes = text.runes.toList(growable: false);
    if (runes.length <= maxTranscriptChars) return text;
    return String.fromCharCodes(runes.sublist(runes.length - maxTranscriptChars));
  }

  String _field(Object? raw) {
    final String value = asString(raw).trim().replaceAll(RegExp(r'\s+'), ' ');
    if (value.length <= maxFieldChars) return value;
    return value.substring(0, maxFieldChars);
  }

  /// Accepts a fenced ```json block or the first-to-last brace span, because
  /// models add prose, code fences, or both despite being told not to.
  Map<String, dynamic> _decodeObject(String text) {
    if (text.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '模型没有返回画面描述');
    }
    final List<String> candidates = <String>[];
    final String? fenced = extractFencedBlock(text, tag: 'json');
    if (fenced != null && fenced.isNotEmpty) candidates.add(fenced);
    final int start = text.indexOf('{');
    final int end = text.lastIndexOf('}');
    if (start >= 0 && end > start) {
      final String braced = text.substring(start, end + 1);
      if (!candidates.contains(braced)) candidates.add(braced);
    }
    for (final String candidate in candidates) {
      try {
        final Object? decoded = jsonDecode(candidate);
        if (decoded is Map) {
          return decoded.map((Object? k, Object? v) => MapEntry(k.toString(), v));
        }
      } on FormatException {
        continue;
      }
    }
    throw AppException(FailureKind.invalidOutput, '模型返回的画面描述无法解析');
  }

  static const String _instruction = '''
你是插画分镜师。根据给出的最近剧情，写出这一帧画面该怎么画，并且只输出一个 JSON 对象，不要解释，不要输出 JSON 以外的任何文字。

JSON 结构：
{"scene":"画面里正在发生什么、在哪里；只写看得见的东西，不写心理活动","subject":"画面的视觉主体，没有明确主体就留空","mood":"一到两个词的情绪氛围","character":"这一帧里最该出镜的角色名，没有就留空"}

要求：
1. scene 用中文写 1–3 句，只描述可见的景物、人物动作和光线，不写台词、不写内心戏。
2. 不要写画风、镜头、比例或任何英文风格词——这些由应用统一追加。
3. 不要出现任何文字、招牌、字幕的描述，模型会把字画成乱码。
4. 只画最近这几段剧情，不要补写还没发生的事。
5. 只输出 JSON。''';
}

/// A drafted illustration: the assembled prompt plus the fields it came from.
///
/// The structured fields are kept so the studio can show them in their own
/// inputs and the reader can correct one of them without losing the rest.
class AutoImageDraft {
  const AutoImageDraft({
    required this.prompt,
    required this.negativePrompt,
    required this.scene,
    required this.subject,
    required this.mood,
    required this.frame,
    this.characterName,
  });

  final String prompt;
  final String negativePrompt;
  final String scene;
  final String subject;
  final String mood;
  final ArtFrame frame;
  final String? characterName;

  Map<String, Object?> toJson() => <String, Object?>{
        'prompt': prompt,
        'negativePrompt': negativePrompt,
        'scene': scene,
        'subject': subject,
        'mood': mood,
        'frame': frame.name,
        'characterName': characterName,
      };

  static AutoImageDraft fromJson(Map<String, Object?> j) => AutoImageDraft(
        prompt: (j['prompt'] ?? '').toString(),
        negativePrompt: (j['negativePrompt'] ?? '').toString(),
        scene: (j['scene'] ?? '').toString(),
        subject: (j['subject'] ?? '').toString(),
        mood: (j['mood'] ?? '').toString(),
        frame: ArtFrame.values.firstWhere(
          (ArtFrame f) => f.name == j['frame'],
          orElse: () => ArtFrame.banner,
        ),
        characterName: j['characterName']?.toString(),
      );
}
