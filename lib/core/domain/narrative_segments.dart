import 'dart:convert';

/// A single unit of model output: either narration (environment, action,
/// interiority) or one character's spoken line.
///
/// Aster keeps prose and dialogue structurally separate so the reading surface
/// can render a narration page next to a character card instead of one grey
/// wall of text. The model is asked for the explicit tag form
/// (`<seg kind="dialogue" speaker="林合">…</seg>`), but every read path also has
/// a heuristic fallback, because a model that ignores the contract - or a
/// message written by 0.1.0 - must still render sensibly.
enum SegmentKind { narration, dialogue }

class NarrativeSegment {
  const NarrativeSegment({
    required this.kind,
    required this.text,
    this.speakerId,
    this.speakerName,
    this.emotion,
  });

  const NarrativeSegment.narration(String text) : this(kind: SegmentKind.narration, text: text);

  const NarrativeSegment.dialogue(
    String text, {
    String? speakerId,
    String? speakerName,
    String? emotion,
  }) : this(
          kind: SegmentKind.dialogue,
          text: text,
          speakerId: speakerId,
          speakerName: speakerName,
          emotion: emotion,
        );

  final SegmentKind kind;

  /// Spoken words for [SegmentKind.dialogue], prose for
  /// [SegmentKind.narration]. Never includes the surrounding tag or quotes.
  final String text;

  /// Character id when [speakerName] matched someone in the cast.
  final String? speakerId;
  final String? speakerName;

  /// Free-form beat label the model may attach ("冷淡", "迟疑").
  final String? emotion;

  bool get isDialogue => kind == SegmentKind.dialogue;
  bool get isNarration => kind == SegmentKind.narration;
  bool get isEmpty => text.trim().isEmpty;

  NarrativeSegment copyWith({
    SegmentKind? kind,
    String? text,
    String? speakerId,
    bool clearSpeaker = false,
    String? speakerName,
    String? emotion,
  }) {
    return NarrativeSegment(
      kind: kind ?? this.kind,
      text: text ?? this.text,
      speakerId: clearSpeaker ? null : (speakerId ?? this.speakerId),
      speakerName: clearSpeaker ? null : (speakerName ?? this.speakerName),
      emotion: emotion ?? this.emotion,
    );
  }

  Map<String, Object?> toJson() => <String, Object?>{
        'kind': kind.name,
        if (text.isNotEmpty) 'text': text,
        if (speakerId != null) 'speakerId': speakerId,
        if (speakerName != null) 'speakerName': speakerName,
        if (emotion != null) 'emotion': emotion,
      };

  static NarrativeSegment fromJson(Map<String, Object?> json) {
    final Object? kindRaw = json['kind'];
    final SegmentKind kind =
        kindRaw == 'dialogue' || kindRaw == 'speech' ? SegmentKind.dialogue : SegmentKind.narration;
    String? str(Object? v) => v is String && v.isNotEmpty ? v : null;
    return NarrativeSegment(
      kind: kind,
      text: json['text'] is String ? json['text']! as String : '',
      speakerId: str(json['speakerId']),
      speakerName: str(json['speakerName'] ?? json['speaker']),
      emotion: str(json['emotion']),
    );
  }

  @override
  String toString() =>
      isDialogue ? 'dialogue(${speakerName ?? speakerId ?? '?'}: $text)' : 'narration($text)';
}

/// JSON helpers shared by the message DAO and the swipe DAO so both tables
/// round-trip through exactly the same shape.
String segmentsToJson(List<NarrativeSegment> segments) =>
    jsonEncode(<Map<String, Object?>>[for (final NarrativeSegment s in segments) s.toJson()]);

List<NarrativeSegment> segmentsFromJson(String? raw) {
  if (raw == null || raw.trim().isEmpty) return const <NarrativeSegment>[];
  Object? decoded;
  try {
    decoded = jsonDecode(raw);
  } on FormatException {
    return const <NarrativeSegment>[];
  }
  if (decoded is! List) return const <NarrativeSegment>[];
  final List<NarrativeSegment> out = <NarrativeSegment>[];
  for (final Object? item in decoded) {
    if (item is Map) {
      final NarrativeSegment s = NarrativeSegment.fromJson(
        <String, Object?>{
          for (final MapEntry<Object?, Object?> e in item.entries) '${e.key}': e.value
        },
      );
      if (!s.isEmpty) out.add(s);
    } else if (item is String && item.trim().isNotEmpty) {
      out.add(NarrativeSegment.narration(item.trim()));
    }
  }
  return out;
}

