import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

String _mimeFor(String path) {
  final lower = path.toLowerCase();
  if (lower.endsWith('.webm')) return 'video/webm';
  if (lower.endsWith('.mov')) return 'video/quicktime';
  return 'video/mp4';
}

Future<String> createVideoObjectUrl(String path, Uint8List bytes) async {
  final blob = web.Blob(
    [bytes.toJS].toJS,
    web.BlobPropertyBag(type: _mimeFor(path)),
  );
  return web.URL.createObjectURL(blob);
}

void revokeVideoObjectUrl(String url) {
  web.URL.revokeObjectURL(url);
}
