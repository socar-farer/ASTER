/// Server-Sent Events framing for OpenAI-compatible streaming.
///
/// Three different units are easy to confuse and each fails differently:
///  * network chunks (arbitrary byte cuts, may split a UTF-8 code point),
///  * protocol events (one `data:` line, framed by a blank line),
///  * display frames (whatever we choose to repaint on).
///
/// Byte decoding is the transport's job (`utf8.decoder` on the byte stream never
/// emits a partial code point). This class only assembles *events* from decoded
/// text, so a `data:` line split across two chunks is still one event, and two
/// events arriving in one chunk are still two events.
class SseEvent {
  const SseEvent({this.event, this.id, required this.data});

  final String? event;
  final String? id;
  final String data;

  bool get isDone => data.trim() == '[DONE]';

  @override
  String toString() => 'SseEvent(event=${event ?? '-'}, data=${data.length} chars)';
}

class SseDecoder {
  SseDecoder({this.maxLineLength = 2 * 1024 * 1024});

  /// Guards against a hostile/broken server that never emits a newline.
  final int maxLineLength;

  final StringBuffer _pending = StringBuffer();
  String? _eventName;
  String? _eventId;
  final List<String> _dataLines = <String>[];

  /// Feeds decoded text; returns every event completed by this chunk.
  List<SseEvent> add(String chunk) {
    final List<SseEvent> out = <SseEvent>[];
    _pending.write(chunk);
    String buf = _pending.toString();

    while (true) {
      final int nl = buf.indexOf('\n');
      if (nl < 0) break;
      String line = buf.substring(0, nl);
      buf = buf.substring(nl + 1);
      if (line.endsWith('\r')) line = line.substring(0, line.length - 1);

      if (line.isEmpty) {
        final SseEvent? e = _dispatch();
        if (e != null) out.add(e);
        continue;
      }
      if (line.startsWith(':')) continue; // comment / keep-alive

      final int colon = line.indexOf(':');
      final String field = colon < 0 ? line : line.substring(0, colon);
      String value = colon < 0 ? '' : line.substring(colon + 1);
      if (value.startsWith(' ')) value = value.substring(1);

      switch (field) {
        case 'data':
          _dataLines.add(value);
        case 'event':
          _eventName = value;
        case 'id':
          _eventId = value;
        case 'retry':
          break; // ignored: retry policy lives in the adapter
        default:
          break; // unknown fields are ignored per the SSE spec
      }
    }

    if (buf.length > maxLineLength) {
      // Fail loudly rather than buffering without bound.
      throw StateError('SSE line exceeded $maxLineLength chars without newline');
    }
    _pending
      ..clear()
      ..write(buf);
    return out;
  }

  /// Call at end of stream: emits a trailing event that had no blank line.
  List<SseEvent> flush() {
    final String rest = _pending.toString().trim();
    _pending.clear();
    final List<SseEvent> out = <SseEvent>[];
    if (rest.isNotEmpty) {
      String line = rest;
      if (line.startsWith('data:')) {
        line = line.substring(5).trimLeft();
        _dataLines.add(line);
      }
    }
    final SseEvent? e = _dispatch();
    if (e != null) out.add(e);
    return out;
  }

  SseEvent? _dispatch() {
    if (_dataLines.isEmpty) {
      _eventName = null;
      _eventId = null;
      return null;
    }
    final SseEvent e = SseEvent(
      event: _eventName,
      id: _eventId,
      data: _dataLines.join('\n'),
    );
    _dataLines.clear();
    _eventName = null;
    _eventId = null;
    return e;
  }
}
