/// Canonical prompt rendering of a world's cast and world outline.
///
/// Both the context compiler and the outline drafting helpers read character
/// facts through this file, so a card imported from SillyTavern (description,
/// scenario, system prompt, speech samples, importance, aliases) reaches every
/// prompt in the same shape instead of drifting between features.
import '../domain/world.dart';

class CastDossier {
  const CastDossier._();

  static const int fieldLimit = 260;
  static const int exampleLimit = 160;
  static const int maxExamples = 2;
  static const int worldOutlineLimit = 1800;

  static String clip(String text, [int max = fieldLimit]) {
    final String flat = text.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (flat.length <= max) return flat;
    return '${flat.substring(0, max)}…';
  }

  /// Core cast first; ties fall back to the author's sort order.
  static List<Character> ranked(List<Character> cast) {
    final List<Character> list =
        cast.where((Character c) => !c.isNarrator).toList(growable: true);
    list.sort((Character a, Character b) {
      final int byImportance = b.importance.compareTo(a.importance);
      if (byImportance != 0) return byImportance;
      final int byOrder = a.sortOrder.compareTo(b.sortOrder);
      return byOrder != 0 ? byOrder : a.name.compareTo(b.name);
    });
    return list;
  }

  static String importanceTier(int importance) {
    if (importance >= 5) return '核心角色';
    if (importance >= 4) return '重要角色';
    if (importance >= 3) return '常驻角色';
    if (importance >= 2) return '配角';
    return '客串';
  }

  static String _extraText(Character c, String key) {
    final Object? value = c.extra[key];
    return value is String ? value.trim() : '';
  }

  static String compact(Character c) {
    final StringBuffer b = StringBuffer();
    b.write('- ${c.name}');
    if (c.aliases.isNotEmpty) {
      b.write('（别名：${c.aliases.map((String e) => e.trim()).where((String e) => e.isNotEmpty).join('、')}）');
    }
    if (c.role.isNotEmpty) b.write('｜身份：${clip(c.role, 80)}');
    b.write('｜重要度：${c.importance}/5（${importanceTier(c.importance)}）');
    if (c.persona.trim().isNotEmpty) b.write('｜人设：${clip(c.persona)}');
    if (c.appearance.trim().isNotEmpty) b.write('｜外貌：${clip(c.appearance, 160)}');
    if (c.speechStyle.trim().isNotEmpty) b.write('｜说话方式：${clip(c.speechStyle, 160)}');
    if (c.goals.isNotEmpty) {
      b.write('｜目标：${clip(c.goals.join('；'), 160)}');
    }
    if (c.forbidden.isNotEmpty) {
      b.write('｜禁区：${clip(c.forbidden.join('；'), 160)}');
    }
    return b.toString();
  }

  static String full(Character c, {bool withExamples = true}) {
    final StringBuffer b = StringBuffer();
    b.writeln('- ${c.name}'
        '${c.aliases.isEmpty ? '' : '（别名：${c.aliases.join('、')}）'}'
        '｜${c.role.isEmpty ? '身份未注明' : clip(c.role, 100)}'
        '｜重要度 ${c.importance}/5（${importanceTier(c.importance)}）');
    void field(String label, String value, [int limit = fieldLimit]) {
      final String text = clip(value, limit);
      if (text.isNotEmpty) b.writeln('  $label：$text');
    }

    field('人设', c.persona);
    field('外貌', c.appearance, 220);
    field('背景', c.background, 280);
    if (c.goals.isNotEmpty) field('目标', c.goals.join('；'), 240);
    if (c.forbidden.isNotEmpty) field('行为禁区', c.forbidden.join('；'), 240);
    field('说话方式', c.speechStyle, 220);
    final String personality = _extraText(c, 'cardPersonality');
    if (personality.isNotEmpty &&
        clip(personality, 200) != clip(c.speechStyle, 220)) {
      field('性格', personality, 200);
    }
    field('场景设定', _extraText(c, 'scenario'), 220);
    final String directive = _extraText(c, 'systemPrompt');
    if (directive.isNotEmpty) field('角色卡系统指令', directive, 260);
    if (withExamples && c.speechExamples.isNotEmpty) {
      b.writeln('  台词样本（必须保持相同口吻与用词习惯）：');
      int count = 0;
      for (final String raw in c.speechExamples) {
        final String text = clip(raw, exampleLimit);
        if (text.isEmpty) continue;
        b.writeln('    · $text');
        count += 1;
        if (count >= maxExamples) break;
      }
    }
    return b.toString().trimRight();
  }
}
