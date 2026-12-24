/// SillyTavern (酒馆) regex script JSON parser and mapping-preview model.
///
/// Pure Dart: no Flutter imports. Tolerates partial/foreign JSON (single object,
/// array of scripts, or an object wrapping `regexes`/`scripts`), preserves the
/// original script map in `raw` / `RegexRule.sourceJson`, and expands ST
/// placement codes into executable or save-only [RegexRule] drafts with
/// human-readable preview notes and yellow warnings.
library;

import 'dart:convert';

import '../text/regex_pipeline.dart';

/// SillyTavern official placement constants
/// (`public/scripts/extensions/regex/engine.js` -> `regex_placement`):
///  * `USER_INPUT = 1`    -> user input before sending
///  * `AI_OUTPUT = 2`     -> AI output
///  * `SLASH_COMMAND = 3` -> slash command scripts (no engine here: save-only)
///  * `WORLD_INFO = 5`    -> world info / lorebook content
///  * `REASONING = 6`     -> reasoning / thinking blocks (save-only here)
const int kStPlacementUserInput = 1;
const int kStPlacementAiOutput = 2;
const int kStPlacementSlashCommand = 3;
const int kStPlacementWorldInfo = 5;
const int kStPlacementReasoning = 6;

/// One parsed SillyTavern regex script (one entry of ST's `regex` settings list).
class TavernRegexScript {
  TavernRegexScript({
    required this.sourceId,
    required this.scriptName,
    required this.findRegex,
    required this.replaceString,
    required this.rawPlacement,
    required this.placements,
    required this.promptOnly,
    required this.markdownOnly,
    required this.minDepth,
    required this.maxDepth,
    required this.runOnEdit,
    required this.substituteRegex,
    required this.disabled,
    required Map<String, Object?> raw,
  }) : raw = _deepCopyMap(raw);

  final String? sourceId;
  final String scriptName;

  /// Original `findRegex`, often `/pattern/flags` (kept verbatim on RegexRule).
  final String findRegex;
  final String replaceString;

  /// Raw `placement` value from JSON (`List`, `int`, or other), unmodified.
  final Object? rawPlacement;

  /// Normalized integer placement codes (deduplicated, original order).
  final List<int> placements;
  final bool promptOnly;
  final bool markdownOnly;
  final int? minDepth;
  final int? maxDepth;
  final bool runOnEdit;

  /// 0 = none, 1 = raw macro substitute, 2 = substitute-then-match (downgraded
  /// to 1 at execution time; original value 2 is preserved on the rule).
  final int substituteRegex;
  final bool disabled;

  /// Complete deep copy of the original script JSON object.
  final Map<String, Object?> raw;

  bool get enabled => !disabled;

  static TavernRegexScript fromJson(Map<String, Object?> json) {
    final Object? rawFind = json['findRegex'];
    final String findRegex = rawFind is String ? rawFind : (rawFind?.toString() ?? '');
    final Object? rawReplace = json['replaceString'];
    final String replaceString = rawReplace is String ? rawReplace : (rawReplace?.toString() ?? '');
    final Object? nameValue = json['scriptName'] ?? json['name'];
    final String scriptName = nameValue is String && nameValue.trim().isNotEmpty
        ? nameValue.trim()
        : (findRegex.trim().isEmpty ? 'Unnamed regex' : findRegex.trim());

    final Object? rawPlacement = json['placement'];
    final List<int> placements = _normalizePlacements(rawPlacement);

    return TavernRegexScript(
      sourceId: json['id']?.toString(),
      scriptName: scriptName,
      findRegex: findRegex,
      replaceString: replaceString,
      rawPlacement: rawPlacement,
      placements: placements,
      promptOnly: _boolOf(json['promptOnly'], false),
      markdownOnly: _boolOf(json['markdownOnly'], false),
      minDepth: _intOrNull(json['minDepth']),
      maxDepth: _intOrNull(json['maxDepth']),
      runOnEdit: _boolOf(json['runOnEdit'], false),
      substituteRegex: _substituteOf(json['substituteRegex']),
      disabled: _boolOf(json['disabled'], false),
      raw: json,
    );
  }

