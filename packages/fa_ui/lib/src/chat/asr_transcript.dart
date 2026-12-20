// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be
// found in the LICENSE file.

/// Formats a diarized ASR transcript for insertion into the chat composer.
///
/// Providers such as Fish Audio return inline speaker markers like
/// `<|speaker:0|> Привет. <|speaker:1|> Привет!`. Rendering those raw tokens
/// in the composer is noise:
/// - a single speaker (or untagged text) loses every marker entirely — there
///   is nobody to distinguish, so no label is shown;
/// - several speakers become readable speaker-turn blocks with the localized
///   [speakerLabel] and a mic glyph, separated by blank lines.
///
/// Markdown hard line breaks (`  \n`) keep the label on its own line in both
/// the plain composer field and the rendered Markdown chat bubble.
library;

final RegExp _speakerTag = RegExp(
  r'<\s*\|\s*speaker\s*:\s*(\d+)\s*\|\s*>',
  caseSensitive: false,
);

String _normalize(String value) => value.replaceAll(RegExp(r'\s+'), ' ').trim();

/// Formats [raw] for the composer using [speakerLabel] for the localized
/// «Speaker N» label. See the library docs for the exact rules.
String formatAsrTranscript(
  String raw, {
  required String Function(int number) speakerLabel,
  String glyph = '🎙',
}) {
  final matches = _speakerTag.allMatches(raw).toList(growable: false);
  if (matches.isEmpty) return _normalize(raw);

  final turns = <({int? speaker, String text})>[];
  var cursor = 0;
  int? current;
  final buffer = StringBuffer();

  void flush() {
    final text = _normalize(buffer.toString());
    buffer.clear();
    if (text.isNotEmpty) turns.add((speaker: current, text: text));
  }

  for (final match in matches) {
    final between = raw.substring(cursor, match.start);
    final next = int.parse(match.group(1)!);
    if (current == null) {
      if (between.trim().isNotEmpty) {
        turns.add((speaker: null, text: _normalize(between)));
      }
      current = next;
    } else if (next != current) {
      buffer.write(between);
      flush();
      current = next;
    } else {
      buffer.write(between);
    }
    cursor = match.end;
  }
  buffer.write(raw.substring(cursor));
  flush();

  final speakers = <int>{
    for (final turn in turns)
      if (turn.speaker != null) turn.speaker!,
  };
  if (speakers.length <= 1) {
    // One speaker needs no labels at all: drop the markers and keep the
    // prose, including any untagged prefix.
    return _normalize(raw.replaceAll(_speakerTag, ' '));
  }

  final numberBySpeaker = <int, int>{};
  final blocks = <String>[];
  for (final turn in turns) {
    final speaker = turn.speaker;
    if (speaker == null) {
      blocks.add(turn.text);
      continue;
    }
    final number = numberBySpeaker.putIfAbsent(
      speaker,
      () => numberBySpeaker.length + 1,
    );
    final label = speakerLabel(number).trim();
    final prefix = label.isEmpty ? glyph : '$glyph $label';
    blocks.add('$prefix  \n${turn.text}');
  }
  return blocks.join('\n\n');
}
