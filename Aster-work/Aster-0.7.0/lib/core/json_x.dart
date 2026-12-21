import 'dart:convert' as convert;

/// JSON helpers that never throw on hostile model output.
///
/// Model-supplied JSON is untrusted input: a reply may contain `null`, a bare
/// string, or a number where an object was promised. Every read here degrades
/// to a typed default instead of raising.
Map<String, dynamic> decodeObject(String? raw) {
  if (raw == null) return <String, dynamic>{};
  final String s = raw.trim();
  if (s.isEmpty) return <String, dynamic>{};
  try {
    final Object? v = convert.jsonDecode(s);
    if (v is Map<String, dynamic>) return v;
    if (v is Map) return v.map((k, val) => MapEntry(k.toString(), val));
  } on FormatException {
    return <String, dynamic>{};
  }
  return <String, dynamic>{};
}

List<dynamic> decodeList(String? raw) {
  if (raw == null) return const <dynamic>[];
  final String s = raw.trim();
  if (s.isEmpty) return const <dynamic>[];
  try {
    final Object? v = convert.jsonDecode(s);
    if (v is List) return v;
  } on FormatException {
    return const <dynamic>[];
  }
  return const <dynamic>[];
}

Map<String, dynamic> asMap(Object? v) {
  if (v is Map<String, dynamic>) return v;
  if (v is Map) return v.map((k, val) => MapEntry(k.toString(), val));
  return <String, dynamic>{};
}

List<dynamic> asList(Object? v) => v is List ? v : const <dynamic>[];

String asString(Object? v, [String fallback = '']) {
  if (v == null) return fallback;
  if (v is String) return v;
  if (v is num || v is bool) return v.toString();
  return fallback;
}

String? asStringOrNull(Object? v) {
  if (v == null) return null;
  if (v is String) return v.isEmpty ? null : v;
  if (v is num || v is bool) return v.toString();
  return null;
}

int asInt(Object? v, [int fallback = 0]) {
  if (v is int) return v;
  if (v is num) return v.toInt();
  if (v is String) return int.tryParse(v.replaceAll(',', '')) ?? fallback;
  return fallback;
}

double asDouble(Object? v, [double fallback = 0]) {
  if (v is double) return v;
  if (v is num) return v.toDouble();
  if (v is String) return double.tryParse(v) ?? fallback;
  return fallback;
}

bool asBool(Object? v, [bool fallback = false]) {
  if (v is bool) return v;
  if (v is int) return v != 0;
  if (v is String) {
    final String s = v.toLowerCase();
    if (s == 'true' || s == '1' || s == 'yes') return true;
    if (s == 'false' || s == '0' || s == 'no') return false;
  }
  return fallback;
}

List<String> asStringList(Object? v) {
  final List<dynamic> list = asList(v);
  return list.map((Object? e) => asString(e)).where((String e) => e.isNotEmpty).toList(growable: false);
}

/// Extracts the first fenced code block whose info string matches [tag].
///
/// Models are asked to emit state as a ```state fenced block. They sometimes
/// emit ```json, ```STATE, or stray prose around it, so the info-string match is
/// case insensitive and a missing trailing fence is tolerated.
String? extractFencedBlock(String text, {required String tag}) {
  final RegExp re = RegExp(
    '```[ \t]*${RegExp.escape(tag)}[^\\n]*\\n([\\s\\S]*?)(?:```|\$)',
    caseSensitive: false,
  );
  final RegExpMatch? m = re.firstMatch(text);
  return m?.group(1)?.trim();
}

/// Removes every fenced block with the given info string from prose output.
String stripFencedBlock(String text, {required String tag}) {
  final RegExp re = RegExp(
    '```[ \t]*${RegExp.escape(tag)}[^\\n]*\\n[\\s\\S]*?(?:```|\$)',
    caseSensitive: false,
  );
  return text.replaceAll(re, '').trim();
}
