// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';
import 'dart:convert';

import 'package:audioplayers/audioplayers.dart';
import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'package:fa_ui/src/strings/fa_ui_strings.dart';

/// A named TTS voice offered by a media model: the [id] sent to the
/// endpoint, a human [label] (defaults to the id), an optional one-word
/// [trait] shown next to the label, and an optional [sampleUrl] the
/// [FaVoicePresetPicker] previews inline.
final class FaVoicePreset {
  /// Creates a preset; [label] defaults to [id].
  const FaVoicePreset({
    required this.id,
    String? label,
    this.trait,
    this.sampleUrl,
  }) : label = label ?? id;

  /// The voice identifier sent to the endpoint.
  final String id;

  /// The display name (defaults to [id]).
  final String label;

  /// A short voice character hint (`Bright`, `Firm`), shown after the label.
  final String? trait;

  /// A publicly accessible sample clip URL, or null when the provider
  /// publishes none (no preview button then).
  final String? sampleUrl;
}

/// The Gemini TTS voices (id → trait), as listed by the AI Studio docs; the
/// sample clips are Google's public CDN (no API key needed).
final List<FaVoicePreset> _geminiTtsVoices = [
  for (final entry in const <String, String>{
    'Zephyr': 'Bright',
    'Puck': 'Upbeat',
    'Charon': 'Informative',
    'Kore': 'Firm',
    'Fenrir': 'Excitable',
    'Leda': 'Youthful',
    'Orus': 'Firm',
    'Aoede': 'Breezy',
    'Callirrhoe': 'Easy-going',
    'Autonoe': 'Bright',
    'Enceladus': 'Breathy',
    'Iapetus': 'Clear',
    'Umbriel': 'Easy-going',
    'Algieba': 'Smooth',
    'Despina': 'Smooth',
    'Erinome': 'Clear',
    'Algenib': 'Gravelly',
    'Rasalgethi': 'Informative',
    'Laomedeia': 'Upbeat',
    'Achernar': 'Soft',
    'Alnilam': 'Firm',
    'Schedar': 'Even',
    'Gacrux': 'Mature',
    'Pulcherrima': 'Forward',
    'Achird': 'Friendly',
    'Zubenelgenubi': 'Casual',
    'Vindemiatrix': 'Gentle',
    'Sadachbia': 'Lively',
    'Sadaltager': 'Knowledgeable',
    'Sulafat': 'Warm',
  }.entries)
    FaVoicePreset(
      id: entry.key,
      trait: entry.value,
      // The CDN file names are case-sensitive (Zephyr.wav, not zephyr.wav).
      sampleUrl:
          'https://www.gstatic.com/aistudio/voices/samples/${entry.key}.wav',
    ),
];

/// The stock Kokoro voices (no published sample clips).
const List<FaVoicePreset> _kokoroVoices = [
  FaVoicePreset(id: 'af_heart'),
  FaVoicePreset(id: 'af_bella'),
  FaVoicePreset(id: 'af_nicole'),
  FaVoicePreset(id: 'af_sarah'),
  FaVoicePreset(id: 'af_sky'),
  FaVoicePreset(id: 'am_adam'),
  FaVoicePreset(id: 'am_michael'),
  FaVoicePreset(id: 'am_onyx'),
  FaVoicePreset(id: 'bf_emma'),
  FaVoicePreset(id: 'bf_isabella'),
  FaVoicePreset(id: 'bm_george'),
  FaVoicePreset(id: 'bm_lewis'),
];

/// The OpenAI TTS voices (no published sample clips).
const List<FaVoicePreset> _openAiTtsVoices = [
  FaVoicePreset(id: 'alloy'),
  FaVoicePreset(id: 'ash'),
  FaVoicePreset(id: 'coral'),
  FaVoicePreset(id: 'echo'),
  FaVoicePreset(id: 'fable'),
  FaVoicePreset(id: 'nova'),
  FaVoicePreset(id: 'onyx'),
  FaVoicePreset(id: 'sage'),
  FaVoicePreset(id: 'shimmer'),
];

