/// Live PCM tap for the browser microphone.
library;

export 'microphone_pcm_types.dart';
export 'microphone_pcm_stub.dart'
    if (dart.library.html) 'microphone_pcm_web.dart';