  /// Expands this script into one preview/rule candidate per placement entry.
  ///
  /// When `placement` contains multiple codes (e.g. `[1, 2]`) and is not
  /// collapsed by save-only placement, multiple independent [RegexRule] drafts
  /// are produced with ids `${baseId}_p$placementCode` so each target can be
  /// enabled, ordered and tested separately.
  List<TavernRegexRuleCandidate> candidates({
    String? storyId,
    String baseId = 'st',
    int baseOrder = 0,
  }) {
    final ParsedRegexPattern parsed =
        RegexPipeline.parsePattern(findRegex, defaultCaseSensitive: false);
    final List<String> scriptWarnings = <String>[];
    for (final String f in parsed.unknownFlags) {
      if (f == 'u') {
        scriptWarnings.add('flag u 非 g/i/m/s，已忽略并继续（Dart Unicode 默认）');
      } else {
        scriptWarnings.add('未知 flag $f 非 g/i/m/s，已忽略并继续');
      }
    }
    if (findRegex.trim().isEmpty) {
      scriptWarnings.add('findRegex 为空，导入后不会命中任何文本');
    } else {
      final String? invalid = const RegexPipeline().validatePattern(findRegex);
      if (invalid != null) {
        scriptWarnings.add('静态检查提示（仍可在隔离试跑中验证）：$invalid');
      }
    }
    if (substituteRegex == 2) {
      scriptWarnings.add('substituteRegex=2：降级为 1（替换后匹配）执行');
    }
    if (promptOnly) {
      scriptWarnings.add('promptOnly：只改模型 Prompt 副本，不修改数据库原文，也不进显示层');
    }

    final List<int> codes = placements.isEmpty ? const <int>[-1] : placements;
    final int total = codes.length;
    final List<TavernRegexRuleCandidate> out = <TavernRegexRuleCandidate>[];

    for (int i = 0; i < codes.length; i++) {
      final int code = codes[i];
      final String placementLabel =
          code < 0 ? _describeRawPlacement() : '$code (${_stPlacementName(code)})';

      final _PlacementMapping m = _mapPlacement(code);
      final List<String> warnings = <String>[...scriptWarnings, ...m.extraWarnings];
      final bool saveOnly = m.targetLabel == 'save_only';

      final Map<String, Object?> sourceJson = <String, Object?>{
        ...raw,
        'markdownOnly': markdownOnly,
        if (sourceId != null) 'sourceScriptId': sourceId,
      };

      final RegexRule rule = RegexRule(
        id: codes.length == 1 && code < 0 ? '${baseId}_pdefault' : '${baseId}_p$code',
        name: total > 1 ? '$scriptName [$placementLabel]' : scriptName,
        pattern: findRegex,
        replacement: replaceString,
        stage: m.stage,
        enabled: enabled,
        order: baseOrder + i * 10,
        caseSensitive: parsed.caseSensitive,
        storyId: storyId,
        placement: m.placement,
        promptOnly: promptOnly,
        displayOnly: saveOnly ? false : m.displayOnly,
        minDepth: minDepth,
        maxDepth: maxDepth,
        runOnEdit: runOnEdit,
        substituteRegex: substituteRegex,
        sourceJson: sourceJson,
      );

      out.add(TavernRegexRuleCandidate(
        script: this,
        rule: rule,
        placementLabel: placementLabel,
        placementCode: code < 0 ? null : code,
        targetLabel: m.targetLabel,
        targetDescription: m.description,
        warnings: warnings,
        splitCount: total,
        splitNote: total > 1,
      ));
    }
    return out;
  }

  static bool isSaveOnlyTarget(String label) => label == 'save_only';

