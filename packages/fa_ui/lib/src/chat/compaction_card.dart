// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:async';

import 'package:flutter/material.dart';

import 'chat_strings.dart';
import 'fa_chat_service.dart';
import '../theme/app_theme.dart';

/// The structured payload a `compaction`-role [FaChatMessage] carries in
/// `data` (gh-2554): the record-kind facts the collapsed system card
/// renders — read straight off the compaction-engine record at the
/// projection, never parsed from marker text.
class FaChatCompactionCard {
  const FaChatCompactionCard({
    this.fromSeq,
    this.toSeq,
    this.coveredTokens,
    this.textTokens,
    this.firstRecordId,
    this.lastRecordId,
    required this.summary,
  });

  /// First/last file-order alias of the covered span (display only —
  /// windowed views leave them null and the subtitle degrades to stats).
  final int? fromSeq;
  final int? toSeq;

  /// What the covered range cost before the compaction (tokens).
  final int? coveredTokens;

  /// What the summary text costs now (tokens).
  final int? textTokens;

  /// The covered span's stable record ids (debug copy affordances).
  final String? firstRecordId;
  final String? lastRecordId;

  /// The expandable summary text.
  final String summary;

  /// Whether the subtitle can show a numeric record range.
  bool get hasRange => fromSeq != null;
}

/// The structured payload a `compactionExpand`-role [FaChatMessage]
/// carries in `data` (gh-2554): the browsable-history control that
/// reveals a hidden range in place.
class FaChatExpandControl {
  const FaChatExpandControl({
    this.fromSeq,
    this.toSeq,
    this.firstRecordId,
    this.lastRecordId,
    this.recordIds,
    this.revealed = false,
  });

  /// Display range (null on windowed views — see [FaChatCompactionCard]).
  final int? fromSeq;
  final int? toSeq;

  /// The covered span by stable record ids (checkpoint fold pointers).
  final String? firstRecordId;
  final String? lastRecordId;

  /// The exact hidden record ids (hidden ranges, consolidated markers).
  final List<String>? recordIds;

  /// Whether the control names any records it could reveal.
  bool get hasPayload =>
      (recordIds != null && recordIds!.isNotEmpty) ||
      (firstRecordId != null && firstRecordId!.isNotEmpty);

  /// DATA-driven revealed state (gh-2554 AC3): the host flips it when the
  /// resolver lands the rows, so the control's label survives transcript
  /// rebuilds (the row's element identity shifts when rows insert above —
  /// tile-local state would silently reset to idle).
  final bool revealed;

  /// A copy marked revealed.
  FaChatExpandControl withRevealed() => FaChatExpandControl(
    fromSeq: fromSeq,
    toSeq: toSeq,
    firstRecordId: firstRecordId,
    lastRecordId: lastRecordId,
    recordIds: recordIds,
    revealed: true,
  );
}

/// Formats a token count the way the engine's markers do: plain below a
/// thousand, one decimal below ten thousand, integer thousands above
/// (`812`, `4.2k`, `139k`).
String faCompactionTokens(int tokens) {
  if (tokens < 1000) return '$tokens';
  if (tokens < 10000) {
    final k = (tokens / 1000).toStringAsFixed(1);
    return '${k.endsWith('.0') ? k.substring(0, k.length - 2) : k}k';
  }
  return '${(tokens / 1000).round()}k';
}

/// The collapsed compaction system card (gh-2554 AC1): title, stats
/// subtitle, expandable to the summary text. Never styled as a user
/// bubble, never editable, never selectable as prompt content.
class FaCompactionCardTile extends StatefulWidget {
  const FaCompactionCardTile({super.key, required this.message});

  /// The `compaction`-role message; [FaChatMessage.data] must carry a
  /// [FaChatCompactionCard].
  final FaChatMessage message;

  @override
  State<FaCompactionCardTile> createState() => _FaCompactionCardTileState();
}

class _FaCompactionCardTileState extends State<FaCompactionCardTile> {
  bool _expanded = false;

  FaChatCompactionCard? get _card => widget.message.data is FaChatCompactionCard
      ? widget.message.data as FaChatCompactionCard
      : null;

  @override
  Widget build(BuildContext context) {
    final strings = FaChatStrings.of(context);
    final card = _card;
    final theme = Theme.of(context);
    final dim = theme.textTheme.bodySmall?.copyWith(
      color: fahChatColorsOf(context).dim,
    );
    return Padding(
      key: const ValueKey('faChatCompactionCard'),
      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
      child: Material(
        color: theme.colorScheme.surfaceContainerHighest.withValues(alpha: 0.4),
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: theme.dividerColor.withValues(alpha: 0.6)),
        ),
        child: InkWell(
          onTap: card == null
              ? null
              : () => setState(() => _expanded = !_expanded),
          borderRadius: BorderRadius.circular(10),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(
                      Icons.auto_awesome_motion,
                      size: 16,
                      color: dim?.color,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        strings.chatCompactionTitle,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ),
                    Icon(
                      _expanded ? Icons.expand_less : Icons.expand_more,
                      size: 18,
                      color: dim?.color,
                    ),
                  ],
                ),
                if (card != null) ...[
                  const SizedBox(height: 2),
                  Text(_subtitle(card, strings), style: dim),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 150),
                    child: _expanded
                        ? Padding(
                            key: const ValueKey('faChatCompactionSummary'),
                            padding: const EdgeInsets.only(top: 8),
                            child: Text(
                              card.summary,
                              style: theme.textTheme.bodySmall,
                            ),
                          )
                        : const SizedBox.shrink(
                            key: ValueKey('faChatCompactionCollapsed'),
                          ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }

