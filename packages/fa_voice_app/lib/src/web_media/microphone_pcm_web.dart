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
///
/// Capture prefers an [web.AudioWorkletNode]. ScriptProcessorNode runs its
/// callback on the main thread and, when that thread stalls (drive sync,
/// session IO), Chrome delivers a burst of stale buffers: the HAR of
/// 27 Dec 2026 shows multi-second gaps followed by a 512 ms window replayed
/// over and over, so spoken audio never reached STT. The worklet copies
/// samples on the audio thread and posts them to the main thread, which
/// queues them across a stall instead of replaying an old buffer.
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

/// Audio-thread capture. Batches render quanta (128 frames) into 4096-frame
/// blocks, matching the previous ScriptProcessor buffer, and transfers a
/// copy so the audio thread can reuse its input.
const microphoneCaptureWorkletJs = r'''
class FahMicCaptureProcessor extends AudioWorkletProcessor {
  constructor() {
    super();
    this._buf = new Float32Array(4096);
    this._n = 0;
  }
  process(inputs) {
    const input = inputs[0];
    if (!input || input.length === 0 || !input[0]) return true;
    const frames = input[0].length;
    const channels = input.length;
    for (let i = 0; i < frames; i++) {
      let sample = input[0][i];
      if (channels > 1) {
        let sum = 0;
        for (let c = 0; c < channels; c++) {
          const ch = input[c];
          sum += ch ? ch[i] : 0;
        }
        sample = sum / channels;
      }
      this._buf[this._n++] = sample;
      if (this._n === this._buf.length) {
        const copy = this._buf;
        this._buf = new Float32Array(4096);
        this._n = 0;
        this.port.postMessage(copy, [copy.buffer]);
      }
    }
    return true;
  }
}
registerProcessor('fah-mic-capture', FahMicCaptureProcessor);
''';

final class _WebMicrophonePcmMonitor implements MicrophonePcmMonitor {
  _WebMicrophonePcmMonitor(this._stream);

  final web.MediaStream _stream;
  final List<void Function(Uint8List pcm)> _listeners = [];
  web.AudioContext? _context;
  web.MediaStreamAudioSourceNode? _source;
  web.ScriptProcessorNode? _processor;
  web.AudioWorkletNode? _worklet;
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
    final mute = context.createGain();
    _mute = mute;
    mute.gain.value = 0;
    _resampler = Pcm16kResampler(context.sampleRate);

    final usedWorklet = await _tryStartWorklet(context, source, mute);
    if (!usedWorklet) {
      _startScriptProcessor(source, mute);
    }
    mute.connect(context.destination);
  }

  Future<bool> _tryStartWorklet(
    web.AudioContext context,
    web.MediaStreamAudioSourceNode source,
    web.GainNode mute,
  ) async {
    String? url;
    try {
      final blob = web.Blob(
        [microphoneCaptureWorkletJs.toJS].toJS,
        web.BlobPropertyBag(type: 'application/javascript'),
      );
      url = web.URL.createObjectURL(blob);
      await context.audioWorklet.addModule(url).toDart;
      if (_stopped) return true;
      final node = web.AudioWorkletNode(context, 'fah-mic-capture');
      _worklet = node;
      node.port.onmessage = ((web.MessageEvent event) {
        if (_stopped) return;
        final data = event.data;
        if (data == null) return;
        final samples = (data as JSFloat32Array).toDart;
        _emit(samples);
      }).toJS;
      node.port.start();
      source.connect(node);
      node.connect(mute);
      return true;
    } on Object {
      try {
        _worklet?.disconnect();
      } on Object {
        // Best effort.
      }
      _worklet = null;
      return false;
    } finally {
      if (url != null) {
        try {
          web.URL.revokeObjectURL(url);
        } on Object {
          // Best effort.
        }
      }
    }
  }

  void _startScriptProcessor(
    web.MediaStreamAudioSourceNode source,
    web.GainNode mute,
  ) {
    final context = _context;
    if (context == null) return;
    final processor = context.createScriptProcessor(4096, 1, 1);
    _processor = processor;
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
      _emit(mono);
    }).toJS;
    source.connect(processor);
    processor.connect(mute);
  }

  void _emit(Float32List mono) {
    final resampler = _resampler;
    if (resampler == null) return;
    final pcm = resampler.convert(mono);
    if (pcm.isEmpty) return;
    _level = pcm16Level(pcm);
    for (final listener in List.of(_listeners)) {
      listener(pcm);
    }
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
      _worklet?.port.onmessage = null;
      _worklet?.port.close();
    } on Object {
      // Best effort.
    }
    try {
      _source?.disconnect();
      _processor?.disconnect();
      _worklet?.disconnect();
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
