// 不变式（本地化收尾）：
// 1. 中英文表键集合完全一致，新增功能的文案两边都有；
// 2. 不再残留 `鈫?` / `鈥?` 之类乱码或 U+FFFD；
// 3. 英文表里不残留中文（`image.busy` 这类历史问题必须修掉）；
// 4. 代码中引用的 UI 键都能在表里找到，避免界面直接显示 key。
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const String _path = 'lib/l10n/strings.dart';

Map<String, String> _map(String segment) {
  final Map<String, String> out = <String, String>{};
  final RegExp single = RegExp(r"'([A-Za-z0-9_.]+)':\s*'((?:[^'\\]|\\.)*)'");
  final RegExp doubleQuoted =
      RegExp("'([A-Za-z0-9_.]+)':\\s*\"((?:[^\"\\\\]|\\\\.)*)\"");
  for (final RegExp re in <RegExp>[single, doubleQuoted]) {
    for (final RegExpMatch m in re.allMatches(segment)) {
      out[m.group(1)!] = m.group(2)!;
    }
  }
  return out;
}

void main() {
  test('中英文键集合一致，且没有乱码 / 英文表残留中文', () {
    final String source = File(_path).readAsStringSync(encoding: utf8);
    final int split = source.indexOf('static const AppStrings en');
    expect(split, greaterThan(0));
    final Map<String, String> zh = _map(source.substring(0, split));
    final Map<String, String> en = _map(source.substring(split));
    expect(zh.length, greaterThan(300));
    expect(en.length, zh.length, reason: '任何新增文案都必须同时补齐两种语言');

    final Set<String> zhOnly = zh.keys.toSet().difference(en.keys.toSet());
    final Set<String> enOnly = en.keys.toSet().difference(zh.keys.toSet());
    expect(zhOnly, isEmpty, reason: '英文缺少：${zhOnly.take(10).join(', ')}');
    expect(enOnly, isEmpty, reason: '中文缺少：${enOnly.take(10).join(', ')}');

    for (final MapEntry<String, String> entry in <String, String>{...zh, ...en}.entries) {
      expect(entry.value.contains('鈫'), isFalse, reason: '${entry.key} 有乱码');
      expect(entry.value.contains('鈥'), isFalse, reason: '${entry.key} 有乱码');
      expect(entry.value.contains('\uFFFD'), isFalse, reason: '${entry.key} 有替换字符');
    }
    for (final MapEntry<String, String> entry in en.entries) {
      expect(
        RegExp(r'[\u4e00-\u9fff]').hasMatch(entry.value),
        isFalse,
        reason: '英文表 ${entry.key} 仍含中文：${entry.value}',
      );
    }

    // The keys introduced by this change must exist in both languages.
    for (final String key in <String>[
      'privacy.imageInput',
      'image.finalPrompt',
      'image.mode.img2img',
      'image.mode.characterRef',
      'world.tab.stories',
      'plugin.title',
      'card.sharedMemory',
      'experts.memory.inheritShared',
      'art.download',
      'settings.backupIncludeImages',
    ]) {
      expect(zh.containsKey(key), isTrue, reason: '中文缺 $key');
      expect(en.containsKey(key), isTrue, reason: '英文缺 $key');
    }
  });

  test('代码里引用的 UI 键都存在于语言表', () {
    final String source = File(_path).readAsStringSync(encoding: utf8);
    final int split = source.indexOf('static const AppStrings en');
    final Set<String> keys = <String>{
      ..._map(source.substring(0, split)).keys,
      ..._map(source.substring(split)).keys,
    };
    final Set<String> used = <String>{};
    final RegExp bracket = RegExp(r"\[\s*'((?:art|image|card|plugin|home|world|settings|experts|common|backup|story|privacy|play|import)\.[A-Za-z0-9_.]+)'\s*\]");
    final RegExp tCall = RegExp(r"s\.t\(\s*'((?:art|image|card|plugin|home|world|settings|experts|common|backup|story|privacy|play|import)\.[A-Za-z0-9_.]+)'");
    for (final FileSystemEntity entity in Directory('lib').listSync(recursive: true)) {
      if (entity is! File || !entity.path.endsWith('.dart')) continue;
      if (entity.path.endsWith('l10n/strings.dart')) continue;
      final String text = entity.readAsStringSync(encoding: utf8);
      for (final RegExpMatch m in bracket.allMatches(text)) {
        used.add(m.group(1)!);
      }
      for (final RegExpMatch m in tCall.allMatches(text)) {
        used.add(m.group(1)!);
      }
    }
    final Set<String> missing = used.difference(keys);
    missing.remove('plugin.json'); // a file name, not a locale key
    expect(missing, isEmpty, reason: '这些键会直接显示为 key：${missing.take(20).join(', ')}');
  });
}
