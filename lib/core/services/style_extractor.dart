import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../data/adapters/text_generation.dart';
import '../domain/provider.dart';
import '../domain/story.dart';
import '../domain/style.dart';
import '../failures.dart';
import '../json_x.dart';
import '../text/token_estimator.dart';
import 'app_runtime.dart';
import 'authorization.dart' show sanitizeDestination;

/// Turns a pasted sample of prose into an editable [StyleProfile].
///
/// This is a one-shot extraction, not a chat: the model receives the sample and
/// returns a JSON object. Nothing is persisted here — the caller opens the
/// editor with the returned draft so the user can review it first.
class StyleExtractor {
  StyleExtractor(this.runtime);

  final AppRuntime runtime;

  /// Longest pasted sample kept, in characters. A token-based cap is applied
  /// after this because [TokenEstimator.truncateTail] budgets tokens, not runes.
  static const int maxSampleChars = 4000;

  /// Longest sample text accepted back from the model.
  static const int maxExtractedSampleChars = 400;

  /// Most samples kept from a single extraction.
  static const int maxExtractedSamples = 3;

  Future<StyleProfile> extract({
    required String storyId,
    required String sampleText,
    String? name,
  }) async {
    final String sample = sampleText.trim();
    if (sample.isEmpty) {
      throw AppException(FailureKind.badRequest, '范文为空，无法提取文风');
    }
    final Story? story = runtime.stories.byId(storyId);
    if (story == null) {
      throw AppException(FailureKind.notConfigured, '找不到这个故事');
    }
    final ProviderProfile provider = runtime.requireTextProvider(story.settings);
    runtime.auth.assertAllowed(
      storyId: storyId,
      providerId: provider.id,
      category: DataCategory.chat,
    );

    final String userContent = '以下是范文：\n\n${_clipSample(sample)}';
    final String model = story.settings.modelId ?? provider.defaultModel;
    // Exact-input cache for this deterministic extraction: identical sample +
    // provider/model returns the previously parsed model JSON locally without
    // another outbound call or audit entry.
    final String cacheKey = 'cache.styleExtract.${sha256.convert(utf8.encode(<String>[
          'v1',
          provider.id,
          model,
          _instruction,
          userContent,
          name?.trim() ?? '',
        ].join('\u0001')))}';
    final String? cachedRaw = runtime.settings.get(cacheKey);
    if (cachedRaw != null && cachedRaw.trim().isNotEmpty) {
      try {
        return _profileFrom(_decodeObject(cachedRaw), storyId: storyId, explicitName: name);
      } on Object {
        runtime.settings.remove(cacheKey);
      }
    }

    // Audit before sending: the sample is already about to leave the device, so
    // even a failed call must leave a trace of what was shared.
    const TokenEstimator estimator = TokenEstimator();
    runtime.auth.record(
      id: runtime.newId(),
      storyId: storyId,
      providerId: provider.id,
      category: DataCategory.chat,
      destination: sanitizeDestination(provider.baseUrl),
      model: model,
      estimatedTokens: estimator.estimate(_instruction) + estimator.estimate(userContent),
      at: runtime.clock.nowUtc(),
    );

    final GenerationResult result = await runtime.textAdapter(provider).complete(
      GenerationRequest(
        model: model,
        messages: <ChatMessage>[
          const ChatMessage('system', _instruction),
          ChatMessage('user', userContent),
        ],
        temperature: 0.3,
        maxTokens: 1200,
        stream: false,
      ),
    );
    final String raw = result.text.trim();
    if (raw.isEmpty) {
      throw AppException(FailureKind.invalidOutput, '模型没有返回文风内容');
    }
    final StyleProfile profile = _profileFrom(_decodeObject(raw), storyId: storyId, explicitName: name);
    try {
      runtime.settings.set(cacheKey, raw);
    } on Object {
      // Cache is best-effort; extraction still succeeds without it.
    }
    return profile;
  }

  /// Keeps the end of an over-long sample: the most recent paragraphs are the
  /// ones the user pasted last and usually the ones they care about.
  String _clipSample(String text) {
    final List<int> runes = text.runes.toList(growable: false);
    final String capped = runes.length <= maxSampleChars
        ? text
        : String.fromCharCodes(runes.sublist(runes.length - maxSampleChars));
    return const TokenEstimator().truncateTail(
      capped,
      maxSampleChars,
      marker: '[…前文已截断]\n',
    );
  }

  /// Accepts a fenced ```json block or the first-to-last brace span, because
  /// models add prose, code fences, or both despite being told not to.
  Map<String, dynamic> _decodeObject(String text) {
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
          return decoded.map((Object? key, Object? value) => MapEntry(key.toString(), value));
        }
      } on FormatException {
        continue;
      }
    }
    throw AppException(FailureKind.invalidOutput, '模型返回的文风 JSON 无法解析');
  }

  StyleProfile _profileFrom(
    Map<String, dynamic> json, {
    required String storyId,
    String? explicitName,
  }) {
    final String modelName = asString(json['name']).trim();
    final String givenName = (explicitName ?? '').trim();
    final String name =
        givenName.isNotEmpty ? givenName : (modelName.isNotEmpty ? modelName : '提取的文风');
    return StyleProfile(
      id: runtime.newId(),
      name: name,
      narrativeStyle: asString(json['narrativeStyle']).trim(),
      dialogueStyle: asString(json['dialogueStyle']).trim(),
      sceneStyle: asString(json['sceneStyle']).trim(),
      pov: _povFrom(json['pov']),
      tense: _tenseFrom(json['tense']),
      sentenceRhythm: asString(json['sentenceRhythm']).trim(),
      bannedPhrases: _bannedFrom(json['bannedPhrases']),
      samples: _samplesFrom(json['samples']),
      storyId: storyId,
    );
  }

  List<String> _bannedFrom(Object? raw) {
    final List<String> out = <String>[];
    for (final String phrase in asStringList(raw)) {
      final String trimmed = phrase.trim();
      if (trimmed.isNotEmpty && !out.contains(trimmed)) out.add(trimmed);
    }
    return out;
  }

  List<StyleSample> _samplesFrom(Object? raw) {
    final List<StyleSample> out = <StyleSample>[];
    for (final Object? entry in asList(raw)) {
      if (out.length >= maxExtractedSamples) break;
      final Map<String, dynamic> map = asMap(entry);
      final String text = asString(map['text']).trim();
      if (text.isEmpty) continue;
      final List<SampleKind> kinds = <SampleKind>[];
      for (final String rawKind in asStringList(map['kinds'])) {
        final SampleKind? kind = _kindFrom(rawKind);
        if (kind != null && !kinds.contains(kind)) kinds.add(kind);
      }
      if (kinds.isEmpty) kinds.add(SampleKind.story);
      kinds.sort((SampleKind a, SampleKind b) => a.index.compareTo(b.index));
      out.add(StyleSample(
        text: _clipRunes(text, maxExtractedSampleChars),
        kinds: List<SampleKind>.unmodifiable(kinds),
        weight: asDouble(map['weight'], 1).clamp(0.0, 2.0).toDouble(),
        note: asString(map['note']).trim(),
      ));
    }
    return out;
  }

  static SampleKind? _kindFrom(String raw) {
    final String value = raw.trim().toLowerCase();
    if (value.isEmpty) return null;
    for (final SampleKind kind in SampleKind.values) {
      if (kind.name.toLowerCase() == value) return kind;
    }
    if (value.contains('对白') || value.contains('对话') || value.contains('dialogue')) {
      return SampleKind.dialogue;
    }
    if (value.contains('场景') || value.contains('scene')) return SampleKind.scene;
    if (value.contains('叙述') || value.contains('story') || value.contains('narrative')) {
      return SampleKind.story;
    }
    return null;
  }

  static StylePov _povFrom(Object? raw) {
    final String value = asString(raw).trim().toLowerCase();
    if (value.contains('第一') || value.contains('first')) return StylePov.firstPerson;
    if (value.contains('第三') || value.contains('third')) return StylePov.thirdPerson;
    if (value.contains('第二') || value.contains('second')) return StylePov.secondPerson;
    return StylePov.secondPerson;
  }

  static StyleTense _tenseFrom(Object? raw) {
    final String value = asString(raw).trim().toLowerCase();
    if (value.contains('过去') || value.contains('past')) return StyleTense.past;
    return StyleTense.present;
  }

  static String _clipRunes(String text, int limit) {
    final List<int> runes = text.runes.toList(growable: false);
    if (runes.length <= limit) return text;
    return String.fromCharCodes(runes.take(limit));
  }

  static const String _instruction = '''
你是文风分析师。请从用户给出的范文里总结可复用的写作风格，并且只输出一个 JSON 对象，不要解释，不要输出 JSON 以外的任何文字。

JSON 结构：
{"name":"不超过 12 字的风格名","narrativeStyle":"叙述风格：人称距离、内心描写、句子如何收尾","dialogueStyle":"对白风格：用词、语速、口头禅、沉默方式","sceneStyle":"场景风格：感官细节、节奏、转场方式","pov":"firstPerson|secondPerson|thirdPerson 或 第一人称|第二人称|第三人称","tense":"past|present 或 过去时|现在时","sentenceRhythm":"句长与节奏特征","bannedPhrases":["应避免的陈词滥调或口头禅"],"samples":[{"text":"从范文中截取的代表性原句，最多 400 字","kinds":["story"],"weight":1,"note":"这条样例主要示范什么"}]}

要求：
1. 三个风格字段各写 1–3 句中文，具体到可执行，不要评价好坏。
2. samples 最多 3 条，每条从范文中摘取，不要改写；kinds 取值 story、dialogue、scene，可多选。
3. weight 在 0 到 2 之间。
4. bannedPhrases 只列范文中刻意回避或明显重复的陈词滥调，没有就给空数组。
5. 只输出 JSON。''';
}
