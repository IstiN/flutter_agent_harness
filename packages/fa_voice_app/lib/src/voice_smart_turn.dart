// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Platform-conditional Smart Turn endpointing scorer.
library;

export 'voice_smart_turn_stub.dart'
    if (dart.library.io) 'voice_smart_turn_io.dart';
export 'voice_smart_turn_features.dart'
    show
        pcm16ToFloatSamples,
        whisperLogMelFeatures,
        whisperNFrames,
        whisperNFft,
        whisperNMels,
        whisperHopLength,
        whisperWindowSamples;
