import 'dart:convert';

import '../domain/world.dart';
import 'app_runtime.dart';

/// One candidate field repair. [currentValue] and [restoredValue] power the
/// side-by-side diff in the preview UI.
class CardFieldRepairItem {
  const CardFieldRepairItem({
    required this.characterId,
    required this.characterName,
    required this.field,
    required this.currentValue,
    required this.restoredValue,
    required this.defaultSelected,
    required this.userModifiedSuspected,
    required this.reason,
    this.personaId,
    this.personaName = '',
    this.note = '',
    this.targetDescription = '',
  });

  final String characterId;
  final String characterName;

  /// `'personality'`, `'background'` or `'personaDescription'`.
  final String field;
  final String currentValue;
  final String restoredValue;
  final bool defaultSelected;
  final bool userModifiedSuspected;

  /// Machine reason: `importer_excerpt_exact`, `possible_manual_edit`,
  /// `persona_auto_created`, `persona_modified`.
  final String reason;

  /// Target player persona id for `personaDescription` items.
  final String? personaId;
  final String personaName;

  /// Human-readable explanation of what the repair will write/clear.
  final String note;
  final String targetDescription;

  /// Stable identity used by the preview checkbox set.
  String get key => '$field:$characterId:${personaId ?? ''}';
}

/// All scanned candidates plus a pure helper to resolve forced/excluded keys.
class CardFieldRepairPreview {
  const CardFieldRepairPreview({required this.items});

  final List<CardFieldRepairItem> items;

  List<CardFieldRepairItem> selectedItems(
    Set<String> forcedKeys,
    Set<String> excludedKeys,
  ) {
    return items.where((CardFieldRepairItem item) {
      if (excludedKeys.contains(item.key)) return false;
      if (forcedKeys.contains(item.key)) return true;
      return item.defaultSelected;
    }).toList(growable: false);
  }
}

class CardRepairApplyResult {
  const CardRepairApplyResult({
    required this.appliedCount,
    required this.characterCount,
    required this.personaCount,
  });

  final int appliedCount;
  final int characterCount;
  final int personaCount;

  int get count => appliedCount;
  int get total => appliedCount;
}

/// Repairs fields that the legacy card importer polluted:
///
/// - `speechStyle` received `_excerpt(card.personality, 240)` instead of being
///   an optional speech-style supplement; the full `personality` lives in
///   `extra['cardPersonality']` / raw card.
/// - `background` received `_excerpt(card.creatorNotes, 400)` while full
///   `creator_notes` lives in `extra['creatorNotes']`.
/// - The default player Persona created alongside a brand-new import world got
///   `_excerpt(card.description, 120)`. Those candidates are NEVER selected by
///   default (they belong to the player, so the player decides).
///
/// Pure Dart: no Flutter UI imports. Undo snapshots are persisted in
/// `app_meta` through [AppRuntime.settings] under [undoSettingsKey], written in
/// the same SQLite transaction as the repair, so they survive restarts and do
/// not depend on any story branch id.
class CardFieldRepairService {
  CardFieldRepairService(this.runtime);

  final AppRuntime runtime;

  static const String undoSettingsKey = 'card_field_repair.last_undo';

  /// Exact copy of legacy `import_wizard_page.dart` `_excerpt`.
  static String importerExcerpt(String text, int max) {
    final String flat = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (flat.length <= max) return flat;
    return '${flat.substring(0, max)}…';
  }

  static String _flat(String text) => text.trim().replaceAll(RegExp(r'\s+'), ' ');

  static Map<String, Object?> _stringKeyed(Object? value) {
    if (value is! Map) return <String, Object?>{};
    return <String, Object?>{
      for (final MapEntry<Object?, Object?> e in value.entries) e.key.toString(): e.value,
    };
  }

  CardFieldRepairPreview preview({String? worldId, String? characterId}) => CardFieldRepairPreview(
        items: scan(worldId: worldId, characterId: characterId),
      );