/// Plain prose view of a segment list, used for search, export and the
/// bubble-style reading mode.
String segmentsToPlainText(List<NarrativeSegment> segments) {
  if (segments.isEmpty) return '';
  final StringBuffer b = StringBuffer();
  for (final NarrativeSegment s in segments) {
    if (s.isEmpty) continue;
    if (b.isNotEmpty) b.write('\n\n');
    if (s.isDialogue) {
      b.write('${s.speakerName ?? '台词'}：「${s.text.trim()}」');
    } else {
      b.write(s.text.trim());
    }
  }
  return b.toString();
}

/// Tag contract the output instruction asks for.
///
/// ```text
/// <seg kind="narration">雨敲在铁皮棚上。</seg>
/// <seg kind="dialogue" speaker="林合" emotion="冷淡">「你迟到了。」</seg>
/// ```
///
/// Deliberately permissive: attributes may be single/double quoted or bare,
/// `kind` may be omitted (a `speaker` attribute implies dialogue), and the
/// closing tag may be missing on the final segment of a truncated stream.
final RegExp _segOpen = RegExp(r'<seg\b([^>]*)>', caseSensitive: false);
final RegExp _segClose = RegExp(r'</seg\s*>', caseSensitive: false);
final RegExp _attr = RegExp(
  r'''([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(?:"([^"]*)"|'([^']*)'|([^\s"'>]+))''',
);

/// Concrete syntax kept in one place because the compiler's output contract,
/// the parser and the editor all have to agree on it.
const String kSegmentTagInstruction = '把这一回合拆成分段输出：旁白用 <seg kind="narration">旁白正文</seg>，'
    '角色台词用 <seg kind="dialogue" speaker="角色名">台词正文</seg>；'
    '台词里不要包含说话人前缀，也不要在标签外写任何正文。';

class SegmentParseResult {
  const SegmentParseResult({
    required this.segments,
    required this.structured,
    this.notes = const <String>[],
  });

  final List<NarrativeSegment> segments;

  /// True when at least one explicit `<seg>` tag was honoured, i.e. the
  /// heuristic did not have to invent the split.
  final bool structured;
  final List<String> notes;

  bool get isEmpty => segments.isEmpty;

  String get plainText => segmentsToPlainText(segments);
}

/// Parses one assistant turn into segments.
///
/// Order of attempts:
///  1. explicit `<seg>` tags (streaming-safe: an unterminated trailing tag is
///     treated as the open segment);
///  2. heuristic split: `Name：台词` / `Name: "台词"` prefixes, quoted speech
///     inside a paragraph, otherwise the whole paragraph is narration.
class SegmentParser {
  const SegmentParser({
    this.knownSpeakers = const <String>[],
    this.defaultSpeaker,
    this.maxSegments = 200,
  });

  /// Display names present in the scene, used to recognise `林合：` prefixes
  /// and to avoid inventing speakers from ordinary colons in narration.
  final List<String> knownSpeakers;

  /// Speaker used when a quoted line has no recognisable attribution.
  final String? defaultSpeaker;
  final int maxSegments;

  SegmentParseResult parse(String raw,
      {Map<String, String> speakerIds = const <String, String>{}}) {
    final String text = raw.trim();
    if (text.isEmpty) {
      return const SegmentParseResult(
        segments: <NarrativeSegment>[],
        structured: false,
      );
    }
    final List<NarrativeSegment> structured = _parseTags(text, speakerIds);
    if (structured.isNotEmpty) {
      return SegmentParseResult(segments: structured, structured: true);
    }
    return SegmentParseResult(
      segments: _heuristic(text, speakerIds),
      structured: false,
      notes: <String>['模型未按分段标签输出，已按启发式拆分'],
    );
  }