/// The ElevenLabs stock voices (ids are ElevenLabs voice ids; no public
/// per-voice sample clips are shipped here).
const List<FaVoicePreset> _elevenLabsVoices = [
  FaVoicePreset(id: '21m00Tcm4TlvDq8ikWAM', label: 'Rachel', trait: 'Calm'),
  FaVoicePreset(id: 'AZnzlk1XvdvUeBnXmld', label: 'Domi', trait: 'Strong'),
  FaVoicePreset(id: 'EXAVITQu4vr4xnSDxMaL', label: 'Bella', trait: 'Soft'),
  FaVoicePreset(id: 'ErXwobaYiN019PkySvjV', label: 'Antoni', trait: 'Warm'),
  FaVoicePreset(id: 'MF3mGyEYCl7XYWbV9V6O', label: 'Elli', trait: 'Emotive'),
  FaVoicePreset(id: 'TxGEqnHWrfWFTfGW9XjX', label: 'Josh', trait: 'Deep'),
  FaVoicePreset(id: 'VR6AewLTigWG4xSOukaG', label: 'Arnold', trait: 'Crisp'),
  FaVoicePreset(id: 'pNInz6obpgDQGcFmaJgB', label: 'Adam', trait: 'Narrator'),
];

/// True when [modelId] names an AIIN self-hosted speech model/alias
/// (`ain/aiin_speech`, `aiin/aiin_tts`, `ain/ain_tts`, …).
bool isAiinSpeechModelId(String modelId) {
  final id = modelId.toLowerCase();
  return id.contains('aiin_tts') ||
      id.contains('ain_tts') ||
      id.contains('aiin_speech') ||
      id.contains('ain_speech');
}

/// Parses the voice enum of [modelId] out of an endpoint's public
/// `GET /audio/speech/models` catalog (`data[].output_modalities[].`
/// `supported_parameters.voice.values`, OpenRouter-shaped). No provider
/// voice names are hardcoded here.
List<FaVoicePreset> faVoicePresetsFromSpeechModelsJson(
  Object? decoded, {
  required String modelId,
}) {
  final rawData = decoded is Map ? decoded['data'] : decoded;
  if (rawData is! List) return const [];
  final wanted = modelId.trim().toLowerCase();
  for (final item in rawData) {
    if (item is! Map) continue;
    final id = (item['id'] ?? '').toString().trim().toLowerCase();
    final matches =
        id == wanted ||
        (isAiinSpeechModelId(wanted) && id.contains('aiin_tts'));
    if (!matches) continue;
    final voices = _voicesOfSpeechModel(item);
    if (voices.isEmpty) continue;
    return [
      for (final voice in voices)
        FaVoicePreset(
          id: voice,
          label: voice.isEmpty
              ? voice
              : '${voice[0].toUpperCase()}${voice.substring(1)}',
        ),
    ];
  }
  return const [];
}

List<String> _voicesOfSpeechModel(Map<Object?, Object?> item) {
  final candidates = <Object?>[];
  void collect(Object? modalities) {
    if (modalities is! List) return;
    for (final modality in modalities) {
      if (modality is! Map) continue;
      candidates.add(modality);
      collect(modality['endpoints']);
    }
  }

  collect(item['output_modalities']);
  collect(item['endpoints']);
  for (final candidate in candidates) {
    if (candidate is! Map) continue;
    final params = candidate['supported_parameters'];
    if (params is! Map) continue;
    final voice = params['voice'];
    if (voice is! Map) continue;
    final values = voice['values'];
    if (values is! List) continue;
    final out = <String>[];
    for (final value in values) {
      final text = value.toString().trim();
      if (text.isNotEmpty && !out.contains(text)) out.add(text);
    }
    if (out.isNotEmpty) return out;
  }
  return const [];
}

/// BlueV3 speakers published by AIIN `GET /v1/audio/speech/models`.
/// Used only when the catalog request fails or the base URL omitted `/v1`,
/// so voice settings still list the speakers.
const List<String> kAiinTtsVoiceIds = [
  'auto',
  'maya',
  'noa',
  'lily',
  'tamar',
  'shira',
  'yael',
  'emma',
  'sara',
  'adam',
  'daniel',
  'david',
  'jonathan',
  'ethan',
  'michael',
  'ariel',
];

List<FaVoicePreset> faAiinFallbackVoicePresets() => [
  for (final voice in kAiinTtsVoiceIds)
    FaVoicePreset(
      id: voice,
      label: voice.isEmpty
          ? voice
          : '${voice[0].toUpperCase()}${voice.substring(1)}',
    ),
];