  List<CardFieldRepairItem> scan({String? worldId, String? characterId}) {
    final List<Character> characters;
    if (characterId != null && characterId.trim().isNotEmpty) {
      final Character? c = runtime.worlds.characterById(characterId.trim());
      characters = c == null ? const <Character>[] : <Character>[c];
    } else if (worldId != null && worldId.trim().isNotEmpty) {
      characters = runtime.worlds.characters(worldId.trim());
    } else {
      characters = runtime.worlds.allCharacters();
    }

    final List<CardFieldRepairItem> items = <CardFieldRepairItem>[];
    final Set<String> seenPersonas = <String>{};

    for (final Character c in characters) {
      if (c.isNarrator) continue;

      // 1) speechStyle polluted by personality excerpt.
      final String personality = c.cardPersonality;
      final String speech = c.speechStyle;
      if (personality.trim().isNotEmpty && speech.trim().isNotEmpty) {
        final String excerpt = importerExcerpt(personality, 240);
        if (speech == excerpt) {
          items.add(
            CardFieldRepairItem(
              characterId: c.id,
              characterName: c.name,
              field: 'personality',
              currentValue: speech,
              restoredValue: personality,
              defaultSelected: true,
              userModifiedSuspected: false,
              reason: 'importer_excerpt_exact',
              targetDescription: '写入完整 personality 并清空 speechStyle 污染',
              note: '将完整性格写回 personality 字段（同步 cardJson/cardRaw），'
                  '并把被旧导入摘录占用的说话风格 speechStyle 清空为空白。',
            ),
          );
        } else if (_looksDerived(speech, personality, excerpt)) {
          items.add(
            CardFieldRepairItem(
              characterId: c.id,
              characterName: c.name,
              field: 'personality',
              currentValue: speech,
              restoredValue: personality,
              defaultSelected: false,
              userModifiedSuspected: true,
              reason: 'possible_manual_edit',
              targetDescription: '疑似手改：确认后才写入 personality 并清空 speechStyle',
              note: '说话风格与旧性格摘录高度相似但不完全相等，疑似导入后手动修改过。'
                  '默认不勾；手动勾选会把完整性格写回 personality 并清空 speechStyle。',
            ),
          );
        }
      }

      // 2) background polluted by creator_notes excerpt.
      final String creatorNotes = c.creatorNotesText;
      final String background = c.background;
      if (creatorNotes.trim().isNotEmpty && background.trim().isNotEmpty) {
        final String excerpt = importerExcerpt(creatorNotes, 400);
        if (background == excerpt) {
          items.add(
            CardFieldRepairItem(
              characterId: c.id,
              characterName: c.name,
              field: 'background',
              currentValue: background,
              restoredValue: creatorNotes,
              defaultSelected: true,
              userModifiedSuspected: false,
              reason: 'importer_excerpt_exact',
              targetDescription: '写入完整 creator_notes 并清空 background 污染',
              note: '将完整作者说明写回 creator_notes（默认不注入提示词），'
                  '并把被旧导入摘录占用的背景 background 清空为空白。',
            ),
          );
        } else if (_looksDerived(background, creatorNotes, excerpt)) {
          items.add(
            CardFieldRepairItem(
              characterId: c.id,
              characterName: c.name,
              field: 'background',
              currentValue: background,
              restoredValue: creatorNotes,
              defaultSelected: false,
              userModifiedSuspected: true,
              reason: 'possible_manual_edit',
              targetDescription: '疑似手改：确认后才写入 creator_notes 并清空 background',
              note: '背景与作者注释摘录高度相似但不完全相等，疑似手动修改过。'
                  '默认不勾；手动勾选会把完整作者说明写回 creator_notes 并清空 background。',
            ),
          );
        }
      }

      // 3) player Persona description overwritten by card description.
      // Always defaultSelected: false — a persona belongs to the player.
      final String cardDescription = c.cardDescription;
      if (cardDescription.trim().isNotEmpty) {
        final String excerpt120 = importerExcerpt(cardDescription, 120);
        final String flatDescription = _flat(cardDescription);
        for (final Persona p in runtime.worlds.personas(c.worldId)) {
          if (seenPersonas.contains(p.id)) continue;
          final String desc = p.description;
          if (desc.trim().isEmpty) continue;
          final bool exact =
              desc == excerpt120 || desc == flatDescription || desc == cardDescription;
          if (!exact) continue;
          seenPersonas.add(p.id);
          items.add(
            CardFieldRepairItem(
              characterId: c.id,
              characterName: c.name,
              field: 'personaDescription',
              currentValue: desc,
              restoredValue: '',
              defaultSelected: false,
              userModifiedSuspected: false,
              reason: 'persona_auto_created',
              personaId: p.id,
              personaName: p.name,
              targetDescription: '将玩家 Persona「${p.name}」的描述清空为干净模板',
              note: '玩家 Persona「${p.name}」的描述与旧导入写入的角色 description 摘录一致。'
                  '属于玩家身份，默认绝不勾选；只有你手动勾选后才会清空其描述为空白。',
            ),
          );
        }
      }
    }

    return items;
  }