  List<NarrativeSegment> _parseTags(String text, Map<String, String> speakerIds) {
    final List<NarrativeSegment> out = <NarrativeSegment>[];
    int cursor = 0;
    bool sawTag = false;
    while (cursor < text.length && out.length < maxSegments) {
      final RegExpMatch? open = _segOpen.firstMatch(text.substring(cursor));
      if (open == null) break;
      sawTag = true;
      final int openStart = cursor + open.start;
      final int bodyStart = cursor + open.end;
      final RegExpMatch? close = _segClose.firstMatch(text.substring(bodyStart));
      final int closeAt = close == null ? -1 : bodyStart + close.start;
      final int bodyEnd = close == null ? text.length : closeAt;

      // Anything between the previous close and this open tag is loose text.
      final String loose = text.substring(cursor, openStart).trim();
      if (loose.isNotEmpty) {
        out.add(NarrativeSegment.narration(_normalise(loose)));
      }

      final Map<String, String> attrs = <String, String>{};
      for (final RegExpMatch m in _attr.allMatches(open.group(1) ?? '')) {
        attrs[m.group(1)!.toLowerCase()] = m.group(2) ?? m.group(3) ?? m.group(4) ?? '';
      }
      final String kindRaw = (attrs['kind'] ?? '').toLowerCase();
      final String? speaker = _pick(attrs['speaker'] ?? attrs['name'] ?? attrs['who']);
      final String body = _normalise(text.substring(bodyStart, bodyEnd));
      if (body.isNotEmpty) {
        final bool dialogue = kindRaw == 'dialogue' ||
            kindRaw == 'speech' ||
            kindRaw == 'line' ||
            (kindRaw.isEmpty && speaker != null);
        if (dialogue) {
          out.add(NarrativeSegment(
            kind: SegmentKind.dialogue,
            text: body,
            speakerName: speaker,
            speakerId: speaker == null ? null : speakerIds[speaker],
            emotion: _pick(attrs['emotion'] ?? attrs['mood']),
          ));
        } else {
          out.add(NarrativeSegment.narration(body));
        }
      }
      if (close == null) {
        // Unclosed tag: the body already ran to the end of the text, so nothing
        // is left to append. Advancing the cursor prevents the trailing-loose
        // branch below from duplicating the paragraph.
        cursor = text.length;
        break;
      }
      cursor = bodyStart + close.end;
    }

    // Without a single recognised tag the caller must fall back to heuristics;
    // otherwise any plain prose would come back as "structured" narration.
    if (!sawTag) return const <NarrativeSegment>[];

    // Trailing loose text after the last close tag.
    if (cursor < text.length && out.length < maxSegments) {
      final String tail = text.substring(cursor).trim();
      if (tail.isNotEmpty) out.add(NarrativeSegment.narration(_normalise(tail)));
    }
    return out;
  }

  List<NarrativeSegment> _heuristic(String text, Map<String, String> speakerIds) {
    final List<NarrativeSegment> out = <NarrativeSegment>[];
    for (final String paragraph in _paragraphs(text)) {
      if (out.length >= maxSegments) break;
      final _Attribution? attr = _attribution(paragraph);
      if (attr != null) {
        final String rest = attr.rest;
        final List<NarrativeSegment> split = _splitQuoted(rest, attr.speaker, speakerIds);
        if (split.isNotEmpty) {
          out.addAll(split);
          continue;
        }
        out.add(NarrativeSegment(
          kind: SegmentKind.dialogue,
          text: _stripQuotes(rest),
          speakerName: attr.speaker,
          speakerId: speakerIds[attr.speaker],
        ));
        continue;
      }
      out.addAll(_splitQuoted(paragraph, defaultSpeaker, speakerIds));
    }
    return out;
  }

  /// Recognises `林合：「…」`, `林合: '…'`, `**林合**：…` and `「…」林合说`.
  _Attribution? _attribution(String paragraph) {
    final RegExpMatch? m =
        RegExp(r'^([^\s：:]{1,12})\s*[：:]\s*(.+)$', dotAll: true).firstMatch(paragraph);
    if (m == null) return null;
    final String candidate = m.group(1)!.replaceAll(RegExp(r'[*_`]'), '').trim();
    if (candidate.isEmpty) return null;
    if (knownSpeakers.isNotEmpty && !knownSpeakers.contains(candidate)) return null;
    if (knownSpeakers.isEmpty && !_looksLikeName(candidate)) return null;
    return _Attribution(candidate, m.group(2)!.trim());
  }