  _PlacementMapping _mapPlacement(int code) {
    switch (code) {
      case kStPlacementSlashCommand:
        return const _PlacementMapping(
          placement: 'slashCommand',
          stage: RegexStage.output,
          targetLabel: 'save_only',
          description: '不支持执行、仅保存（当前版本无斜杠命令脚本引擎）',
          displayOnly: false,
          extraWarnings: <String>[
            '斜杠命令 placement(3)：不支持执行、仅保存（当前版本无斜杠命令脚本引擎）',
          ],
        );
      case kStPlacementReasoning:
        return const _PlacementMapping(
          placement: 'reasoning',
          stage: RegexStage.output,
          targetLabel: 'save_only',
          description: '不支持执行、仅保存（未接入推理思考 reasoning 执行环境）',
          displayOnly: false,
          extraWarnings: <String>[
            '推理思考 placement(6)：不支持执行、仅保存（未接入 reasoning 执行环境）',
          ],
        );
      case kStPlacementUserInput when promptOnly:
        return const _PlacementMapping(
          placement: 'prompt',
          stage: RegexStage.prompt,
          targetLabel: 'prompt',
          description: '只改 Prompt（promptOnly 强制作用于模型输入副本，不改玩家输入原文）',
          displayOnly: false,
          extraWarnings: <String>[],
        );
      case kStPlacementUserInput when markdownOnly:
        return const _PlacementMapping(
          placement: 'display',
          stage: RegexStage.display,
          targetLabel: 'display',
          description: '只改屏幕显示（markdownOnly，不修改数据库正文 / Prompt）',
          displayOnly: true,
          extraWarnings: <String>['markdownOnly：只改屏幕显示，不改数据库原文'],
        );
      case kStPlacementUserInput:
        return const _PlacementMapping(
          placement: 'userInput',
          stage: RegexStage.input,
          targetLabel: 'input',
          description: '玩家输入发送前处理（进入模型前替换）',
          displayOnly: false,
          extraWarnings: <String>[],
        );
      case kStPlacementAiOutput when markdownOnly && !promptOnly:
        return const _PlacementMapping(
          placement: 'display',
          stage: RegexStage.display,
          targetLabel: 'display',
          description: '只改屏幕显示（markdownOnly，不修改 Prompt / 数据库正文）',
          displayOnly: true,
          extraWarnings: <String>['markdownOnly：只改屏幕显示，不改 Prompt 或数据库原文'],
        );
      case kStPlacementAiOutput:
        return _PlacementMapping(
          placement: 'prompt',
          stage: RegexStage.prompt,
          targetLabel: 'prompt',
          description: promptOnly ? '只改 Prompt，不改数据库原文' : '作用于 Prompt 的 AI 输出段（默认目标 prompt）',
          displayOnly: false,
          extraWarnings: const <String>[],
        );
      case kStPlacementWorldInfo when promptOnly:
        return const _PlacementMapping(
          placement: 'prompt',
          stage: RegexStage.prompt,
          targetLabel: 'prompt',
          description: 'promptOnly：只改模型 Prompt 副本（含世界书注入文本）',
          displayOnly: false,
          extraWarnings: <String>[],
        );
      case kStPlacementWorldInfo:
        return const _PlacementMapping(
          placement: 'worldInfo',
          stage: RegexStage.worldInfo,
          targetLabel: 'worldInfo',
          description: '在世界书内容注入提示词前套用',
          displayOnly: false,
          extraWarnings: <String>[],
        );
      default:
        return _PlacementMapping(
          placement: 'saveOnly',
          stage: RegexStage.output,
          targetLabel: 'save_only',
          description:
              code < 0 ? '未指定有效 placement：仅保存不执行（可在编辑页手动改作用目标）' : '未知 placement($code)：仅保存不执行',
          displayOnly: false,
          extraWarnings: <String>[
            code < 0 ? '缺少有效 placement：默认仅保存不执行，避免误改正文' : '未知 placement($code)：仅保存不执行',
          ],
        );
    }
  }

  String _describeRawPlacement() {
    if (rawPlacement == null) return '未指定';
    return rawPlacement.toString();
  }

  /// Convenience draft list without preview wrapper.
  List<RegexRule> toRuleDrafts({
    String? storyId,
    String baseId = 'st',
    int baseOrder = 0,
  }) =>
      candidates(storyId: storyId, baseId: baseId, baseOrder: baseOrder)
          .map((TavernRegexRuleCandidate c) => c.rule)
          .toList(growable: false);
}

/// One row in the import preview dialog plus the ready-to-save [RegexRule].
class TavernRegexRuleCandidate {
  const TavernRegexRuleCandidate({
    required this.script,
    required this.rule,
    required this.placementLabel,
    required this.placementCode,
    required this.targetLabel,
    required this.targetDescription,
    required this.warnings,
    required this.splitCount,
    required this.splitNote,
  });

  final TavernRegexScript script;

  /// Draft rule (with unique candidate id). UI reassigns `storyId` according to
  /// the user's scope choice before calling `RegexDao.upsert`.
  final RegexRule rule;

  /// Human-readable original placement (e.g. `2 (AI_OUTPUT)` or `[1, 2]`).
  final String placementLabel;
  final int? placementCode;

  /// `prompt` / `display` / `input` / `worldInfo` / `save_only`.
  final String targetLabel;
  final String targetDescription;

  /// Non-fatal yellow warnings (save-only, unknown flags, substituteRegex=2...).
  final List<String> warnings;

  /// Number of rules this script expands into.
  final int splitCount;
  final bool splitNote;
}

/// Parses a SillyTavern regex JSON string into scripts.
///
/// Accepts a single JSON object, an array of script objects, or an object with
/// a `regexes`/`scripts` array. Never throws on malformed JSON: returns `[]`
/// and appends a human-readable note to [warnings]. Non-object array entries
/// are skipped and reported in [warnings].
List<TavernRegexScript> parseTavernRegexScripts(
  String jsonText, {
  List<String>? warnings,
}) {
  Object? decoded;
  try {
    decoded = jsonDecode(jsonText);
  } on FormatException catch (e) {
    warnings?.add('JSON 解析失败：${e.message}');
    return const <TavernRegexScript>[];
  }
  return parseTavernRegexScriptObjects(decoded, warnings: warnings);
}