  static bool _looksDerived(
    String current,
    String sourceFull,
    String sourceExcerpt,
  ) {
    final String c = _flat(current).replaceAll('…', '').trim();
    final String s = _flat(sourceFull);
    final String ex = _flat(sourceExcerpt).replaceAll('…', '').trim();
    if (c.isEmpty || s.isEmpty) return false;
    if (c.length >= 8 && s.startsWith(c)) return true;
    if (ex.length >= 8 && c.startsWith(ex)) return true;
    if (s.length >= 8 && c.startsWith(s)) return true;
    if (c.length >= 16 && s.contains(c)) return true;
    if (s.length >= 16 && c.contains(s)) return true;
    if (c.length >= 100 && s.length >= 100 && c.substring(0, 100) == s.substring(0, 100)) {
      return true;
    }
    int common = 0;
    final int maxCmp = c.length < s.length ? c.length : s.length;
    while (common < maxCmp && c.codeUnitAt(common) == s.codeUnitAt(common)) {
      common++;
    }
    if (common >= 20) return true;
    if (common >= 10 && common >= maxCmp * 0.6) return true;
    return false;
  }

  Persona? _resolvePersona(CardFieldRepairItem item) {
    final String? id = item.personaId;
    if (id != null && id.isNotEmpty) {
      return runtime.worlds.personaById(id);
    }
    final Character? c = runtime.worlds.characterById(item.characterId);
    if (c == null) return null;
    for (final Persona p in runtime.worlds.personas(c.worldId)) {
      if (p.description != item.currentValue) continue;
      if (item.personaName.isNotEmpty && p.name != item.personaName) continue;
      return p;
    }
    return null;
  }

