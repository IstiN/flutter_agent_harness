import 'dart:async';
import 'dart:js_interop';
import 'dart:typed_data';

import 'package:web/web.dart' as web;

import 'microphone_pcm_convert.dart';
import 'microphone_pcm_types.dart';

/// Opens a Web Audio tap on the MediaRecorder's [MediaStream].
///
/// MediaRecorder itself only yields compressed webm/ogg blobs, which the
/// realtime STT socket cannot consume. The AudioContext reads the same
/// capture stream as float samples and this monitor emits PCM16 16 kHz.
Future<MicrophonePcmMonitor?> startMicrophonePcmMonitor(Object? stream) async {
  if (stream is! web.MediaStream) return null;
  try {
    final monitor = _WebMicrophonePcmMonitor(stream);
    await monitor.start();
    return monitor;
  } on Object {
    return null;
  }
}

final class _WebMicrophonePcmMonitor implements MicrophonePcmMonitor {
  _WebMicrophonePcmMonitor(this._stream);

  final web.MediaStream _stream;
  final List<void Function(Uint8List pcm)> _listeners = [];
  web.AudioContext? _context;
  web.MediaStreamAudioSourceNode? _source;
  web.ScriptProcessorNode? _processor;
  web.GainNode? _mute;
  Pcm16kResampler? _resampler;
  double? _level;
  bool _stopped = false;

  @override
  double? get level => _level;

  Future<void> start() async {
    final context = web.AudioContext();
    _context = context;
    if (context.state == 'suspended') {
      await context.resume().toDart;
    }
    final source = context.createMediaStreamSource(_stream);
    _source = source;
    final processor = context.createScriptProcessor(4096, 1, 1);
    _processor = processor;
    final mute = context.createGain();
    _mute = mute;
    mute.gain.value = 0;
    _resampler = Pcm16kResampler(context.sampleRate);
    processor.onaudioprocess = ((web.Event event) {
      if (_stopped) return;
      final audio = event as web.AudioProcessingEvent;
      final input = audio.inputBuffer;
      final channels = input.numberOfChannels;
      if (channels < 1) return;
      final first = input.getChannelData(0).toDart;
      Float32List mono = first;
      if (channels > 1) {
        mono = Float32List.fromList(first);
        for (var c = 1; c < channels; c++) {
          final data = input.getChannelData(c).toDart;
          final n = mono.length < data.length ? mono.length : data.length;
          for (var i = 0; i < n; i++) {
            mono[i] += data[i];
          }
        }
        for (var i = 0; i < mono.length; i++) {
          mono[i] /= channels;
        }
      }
      final pcm = _resampler!.convert(mono);
      if (pcm.isEmpty) return;
      _level = pcm16Level(pcm);
      for (final listener in List.of(_listeners)) {
        listener(pcm);
      }
    }).toJS;
    source.connect(processor);
    processor.connect(mute);
    mute.connect(context.destination);
  }

  @override
  void addListener(void Function(Uint8List pcm) onPcm) {
    if (!_listeners.contains(onPcm)) _listeners.add(onPcm);
  }

  @override
  void removeListener(void Function(Uint8List pcm) onPcm) {
    _listeners.remove(onPcm);
  }

  @override
  Future<void> stop() async {
    if (_stopped) return;
    _stopped = true;
    _listeners.clear();
    try {
      _processor?.onaudioprocess = null;
    } on Object {
      // Best effort.
    }
    try {
      _source?.disconnect();
      _processor?.disconnect();
      _mute?.disconnect();
    } on Object {
      // Best effort.
    }
    final context = _context;
    _context = null;
    if (context != null) {
      try {
        await context.close().toDart;
      } on Object {
        // Best effort.
      }
    }
  }
}
