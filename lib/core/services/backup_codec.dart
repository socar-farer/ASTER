import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:pointycastle/export.dart';

import '../failures.dart';

/// Password-based envelope for story backups.
///
/// Container layout (all integers big-endian):
///
/// ```
/// magic 'ASTB' (4) | version (1) | pbkdf2 iterations (4)
/// salt (16) | nonce (12) | AES-256-GCM ciphertext + tag
/// ```
///
/// Version 2 authenticates the 9-byte header as GCM AAD, so a tampered version
/// or iteration count fails the tag check outright instead of merely deriving a
/// wrong key. Version 1 containers (empty AAD) are still accepted for reading,
/// so older backups keep restoring; new backups are always written as v2.
/// Splitting this out of [BackupService] keeps it pure testable Dart with no
/// database or paths involved.
class BackupCodec {
  const BackupCodec._();

  static const List<int> magic = <int>[0x41, 0x53, 0x54, 0x42]; // 'ASTB'
  static const int formatVersion = 2;
  static const int defaultIterations = 150000;
  static const int minPasswordLength = 8;

  /// Rejects short passwords before any key derivation happens.
  static void assertPassword(String password) {
    if (password.length < minPasswordLength) {
      throw AppException(
        FailureKind.badRequest,
        '备份密码至少 $minPasswordLength 位',
      );
    }
  }

  static Uint8List encrypt(
    Uint8List plain,
    String password, {
    int iterations = defaultIterations,
    Random? random,
  }) {
    assertPassword(password);
    final Random rng = random ?? Random.secure();
    final Uint8List salt = _randomBytes(rng, 16);
    final Uint8List nonce = _randomBytes(rng, 12);
    final Uint8List key = _deriveKey(password, salt, iterations);
    try {
      final BytesBuilder out = BytesBuilder();
      out.add(magic);
      final ByteData header = ByteData(5);
      header.setUint8(0, formatVersion);
      header.setUint32(1, iterations, Endian.big);
      out.add(header.buffer.asUint8List());
      // v2: the header itself is authenticated as AAD.
      final Uint8List aad = out.toBytes();
      final GCMBlockCipher gcm = GCMBlockCipher(AESEngine())
        ..init(true, AEADParameters(KeyParameter(key), 128, nonce, aad));
      final Uint8List cipher = gcm.process(plain);

      out.add(salt);
      out.add(nonce);
      out.add(cipher);
      return out.toBytes();
    } finally {
      _wipe(key);
    }
  }

  static Uint8List decrypt(Uint8List bytes, String password) {
    final int headerEnd = magic.length + 5;
    if (bytes.length < headerEnd + 16 + 12 + 16) {
      throw AppException(FailureKind.malformed, '备份文件已损坏（长度不足）');
    }
    for (int i = 0; i < magic.length; i++) {
      if (bytes[i] != magic[i]) {
        throw AppException(FailureKind.malformed, '这不是 Aster 的备份文件');
      }
    }
    final ByteData header = ByteData.sublistView(bytes, magic.length, headerEnd);
    final int version = header.getUint8(0);
    if (version != 1 && version != formatVersion) {
      throw AppException(FailureKind.malformed, '备份格式版本 $version 不受支持');
    }
    final int iterations = header.getUint32(1, Endian.big);
    if (iterations <= 0 || iterations > 5000000) {
      throw AppException(FailureKind.malformed, '备份头部的迭代次数不合理');
    }
    final int saltEnd = headerEnd + 16;
    final int nonceEnd = saltEnd + 12;
    final Uint8List salt = Uint8List.sublistView(bytes, headerEnd, saltEnd);
    final Uint8List nonce = Uint8List.sublistView(bytes, saltEnd, nonceEnd);
    final Uint8List cipher = Uint8List.sublistView(bytes, nonceEnd);

    final Uint8List key = _deriveKey(password, salt, iterations);
    try {
      // v1 legacy containers used an empty AAD; v2 authenticates the header.
      final Uint8List aad =
          version >= 2 ? Uint8List.sublistView(bytes, 0, headerEnd) : Uint8List(0);
      final GCMBlockCipher gcm = GCMBlockCipher(AESEngine())
        ..init(false, AEADParameters(KeyParameter(key), 128, nonce, aad));
      return gcm.process(cipher);
    } on InvalidCipherTextException {
      throw AppException(FailureKind.unauthorized, '密码错误，或备份已损坏');
    } finally {
      _wipe(key);
    }
  }

  static Map<String, Object?> decryptJson(Uint8List bytes, String password) {
    final Uint8List plain = decrypt(bytes, password);
    final Object? decoded = jsonDecode(utf8.decode(plain));
    if (decoded is! Map<String, Object?>) {
      throw AppException(FailureKind.malformed, '备份内容不是合法的 JSON 对象');
    }
    return decoded;
  }

  static Uint8List _deriveKey(String password, Uint8List salt, int iterations) {
    final PBKDF2KeyDerivator derivator = PBKDF2KeyDerivator(HMac(SHA256Digest(), 64))
      ..init(Pbkdf2Parameters(salt, iterations, 32));
    return derivator.process(Uint8List.fromList(utf8.encode(password)));
  }

  static void _wipe(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);

  static Uint8List _randomBytes(Random random, int length) {
    final Uint8List out = Uint8List(length);
    for (int i = 0; i < length; i++) {
      out[i] = random.nextInt(256);
    }
    return out;
  }
}
