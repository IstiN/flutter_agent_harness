/// A minimal LSP-framed echo server, spawned as a child process by
/// `io_lsp_transport_test.dart`. Not a test itself.
///
/// Protocol: answers `initialize` with canned capabilities, echoes every
/// other request as `{echo: method, params: params}`, answers `shutdown`
/// with null, and exits 0 on the `exit` notification.
///
/// Perf note (test-floors-r2): this file deliberately imports ONLY
/// `dart:convert`/`dart:io` — not the `flutter_agent_harness` barrel.
/// Each spawn test boots a fresh child VM; importing the barrel made the
/// child JIT-compile the whole package import graph (~3.9s per spawn,
/// measured). The inline `Content-Length` framing below produces
/// byte-identical wire messages (`Content-Length: <n>\r\n\r\n<n bytes>`),
/// so the tests still exercise the production `IoLspTransport`/
/// `LspClient` against the real LSP stdio framing — only the fixture's
/// internal buffer handling is hand-rolled.
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

/// Buffered bytes not yet consumed by [_drainMessages].
final _pending = BytesBuilder(copy: true);

/// Extracts every complete `Content-Length`-framed JSON text from the
/// pending buffer, consuming exactly the bytes it returns.
///
/// A header block without a `Content-Length` is skipped up to its
/// `\r\n\r\n` terminator instead of stalling forever (same resync
/// behavior as the production framer).
List<String> _drainMessages() {
  final bytes = _pending.takeBytes();
  final messages = <String>[];
  var start = 0;
  while (true) {
    final headerEnd = _indexOfHeaderEnd(bytes, start);
    if (headerEnd == -1) break;
    final headerText = utf8.decode(bytes.sublist(start, headerEnd));
    final match = RegExp(
      r'Content-Length: (\d+)',
      caseSensitive: false,
    ).firstMatch(headerText);
    if (match == null) {
      start = headerEnd + 4; // resync past the junk header block
      continue;
    }
    final bodyStart = headerEnd + 4;
    final bodyEnd = bodyStart + int.parse(match.group(1)!);
    if (bytes.length < bodyEnd) break;
    messages.add(utf8.decode(bytes.sublist(bodyStart, bodyEnd)));
    start = bodyEnd;
  }
  if (start < bytes.length) {
    _pending.add(bytes.sublist(start));
  }
  return messages;
}

/// Index of the `\r\n\r\n` terminator at/after [from], or -1.
int _indexOfHeaderEnd(Uint8List bytes, int from) {
  for (var i = from; i + 3 < bytes.length; i++) {
    if (bytes[i] == 13 &&
        bytes[i + 1] == 10 &&
        bytes[i + 2] == 13 &&
        bytes[i + 3] == 10) {
      return i;
    }
  }
  return -1;
}

/// Frames [jsonText] as `Content-Length: <n>\r\n\r\n<n UTF-8 bytes>`.
Uint8List _frame(String jsonText) {
  final body = utf8.encode(jsonText);
  final header = utf8.encode('Content-Length: ${body.length}\r\n\r\n');
  return Uint8List.fromList([...header, ...body]);
}

void main() {
  stdin.listen((chunk) {
    _pending.add(chunk);
    for (final text in _drainMessages()) {
      final message = jsonDecode(text);
      if (message is! Map<String, dynamic>) continue;
      final method = message['method'];
      final id = message['id'];
      if (method == 'exit') {
        exit(0);
      }
      if (method is String && id != null) {
        final Object? result = switch (method) {
          'initialize' => {
            'capabilities': {'textDocumentSync': 1},
          },
          'shutdown' => null,
          _ => {'echo': method, 'params': message['params']},
        };
        final response = jsonEncode({
          'jsonrpc': '2.0',
          'id': id,
          'result': result,
        });
        stdout.add(_frame(response));
      }
    }
  });
}