  /// Splits a paragraph into narration/quoted-speech runs.
  List<NarrativeSegment> _splitQuoted(
    String paragraph,
    String? fallbackSpeaker,
    Map<String, String> speakerIds,
  ) {
    final List<NarrativeSegment> out = <NarrativeSegment>[];
    final RegExp quote = RegExp(r'「([^」]*)」|“([^”]*)”|"([^"]*)"');
    int cursor = 0;
    for (final RegExpMatch m in quote.allMatches(paragraph)) {
      final String before = paragraph.substring(cursor, m.start).trim();
      if (before.isNotEmpty) out.add(NarrativeSegment.narration(_normalise(before)));
      final String said = (m.group(1) ?? m.group(2) ?? m.group(3) ?? '').trim();
      if (said.isNotEmpty) {
        out.add(NarrativeSegment(
          kind: SegmentKind.dialogue,
          text: said,
          speakerName: fallbackSpeaker,
          speakerId: fallbackSpeaker == null ? null : speakerIds[fallbackSpeaker],
        ));
      }
      cursor = m.end;
    }
    final String rest = paragraph.substring(cursor).trim();
    if (rest.isNotEmpty) out.add(NarrativeSegment.narration(_normalise(rest)));
    if (out.isEmpty && paragraph.trim().isNotEmpty) {
      out.add(NarrativeSegment.narration(_normalise(paragraph)));
    }
    return out;
  }

  static Iterable<String> _paragraphs(String text) sync* {
    for (final String chunk in text.split(RegExp(r'\n\s*\n'))) {
      final String p = chunk.trim();
      if (p.isNotEmpty) yield p;
    }
  }

  static bool _looksLikeName(String s) {
    if (s.contains(RegExp(r'[。！？，、…]'))) return false;
    return s.runes.length <= 6;
  }

  static String _normalise(String s) => s.replaceAll(RegExp(r'[ \t]+\n'), '\n').trim();

  static String _stripQuotes(String s) {
    final String t = s.trim();
    final RegExp outer = RegExp(r'^[「“"](.*)[」”"]$', dotAll: true);
    final RegExpMatch? m = outer.firstMatch(t);
    return (m == null ? t : m.group(1)!.trim());
  }

  static String? _pick(String? v) {
    if (v == null) return null;
    final String t = v.trim();
    return t.isEmpty ? null : t;
  }
}

class _Attribution {
  const _Attribution(this.speaker, this.rest);
  final String speaker;
  final String rest;
}

/// Removes the plumbing the reader must never see: the ```state fenced patch
/// block and `<think>` reasoning. Works on partial text so a streaming reader
/// never flashes half a JSON block; [StreamSanitizer] wraps it for deltas.
String sanitizeProse(String text, {bool final_ = true}) {
  String out = _dropFences(text, 'state');
  out = _dropFences(out, 'outline');
  out = _dropFences(out, 'cast');
  out = _dropTagPair(out, 'think');
  out = _dropTagPair(out, 'thinking');
  out = _dropTagPair(out, 'reasoning');
  // The `<seg …>` wrappers are deliberately kept here: the parser reads them to
  // recover who said what. They are stripped at the display layer instead (see
  // [StreamSanitizer] and `segmentsToPlainText`).
  if (final_) return out.trim();
  return out;
}

/// Model prose with only machine protocol removed, safe for message history.
///
/// Unlike [tidyProse], this does not reflow line breaks or collapse spacing and
/// unlike `segmentsToPlainText` it never synthesizes `Name: 「…」` wrappers.
String cleanNaturalProse(String text) => _stripSegTags(sanitizeProse(text)).trim();

/// Reader-facing typography cleanup for *committed* model prose.
///
/// Models regularly emit three or four blank lines between paragraphs, trailing
/// spaces, or a wall of single newlines where a paragraph break was meant. This
/// normalises the whitespace without touching a single word or punctuation
/// mark, so bubble mode, AVG mode and export all read the same tidy text.
/// Applied only at commit time (never to the streaming buffer), so what the
/// reader watched scroll by is never retroactively reflowed mid-stream.
String tidyProse(String text) {
  // Trailing whitespace on each line (keeps the newline itself).
  String out = text.replaceAll(RegExp(r'[ \t]+(?=\n)'), '');
  // Three or more consecutive newlines collapse to one blank line.
  out = out.replaceAll(RegExp(r'\n{3,}'), '\n\n');
  // Runs of spaces inside a line collapse, but leading indentation is kept
  // (some authors format dialogue with it).
  out = out.replaceAllMapped(RegExp(r'(?<=\S)[ \t]{2,}(?=\S)'), (Match m) => ' ');
  return out.trim();
}