/// Same as [parseTavernRegexScripts] for callers that already ran `jsonDecode`.
List<TavernRegexScript> parseTavernRegexScriptObjects(
  Object? decoded, {
  List<String>? warnings,
}) {
  List<Object?> entries;
  if (decoded is List) {
    entries = decoded;
  } else if (decoded is Map) {
    final Object? inner = decoded['regexes'] ?? decoded['scripts'];
    if (inner is List) {
      entries = inner;
    } else {
      entries = <Object?>[decoded];
    }
  } else {
    warnings?.add('JSON 结构不符：需要脚本对象、脚本数组，或包含 regexes/scripts 数组的对象');
    return const <TavernRegexScript>[];
  }

  final List<TavernRegexScript> out = <TavernRegexScript>[];
  for (int i = 0; i < entries.length; i++) {
    final Object? entry = entries[i];
    if (entry is! Map) {
      warnings?.add('第 ${i + 1} 项不是 JSON 对象，已跳过');
      continue;
    }
    final Map<String, Object?> map = entry.map(
      (Object? k, Object? v) => MapEntry<String, Object?>('$k', v),
    );
    out.add(TavernRegexScript.fromJson(map));
  }
  return out;
}

/// Flattens scripts into uniquely-identified rule candidates for preview UI.
List<TavernRegexRuleCandidate> previewTavernRegexImport(
  List<TavernRegexScript> scripts, {
  String? storyId,
  String idPrefix = 'st',
  int baseOrder = 0,
}) {
  final List<TavernRegexRuleCandidate> out = <TavernRegexRuleCandidate>[];
  int order = baseOrder;
  for (int s = 0; s < scripts.length; s++) {
    final TavernRegexScript script = scripts[s];
    final String rawId = (script.sourceId ?? '').trim();
    final String safeId = rawId.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');
    final String baseId = '${idPrefix}_${s}_${safeId.isEmpty ? 'script' : safeId}';
    final List<TavernRegexRuleCandidate> batch = script.candidates(
      storyId: storyId,
      baseId: baseId,
      baseOrder: order,
    );
    order += (batch.isEmpty ? 1 : batch.length) * 10;
    out.addAll(batch);
  }
  return out;
}

class _PlacementMapping {
  const _PlacementMapping({
    required this.placement,
    required this.stage,
    required this.targetLabel,
    required this.description,
    required this.displayOnly,
    required this.extraWarnings,
  });

  final String placement;
  final RegexStage stage;
  final String targetLabel;
  final String description;
  final bool displayOnly;
  final List<String> extraWarnings;
}

String _stPlacementName(int code) {
  switch (code) {
    case kStPlacementUserInput:
      return 'USER_INPUT';
    case kStPlacementAiOutput:
      return 'AI_OUTPUT';
    case kStPlacementSlashCommand:
      return 'SLASH_COMMAND';
    case kStPlacementWorldInfo:
      return 'WORLD_INFO';
    case kStPlacementReasoning:
      return 'REASONING';
    default:
      return 'UNKNOWN';
  }
}

List<int> _normalizePlacements(Object? raw) {
  final List<int> out = <int>[];
  void add(Object? v) {
    final int? n = _intOrNull(v);
    if (n != null && !out.contains(n)) out.add(n);
  }

  if (raw is List) {
    for (final Object? e in raw) {
      add(e);
    }
  } else {
    add(raw);
  }
  return List<int>.unmodifiable(out);
}

int? _intOrNull(Object? v) {
  if (v == null) return null;
  if (v is bool) return v ? 1 : 0;
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) {
    final String s = v.trim();
    if (s.isEmpty) return null;
    return int.tryParse(s);
  }
  return null;
}

int _substituteOf(Object? v) {
  final int? n = _intOrNull(v);
  if (n == 1 || n == 2) return n!;
  return 0;
}

bool _boolOf(Object? v, bool fallback) {
  if (v is bool) return v;
  if (v is num) return v != 0;
  if (v is String) {
    final String s = v.trim().toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return fallback;
}

Map<String, Object?> _deepCopyMap(Map<String, Object?> raw) {
  final Object? copied = jsonDecode(jsonEncode(raw));
  return (copied as Map<Object?, Object?>).map(
    (Object? k, Object? v) => MapEntry<String, Object?>('$k', v),
  );
}
