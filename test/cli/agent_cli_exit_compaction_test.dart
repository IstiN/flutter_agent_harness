@TestOn('vm')
library;

/// gh-2507 — the end-of-run headless compaction (compact on exit): a
/// headless run whose raw history NEVER crossed the mid-run window
/// trigger still lands ONE compaction checkpoint after the drain, before
/// the session seals, so a cached factory session resumed for the next
/// leg starts with minimal cold-start tokens.
///
/// Pinned here:
/// - the floor — a trivial one-turn session stays untouched; a few
///   messages carrying one big tool result clear the token floor;
/// - the kill switch — `headless: compactOnExit: false` opts out (the
///   A/B knob for raw-resume-with-cache vs compacted-resume);
/// - the honest record — the pass appends its own hide record and the
///   exit notice is PERSISTED at the session leaf (an in-memory queue
///   would die with the process), naming the run-exit boundary;
/// - the resume simulation — the next headless run on the compacted
///   session starts with measurably fewer input tokens than on the raw
///   session, and the leg state (branch/PR/test verdicts) rides the
///   checkpoint summary without re-reading files;
/// - the cheap summarizer — with a separate smol role wired, the exit
///   digest rides the smol stream, never the main model;
/// - best-effort — a failed exit pass never fails a finished run.

import 'dart:async';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

// 131k window with the gh-241 fixture seam: the mid-run trigger sits at
// window − reserve (100) — never crossed by the ~12k-token fixture
// transcript, so the ONLY LM pass of the run is the exit pass.
const _window = 131072;

const _settings = CompactionSettings(
  enabled: true,
  reserveTokens: 100,
  keepRecentTokens: 100,
);

Model _model() => const Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: _window,
  maxTokens: 4096,
);

const _measured = OverheadCalibration(1.0, measured: true);

const _sessionName = 'exit-compaction-target';