/// Catalog URLs to try for [baseUrl]. A host stored without `/v1`
/// (`https://api.aiin.by`) 404s on `/audio/speech/models`; the API serves
/// the catalog at `/v1/audio/speech/models`.
List<Uri> aiinSpeechModelsUris(String baseUrl) {
  final base = baseUrl.trim().replaceAll(RegExp(r'/+$'), '');
  if (base.isEmpty) return const [];
  final uris = <Uri>[Uri.parse('$base/audio/speech/models')];
  final path = Uri.tryParse(base)?.path ?? '';
  if (!path.split('/').contains('v1')) {
    uris.add(Uri.parse('$base/v1/audio/speech/models'));
  }
  return uris;
}

/// Fetches the AIIN speech-model catalog (`GET {base}/audio/speech/models`)
/// and parses [modelId]'s voice enum. When the host is an AIIN speech model
/// but the catalog cannot be read, returns the built-in BlueV3 speaker list
/// so settings still show the voices.
Future<List<FaVoicePreset>> faFetchAiinVoicePresets({
  required String? baseUrl,
  required String modelId,
  http.Client? client,
  Duration timeout = const Duration(seconds: 8),
}) async {
  final base = (baseUrl ?? '').trim();
  final model = modelId.trim();
  if (!isAiinSpeechModelId(model)) return const [];
  if (base.isEmpty) return faAiinFallbackVoicePresets();
  final httpClient = client ?? http.Client();
  try {
    for (final uri in aiinSpeechModelsUris(base)) {
      try {
        final response = await httpClient
            .get(uri, headers: {'accept': 'application/json'})
            .timeout(timeout);
        if (response.statusCode != 200) continue;
        final presets = faVoicePresetsFromSpeechModelsJson(
          jsonDecode(response.body),
          modelId: model,
        );
        if (presets.isNotEmpty) return presets;
      } on Object {
        // Try the next catalog URL, then the built-in speaker list.
      }
    }
    return faAiinFallbackVoicePresets();
  } finally {
    if (client == null) httpClient.close();
  }
}

/// The known voice presets for a media model, matched by its provider
/// [baseUrl] (may be null — e.g. "same as main connection") and [modelId],
/// both case-insensitively:
///
/// - Gemini TTS: [baseUrl] contains `generativelanguage`, or [modelId]
///   contains both `gemini` and `tts` → the 30 Gemini voices, each with a
///   sample clip on Google's public CDN.
/// - AIIN TTS (`aiin/aiin_tts`, `ain/ain_tts`, `ain/aiin_speech`) → empty:
///   its speaker enum is model-specific and comes from the endpoint's public
///   `GET /audio/speech/models` catalog (no hardcoded voice list).
/// - Kokoro: [modelId] contains `kokoro` → the 12 stock Kokoro voices.
/// - OpenAI-compatible TTS: [modelId] contains `tts` → the 9 OpenAI voices.
///
/// Anything else returns an empty list — callers fall back to free-text
/// voice entry.
List<FaVoicePreset> faVoicePresetsFor({
  String? baseUrl,
  required String modelId,
}) {
  final url = (baseUrl ?? '').toLowerCase();
  final id = modelId.toLowerCase();
  if (url.contains('generativelanguage') ||
      (id.contains('gemini') && id.contains('tts'))) {
    return _geminiTtsVoices;
  }
  if (isAiinSpeechModelId(id)) return const [];
  if (id.contains('kokoro')) return _kokoroVoices;
  if (id.contains('eleven') || url.contains('eleven')) {
    return _elevenLabsVoices;
  }
  if (id.contains('tts')) return _openAiTtsVoices;
  return const [];
}

/// A dropdown picking one of [presets] (`label — trait` items), with a
/// compact play/stop button next to it previewing the selected voice's
/// [FaVoicePreset.sampleUrl] (hidden when the preset publishes no sample).
///
/// A [value] that is not among [presets] (a saved free-form voice, a model
/// switch) is kept as an extra raw item — the selection is never silently
/// dropped. Preview playback shares one `AudioPlayer`: starting a preview
/// stops the previous one, network errors reset the state silently.
class FaVoicePresetPicker extends StatefulWidget {
  /// Creates the picker for [presets]; [value] is the current voice id.
  const FaVoicePresetPicker({
    super.key,
    required this.presets,
    required this.value,
    required this.onChanged,
    this.enabled = true,
  });

  /// The voices to choose from ([faVoicePresetsFor]).
  final List<FaVoicePreset> presets;

  /// The current voice id, or null when none is set.
  final String? value;

  /// Called with the picked voice id.
  final ValueChanged<String> onChanged;