/// Drops the `<seg …>` wrappers but keeps the words inside them.
///
/// The model is asked to mark narration and dialogue with these elements, so
/// they are protocol, not prose. The parser re-derives the structure later; a
/// streaming reader would otherwise watch raw tags scroll past before the
/// committed message replaces them.
String _stripSegTags(String text) {
  final RegExp paired = RegExp(
    r'<seg\b[^>]*>([\s\S]*?)</seg\s*>',
    caseSensitive: false,
  );
  String out = text.replaceAllMapped(paired, (Match m) => m.group(1) ?? '');
  out = out.replaceAll(RegExp(r'</?seg\b[^>]*>', caseSensitive: false), '');
  // Half-received opening tag ("<seg kind=\"narr"): hold it back.
  final int open = out.toLowerCase().lastIndexOf('<seg');
  if (open >= 0 && !out.substring(open).contains('>')) {
    out = out.substring(0, open);
  }
  return out;
}

String _dropFences(String text, String tag) {
  final RegExp closed = RegExp('```$tag\\b[\\s\\S]*?```', caseSensitive: false);
  String out = text.replaceAll(closed, '');
  // Unterminated fence: hide everything from the opening marker onwards.
  final int open = out.toLowerCase().indexOf('```$tag');
  if (open >= 0) out = out.substring(0, open);
  return out;
}

String _dropTagPair(String text, String tag) {
  final RegExp closed = RegExp('<$tag\\b[^>]*>[\\s\\S]*?</$tag\\s*>', caseSensitive: false);
  String out = text.replaceAll(closed, '');
  final RegExp open = RegExp('<$tag\\b[^>]*>', caseSensitive: false);
  final RegExpMatch? m = open.firstMatch(out);
  if (m != null) out = out.substring(0, m.start);
  return out;
}

/// Cuts a trailing marker fragment (` ` `/ </ ` / `<thi`) so a pipe that ends
/// mid-marker does not leak it. The next delta re-emits the real text.
String _trimPartialMarker(String s) {
  final int lastBacktick = s.lastIndexOf('`');
  if (lastBacktick >= 0) {
    // Eat the whole run: holding back only the final backtick of "```sta"
    // would still leak the two before it.
    int start = lastBacktick;
    while (start > 0 && s[start - 1] == '`') {
      start--;
    }
    final String run = s.substring(start);
    final bool bareRun = RegExp(r'^`{1,}$').hasMatch(run);
    final bool fenceWord = RegExp(r'^`{3}[A-Za-z]{0,10}$').hasMatch(run);
    if (bareRun || fenceWord) return s.substring(0, start);
  }
  final int lt = s.lastIndexOf('<');
  if (lt >= 0) {
    final String tail = s.substring(lt);
    if (!tail.contains('>') && tail.length <= 12) return s.substring(0, lt);
  }
  return s;
}

/// Converts raw deltas into reader-visible text, holding back anything that is
/// still a candidate marker (a partial fence, an open `<think>` block).
class StreamSanitizer {
  StreamSanitizer();

  final StringBuffer _all = StringBuffer();
  int _emitted = 0;

  /// True once any potential marker character has been seen. Until then the
  /// visible text is exactly the raw text, so deltas can be forwarded without
  /// re-sanitizing the whole buffer (which was O(n²) over a long reply).
  bool _sawMarker = false;

  String _visible() => _trimPartialMarker(
        _stripSegTags(sanitizeProse(_all.toString(), final_: false)),
      );

  /// Appends [delta] and returns only the newly visible text.
  String push(String delta) {
    _all.write(delta);
    if (!_sawMarker && !delta.contains('`') && !delta.contains('<')) {
      // No marker anywhere in the stream so far: sanitize is the identity and
      // nothing is held back, so the delta itself is the newly visible text.
      _emitted += delta.length;
      return delta;
    }
    _sawMarker = true;
    return _emit(_visible());
  }

  /// Called when the stream ends; releases anything held back.
  String flush() => _emit(_stripSegTags(sanitizeProse(_all.toString())));

  String get raw => _all.toString();

  String get visible => _visible();

  String _emit(String visible) {
    if (visible.length <= _emitted) return '';
    final String out = visible.substring(_emitted);
    _emitted = visible.length;
    return out;
  }
}