void main() {
  late MemoryExecutionEnv env;
  late FakeCliIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = FakeCliIO();
    // The bulk of the raw history: a real `read` tool result (~48.6k
    // chars ≈ 12k estimated tokens) — big enough to clear the exit floor
    // (4096 transcript tokens), far below the mid-run trigger.
    env.writeFile('big.txt', List.filled(1080, 'x' * 45).join('\n'));
  });

  tearDown(() => io.close());

  AgentCli buildCli(
    FakeStreamFunction stream, {
    HeadlessConfig? headless,
    ModelRolesResolver? rolesResolver,
    String? homeDir,
    CompactionEngine compactionEngine = CompactionEngine.classic,
  }) => AgentCli(
    config: AgentCliConfig(
      systemPrompt: tinyPrompt,
      runtimeTools: tinyTools(const ['read', 'bash']),
      model: _model(),
      apiKey: '[REDACTED:Sensitive-Value]',
      env: env,
      sessionRoot: '/sessions',
      sessionName: _sessionName,
      providerKind: 'openai-completions',
      compactionEngine: compactionEngine,
      compactionSettings: _settings,
      initialOverheadCalibration: _measured,
      headless: headless ?? const HeadlessConfig(),
      modelRolesResolver: rolesResolver,
      homeDir: homeDir,
    ),
    io: io,
    streamFunction: stream.call,
  );

  /// One turn delegating to `read big.txt` — the executed tool result
  /// carries the ~12k estimated tokens of raw history.
  List<AssistantMessageEvent> bigReadTurn() => toolTurn([
    const ToolCall(id: 't1', name: 'read', arguments: {'path': 'big.txt'}),
  ]);

  /// The scripted exit-pass summary: the leg's key facts the next leg
  /// must be able to name without re-reading files (gh-2507 AC2).
  List<AssistantMessageEvent> exitSummaryTurn() => textTurn(
    'checkpoint: original ask "count the words"; branch ai/gh-2507; '
    'PR #42 open; tests green',
  );

  Future<List<SessionRecord>> recordsOnDisk() async {
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final sessions = await repo.list(cwd: '/work');
    final opened = await repo.open(singles(sessions));
    return opened.getEntries();
  }

  int requestTokensOf(Context context) =>
      estimateContextTokens(context.messages).tokens +
      estimateRequestOverheadTokens(
        context.systemPrompt,
        context.tools ?? const [],
      );

  String requestTextOf(Context context) => [
    for (final message in context.messages)
      if (message is UserMessage) messageText(message),
  ].join('\n');

  test(
    'a run below the mid-run trigger still lands an end-of-run '
    'compaction checkpoint (gh-2507 AC1)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        3,
        reason:
            'the turn + the ONE bounded exit compaction call — '
            'no mid-run pass ever fired (the trigger was never crossed)',
      );
      final records = await recordsOnDisk();
      // The honest record: the exit pass appended its own hide record
      // (the classic compaction boundary) — not a silent rewrite.
      expect(records.where(isHideRecord), isNotEmpty);
      // The exit notice is PERSISTED at the session leaf and names the
      // run-exit boundary, so the next leg's first request carries it.
      final noticeTexts = [
        for (final record in records)
          if (record is MessageRecord)
            if (messageText(
              record.message,
            ).contains('records hidden at run exit'))
              messageText(record.message),
      ];
      expect(noticeTexts, hasLength(1));
      expect(noticeTexts.single, startsWith('<system-notice>'));
      // The fixture writes no working set, so the notice carries the fix
      // clause (a working set would pin the "pinned — continue" one).
      expect(noticeTexts.single, contains('no working set yet'));
    },
  );

  test(
    'a trivial one-turn session stays untouched (the floor, gh-2507 AC1)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([textTurn('done')]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('hi');

      expect(exitCode, 0);
      expect(
        stream.calls,
        1,
        reason:
            'the smol summarization call must not cost more than the '
            'cold-start it saves — no exit pass under the floor',
      );
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
      expect(
        records.whereType<MessageRecord>().map((r) => messageText(r.message)),
        everyElement(isNot(contains('at run exit'))),
      );
    },
  );

  test(
    'compactOnExit: false is the kill switch — no exit pass, no notice',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(
        stream,
        headless: const HeadlessConfig(compactOnExit: false),
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(stream.calls, 2, reason: 'the raw history rides to the seal');
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isEmpty);
    },
  );

  test(
    'resume simulation: the next headless run on the compacted session '
    'starts with measurably fewer input tokens, and the leg state rides '
    'the summary (gh-2507 AC2)',
    timeout: const Timeout(Duration(seconds: 180)),
    () async {
      Future<int> leg2FirstRequestTokens({
        required HeadlessConfig headless,
        required String expectedSummaryNeedle,
      }) async {
        final leg1 = FakeStreamFunction([
          bigReadTurn(),
          textTurn('task complete: all files counted'),
          exitSummaryTurn(),
        ]);
        await buildCli(leg1, headless: headless).runHeadless('count the words');
        final leg2 = FakeStreamFunction([textTurn('resumed and answered')]);
        await buildCli(
          leg2,
          headless: headless,
        ).runHeadless('continue the leg');
        expect(leg2.calls, 1);
        expect(
          requestTextOf(leg2.contexts.single),
          contains(expectedSummaryNeedle),
          reason: 'the checkpoint summary is in the resumed context',
        );
        expect(
          requestTextOf(leg2.contexts.single),
          contains('records hidden at run exit'),
          reason: 'the persisted exit notice rides the first request',
        );
        return requestTokensOf(leg2.contexts.single);
      }

      final compacted = await leg2FirstRequestTokens(
        headless: const HeadlessConfig(),
        expectedSummaryNeedle: 'tests green',
      );
      final raw = await leg2FirstRequestTokens(
        headless: const HeadlessConfig(compactOnExit: false),
        expectedSummaryNeedle: 'count the words',
      );

      expect(
        compacted,
        lessThan(raw),
        reason: 'the compacted resume measurably undercuts the raw resume',
      );
    },
  );

  test(
    'a lone huge prompt clears no floor — the assignment never folds',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([textTurn('answered the huge ask')]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('ask ' * 4000);

      expect(exitCode, 0);
      expect(
        stream.calls,
        1,
        reason:
            'the floor measures FOLDABLE history — everything before '
            'the newest real user turn — and there is nothing behind the '
            'assignment to fold',
      );
    },
  );

  test(
    'a failed exit pass never fails a finished run (best-effort)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      List<AssistantMessageEvent> errorTurn() {
        final failed = testAssistant(
          content: const [TextContent(text: 'provider exploded')],
          stopReason: StopReason.error,
          errorMessage: 'provider exploded',
        );
        return [
          StartEvent(partial: testAssistant()),
          DoneEvent(reason: StopReason.error, message: failed),
        ];
      }

      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        errorTurn(),
      ]);
      final cli = buildCli(stream);

      final exitCode = await cli.runHeadless('count the words');

      expect(
        exitCode,
        0,
        reason:
            'the turn finished; the exit pass is '
            'best-effort — a dead summarizer must not flip the verdict',
      );
      expect(io.out.toString(), contains('exit compaction failed'));
    },
  );

  test(
    'the exit-pass snapshot read failing never flips a finished run '
    '(best-effort covers the session I/O around the pass)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final repo = _FaultRepo(
        JsonlSessionRepo(fs: env, sessionsRoot: '/sessions'),
      );
      // Arm while the 'task complete' turn streams: its request build
      // has already read entries; the next getEntries is the exit
      // pass's own snapshot.
      final stream = _HookedStream(
        [
          bigReadTurn(),
          textTurn('task complete: all files counted'),
          exitSummaryTurn(),
        ],
        (callIndex) {
          if (callIndex == 1) repo.faults.failSnapshotRead = true;
        },
      );
      final cli = buildCli(stream);
      cli.repoForTest = repo;

      final exitCode = await cli.runHeadless('count the words');

      expect(
        exitCode,
        0,
        reason:
            'the getEntries() snapshot sits before the compaction call '
            'but inside the same best-effort guard — a finished run '
            'keeps its verdict (gh-1589 semantics)',
      );
      expect(io.out.toString(), contains('exit compaction failed'));
    },
  );

  test(
    'the persisted exit notice failing to write never flips a finished '
    'run (best-effort covers the post-hide notice persist)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        exitSummaryTurn(),
      ]);
      final cli = buildCli(stream);
      cli.repoForTest = _FaultRepo(
        JsonlSessionRepo(fs: env, sessionsRoot: '/sessions'),
        failNoticePersist: true,
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(
        exitCode,
        0,
        reason:
            'the notice persist is a session append AFTER the guarded '
            'pass — under a full disk it must stay one dim line, not '
            'exit 1 on a successful run',
      );
      expect(io.out.toString(), contains('exit compaction failed'));
    },
  );

  test(
    'a session dropped before the exit pass still names its skip on the '
    'diagnostic log — the no-session reason reaches the A/B log',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      AgentCli? cliRef;
      // Swap the session out while the last turn streams: its request
      // build already ran, and the exit pass then gates on
      // `hasSession: false`.
      final stream = _HookedStream(
        [bigReadTurn(), textTurn('task complete: all files counted')],
        (callIndex) {
          if (callIndex == 1) cliRef?.sessionForTest = null;
        },
      );
      final cli = buildCli(stream, homeDir: '/home');
      cliRef = cli;

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      final log =
          (await env.readTextFile('/home/.fah/logs/fa.log')).valueOrNull ?? '';
      expect(
        log,
        contains('exit-compaction skipped'),
        reason:
            'every skip names itself on the diagnostic log — the line '
            'the A/B measurement reads — including the null-session bail',
      );
      expect(log, contains('no session'));
    },
  );

  test(
    'with a separate smol role wired, the exit digest rides the smol '
    'stream — never the main model (gh-2507: the cheap summarizer)',
    timeout: const Timeout(Duration(seconds: 120)),
    () async {
      final smolStream = FakeStreamFunction([exitSummaryTurn()]);
      final resolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: {
            smolModelRole: [
              const ModelRef(
                provider: 'anthropic',
                modelId: 'test-smol',
                contextWindow: 34000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
        streamFactory: (kind, apiKey) => smolStream.call,
      );
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(stream, rolesResolver: resolver);

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        2,
        reason: 'the exit pass never touches the main stream',
      );
      expect(smolStream.calls, 1, reason: 'ONE bounded smol digest call');
      final records = await recordsOnDisk();
      expect(records.where(isHideRecord), isNotEmpty);
    },
  );

  /// A VALID hand-over reply (the `## Open User Requests` heading is
  /// graded — a missing heading buys ONE corrective retry): the transfer
  /// text rides after the `## Hand-over` heading.
  List<AssistantMessageEvent> handOverSummaryTurn() => textTurn(
    '## Open User Requests\n- none open\n## Hand-over\n'
    'checkpoint: original ask "count the words"; branch ai/gh-2507; '
    'PR #42 open; tests green',
  );

  test(
    'structured engine + no smol role: the exit fold rides the warm-cache '
    'merged hand-over — ONE call replaying the S0 prefix (gh-2895 AC4)',
    timeout: const Timeout(Duration(seconds: 180)),
    () async {
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
        handOverSummaryTurn(),
      ]);
      final cli = buildCli(
        stream,
        compactionEngine: CompactionEngine.structured,
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        3,
        reason:
            'the turn + the ONE bounded exit fold — the merged '
            'hand-over rides the main stream (the session model) over '
            'the S0 prefix',
      );
      final exitCall = stream.contexts.last;
      // The merged hand-over REPLAYS the S0 prefix (the original
      // assignment and its tool result ride as history) and appends the
      // hand-over instruction — never the flat serialized digest prompt
      // of the standalone path (1 message, 0 cache hits).
      expect(
        exitCall.messages.map(messageText).join('\n'),
        contains('count the words'),
        reason: 'the S0 prefix rides the request (cache-warm)',
      );
      expect(exitCall.messages.length, greaterThan(1));
      expect(
        messageText(exitCall.messages.last),
        isNot(contains('[User]:')),
        reason: 'no serialized-conversation digest prompt',
      );
    },
  );

  test(
    'structured engine + a DISTINCT smol role: the exit digest still '
    'rides the smol stream standalone (gh-2895 AC4, mode table row 3)',
    timeout: const Timeout(Duration(seconds: 180)),
    () async {
      final smolStream = FakeStreamFunction([exitSummaryTurn()]);
      final resolver = ModelRolesResolver(
        config: ModelRolesConfig(
          roles: {
            smolModelRole: [
              const ModelRef(
                provider: 'anthropic',
                modelId: 'test-smol',
                contextWindow: 34000,
                maxTokens: 128,
              ),
            ],
          },
        ),
        secrets: const {'ANTHROPIC_API_KEY': 'test-key'},
        streamFactory: (kind, apiKey) => smolStream.call,
      );
      final stream = FakeStreamFunction([
        bigReadTurn(),
        textTurn('task complete: all files counted'),
      ]);
      final cli = buildCli(
        stream,
        compactionEngine: CompactionEngine.structured,
        rolesResolver: resolver,
      );

      final exitCode = await cli.runHeadless('count the words');

      expect(exitCode, 0);
      expect(
        stream.calls,
        2,
        reason: 'the exit pass never touches the main stream',
      );
      expect(smolStream.calls, 1, reason: 'ONE bounded smol digest call');
      // Standalone digest shape: ONE flat serialized prompt on smol.
      expect(smolStream.contexts.single.messages, hasLength(1));
    },
  );
}

