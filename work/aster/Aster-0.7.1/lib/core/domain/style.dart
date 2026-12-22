import 'dart:convert';

import 'common.dart';

/// Which aspect of the writing a sample demonstrates. A sample may demonstrate
/// several, which is what makes "composite" examples useful.
enum SampleKind { story, dialogue, scene }

/// One excerpt the model should imitate.
class StyleSample {
  const StyleSample({
    required this.text,
    this.kinds = const <SampleKind>[SampleKind.story],
    this.weight = 1.0,
    this.note = '',
  });

  final String text;
  final List<SampleKind> kinds;

  /// Relative share of the sample budget; 0 disables.
  final double weight;

  final String note;

  /// True when the sample demonstrates more than one aspect.
  bool get isComposite => kinds.length > 1;

  Json toJson() => <String, Object?>{
        'text': text,
        'kinds': kinds.map((SampleKind k) => k.name).toList(),
        'weight': weight,
        'note': note,
      };

  static StyleSample fromJson(Json j) => StyleSample(
        text: (j['text'] as String?) ?? '',
        kinds: (j['kinds'] is List ? j['kinds']! as List<dynamic> : const <dynamic>[])
            .map((Object? e) => SampleKind.values.firstWhere(
                  (SampleKind k) => k.name == e,
                  orElse: () => SampleKind.story,
                ))
            .toList(growable: false),
        weight: (j['weight'] as num?)?.toDouble() ?? 1,
        note: (j['note'] as String?) ?? '',
      );
}

/// Authoring instructions for voice, plus examples. Split into three dimensions
/// because they fail differently: a wrong narrative voice ruins everything,
/// a wrong dialogue voice ruins one character, a wrong scene voice ruins pacing.
class StyleProfile {
  const StyleProfile({
    required this.id,
    required this.name,
    this.narrativeStyle = '',
    this.dialogueStyle = '',
    this.sceneStyle = '',
    this.pov = StylePov.secondPerson,
    this.tense = StyleTense.present,
    this.sentenceRhythm = '',
    this.bannedPhrases = const <String>[],
    this.samples = const <StyleSample>[],
    this.storyId,
    this.isDefault = false,
  });

  final String id;
  final String name;

  /// How the narrator writes (tense, distance, interiority).
  final String narrativeStyle;

  /// How characters speak (rhythm, register, verbal tics).
  final String dialogueStyle;

  /// How scenes are built (sensory detail, pacing, transitions).
  final String sceneStyle;

  final StylePov pov;
  final StyleTense tense;
  final String sentenceRhythm;

  /// Literal strings the model must avoid ("a shiver ran down her spine").
  final List<String> bannedPhrases;

  final List<StyleSample> samples;

  /// Null for a global profile usable by any story.
  final String? storyId;

  final bool isDefault;

  StyleProfile copyWith({
    String? name,
    String? narrativeStyle,
    String? dialogueStyle,
    String? sceneStyle,
    StylePov? pov,
    StyleTense? tense,
    String? sentenceRhythm,
    List<String>? bannedPhrases,
    List<StyleSample>? samples,
    bool? isDefault,
  }) {
    return StyleProfile(
      id: id,
      name: name ?? this.name,
      narrativeStyle: narrativeStyle ?? this.narrativeStyle,
      dialogueStyle: dialogueStyle ?? this.dialogueStyle,
      sceneStyle: sceneStyle ?? this.sceneStyle,
      pov: pov ?? this.pov,
      tense: tense ?? this.tense,
      sentenceRhythm: sentenceRhythm ?? this.sentenceRhythm,
      bannedPhrases: bannedPhrases ?? this.bannedPhrases,
      samples: samples ?? this.samples,
      storyId: storyId,
      isDefault: isDefault ?? this.isDefault,
    );
  }

  /// Samples relevant to a dimension, composite ones first (they carry more
  /// signal per token).
  List<StyleSample> samplesFor(SampleKind kind) {
    final List<StyleSample> out = samples
        .where((StyleSample s) => s.weight > 0 && s.kinds.contains(kind))
        .toList();
    out.sort((StyleSample a, StyleSample b) {
      if (a.isComposite != b.isComposite) return a.isComposite ? -1 : 1;
      return b.weight.compareTo(a.weight);
    });
    return out;
  }

  static StyleProfile fromRow(Row r) => StyleProfile(
        id: r['id']! as String,
        name: (r['name'] as String?) ?? '',
        narrativeStyle: (r['narrative_style'] as String?) ?? '',
        dialogueStyle: (r['dialogue_style'] as String?) ?? '',
        sceneStyle: (r['scene_style'] as String?) ?? '',
        pov: StylePov.values.firstWhere(
          (StylePov p) => p.name == r['pov'],
          orElse: () => StylePov.secondPerson,
        ),
        tense: StyleTense.values.firstWhere(
          (StyleTense t) => t.name == r['tense'],
          orElse: () => StyleTense.present,
        ),
        sentenceRhythm: (r['sentence_rhythm'] as String?) ?? '',
        bannedPhrases: r['banned_phrases'] is String ? _strings(r['banned_phrases']! as String) : const <String>[],
        samples: r['samples'] is String ? _samples(r['samples']! as String) : const <StyleSample>[],
        storyId: strOrNull(r['story_id']),
        isDefault: intOr(r['is_default'], 0) != 0,
      );

  Row toRow() => <String, Object?>{
        'id': id,
        'name': name,
        'narrative_style': narrativeStyle,
        'dialogue_style': dialogueStyle,
        'scene_style': sceneStyle,
        'pov': pov.name,
        'tense': tense.name,
        'sentence_rhythm': sentenceRhythm,
        'banned_phrases': jsonEncode(bannedPhrases),
        'samples': jsonEncode(samples.map((StyleSample s) => s.toJson()).toList()),
        'story_id': storyId,
        'is_default': isDefault ? 1 : 0,
      };
}

enum StylePov { firstPerson, secondPerson, thirdPerson }

enum StyleTense { past, present }

List<String> _strings(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) return v.whereType<String>().toList(growable: false);
  } on FormatException {
    return const <String>[];
  }
  return const <String>[];
}

List<StyleSample> _samples(String raw) {
  try {
    final Object? v = jsonDecode(raw);
    if (v is List) {
      return v
          .whereType<Map<dynamic, dynamic>>()
          .map((Map<dynamic, dynamic> m) =>
              StyleSample.fromJson(m.map((Object? k, Object? val) => MapEntry(k.toString(), val))))
          .toList(growable: false);
    }
  } on FormatException {
    return const <StyleSample>[];
  }
  return const <StyleSample>[];
}
