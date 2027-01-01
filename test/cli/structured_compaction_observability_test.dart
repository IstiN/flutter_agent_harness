import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// Issue #438 — structured compaction must be observable on stderr.
///
/// An orchestrator watching stderr (the dmtools CI loop) must be able to
/// distinguish «compacted and still working» from «hung»: every structured
/// fold prints a receipt whose counters match the session's fold records
/// (hidden_range ids / checkpoint covered messages), and the receipts
/// alone (no session file) classify «alive, compacted N times».
void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
    // Three huge files, read one per turn: the executed tool results
    // (~12.3k estimated tokens each) blow the 40k window on the third
    // read — the over-window guard refuses the next request. gh-209:
    // with only three tool turns the whole transcript (7 ledger
    // entries) sits INSIDE the deterministic relief's protected tail
    // (8 entries), so the relief has nothing to hide, the trim valve
    // declines (the newest result dwarfs the keep region), and the
    // relief writes NO records — every fold the fixture asserts on
    // comes from the receipted structured engine (the settle funnel at
    // the turn boundary), keeping the issue #438 contract intact.
    for (var i = 1; i <= 3; i++) {
      env.writeFile('big$i.txt', List.filled(1200, 'x' * 40).join('\n'));
    }
  });

  tearDown(() => io.close());

  /// The content-aware fake: agent requests get the next scripted `read`
  /// tool call, hide-judge requests (the context-hygiene judge system
  /// prompt) get hide picks over the oldest pairs, checkpoint/summarizer
  /// requests get a text summary, and the closing agent turn gets the
  StreamFunction foldRun() {
    var nextFile = 1;
    List<AssistantMessageEvent> answer(Context context) {
      final system = context.systemPrompt ?? '';
      // GOAL #2394: the merged hand-over call (the default without a smol
      // role) answers with a valid transfer; no hides, so one fold record
      // per pass.
      if (isHandOverCall(context)) {
        return textTurn(
          handOverReplyFor(context, text: 'checkpoint: the file counting'),
        );
      }
      if (system.contains('context-hygiene judge')) {
        return textTurn('[2, 3, 4, 5, 6, 7, 8, 9, 10, 11]');
      }
      final last = context.messages.last;
      final text = last is UserMessage
          ? (last.content is String
                ? last.content as String
                : (last.content as List<Object>)
                      .whereType<TextContent>()
                      .map((b) => b.text)
                      .join())
          : '';
      if (text.contains('<conversation>') || system.contains('hand off')) {
        return textTurn('checkpoint: the file counting investigation');
      }
      if (nextFile > 3) return textTurn('done: all files counted');
      final file = nextFile++;
      return toolTurn([
        ToolCall(
          id: 't$file',
          name: 'read',
          arguments: {'path': 'big$file.txt'},
        ),
      ]);
    }

    return (model, context, {cancelToken}) {
      final events = answer(context);
      final stream = AssistantMessageEventStream();
      for (final event in events) {
        stream.push(event);
      }
      stream.end();
      return stream;
    };
  }

  AgentCli buildCli(
    StreamFunction stream, {
    bool showCompactionDetails = false,
  }) => AgentCli(
    config: AgentCliConfig(
      // gh-2411: overflow through messages, not overhead — with the
      // real CLI prompt (~14.4k tokens) the guard would already refuse
      // the request after the SECOND read, one turn early.
      systemPrompt: tinyPrompt,
      runtimeTools: tinyTools(const ['read', 'bash']),
      model: const Model(
        id: 'tiny-window',
        api: 'test-api',
        provider: 'test-provider',
        baseUrl: 'https://example.test',
        contextWindow: 40000,
        maxTokens: 4096,
      ),
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      providerKind: 'openai-completions',
      compactionSettings: const CompactionSettings(
        enabled: true,
        reserveTokens: 2000,
        keepRecentTokens: 2000,
      ),
      // gh-1636: the full receipt block (records + summary) is the
      // opt-in; the default receipt is the one-line marker.
      showCompactionDetails: showCompactionDetails,
    ),
    io: io,
    streamFunction: stream.call,
  );

  Future<Session> openRunSession() async {
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final sessions = await repo.list(cwd: '/work');
    return repo.open(sessions.single);
  }

  test(
    'IT-stderr-receipt: every fold prints a receipt whose counters match '
    'the session fold records',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final cli = buildCli(foldRun());
      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0, reason: 'the turn finished after the folds');
      final stderrText = io.out.toString();
      expect(stderrText, contains('done: all files counted'));

      final session = await openRunSession();
      final entries = await session.getEntries();
      final hiddenRanges = entries.whereType<HiddenRangeRecord>().toList();
      final checkpoints = entries.whereType<CompactCheckpointRecord>().toList();
      expect(
        hiddenRanges.length + checkpoints.length,
        greaterThanOrEqualTo(1),
        reason: 'the fixture must really fold',
      );

      // One receipt per fold event — no silent folds (the issue #438
      // fixture: five folds, zero compaction lines). The gh-1636 default
      // receipt is the ONE-LINE marker (`● auto-compacted …: N → M
      // tokens (F freed · P%)`) — the counters moved behind the
      // `tui.showCompactionDetails` opt-in (asserted below). gh-2507: the
      // compact-on-exit pass's receipt carries its own `compacted at
      // exit` header and counts as a fold receipt the same way.
      final receipts = RegExp(
        r'^● (?:auto-compacted|compacted at exit)',
        multiLine: true,
      ).allMatches(stderrText).length;
      final foldRecords = hiddenRanges.length + checkpoints.length;
      expect(
        receipts,
        greaterThanOrEqualTo(foldRecords),
        reason:
            'stderr must carry a receipt per fold '
            '($receipts receipts for $foldRecords session fold records '
            '— structured checkpoint folds plus any classic exit fold):\n'
            '$stderrText',
      );
      // Each one-liner is still honest about the token movement.
      final markerLines = RegExp(
        r'^● (?:auto-compacted|compacted at exit).*: '
        r'(\d+) → (\d+) tokens \((\d+) freed',
        multiLine: true,
      ).allMatches(stderrText);
      expect(markerLines.length, receipts, reason: stderrText);
      // The default receipt carries NO checkpoint text and no counters.
      expect(stderrText, isNot(contains('records: ')), reason: stderrText);
      expect(stderrText, isNot(contains('```')), reason: stderrText);
    },
  );

  test(
    'IT-stderr-receipt-details: with tui.showCompactionDetails the '
    'receipt counters match the session fold records',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final cli = buildCli(foldRun(), showCompactionDetails: true);
      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0, reason: 'the turn finished after the folds');
      final stderrText = io.out.toString();

      final session = await openRunSession();
      final entries = await session.getEntries();
      final hiddenRanges = entries.whereType<HiddenRangeRecord>().toList();
      final checkpoints = entries.whereType<CompactCheckpointRecord>().toList();
      expect(
        hiddenRanges.length + checkpoints.length,
        greaterThanOrEqualTo(1),
        reason: 'the fixture must really fold',
      );

      // Honest counters: the receipts' hidden counts sum to the records
      // the session's hidden_range records actually cover, and the
      // summarized counts to the checkpoints' covered message records —
      // «0 hidden» while work happened is the issue fixture lie.
      final sessionHidden = hiddenRanges.fold(
        0,
        (sum, r) => sum + r.recordIds.length,
      );
      final sessionSummarized = checkpoints.fold(0, (sum, c) {
        final byId = {for (final e in entries) e.id: e};
        return sum +
            c.coversRecordIds.where((id) {
              final record = byId[id];
              return record is MessageRecord;
            }).length;
      });
      final claimedHidden = RegExp(r'records: (\d+) hidden')
          .allMatches(stderrText)
          .fold(0, (sum, m) => sum + int.parse(m.group(1)!));
      final claimedSummarized = RegExp(r'· (\d+) summarized')
          .allMatches(stderrText)
          .fold(0, (sum, m) => sum + int.parse(m.group(1)!));
      // gh-2507: the compact-on-exit pass may land through the classic
      // residual fallback (the structured ladder declined a post-fold
      // under-trigger tail) — its fold record is a `compaction`, whose
      // counters are the ENTRIES before the kept boundary and the
      // message records among them. The session side sums both kinds.
      final recordIndex = <String, int>{
        for (var i = 0; i < entries.length; i++) entries[i].id: i,
      };
      var classicHidden = 0;
      var classicSummarized = 0;
      for (final record in entries.whereType<CompactionRecord>()) {
        final keptIndex = recordIndex[record.firstKeptEntryId] ?? 0;
        if (keptIndex <= 0) continue;
        classicHidden += keptIndex;
        classicSummarized += entries
            .take(keptIndex)
            .whereType<MessageRecord>()
            .length;
      }
      expect(
        claimedHidden,
        sessionHidden + classicHidden,
        reason:
            'hidden counters must match the session hidden_ranges plus '
            'the classic folds (claimed $claimedHidden, session holds '
            '${sessionHidden + classicHidden}):\n$stderrText',
      );
      expect(
        claimedSummarized,
        sessionSummarized + classicSummarized,
        reason:
            'summarized counters must match the checkpoints\' covered '
            'message records plus the classic folds (claimed '
            '$claimedSummarized, session holds '
            '${sessionSummarized + classicSummarized}):\n$stderrText',
      );
    },
  );

  test(
    'E2E-watcher: stderr alone classifies «alive, compacted N times»',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final cli = buildCli(foldRun());
      await cli.runHeadless('count the words');

      // The external watcher's whole view: the stderr text — no session
      // file access.
      final verdict = classifyWatchedRun(io.out.toString());
      expect(verdict.alive, isTrue, reason: 'the run finished its task');

      final foldEvents = (await (await openRunSession()).getEntries())
          .where((r) => r is HiddenRangeRecord || r is CompactCheckpointRecord)
          .length;
      expect(
        verdict.compactions,
        foldEvents,
        reason:
            'the watcher counts fold receipts — one per session '
            'hidden_range/checkpoint record',
      );
    },
  );
}

/// What a stderr-watching orchestrator can tell about a run (issue #438
/// AC6): alive/dead and how many compaction folds it saw — from the
/// receipt lines alone.
({bool alive, int compactions}) classifyWatchedRun(String stderr) {
  // gh-2895: the exit fold rides the structured engine now — its
  // receipt names itself `compacted at exit` (gh-2507) and counts as a
  // fold receipt the same way the mid-run `auto-compacted` line does
  // (the sibling IT-stderr-receipt assertion below already counts both).
  final compactions = RegExp(
    r'^● (?:auto-compacted|compacted at exit)',
    multiLine: true,
  ).allMatches(stderr).length;
  return (alive: stderr.contains('done:'), compactions: compactions);
}