  /// Applies all [selected] items atomically in one `db.write` transaction and
  /// stores a persistent undo snapshot of the pre-repair rows inside the same
  /// transaction. Does nothing (and preserves any prior undo snapshot) when
  /// [selected] is empty or resolves to zero live rows.
  CardRepairApplyResult apply(List<CardFieldRepairItem> selected) {
    if (selected.isEmpty) {
      return const CardRepairApplyResult(
        appliedCount: 0,
        characterCount: 0,
        personaCount: 0,
      );
    }

    final Map<String, Character> baseChars = <String, Character>{};
    final Map<String, String> personalityTargets = <String, String>{};
    final Map<String, String> creatorTargets = <String, String>{};
    final Map<String, Persona> personaUpdates = <String, Persona>{};

    for (final CardFieldRepairItem item in selected) {
      if (item.field == 'personality' || item.field == 'background') {
        final Character? c =
            baseChars[item.characterId] ?? runtime.worlds.characterById(item.characterId);
        if (c == null) continue;
        baseChars[c.id] = c;
        if (item.field == 'personality') {
          personalityTargets[c.id] =
              item.restoredValue.isNotEmpty ? item.restoredValue : c.cardPersonality;
        } else {
          creatorTargets[c.id] =
              item.restoredValue.isNotEmpty ? item.restoredValue : c.creatorNotesText;
        }
      } else if (item.field == 'personaDescription') {
        final Persona? p = _resolvePersona(item);
        if (p == null || personaUpdates.containsKey(p.id)) continue;
        personaUpdates[p.id] = Persona.fromRow(
          <String, Object?>{...p.toRow(), 'description': ''},
        );
      }
    }

    final Set<String> touchedCharIds = <String>{...personalityTargets.keys, ...creatorTargets.keys};
    if (touchedCharIds.isEmpty && personaUpdates.isEmpty) {
      return const CardRepairApplyResult(
        appliedCount: 0,
        characterCount: 0,
        personaCount: 0,
      );
    }

    return runtime.db.write<CardRepairApplyResult>(() {
      final List<Map<String, Object?>> charRows = <Map<String, Object?>>[];
      for (final String id in touchedCharIds) {
        final Map<String, Object?>? row = runtime.db.queryOne(
          'SELECT * FROM characters WHERE id = ?',
          <Object?>[id],
        );
        if (row != null) charRows.add(row);
      }
      final List<Map<String, Object?>> personaRows = <Map<String, Object?>>[];
      for (final String id in personaUpdates.keys) {
        final Map<String, Object?>? row = runtime.db.queryOne(
          'SELECT * FROM personas WHERE id = ?',
          <Object?>[id],
        );
        if (row != null) personaRows.add(row);
      }

      final Map<String, Object?> snapshot = <String, Object?>{
        'version': 1,
        'timestamp': DateTime.now().toUtc().toIso8601String(),
        'characters': charRows,
        'personas': personaRows,
        'summary':
            'card field repair: ${touchedCharIds.length} character(s), ${personaUpdates.length} persona(s)',
      };
      runtime.settings.set(undoSettingsKey, jsonEncode(snapshot));

      int updatedCharacters = 0;
      for (final String id in touchedCharIds) {
        final Character? current = runtime.worlds.characterById(id);
        if (current == null) continue;
        final bool restorePersonality = personalityTargets.containsKey(id);
        final bool restoreCreatorNotes = creatorTargets.containsKey(id);
        Character next = current.withTavernCardFields(
          personality: restorePersonality ? personalityTargets[id] : null,
          creatorNotes: restoreCreatorNotes ? creatorTargets[id] : null,
        );
        next = next.copyWith(
          speechStyle: restorePersonality ? '' : next.speechStyle,
          background: restoreCreatorNotes ? '' : next.background,
        );
        runtime.worlds.upsertCharacter(next);
        updatedCharacters++;
      }

      for (final Persona p in personaUpdates.values) {
        runtime.worlds.upsertPersona(p);
      }

      return CardRepairApplyResult(
        appliedCount: personalityTargets.length + creatorTargets.length + personaUpdates.length,
        characterCount: updatedCharacters,
        personaCount: personaUpdates.length,
      );
    });
  }

  bool hasUndo() {
    final String? raw = runtime.settings.get(undoSettingsKey);
    return raw != null && raw.trim().isNotEmpty && latestUndo() != null;
  }

  Map<String, Object?>? latestUndo() {
    final String? raw = runtime.settings.get(undoSettingsKey);
    if (raw == null || raw.trim().isEmpty) return null;
    try {
      final Object? decoded = jsonDecode(raw);
      return decoded is Map ? _stringKeyed(decoded) : null;
    } on FormatException {
      return null;
    }
  }

  /// Restores exact pre-repair character/persona rows from the latest snapshot
  /// in one transaction and consumes the snapshot. Returns `false` when no
  /// usable snapshot exists.
  bool undoLast() {
    final Map<String, Object?>? snapshot = latestUndo();
    if (snapshot == null) {
      if (_hasUndoRaw()) runtime.settings.remove(undoSettingsKey);
      return false;
    }
    return runtime.db.write<bool>(() {
      final Object? chars = snapshot['characters'];
      if (chars is List) {
        for (final Object? row in chars) {
          if (row is Map) {
            runtime.worlds.upsertCharacter(Character.fromRow(_stringKeyed(row)));
          }
        }
      }
      final Object? personas = snapshot['personas'];
      if (personas is List) {
        for (final Object? row in personas) {
          if (row is Map) {
            runtime.worlds.upsertPersona(Persona.fromRow(_stringKeyed(row)));
          }
        }
      }
      runtime.settings.remove(undoSettingsKey);
      return true;
    });
  }

  bool _hasUndoRaw() {
    final String? raw = runtime.settings.get(undoSettingsKey);
    return raw != null && raw.isNotEmpty;
  }
}
