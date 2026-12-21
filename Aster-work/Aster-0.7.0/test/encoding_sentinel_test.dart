// 不变式（源码编码守门）：仓库里每一个 .dart 都必须是严格 UTF-8 且不含替换字符 U+FFFD。
// 这一条专门防「PowerShell 5.1 按 ANSI/CP936 读 UTF-8 再写回」的事故：
// 这种写法会把中文截成问号或替换字符，轻则界面文案乱码，重则字符串没有右引号、整个包编译不过。
// 失败时直接打印出问题文件路径与原因，10 秒内可定位。
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

/// 收集 `lib/` 与 `test/` 下所有 .dart 文件（不含 .dart_tool、生成物）。
List<File> _dartFiles(Directory root) {
  final List<File> files = <File>[];
  for (final String top in <String>['lib', 'test']) {
    final Directory dir = Directory('${root.path}${Platform.pathSeparator}$top');
    expect(dir.existsSync(), isTrue, reason: '测试必须从包根目录运行，找不到 $top/ 就无法做编码守门');
    for (final FileSystemEntity entity in dir.listSync(recursive: true)) {
      if (entity is File && entity.path.endsWith('.dart')) {
        files.add(entity);
      }
    }
  }
  return files;
}

void main() {
  test('lib/ 与 test/ 下所有 .dart 都是严格 UTF-8，且不含 U+FFFD', () {
    final List<File> files = _dartFiles(Directory.current);

    expect(files.length, greaterThan(20),
        reason: '扫描到的 .dart 太少（${files.length} 个），说明目录解析错了，这条守门等于没生效');

    final List<String> problems = <String>[];
    for (final File file in files) {
      final List<int> bytes = file.readAsBytesSync();
      final String name = file.path.replaceAll('\\', '/');

      final String text;
      try {
        text = utf8.decode(bytes, allowMalformed: false);
      } on FormatException catch (error) {
        problems.add('$name → 不是严格 UTF-8：${error.message}');
        continue;
      }

      if (text.contains('\uFFFD')) {
        final int index = text.indexOf('\uFFFD');
        final int line = '\n'.allMatches(text.substring(0, index)).length + 1;
        problems.add('$name → 第 $line 行含 U+FFFD（替换字符），原文字节已丢失');
      }
    }

    expect(
      problems,
      isEmpty,
      reason: '以下文件被非 UTF-8 的写法破坏了（典型原因：PowerShell 的 Get-Content/Set-Content '
          '按 ANSI/CP936 处理中文）。请用 write/edit 工具整份重写，禁止对源码用 PowerShell 文本 cmdlet：\n'
          '${problems.join('\n')}',
    );
  });
}
