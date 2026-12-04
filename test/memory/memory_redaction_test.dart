@TestOn('vm')
library;

import 'package:flutter_agent_harness/src/env/execution_env.dart';
import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/memory/memory_controller.dart';
import 'package:flutter_agent_harness/src/redact/redaction_types.dart';
import 'package:test/test.dart';

import 'sync/fake_replica.dart';

/// gh-2607 AC6/T8: the memory WRITE path redacts credential-shaped values
/// before anything is stored — locally (the note file) AND in the sync
/// payload (the hosted-store event). The byte-scan REG: nothing the write
/// path stores contains a credential-shaped value.
void main() {
  late FakeMemoryReplica replica;
  final envs = <String, MemoryExecutionEnv>{};

  MemoryExecutionEnv envFor(String id) => envs.putIfAbsent(
    id,
    () => MemoryExecutionEnv(cwd: '/work-$id'),
  );

  MemoryController runner(String id) => MemoryController(
    env: envFor(id),
    projectRoot: '/work-$id',
    syncReplica: replica,
    syncRunnerId: id,
  );

  setUp(() {
    replica = FakeMemoryReplica();
    envs.clear();
  });

  group('memory write-path redaction (AC6 byte-scan)', () {
    test('a note full of credential shapes stores only redacted bytes',
        () async {
      const ghPat = 'ghp_16C7e42F292c6912E7710c838347Ae178B4a';
      const awsKey = 'AKIAIOSFODNN7EXAMPLE';
      const openai = 'sk-proj-4f9a2b8c7e1d3f6a5b0c9d8e7f2a1b3c4d';
      const jwt =
          'eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.'
          'dozjgNryP4J3jVmNHl0w5N_XgL0n3I9PlFUP0THsR8U';
      final a = runner('runner-a');
      final entry = await a.add(
        text: 'The CI credentials for the failing leg: $ghPat / $awsKey / '
            '$openai / $jwt — and password=hunter2 in the fixture',
        tags: ['creds-$ghPat'],
      );

      // The returned entry never echoes the raw values.
      expect(entry.text, isNot(contains(ghPat)));
      expect(entry.tags.first, isNot(contains(ghPat)));

      // BYTE-SCAN of the local store: the raw shapes are gone.
      final dir = await envFor(
        'runner-a',
      ).listDir('/work-runner-a/.fah/memory/note');
      final files = dir.valueOrNull ?? <FileInfo>[];
      expect(files, hasLength(1));
      final raw = await envFor('runner-a')
          .readTextFile('/work-runner-a/.fah/memory/note/${files.first.name}');
      final stored = raw.valueOrNull ?? '';
      for (final shape in [ghPat, awsKey, openai, jwt, 'hunter2']) {
        expect(stored, isNot(contains(shape)), reason: 'shape: $shape');
      }
      expect(stored, contains('[REDACTED:'));

      // BYTE-SCAN of the sync payload: the hosted event is clean too.
      expect(replica.log, hasLength(1));
      final payload = replica.log.single.toJson();
      final payloadText = payload.values.map((v) => '$v').join('\n');
      for (final shape in [ghPat, awsKey, openai, jwt, 'hunter2']) {
        expect(payloadText, isNot(contains(shape)), reason: 'shape: $shape');
      }
    });

    test('plain facts pass through byte-identical (no false positives)',
        () async {
      final a = runner('runner-a');
      final entry = await a.add(
        text: 'Use memoryTextFingerprint for hashes; tags ride the sync',
        tags: ['sync', 'gh-2607'],
      );
      expect(entry.text, 'Use memoryTextFingerprint for hashes; tags ride the sync');
      expect(entry.tags, ['sync', 'gh-2607']);
      expect(replica.log.single.text, entry.text);
    });

    test('the guard is switchable off (enabled: false skips the layer set '
        'the package agent does not cover)', () async {
      final env = envFor('runner-b');
      final raw = MemoryController(
        env: env,
        projectRoot: '/work-runner-b',
        redactionConfig: const RedactionConfig(enabled: false),
      );
      // A shape MY pipeline catches but the package's built-in
      // KBSecretRedactionAgent does not: flutter_agent_memory 0.2.4
      // covers xox*/GitHub fine-grained/Google/AWS-secret/Bearer shapes,
      // but a prefix-less high-entropy token below its bare 40-char
      // floor has no layer there — with the guard off it lands raw.
      final secret = ['xK9mTq2Wp8Rv4Lb7Ns3Zd6Yh1Jc5Fg0XeA2u'].join();
      await raw.add(text: 'token $secret kept');
      final dir = await env.listDir('/work-runner-b/.fah/memory/note');
      final stored = await env.readTextFile(
        '/work-runner-b/.fah/memory/note/${dir.valueOrNull!.first.name}',
      );
      expect(stored.valueOrNull, contains(secret));
    });
  });
}