/// Single-session guard with a readable failure — the helper every test
/// reads the sealed file through.
SessionMetadata singles(List<SessionMetadata> sessions) {
  if (sessions.length != 1) {
    throw StateError('expected exactly one session, got ${sessions.length}');
  }
  return sessions.single;
}

/// The exit-pass fault switches (the review-thread regression seam): the
/// snapshot read ([SessionStorage.getEntries]) the pass takes before its
/// compaction call. The stream arms it mid-run — a shared mutable switch
/// is deterministic here because the arm lands while a scripted turn
/// streams: every request build has already read its entries (a request
/// build precedes its stream call), so arming during the turn BEFORE the
/// exit pass puts the fault live for the pass's own snapshot and nothing
/// earlier (arming any later lands inside the guarded compaction pass).
final class _ExitFaults {
  var failSnapshotRead = false;
}

/// A [FakeStreamFunction] that reports every call index before serving
/// the scripted turn — each test arms its fault at the exact turn it
/// names.
final class _HookedStream extends FakeStreamFunction {
  _HookedStream(super.turns, this._onCall);

  final void Function(int callIndex) _onCall;

  @override
  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    _onCall(calls);
    return super.call(model, context, cancelToken: cancelToken);
  }
}

/// The storage fault seam: forwards everything to [inner] except the two
/// exit-pass failures the review thread pins — the snapshot read (armed
/// via [_ExitFaults]) and the persisted post-hide notice append (the
/// record carrying the `records hidden at run exit` needle — only that
/// record of the whole run matches).
final class _FaultStorage implements SessionStorage {
  _FaultStorage(this._inner, this._faults, {required this.failNoticePersist});