  /// `records 2–141 · 139k → 864 tokens`, degrading honestly: no seqs →
  /// stats only, nothing → no subtitle (the title carries the row).
  String _subtitle(FaChatCompactionCard card, FaChatStrings strings) {
    final parts = <String>[];
    if (card.hasRange) {
      parts.add(
        strings.chatCompactionRecords(
          card.fromSeq!,
          card.toSeq ?? card.fromSeq!,
        ),
      );
    }
    if (card.coveredTokens != null && card.textTokens != null) {
      parts.add(
        strings.chatCompactionTokens(
          faCompactionTokens(card.coveredTokens!),
          faCompactionTokens(card.textTokens!),
        ),
      );
    }
    return parts.join(' · ');
  }
}

/// The browsable-history control (gh-2554 AC3): activating it loads the
/// hidden range through the host's [FaChatService.expandCompactionRange]
/// resolver and reveals it above the control; repeated activations walk
/// further back. A null/empty result degrades to an explicit unavailable
/// note (E2) — never a dead button.
class FaExpandControlTile extends StatefulWidget {
  const FaExpandControlTile({super.key, required this.message, this.onExpand});

  /// The `compactionExpand`-role message; [FaChatMessage.data] must
  /// carry a [FaChatExpandControl].
  final FaChatMessage message;

  /// The host's reveal action — returns the resolved rows (the host
  /// inserts them into the transcript) or null when the range cannot be
  /// resolved. Null callback = unavailable from the start.
  final Future<List<FaChatMessage>?> Function(FaChatExpandControl control)?
  onExpand;

  @override
  State<FaExpandControlTile> createState() => _FaExpandControlTileState();
}

class _FaExpandControlTileState extends State<FaExpandControlTile> {
  FaExpandControlPhase _phase = FaExpandControlPhase.idle;

  FaChatExpandControl? get _control =>
      widget.message.data is FaChatExpandControl
      ? widget.message.data as FaChatExpandControl
      : null;

  Future<void> _activate() async {
    final control = _control;
    if (control == null ||
        control.revealed ||
        _phase != FaExpandControlPhase.idle) {
      return;
    }
    final action = widget.onExpand;
    if (action == null) {
      setState(() => _phase = FaExpandControlPhase.unavailable);
      return;
    }
    setState(() => _phase = FaExpandControlPhase.loading);
    try {
      final rows = await action(control);
      if (!mounted) return;
      setState(() {
        _phase = (rows == null || rows.isEmpty)
            ? FaExpandControlPhase.unavailable
            : FaExpandControlPhase.revealed;
      });
    } on Object {
      if (!mounted) return;
      setState(() => _phase = FaExpandControlPhase.unavailable);
    }
  }

  @override
  Widget build(BuildContext context) {
    final strings = FaChatStrings.of(context);
    final theme = Theme.of(context);
    final dim = theme.textTheme.bodySmall?.copyWith(
      color: fahChatColorsOf(context).dim,
    );
    final control = _control;
    // The DATA-driven revealed flag survives transcript rebuilds (the
    // row's element shifts when rows insert above); the tile-local phase
    // only carries loading/unavailable.
    final phase = (control?.revealed ?? false)
        ? FaExpandControlPhase.revealed
        : _phase;
    final label = switch (phase) {
      FaExpandControlPhase.idle => strings.chatExpandHistory(
        control?.hasPayload ?? false,
      ),
      FaExpandControlPhase.loading => strings.chatExpandHistoryLoading,
      FaExpandControlPhase.revealed => strings.chatExpandHistoryRevealed,
      FaExpandControlPhase.unavailable => strings.chatCompactionUnavailable,
    };
    return Padding(
      key: const ValueKey('faChatExpandControl'),
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 4),
      child: Row(
        children: [
          if (phase != FaExpandControlPhase.unavailable) ...[
            Icon(
              phase == FaExpandControlPhase.loading
                  ? Icons.hourglass_top
                  : Icons.unfold_more,
              size: 14,
              color: dim?.color,
            ),
            const SizedBox(width: 8),
          ],
          Expanded(
            child: _phase == FaExpandControlPhase.unavailable
                ? Text(label, style: dim)
                : InkWell(
                    onTap: _activate,
                    borderRadius: BorderRadius.circular(8),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(vertical: 4),
                      child: Text(
                        label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: dim?.copyWith(
                          decoration: TextDecoration.underline,
                        ),
                      ),
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}

/// The reveal-control's lifecycle states.
enum FaExpandControlPhase { idle, loading, revealed, unavailable }