  /// Whether the dropdown is interactive (the preview stays enabled).
  final bool enabled;

  @override
  State<FaVoicePresetPicker> createState() => _FaVoicePresetPickerState();
}

enum _PreviewState { idle, loading, playing }

class _FaVoicePresetPickerState extends State<FaVoicePresetPicker> {
  /// The one shared player; created lazily so tests and non-preview picks
  /// never touch the audio backend.
  AudioPlayer? _player;
  StreamSubscription<void>? _completeSubscription;
  _PreviewState _previewState = _PreviewState.idle;

  @override
  void dispose() {
    unawaited(_completeSubscription?.cancel());
    unawaited(_player?.dispose());
    super.dispose();
  }

  Future<void> _togglePreview(String url) async {
    if (_previewState != _PreviewState.idle) {
      await _stopPreview();
      return;
    }
    setState(() => _previewState = _PreviewState.loading);
    try {
      final player = _player ??= AudioPlayer();
      _completeSubscription ??= player.onPlayerComplete.listen((_) {
        if (mounted) setState(() => _previewState = _PreviewState.idle);
      });
      // play() on the shared player stops any previous preview.
      await player.play(UrlSource(url));
      if (!mounted) return;
      setState(() => _previewState = _PreviewState.playing);
    } on Object {
      // No network, bad URL, missing plugin in tests — silently reset.
      if (mounted) setState(() => _previewState = _PreviewState.idle);
    }
  }

  Future<void> _stopPreview() async {
    try {
      await _player?.stop();
    } on Object {
      // Ignored — the state resets either way.
    }
    if (mounted) setState(() => _previewState = _PreviewState.idle);
  }

  @override
  Widget build(BuildContext context) {
    final strings = FaUiStrings.of(context);
    final theme = Theme.of(context);
    final value = widget.value;
    final selected = _selected(value);
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: _dropdown(
            strings,
            value: value,
            items: _items(value, selected),
          ),
        ),
        if (selected?.sampleUrl != null) ...[
          const SizedBox(width: 4),
          _previewButton(theme, selected!),
        ],
      ],
    );
  }

  /// The preset matching [value], or null for unset / free-form voices.
  FaVoicePreset? _selected(String? value) => value == null
      ? null
      : widget.presets.where((preset) => preset.id == value).firstOrNull;

  /// `label — trait` items over the presets; a saved voice unknown to the
  /// presets stays selectable as a raw extra item.
  List<DropdownMenuItem<String>> _items(
    String? value,
    FaVoicePreset? selected,
  ) => [
    for (final preset in widget.presets)
      DropdownMenuItem(
        value: preset.id,
        child: Text(_itemLabel(preset), overflow: TextOverflow.ellipsis),
      ),
    if (_keepsRawValue(value, selected))
      DropdownMenuItem(
        value: value,
        child: Text(value!, overflow: TextOverflow.ellipsis),
      ),
  ];

  String _itemLabel(FaVoicePreset preset) =>
      preset.trait == null ? preset.label : '${preset.label} — ${preset.trait}';

  bool _keepsRawValue(String? value, FaVoicePreset? selected) =>
      value != null && value.isNotEmpty && selected == null;

  Widget _dropdown(
    FaUiStrings strings, {
    required String? value,
    required List<DropdownMenuItem<String>> items,
  }) => DropdownButtonFormField<String>(
    // The key re-seeds the FormField when the value changes
    // programmatically (a model switch replacing the presets).
    key: ValueKey<String?>(value),
    initialValue: value == null || value.isEmpty ? null : value,
    isExpanded: true,
    decoration: InputDecoration(labelText: strings.mediaModelsVoiceLabel),
    items: items,
    onChanged: !widget.enabled
        ? null
        : (picked) {
            if (picked != null) widget.onChanged(picked);
          },
  );

  /// The compact play/stop button previewing the selected sample.
  Widget _previewButton(ThemeData theme, FaVoicePreset selected) => IconButton(
    onPressed: () => unawaited(_togglePreview(selected.sampleUrl!)),
    visualDensity: VisualDensity.compact,
    color: theme.colorScheme.primary,
    icon: switch (_previewState) {
      _PreviewState.loading => const SizedBox(
        width: 18,
        height: 18,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      _PreviewState.playing => const Icon(Icons.stop, size: 20),
      _PreviewState.idle => const Icon(Icons.play_arrow, size: 20),
    },
  );
}