  final SessionStorage _inner;
  final _ExitFaults _faults;
  final bool failNoticePersist;
  var _snapshotFaultSpent = false;

  @override
  Future<List<SessionRecord>> getEntries() async {
    if (_faults.failSnapshotRead && !_snapshotFaultSpent) {
      _snapshotFaultSpent = true;
      throw StateError('disk full reading the session file');
    }
    return _inner.getEntries();
  }

  @override
  Future<void> appendEntry(SessionRecord record) async {
    if (failNoticePersist &&
        record is MessageRecord &&
        messageText(record.message).contains('records hidden at run exit')) {
      throw StateError('disk full appending the exit notice');
    }
    return _inner.appendEntry(record);
  }

  @override
  Future<SessionMetadata> getMetadata() => _inner.getMetadata();

  @override
  Future<String?> getLeafId() => _inner.getLeafId();

  @override
  Future<void> setLeafId(String? leafId) => _inner.setLeafId(leafId);

  @override
  Future<String> createEntryId() => _inner.createEntryId();

  @override
  Future<SessionRecord?> getEntry(String id) => _inner.getEntry(id);

  @override
  Future<List<SessionRecord>> findEntries(String type) =>
      _inner.findEntries(type);

  @override
  Future<String?> getLabel(String id) => _inner.getLabel(id);

