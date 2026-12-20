// 保护不变式：备份文件是"密码学密封"的——同一密码必须能还原原始字节，错误密码
// 或任何一个被改动的字节都必须失败（AEAD 认证），且相同明文两次加密不得产生相同
// 密文（随机 salt/nonce），否则离线破解与重放都会变成可能。
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import 'package:aster_rp/core/clock.dart';
import 'package:aster_rp/core/failures.dart';
import 'package:aster_rp/core/persistence/database.dart';
import 'package:aster_rp/core/services/app_runtime.dart';
import 'package:aster_rp/core/services/backup_codec.dart';
import 'package:aster_rp/core/services/backup_service.dart';
import 'package:aster_rp/data/secrets.dart';

final DateTime t0 = DateTime.utc(2026, 1, 1, 12);
const String password = 'correct-horse-battery';
const int fastIterations = 4000; // 只测试协议正确性，PBKDF2 成本由 BackupCodec 的常量覆盖

void main() {
  late AppDatabase db;
  late AppRuntime rt;
  late BackupService service;

  setUp(() {
    db = AppDatabase.inMemory();
    rt = AppRuntime.fromDatabase(
      db,
      clock: FixedClock(t0),
      secrets: MemorySecretStore(),
      newId: () => 'id',
    );
    service = BackupService(rt);
  });

  tearDown(() async {
    await rt.close();
  });

  Uint8List plainOf(String text) => Uint8List.fromList(utf8.encode(text));

  test('加密再解密得到完全相同的字节', () {
    final Uint8List plain = plainOf('{"stories":[{"title":"第三个雨夜"}]}');
    final Uint8List sealed =
        service.encryptBytes(plain, password, iterations: fastIterations);
    final Uint8List opened = service.decryptBytes(sealed, password);
    expect(opened, orderedEquals(plain), reason: '备份往返必须逐字节一致，否则恢复会丢数据');
  });

  test('空明文也能往返（边界长度）', () {
    final Uint8List plain = Uint8List(0);
    final Uint8List sealed =
        service.encryptBytes(plain, password, iterations: fastIterations);
    expect(service.decryptBytes(sealed, password), isEmpty,
        reason: '空内容不应被特殊处理成错误');
  });

  test('错误密码抛 unauthorized', () {
    final Uint8List sealed =
        service.encryptBytes(plainOf('秘密'), password, iterations: fastIterations);
    expect(
      () => service.decryptBytes(sealed, 'wrong-password-123'),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.unauthorized)),
      reason: '错密码必须被 GCM 认证拒绝，且归类为 unauthorized（不是 malformed）',
    );
  });

  test('密文被翻转一个字节后解密失败（防篡改）', () {
    final Uint8List sealed =
        service.encryptBytes(plainOf('一段不能被悄悄改动的正文'), password, iterations: fastIterations);
    final Uint8List tampered = Uint8List.fromList(sealed);
    // 头部之后是密文区，取最后一个字节（属于 GCM tag），翻转必然破坏认证。
    tampered[tampered.length - 1] ^= 0x01;
    expect(
      () => service.decryptBytes(tampered, password),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.unauthorized)),
      reason: 'AEAD 必须拒绝被改动的密文，否则攻击者可以定点修改存档',
    );
  });

  test('密文中间任意一个字节被改也失败', () {
    final Uint8List sealed =
        service.encryptBytes(plainOf('abcdefghijklmnop'), password, iterations: fastIterations);
    for (final int index in <int>[4, 9, 20, sealed.length - 17]) {
      final Uint8List tampered = Uint8List.fromList(sealed);
      tampered[index] ^= 0xFF;
      expect(
        () => service.decryptBytes(tampered, password),
        throwsA(isA<AppException>()),
        reason: '偏移 $index 处的篡改也必须被检测到',
      );
    }
  });

  test('同一明文两次加密产生不同密文（随机 salt/nonce）', () {
    final Uint8List plain = plainOf('同一份存档');
    final Uint8List a = service.encryptBytes(plain, password, iterations: fastIterations);
    final Uint8List b = service.encryptBytes(plain, password, iterations: fastIterations);
    expect(a, isNot(orderedEquals(b)),
        reason: '若两次密文相同，说明 salt/nonce 固定，密文可被离线对比识别');
    expect(service.decryptBytes(a, password), orderedEquals(plain),
        reason: 'a 仍然必须能解开');
    expect(service.decryptBytes(b, password), orderedEquals(plain),
        reason: 'b 仍然必须能解开');
  });

  test('长度不足或 magic 不符时按 malformed 拒绝，而不是崩溃', () {
    expect(
      () => service.decryptBytes(Uint8List.fromList(<int>[1, 2, 3]), password),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.malformed)),
      reason: '截断文件必须给出可读的"文件已损坏"',
    );
    final Uint8List notBackup = Uint8List(64)..fillRange(0, 64, 0x41);
    expect(
      () => service.decryptBytes(notBackup, password),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.malformed)),
      reason: 'magic 不是 ASTB 的文件不能被当作备份解析',
    );
  });

  test('BackupCodec 对过短密码给出 badRequest（用户可读的失败）', () {
    expect(
      () => BackupCodec.encrypt(plainOf('x'), '123'),
      throwsA(isA<AppException>()
          .having((AppException e) => e.kind, 'kind', FailureKind.badRequest)),
      reason: '备份密码太短必须在使用前被拒绝，而不是加密完再报错',
    );
  });

  test('BackupCodec 加密的 JSON 能被解密并还原字段', () {
    final Uint8List sealed = BackupCodec.encrypt(
      plainOf('{"schemaVersion":1,"stories":[]}'),
      password,
      iterations: fastIterations,
    );
    final Map<String, Object?> restored =
        BackupCodec.decryptJson(sealed, password);
    expect(restored['schemaVersion'], 1, reason: '备份 JSON 的字段必须原样还原');
    expect(restored['stories'], isEmpty, reason: '列表内容同样必须原样还原');
  });
}
