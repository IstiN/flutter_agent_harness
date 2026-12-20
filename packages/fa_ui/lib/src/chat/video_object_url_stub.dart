// Non-web stub: the web build swaps this for video_object_url_web.dart.
import 'dart:typed_data';

Future<String> createVideoObjectUrl(String path, Uint8List bytes) =>
    throw UnsupportedError('video object URLs are web-only');

void revokeVideoObjectUrl(String url) {}
