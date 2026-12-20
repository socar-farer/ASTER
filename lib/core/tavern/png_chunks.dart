/// Minimal PNG chunk reader, enough for SillyTavern character cards.
///
/// Pure Dart: only `dart:convert` and `dart:typed_data`. The reader is
/// deliberately tolerant — a bad CRC, a truncated chunk or a non-PNG input
/// yields a warning and an empty/partial result instead of an exception, so a
/// corrupt card cannot crash the import flow. [parseCharacterCardPng] is the
/// one place that surfaces failure as [TavernParseException].
library;

import 'dart:convert';
import 'dart:typed_data';

/// One raw PNG chunk.
class PngChunk {
  const PngChunk({required this.type, required this.data});

  /// Four ASCII bytes, e.g. `IHDR`, `tEXt`, `IDAT`.
  final String type;

  /// Chunk payload (the CRC is validated but not kept).
  final List<int> data;
}

/// A decoded `tEXt` (latin1, [international] false) or `iTXt` (UTF-8,
/// [international] true) chunk.
class PngTextChunk {
  const PngTextChunk({required this.keyword, required this.text, required this.international});

  final String keyword;
  final String text;
  final bool international;
}

const List<int> _pngSignature = <int>[137, 80, 78, 71, 13, 10, 26, 10];

/// True when [bytes] starts with the PNG signature.
bool hasPngSignature(List<int> bytes) {
  if (bytes.length < _pngSignature.length) return false;
  for (int i = 0; i < _pngSignature.length; i++) {
    if (bytes[i] != _pngSignature[i]) return false;
  }
  return true;
}

/// Walks the chunk stream.
///
/// Stops early at `IDAT` (the pixel data is irrelevant here) or at `IEND`.
/// A missing signature returns an empty list and records a warning.
List<PngChunk> parsePngChunks(Uint8List bytes, {List<String>? warnings}) {
  if (!hasPngSignature(bytes)) {
    warnings?.add('PNG: missing the 8-byte signature');
    return const <PngChunk>[];
  }
  return _walk(bytes, warnings: warnings, stopAtImageData: true);
}

/// Decodes every `tEXt`/`iTXt` chunk in the file.
///
/// Unlike [parsePngChunks] this keeps scanning past `IDAT`, because some
/// writers append metadata after the image data.
List<PngTextChunk> readPngTextChunks(Uint8List bytes, {List<String>? warnings}) {
  if (!hasPngSignature(bytes)) {
    warnings?.add('PNG: missing the 8-byte signature');
    return const <PngTextChunk>[];
  }
  final List<PngTextChunk> result = <PngTextChunk>[];
  for (final PngChunk chunk in _walk(bytes, warnings: warnings, stopAtImageData: false)) {
    final PngTextChunk? decoded = switch (chunk.type) {
      'tEXt' => _decodeTExt(chunk.data, warnings),
      'iTXt' => _decodeITxt(chunk.data, warnings),
      _ => null,
    };
    if (decoded != null) result.add(decoded);
  }
  return result;
}

/// Returns the Base64-decoded `chara` (V2) or `ccv3` (V3) payload as a UTF-8
/// JSON string. Returns null when neither chunk exists or the payload is not
/// recoverable Base64/UTF-8.
String? extractCharaPayload(Uint8List bytes, {List<String>? warnings}) {
  PngTextChunk? v2;
  PngTextChunk? v3;
  for (final PngTextChunk chunk in readPngTextChunks(bytes, warnings: warnings)) {
    final String keyword = chunk.keyword.toLowerCase();
    if (keyword == 'chara') {
      v2 ??= chunk;
    } else if (keyword == 'ccv3') {
      v3 ??= chunk;
    }
  }
  final PngTextChunk? chosen = v2 ?? v3;
  if (chosen == null) {
    warnings?.add('PNG: no "chara" or "ccv3" text chunk');
    return null;
  }
  final String? payload = _decodeBase64Utf8(chosen.text);
  if (payload == null) {
    warnings?.add('PNG: the "${chosen.keyword}" payload is not valid Base64 UTF-8');
  }
  return payload;
}

/// CRC-32 as used by PNG (polynomial 0xEDB88320), exposed so callers and tests
/// can build well-formed chunks.
int pngCrc32(List<int> bytes) {
  int crc = 0xFFFFFFFF;
  for (final int byte in bytes) {
    crc ^= byte & 0xFF;
    for (int bit = 0; bit < 8; bit++) {
      crc = (crc & 1) == 1 ? (crc >> 1) ^ 0xEDB88320 : crc >> 1;
    }
  }
  return crc ^ 0xFFFFFFFF;
}

List<PngChunk> _walk(
  Uint8List bytes, {
  List<String>? warnings,
  required bool stopAtImageData,
}) {
  final List<PngChunk> chunks = <PngChunk>[];
  int offset = _pngSignature.length;
  while (offset + 8 <= bytes.length) {
    final int length = _uint32(bytes, offset);
    final int dataStart = offset + 8;
    final int dataEnd = dataStart + length;
    if (length < 0 || dataEnd + 4 > bytes.length) {
      warnings?.add('PNG: chunk at byte $offset is truncated');
      return chunks;
    }
    final String type = latin1.decode(bytes.sublist(offset + 4, dataStart));
    final int storedCrc = _uint32(bytes, dataEnd);
    final int computedCrc = pngCrc32(bytes.sublist(offset + 4, dataEnd));
    if (storedCrc != computedCrc) {
      // CRC failures are common in hand-edited files; keep the payload.
      warnings?.add('PNG: chunk "$type" has an invalid CRC');
    }
    chunks.add(PngChunk(type: type, data: bytes.sublist(dataStart, dataEnd)));
    offset = dataEnd + 4;
    if (type == 'IEND') break;
    if (stopAtImageData && type == 'IDAT') break;
  }
  return chunks;
}

