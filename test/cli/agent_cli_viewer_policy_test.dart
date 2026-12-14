import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'agent_cli_test_support.dart';

/// gh-2764 UT-5/IT-1 (AC2): the CENTRAL viewer capability policy. A
/// viewer is read-only: plain text rides the owner's mailbox; local
/// display commands run; `/reset` and `/session` are intentional switch
/// operations; every driver/session-mutating command — `/compact` the
/// required negative fixture, model/provider/key changes, modes,
/// settings, skills — is refused loudly WITHOUT touching the owner's
/// session. The same gate covers machine-started runs (`startRun`), so
/// background completions, inbox wakes, and scheduled fires cannot drive
/// a viewer's provider either.
void main() {
  group('viewerCommandPolicy (UT-5 table)', () {
    test('local display + exit commands are allowed', () {
      for (final command in const [
        '/exit',
        '/help',
        '/stats',
        '/tasks',
        '/transcript',
      ]) {
        expect(
          viewerCommandPolicy(command),
          ViewerCommandVerdict.allowed,
          reason: '$command is read-only/local',
        );
      }
    });

    test('intentional switch operations are allowed', () {
      for (final command in const [
        '/reset',
        '/session',
        '/session-new',
        '/sessions',
        '/resume',
        '/handoff',
      ]) {
        expect(
          viewerCommandPolicy(command),
          ViewerCommandVerdict.switchOperation,
          reason: '$command intentionally leaves/switches the attachment',
        );
      }
    });

    test('driver and owner-session mutations are refused', () {
      for (final command in const [
        '/compact',
        '/model',
        '/models',
        '/model-edit',
        '/provider',
        '/key',
        '/allow',
        '/mode',
        '/approval',
        '/settings',
        '/update',
        '/rename-session',
        '/mcp',
        '/redact',
        '/timer',
        '/skill',
        '/code',
        '/architect',
        '/review',
        '/doctor',
      ]) {
        expect(
          viewerCommandPolicy(command),
          ViewerCommandVerdict.refused,
          reason: '$command mutates the driven session or the driver',
        );
      }
    });

    test('unknown commands are refused (never executed from a viewer)', () {
      expect(viewerCommandPolicy('/definitely-not-a-command'), ViewerCommandVerdict.refused);
    });

    test('case-insensitive match', () {
      expect(viewerCommandPolicy('/COMPACT'), ViewerCommandVerdict.refused);
      expect(viewerCommandPolicy('/Exit'), ViewerCommandVerdict.allowed);
    });
  });

  group('viewer gates (IT-1)', () {
    late MemoryExecutionEnv env;
    late FakeCliIO io;
    late JsonlSessionRepo repo;
    late FileSessionLeaseStore store;

    setUp(() {
      env = MemoryExecutionEnv(cwd: '/work');
      io = FakeCliIO();
      repo = JsonlSessionRepo(fs: env, sessionsRoot: '/sessions');
      store = FileSessionLeaseStore(env: env);
    });
    tearDown(() => io.close());

    Future<AgentCli> viewerCli() async {
      final session = await repo.create(JsonlSessionCreateOptions(cwd: '/work'));
      final meta = await session.getMetadata();
      final when = DateTime(2026, 9, 15, 14, 32).toUtc();
      await env.writeFile(
        store.sidecarPath(meta.path),
        '{"host":"cli","sessionId":"${meta.id}","pid":999,'
        '"bootId":"owner-boot","heartbeatAt":"${when.toIso8601String()}",'
        '"acquiredAt":"${when.toIso8601String()}"}',
      );
      final cli = AgentCli(
        config: AgentCliConfig(
          model: testModel,
          apiKey: '[REDACTED:Sensitive-Value]',
          env: env,
          sessionRoot: '/sessions',
          providerKind: 'openai-completions',
          leaseStore: store,
          processId: 4242,
        ),
        io: io,
        // Any provider call from the viewer FAILS the test.
        streamFunction: (model, context, {cancelToken}) {
          fail('the viewer started a provider request');
        },
      );
      cli.session = await repo.open(meta);
      await cli.claimSessionLease();
      expect(cli.viewer, isNotNull, reason: 'rig precondition: viewer mode');
      return cli;
    }

    String out() => io.out.toString();

    test('/compact is refused loudly without touching the session', () async {
      final cli = await viewerCli();
      final meta = await cli.session!.getMetadata();
      final before = (await env.readTextFile(meta.path)).valueOrNull;

      await cli.handleCommand('/compact');

      expect(out(), contains('/compact'));
      expect(out(), contains('viewer'));
      final after = (await env.readTextFile(meta.path)).valueOrNull;
      expect(after, before, reason: 'zero owner bytes from a viewer');
      expect(cli.viewer, isNotNull, reason: 'still a viewer');
    });

    test('runManualCompact refuses even when called directly', () async {
      final cli = await viewerCli();
      await cli.runManualCompact();
      expect(out(), contains('viewer'));
    });

    test('startRun refuses machine-started runs for a viewer', () async {
      final cli = await viewerCli();
      cli.startRun('background wake tried to drive');
      expect(out(), contains('viewer'));
    });

    test('plain text still rides the owner mailbox', () async {
      final cli = await viewerCli();
      await cli.dispatchInput('hello owner');
      expect(out(), contains('hello owner'));
    });

    test('/reset is the viewer route OUT — it claims a new session', () async {
      final cli = await viewerCli();
      await cli.handleCommand('/reset');
      expect(cli.viewer, isNull, reason: 'the attachment is gone');
      final meta = await cli.session!.getMetadata();
      expect(
        (await env.readTextFile(store.sidecarPath(meta.path))).valueOrNull,
        isNotNull,
        reason: 'the new session was claimed by this process',
      );
    });
  });
}
