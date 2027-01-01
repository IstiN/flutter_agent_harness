/// Headless HEP (`--output events`) integration through the real
/// [AgentCli.runHeadless] — issue #155.
///
/// Pins the backend-mode contract at the CLI layer: the HepWriter emits the
/// ordered frame stream, attachments ride the first user message, SIGINT
/// abort yields a `cancelled` frame (and, with the events profile, the
/// partial transcript persists), compaction surfaces frames, and WITHOUT
/// the writer stdout stays byte-identical prose (REG).
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/cli/headless_config.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

const _model = Model(
  id: 'test-model',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 100000,
  maxTokens: 4096,
);

/// Window 16384: the ~10000-token answer pushes the post-turn request size
/// (transcript + the ~3.4k system-prompt/tool-schema overhead of the
/// gh-2411 fixture seam, while unanchored) over the compaction threshold
/// at 12288 (same shape as the auto-compact suite).
const _tinyWindow = Model(
  id: 'tiny',
  api: 'test-api',
  provider: 'test-provider',
  baseUrl: 'https://example.test',
  contextWindow: 16384,
  maxTokens: 4096,
);

AssistantMessage _assistant({
  List<ContentBlock> content = const [],
  StopReason stopReason = StopReason.stop,
  String? errorMessage,
}) {
  return AssistantMessage(
    content: content,
    api: 'test-api',
    provider: 'test-provider',
    model: 'test-model',
    usage: Usage.zero,
    stopReason: stopReason,
    errorMessage: errorMessage,
    timestamp: DateTime.utc(2026),
  );
}

/// A turn that ends with a provider cap refusal (gh-1680 shape): the
/// error text classifies as a message-cap refusal (`too many messages`
/// = cap-unknown, no parseable limit).
List<AssistantMessageEvent> _capRefusalTurn(String error) {
  final msg = _assistant(stopReason: StopReason.error, errorMessage: error);
  return [
    StartEvent(partial: msg),
    ErrorEvent(reason: StopReason.error, error: msg),
  ];
}

/// A turn that hangs until cancelled, then reports aborted.
class _AbortableStreamFunction {
  var started = false;

  AssistantMessageEventStream call(
    Model model,
    Context context, {
    CancelToken? cancelToken,
  }) {
    started = true;
    final stream = AssistantMessageEventStream();
    stream.push(StartEvent(partial: _assistant()));
    cancelToken?.onCancel.then((_) {
      stream.push(
        ErrorEvent(
          reason: StopReason.aborted,
          error: _assistant(
            stopReason: StopReason.aborted,
            errorMessage: 'Operation aborted',
          ),
        ),
      );
      stream.end();
    });
    return stream;
  }
}

/// Headless IO with the stdout/stderr channel split.
class _HeadlessIO implements CliIO {
  final _interrupts = StreamController<void>.broadcast();
  final out = StringBuffer();
  final diag = StringBuffer();
  var eventsMode = false;

  @override
  bool get isInteractive => false;

  @override
  int columns = 80;

  @override
  int rows = 24;

  @override
  Stream<String> get lines => const Stream.empty();

  @override
  Stream<void> get interrupts => _interrupts.stream;

  @override
  Stream<KeyEvent> get keys => const Stream<KeyEvent>.empty();

  @override
  bool get supportsRawMode => false;

  @override
  void write(String text) {
    if (!eventsMode) out.write(text);
  }

  @override
  void writeln(String text) => diag.write('$text\n');

  void interrupt() => _interrupts.add(null);

  Future<void> close() => _interrupts.close();
}