  @override
  Future<List<SessionRecord>> getPathToRoot(String? leafId) =>
      _inner.getPathToRoot(leafId);
}

/// The repo seam: decorates every session it hands out with
/// [_FaultStorage] (the CLI boots its session through the repo, so the
/// faults reach the exit pass without swapping a live session mid-run).
final class _FaultRepo implements SessionRepo {
  _FaultRepo(this._inner, {this.failNoticePersist = false});

  final SessionRepo _inner;
  final _ExitFaults _faults = _ExitFaults();
  final bool failNoticePersist;

  /// The fault switches the scripted stream arms mid-run.
  _ExitFaults get faults => _faults;

  Session _decorate(Session session) => session.decorateStorage(
    (storage) =>
        _FaultStorage(storage, _faults, failNoticePersist: failNoticePersist),
  );

  @override
  Future<Session> create(JsonlSessionCreateOptions options) async =>
      _decorate(await _inner.create(options));

  @override
  Future<Session> open(
    SessionMetadata metadata, {
    bool windowed = false,
    bool wholeFileOnly = false,
  }) async => _decorate(
    await _inner.open(
      metadata,
      windowed: windowed,
      wholeFileOnly: wholeFileOnly,
    ),
  );

  @override
  Future<List<SessionMetadata>> list({String? cwd}) => _inner.list(cwd: cwd);

  @override
  Future<List<SessionMetadata>> listArchived({String? cwd}) =>
      _inner.listArchived(cwd: cwd);

  @override
  Future<void> delete(SessionMetadata metadata, {String actor = 'unknown'}) =>
      _inner.delete(metadata, actor: actor);

  @override
  Future<Session> fork(
    SessionMetadata source, {
    required String cwd,
    String? entryId,
    ForkPosition position = ForkPosition.before,
    String? id,
    String? parentSessionPath,
    Map<String, dynamic>? metadata,
  }) async => _decorate(
    await _inner.fork(
      source,
      cwd: cwd,
      entryId: entryId,
      position: position,
      id: id,
      parentSessionPath: parentSessionPath,
      metadata: metadata,
    ),
  );
}
