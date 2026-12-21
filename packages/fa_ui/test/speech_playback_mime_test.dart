import 'dart:typed_data';

import 'package:fa_ui/fa_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('sniffs speech MIME types from magic bytes', () {
    expect(
      faSpeechMimeType(
        Uint8List.fromList([
          0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x41, 0x56, 0x45, //
        ]),
      ),
      'audio/wav',
    );
    expect(
      faSpeechMimeType(Uint8List.fromList([0x4F, 0x67, 0x67, 0x53])),
      'audio/ogg',
    );
    expect(
      faSpeechMimeType(Uint8List.fromList([0x66, 0x4C, 0x61, 0x43])),
      'audio/flac',
    );
    expect(
      faSpeechMimeType(Uint8List.fromList([0x49, 0x44, 0x33, 0])),
      'audio/mpeg',
    );
    expect(
      faSpeechMimeType(Uint8List.fromList([0xFF, 0xFB, 0x90, 0x00])),
      'audio/mpeg',
    );
    expect(faSpeechMimeType(Uint8List.fromList([1, 2, 3])), isNull);
  });
}