Future<void> _waitFor(bool Function() condition, {String? reason}) async {
  for (var i = 0; i < 400; i++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('timed out waiting: ${reason ?? 'condition'}');
}

void main() {
  late MemoryExecutionEnv env;
  late _HeadlessIO io;

  setUp(() {
    env = MemoryExecutionEnv(cwd: '/work');
    io = _HeadlessIO();
  });

  tearDown(() => io.close());

  AgentCli cliFor(
    StreamFunction streamFunction, {
    Model model = _model,
    bool persistAbortedPartials = false,
    // gh-2411: the compaction suites overflow through MESSAGES — with
    // the real CLI prompt the ~14.4k-token fixed overhead alone crosses
    // the 16384 window's 12288 trigger: the soft-window regime, where no
    // compaction run opens by design.
    bool tinyOverhead = false,
    // gh-2892: the exit pass skips unnamed print runs (session-reuse
    // intent); these HEP-counting tests predate that gate and pin the
    // pre-gh-2892 unnamed-run folding, so they force 'always'.
    HeadlessConfig headless = const HeadlessConfig(compactOnExitAlways: true),
  }) {
    return AgentCli(
      config: AgentCliConfig(
        model: model,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        persistAbortedPartials: persistAbortedPartials,
        systemPrompt: tinyOverhead ? tinyPrompt : null,
        runtimeTools: tinyOverhead ? tinyTools(const ['read']) : null,
        headless: headless,
      ),
      io: io,
      streamFunction: streamFunction,
    );
  }

  Future<List<SessionRecord>> sessionEntries() async {
    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final sessions = await repo.list(cwd: '/work');
    if (sessions.isEmpty) return const [];
    final session = await repo.open(sessions.first);
    return session.getEntries();
  }

  test(
    'events run: header first, ordered frames, stdout stays empty',
    () async {
      final fake = FakeStreamFunction([
        toolTurn([
          ToolCall(
            id: 'c1',
            name: 'read',
            arguments: const {'path': 'notes.txt'},
          ),
        ]),
        textTurn('done reading'),
      ]);
      final cli = cliFor(fake.call);
      // The host wraps the IO for stdout purity (bin/fah.dart does the
      // same in events mode): deltas ride frames, prose rides diagnostics.
      io.eventsMode = true;
      final frames = <String>[];
      final hep = HepWriter(emit: frames.add, fahVersion: 'test');

      final code = await cli.runHeadless('read notes.txt', hep: hep);

      expect(code, 0);
      // Stdout carries NOTHING but the HEP stream: the writer owns stdout;
      // prose goes to the diagnostics channel only.
      expect(io.out.toString(), isEmpty);

      final parsed = [
        for (final line in frames) jsonDecode(line) as Map<String, dynamic>,
      ];
      expect(parsed.first['type'], 'hep_header');
      expect(parsed.first['session'], isNotNull);
      expect(parsed.first['hep'], 'v1');
      expect(parsed.first['fah'], 'test');
      expect(
        parsed.map((f) => f['type']),
        containsAllInOrder([
          'hep_header',
          'agent_start',
          'message_start',
          'tool_start',
          'turn_done',
          'turn_done',
        ]),
      );
      // The last frame is the final turn_done with the assistant text.
      final last = parsed.last;
      expect(last['type'], 'turn_done');
      expect(last['message'], 'done reading');
      // The session persisted like any headless run.
      final messages = (await sessionEntries()).whereType<MessageRecord>();
      expect(messages, isNotEmpty);
    },
  );

  test('REG: without a HepWriter stdout stays prose (no frames)', () async {
    final fake = FakeStreamFunction([textTurn('plain answer')]);
    final cli = cliFor(fake.call);

    final code = await cli.runHeadless('hi');

    expect(code, 0);
    expect(io.out.toString(), 'plain answer\n');
    expect(
      io.out.toString().split('\n').every((line) {
        if (line.trim().isEmpty) return true;
        try {
          final decoded = jsonDecode(line);
          return decoded is! Map<String, dynamic>;
        } on FormatException {
          return true;
        }
      }),
      isTrue,
      reason: 'stdout must stay human prose without --output events',
    );
  });

  test('attachments ride the first user message as image blocks', () async {
    final fake = FakeStreamFunction([textTurn('seen')]);
    final cli = cliFor(fake.call);

    final code = await cli.runHeadless(
      'what is in the photo',
      images: const [ImageContent(data: 'cGhvdG8=', mimeType: 'image/jpeg')],
    );

    expect(code, 0);
    final request = fake.contexts.single;
    final user = request.messages.whereType<UserMessage>().first;
    final blocks = user.content as List<ContentBlock>;
    final image = blocks.singleWhere((b) => b is ImageContent) as ImageContent;
    expect(image.data, 'cGhvdG8=');
    expect(image.mimeType, 'image/jpeg');
    // The prompt text rides alongside, plus the F3 label of the in-place
    // image.
    final texts = blocks.whereType<TextContent>().toList();
    expect(texts, hasLength(2));
    expect(texts[0].text, 'what is in the photo');
    expect(texts[1].text, '[Image 0]');
  });

  test(
    'interrupt mid-run: cancelled frame, exit 130, partial persisted',
    () async {
      final fake = _AbortableStreamFunction();
      final cli = cliFor(fake.call, persistAbortedPartials: true);
      final frames = <String>[];
      final hep = HepWriter(emit: frames.add, fahVersion: 'test');

      final run = cli.runHeadless('hang', hep: hep);
      await _waitFor(() => fake.started, reason: 'stream started');
      io.interrupt();

      expect(await run, 130);
      expect(frames.last, contains('"type":"cancelled"'));
      // The aborted partial assistant message persisted to the JSONL (the
      // backend-mode cancel contract) — and the user message always does.
      final messages = (await sessionEntries()).whereType<MessageRecord>();
      expect(messages.first.message.role, 'user');
      expect(messages.last.message.role, 'assistant');
    },
  );

  test('compaction over threshold emits compaction_start/end frames', () async {
    final fake = FakeStreamFunction([
      // gh-2411 + #2416: ~12.5k tokens — the slim manifest shrank the
      // seam's fixed overhead (~1.9k), so the answer grew to keep the
      // post-turn request over the 12288 trigger, under the 16384 window.
      textTurn('a' * 50000),
      textTurn('AUTO SUMMARY'),
    ]);
    final cli = cliFor(fake.call, model: _tinyWindow, tinyOverhead: true);
    final frames = <String>[];
    final hep = HepWriter(emit: frames.add, fahVersion: 'test');

    final code = await cli.runHeadless('q', hep: hep);

    expect(code, 0);
    final types = [
      for (final line in frames)
        (jsonDecode(line) as Map<String, dynamic>)['type'] as String,
    ];
    expect(types, contains('compaction_start'));
    final end = frames
        .map((l) => jsonDecode(l) as Map<String, dynamic>)
        .firstWhere((f) => f['type'] == 'compaction_end');
    expect(end['tokens_freed'] as int, greaterThanOrEqualTo(0));
    // Frames stay balanced.
    expect(
      types.where((t) => t == 'compaction_start').length,
      types.where((t) => t == 'compaction_end').length,
    );
  });

  test('one-pass compaction run counts passes, bracket balanced '
      '(issue #2273)', () async {
    // A pass-carrying run: every engine receipt counts toward the counter
    // (the runs themselves must not — pinned at 0 by the zero-pass test
    // below), and the bracket stays balanced with honest freed numbers.
    // The foldable material is a tool group of the run's own turn
    // (gh-2411: the newest user turn is pinned and never folds, so a
    // lone prompt-and-answer transcript has nothing to checkpoint).
    // #2416: ~12.4k tokens — the slim manifest shrank the seam's fixed
    // overhead (~1.9k), so the result grew to keep the post-turn request
    // over the 12288 trigger, under the 16384 window.
    env.writeFile('big.txt', List.filled(1100, 'x' * 45).join('\n'));
    final fake = FakeStreamFunction([
      toolTurn([
        const ToolCall(id: 'c1', name: 'read', arguments: {'path': 'big.txt'}),
      ]),
      textTurn('done reading'),
      textTurn('AUTO SUMMARY'),
      textTurn('AUTO SUMMARY'),
      textTurn('AUTO SUMMARY'),
      textTurn('AUTO SUMMARY'),
      textTurn('mem'),
    ]);
    final cli = cliFor(fake.call, model: _tinyWindow, tinyOverhead: true);
    io.eventsMode = true;
    final frames = <String>[];
    final hep = HepWriter(emit: frames.add, fahVersion: 'test');

    final code = await cli.runHeadless('q', hep: hep);

    expect(code, 0);
    expect(cli.compactionPassesStartedForTest, greaterThanOrEqualTo(1));
    final parsed = [
      for (final line in frames) jsonDecode(line) as Map<String, dynamic>,
    ];
    final types = [for (final f in parsed) f['type'] as String];
    expect(
      types.where((t) => t == 'compaction_start'),
      hasLength(2),
      reason:
          'the mid-run pass plus the gh-2507 compact-on-exit pass — '
          'each opens its own HEP bracket',
    );
    final ends = parsed.where((f) => f['type'] == 'compaction_end').toList();
    expect(ends, hasLength(2));
    expect([
      for (final end in ends) end['tokens_freed'] as int,
    ], everyElement(greaterThanOrEqualTo(0)));
  });

  test('zero-pass structured run closes its bracket without counting a run '
      'as a pass (issue #2273)', () async {
    // Drive the real pre-flight gate with an over-trigger transcript, then
    // shrink the live state between that gate and the engine's own estimate.
    // This is the documented gate/engine divergence window, not a synthetic
    // hook call: compaction_start has opened the HEP bracket, but the
    // structured engine now sees an under-trigger transcript and returns
    // without a pass or provider call.
    final fake = FakeStreamFunction([textTurn('healthy answer')]);
    final cli = cliFor(fake.call, model: _tinyWindow, tinyOverhead: true);
    io.eventsMode = true;
    final frames = <String>[];
    var compactionStarts = 0;
    void emit(String line) {
      frames.add(line);
      final frame = jsonDecode(line) as Map<String, dynamic>;
      switch (frame['type']) {
        case 'hep_header':
          // The header fires after session initialization and before the
          // pre-flight gate. An older ~12500-token turn plus the ~1.9k
          // overhead (#2416: the slim manifest's seam footprint) crosses
          // the 16384-token model's 12288-token compaction trigger. The
          // newest user turn stays small on purpose (gh-2411): a lone
          // huge user turn IS the soft-window regime, where the gate
          // stands down before any run opens.
          cli.agent.state.messages = [
            UserMessage.text('a' * 50000),
            UserMessage.text('q'),
          ];
        case 'compaction_start':
          compactionStarts++;
          // The gate has committed to a run; the engine re-estimates after
          // this mutation and takes its genuine zero-pass terminal path.
          cli.agent.state.messages = [UserMessage.text('tiny')];
      }
    }

    final hep = HepWriter(emit: emit, fahVersion: 'test');
    expect(await cli.runHeadless('q', hep: hep), 0);

    expect(compactionStarts, 1);
    expect(
      fake.calls,
      1,
      reason: 'only the user turn reached the provider; compaction ran no pass',
    );
    final compactionFrames = [
      for (final line in frames) jsonDecode(line) as Map<String, dynamic>,
    ].where((f) => (f['type'] as String).startsWith('compaction_')).toList();
    expect(compactionFrames.map((f) => f['type']), [
      'compaction_start',
      'compaction_end',
    ]);
    expect(compactionFrames.last['tokens_freed'], 0);
    expect(cli.compactionPassesStartedForTest, 0);
  });

  test('cap-unknown refusal post-run fold opens no compaction bracket '
      '(gh-2259 REG; issue #2273 counter)', () async {
    // The cap-unknown E1 channel (gh-1680): the turn's refusal arms the
    // one-shot pre-emptive pass; the POST-RUN fold runs UNFORCED over an
    // UNDER-TRIGGER transcript. gh-2259 (#2308) reworked this channel —
    // the unforced fold no longer consumes the armed pass (it survives
    // for the next forced pre-flight) — so the fold must not open a
    // compaction bracket at all: no frames, and the receipt-counting
    // pass counter (issue #2273) stays at zero. This is deliberately a
    // NO-RUN pin after gh-2259; the zero-pass engine/HEP contract has its
    // own direct test above, which also goes RED when #2273 is reverted.
    final tempHome = Directory.systemTemp.createTempSync('fa_hep_2273_');
    addTearDown(() => tempHome.deleteSync(recursive: true));
    final capEnv = MemoryExecutionEnv(cwd: '/work');
    await capEnv.writeFile('/work/.fah/memory/.last_maintenance', '');
    final fake = FakeStreamFunction([
      // Attempt 1: the cap-unknown refusal (no parseable limit — arms the
      // E1 pass without learning a numeric cap, so the host's capTriggered
      // stays false and the zero-pass short-circuit would be taken).
      _capRefusalTurn('too many messages'),
      // Attempt 2: the heal retry completes the turn.
      textTurn('healed reply'),
      // Spare: the gh-1636 memory-extraction call if one ever fires.
      textTurn('mem'),
    ]);
    final cli = AgentCli(
      config: AgentCliConfig(
        model: _model,
        apiKey: 'test-key',
        env: capEnv,
        sessionRoot: '/sessions',
        providerKind: 'openai-completions',
        homeDir: tempHome.path,
      ),
      io: io,
      streamFunction: fake.call,
    );
    io.eventsMode = true;
    final frames = <String>[];
    final hep = HepWriter(emit: frames.add, fahVersion: 'test');

    final code = await cli.runHeadless('q', hep: hep);

    expect(code, 0);
    // The turn completed on the heal retry — and the unforced post-run
    // fold ran NO compaction: no compaction frames at all, the armed
    // pass survived, and the receipt-counting counter stayed clean.
    final types = [
      for (final line in frames)
        (jsonDecode(line) as Map<String, dynamic>)['type'] as String,
    ];
    expect(types.where((t) => t.startsWith('compaction_')), isEmpty);
    expect(cli.compactionPassesStartedForTest, 0);
  });

  test('unknown session key on a clean root starts a fresh session', () async {
    // First run seeds one session in the root.
    final seedFake = FakeStreamFunction([textTurn('seed')]);
    final seedCli = cliFor(seedFake.call);
    await seedCli.runHeadless('seed prompt');

    final repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
    final before = await repo.list(cwd: '/work');
    expect(before, hasLength(1));
    final seededId = before.first.id;

    // Second run with an UNKNOWN key on the same root: a fresh session
    // with that name — never the seeded session's file.
    final fake = FakeStreamFunction([textTurn('fresh')]);
    final cli = AgentCli(
      config: AgentCliConfig(
        model: _model,
        apiKey: 'test-key',
        env: env,
        sessionRoot: '/sessions',
        sessionName: 'u:42',
      ),
      io: io,
      streamFunction: fake.call,
    );
    final code = await cli.runHeadless('second prompt');

    expect(code, 0);
    final after = await repo.list(cwd: '/work');
    expect(after, hasLength(2));
    expect(after.map((s) => s.id), contains(seededId));
    final named = await repo.open(after.firstWhere((s) => s.id != seededId));
    expect(await named.getSessionName(), 'u:42');
  });
}