PngTextChunk? _decodeTExt(List<int> data, List<String>? warnings) {
  final int separator = data.indexOf(0);
  if (separator <= 0) {
    warnings?.add('PNG: malformed tEXt chunk (no keyword separator)');
    return null;
  }
  return PngTextChunk(
    keyword: latin1.decode(data.sublist(0, separator)),
    text: latin1.decode(data.sublist(separator + 1)),
    international: false,
  );
}

PngTextChunk? _decodeITxt(List<int> data, List<String>? warnings) {
  final int separator = data.indexOf(0);
  if (separator <= 0) {
    warnings?.add('PNG: malformed iTXt chunk (no keyword separator)');
    return null;
  }
  final String keyword = latin1.decode(data.sublist(0, separator));
  int cursor = separator + 1;
  if (cursor + 2 > data.length) {
    warnings?.add('PNG: truncated iTXt chunk "$keyword"');
    return null;
  }
  final int compressionFlag = data[cursor];
  final int compressionMethod = data[cursor + 1];
  cursor += 2;
  // Skip the language tag and the translated keyword, both NUL-terminated.
  for (int field = 0; field < 2; field++) {
    final int end = data.indexOf(0, cursor);
    if (end < 0) {
      warnings?.add('PNG: truncated iTXt chunk "$keyword"');
      return null;
    }
    cursor = end + 1;
  }
  if (compressionFlag != 0 || compressionMethod != 0) {
    warnings?.add('PNG: compressed iTXt chunk "$keyword" is not supported');
    return null;
  }
  return PngTextChunk(
    keyword: keyword,
    text: utf8.decode(data.sublist(cursor), allowMalformed: true),
    international: true,
  );
}

String? _decodeBase64Utf8(String source) {
  String text = source.replaceAll(RegExp(r'\s'), '').replaceAll('-', '+').replaceAll('_', '/');
  if (text.isEmpty) return null;
  final int remainder = text.length % 4;
  if (remainder == 1) return null;
  if (remainder > 0) text = text.padRight(text.length + 4 - remainder, '=');
  try {
    return utf8.decode(base64.decode(text));
  } on FormatException {
    return null;
  }
}

int _uint32(List<int> bytes, int offset) =>
    (bytes[offset] << 24) |
    (bytes[offset + 1] << 16) |
    (bytes[offset + 2] << 8) |
    bytes[offset + 3];

/// Returns a copy of [bytes] with the given `tEXt` chunks inserted after IHDR.
///
/// Existing chunks with the same keyword are dropped first, so exporting a card
/// twice never leaves two competing `chara` payloads. The caller is responsible
/// for passing base64/ASCII text (a character card payload always is).
Uint8List embedPngTextChunks(Uint8List bytes, Map<String, String> entries) {
  if (!hasPngSignature(bytes) || entries.isEmpty) return bytes;
  final Uint8List signature = Uint8List.fromList(_pngSignature);
  final BytesBuilder out = BytesBuilder()..add(signature);
  int offset = _pngSignature.length;
  final Set<String> replaced = entries.keys.map((String k) => k.toLowerCase()).toSet();
  bool inserted = false;

  void addChunk(String type, List<int> data) {
    final Uint8List typeBytes = Uint8List.fromList(latin1.encode(type));
    final BytesBuilder crcInput = BytesBuilder()
      ..add(typeBytes)
      ..add(data);
    final int crc = pngCrc32(crcInput.toBytes());
    final ByteData header = ByteData(4)..setUint32(0, data.length, Endian.big);
    final ByteData footer = ByteData(4)..setUint32(0, crc, Endian.big);
    out
      ..add(header.buffer.asUint8List())
      ..add(typeBytes)
      ..add(data)
      ..add(footer.buffer.asUint8List());
  }

  void insertTexts() {
    for (final MapEntry<String, String> entry in entries.entries) {
      final String keyword = entry.key;
      final List<int> text = <int>[...latin1.encode(keyword), 0, ...latin1.encode(entry.value)];
      addChunk('tEXt', text);
    }
    inserted = true;
  }

  while (offset + 8 <= bytes.length) {
    final int length = _uint32(bytes, offset);
    final int dataStart = offset + 8;
    final int dataEnd = dataStart + length;
    if (length < 0 || dataEnd + 4 > bytes.length) break;
    final String type = latin1.decode(bytes.sublist(offset + 4, dataStart));
    final bool replace = (type == 'tEXt' || type == 'iTXt') && _keywordOf(bytes, dataStart, dataEnd) != null &&
        replaced.contains(_keywordOf(bytes, dataStart, dataEnd)!.toLowerCase());
    if (!replace) {
      out.add(bytes.sublist(offset, dataEnd + 4));
    }
    if (type == 'IHDR' && !inserted) {
      insertTexts();
    }
    offset = dataEnd + 4;
    if (type == 'IEND') break;
  }
  if (!inserted) insertTexts();
  return out.toBytes();
}

String? _keywordOf(Uint8List bytes, int start, int end) {
  final int nul = bytes.sublist(start, end).indexOf(0);
  if (nul <= 0) return null;
  return latin1.decode(bytes.sublist(start, start + nul));
}
