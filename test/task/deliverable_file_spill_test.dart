@TestOn('vm')
/// gh-2855 — oversized subagent replies spill to a REAL session-scoped file:
/// a `reply`/`agent_message` body over `maxReplyChars` is written in full
/// (redacted) to `.fah/deliverables/<sessionId>/<sanitized-outputId>.md`
/// through the injected writer seam, the parent envelope names the absolute
/// path (`[full report: <path> (N chars, M bytes)]`), and a body that fits
/// the budget stays inline byte-identically with no file and no pointer.
///
/// Layers covered here: path sanitization (UT-PATH-SANITIZE), the file
/// spill itself (UT-FILE-SPILL), the envelope path line (UT-ENVELOPE-PATH),
/// write-failure degradation (UT-FILE-FAIL), durable-row restore
/// (UT-RESUME-FILE), and distinct concurrent paths (UT-CONCURRENT-PATHS).
library;

import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

final class _Writes {
  final paths = <String>[];
  final contents = <String>[];
  void clear() {
    paths.clear();
    contents.clear();
  }
}

/// A rig: manager with a registered child + store + capture, wired with a
/// recording fake writer that answers `answer` per call (default: the
/// absolute form of the canonical relative path).
final class _Rig {
  _Rig(this.manager, this.store, this.capture, this.writes, {this.writeAnswer});

  final SubagentManager manager;
  final AgentOutputStore store;
  final DeliverableCapture capture;
  final _Writes writes;
  final String? Function(String content, String outputId)? writeAnswer;
}

_Rig _rig({
  int cap = 200,
  String Function(String text)? redact,
  String childId = 'kid',
  bool Function()? autoSpill,
  Future<void> Function(Map<String, dynamic> artifact)? persistArtifact,
  Future<List<Map<String, dynamic>>> Function()? restoreArtifacts,
  String? Function(String content, String outputId)? writeAnswer,
  bool withWriter = true,
}) {
  final manager = SubagentManager(parentSessionId: 'p', maxReplyChars: cap);
  manager.register(id: childId, name: childId, agentType: 'task', task: 't');
  final store = AgentOutputStore();
  final writes = _Writes();
  final capture = DeliverableCapture(
    store: store,
    manager: manager,
    redact: redact,
    autoSpill: autoSpill,
    persistArtifact: persistArtifact,
    restoreArtifacts: restoreArtifacts,
    fileWriter: withWriter
        ? (content, outputId) async {
            if (writeAnswer != null) return writeAnswer(content, outputId);
            final path = '/work/${deliverableRelativePath('sess1', outputId)}';
            writes.paths.add(path);
            writes.contents.add(content);
            return path;
          }
        : null,
  );
  return _Rig(manager, store, capture, writes, writeAnswer: writeAnswer);
}

/// The ToolCall helper keeps the file self-contained.
ToolCall _call(String name, Map<String, dynamic> args) =>
    ToolCall(id: 'c1', name: name, arguments: args);

final _overCapBody = 'report body — ' * 30; // > 200 chars at cap 200

void main() {
  group('T1 — path sanitization (UT-PATH-SANITIZE)', () {
    test('canonical ids pass through deterministically', () {
      expect(
        deliverableRelativePath('sess1', 'pr3_analysis-report'),
        '.fah/deliverables/sess1/pr3_analysis-report.md',
      );
    });

    test('traversal ids never escape the deliverables dir', () {
      for (final hostile in [
        '../../etc/passwd',
        'a/b',
        '/etc/passwd',
        '..',
        r'..\..\x',
        '',
      ]) {
        final rel = deliverableRelativePath('s', hostile);
        expect(
          rel.startsWith('.fah/deliverables/s/'),
          isTrue,
          reason: 'hostile id "$hostile" must stay under the session dir',
        );
        expect(
          rel.split('/').skip(3).join('/').contains(RegExp(r'[/\\]')),
          isFalse,
          reason: 'hostile id "$hostile" must sanitize to ONE segment',
        );
        expect(rel.endsWith('.md'), isTrue);
      }
    });

    test('control characters and CR/LF never reach the filename', () {
      final rel = deliverableRelativePath('s', 'bad\r\nid\x00\x1f');
      expect(rel, '.fah/deliverables/s/bad__id__.md');
    });

    test('sanitized stems stay deterministic across repeats', () {
      expect(
        deliverableRelativePath('s', '../x'),
        deliverableRelativePath('s', '../x'),
      );
    });
  });

  group('T2 — file spill on over-budget reply (UT-FILE-SPILL)', () {
    test('cap+1 writes the full redacted text and records filePath', () async {
      final rig = _rig(cap: 200, redact: (t) => t.replaceAll('secret', '***'));
      final record = await rig.capture.deliverReply(
        'kid',
        '${'x' * 150} secret ${'y' * 100}',
      );
      expect(record, isNotNull);
      // One file, canonical path, exactly the redacted bytes.
      expect(rig.writes.paths, hasLength(1));
      expect(
        rig.writes.paths.single,
        endsWith('/.fah/deliverables/sess1/kid-report.md'),
      );
      expect(rig.writes.contents.single, isNot(contains('secret')));
      expect(rig.writes.contents.single.length, record!.chars);
      expect(utf8.encode(rig.writes.contents.single).length, record.bytes);
      expect(record.filePath, rig.writes.paths.single);
      // Meta carries the path for agent://-adjacent consumers.
      expect(
        rig.store.artifactMeta(record.outputId!)!.filePath,
        record.filePath,
      );
    });

    test('in-budget body writes NO file (AC1)', () async {
      final rig = _rig(cap: 8000);
      final record = await rig.capture.deliverReply('kid', 'a' * 8000);
      expect(record, isNull);
      expect(rig.writes.paths, isEmpty);
      expect(rig.store.availableIds, isEmpty);
    });

    test(
      'no writer seam / null answer → no path claim, artifact fallback (AC4)',
      () async {
        final noWriter = _rig(cap: 200, withWriter: false);
        final record = await noWriter.capture.deliverReply('kid', _overCapBody);
        expect(record, isNotNull);
        expect(record!.filePath, isNull);
        expect(record.pointer, 'agent://${record.outputId}');
        final nullAnswer = _rig(cap: 200, writeAnswer: (_, _) => null);
        final record2 = await nullAnswer.capture.deliverReply(
          'kid',
          _overCapBody,
        );
        expect(record2, isNotNull);
        expect(record2!.filePath, isNull);
        // UC-4: a WIRED writer that failed makes the envelope say so —
        // the parent never waits on a path line that will not come.
        final envelope2 = nullAnswer.capture.envelopeText(record2);
        expect(envelope2, contains('[full report file unavailable'));
        expect(envelope2, contains('agent://${record2.outputId}'));
        // ...while a no-writer host stays byte-identical to the legacy
        // envelope (no file concept at all).
        final envelope1 = noWriter.capture.envelopeText(record);
        expect(envelope1, isNot(contains('file unavailable')));
      },
    );

    test('throwing writer degrades like a null answer (AC4)', () async {
      final rig = _rig(
        cap: 200,
        writeAnswer: (_, _) => throw StateError('disk full'),
      );
      final record = await rig.capture.deliverReply('kid', _overCapBody);
      expect(record, isNotNull);
      expect(record!.filePath, isNull);
    });

    test(
      'tiny cap + throwing writer renders the truthful degraded envelope, '
      'never throws (AC4 — review gh-2856 thread: budget can go <= 0)',
      () async {
        final rig = _rig(
          cap: 150,
          writeAnswer: (_, _) => throw StateError('disk full'),
        );
        final record = await rig.capture.deliverReply('kid', _overCapBody);
        expect(record, isNotNull);
        expect(record!.filePath, isNull);
        // The degradation path must RENDER: a RangeError here escaped into
        // the reply tool's catch and surfaced as a FALSE "could not be
        // stored safely" error (the artifact was stored).
        final envelope = rig.capture.envelopeText(record);
        expect(envelope, contains('[full report file unavailable'));
        expect(envelope, contains('agent://${record.outputId}'));
        expect(envelope, contains('[deliverable complete'));
      },
    );

    test('kill switch never invokes the writer (E6)', () async {
      final rig = _rig(cap: 200, autoSpill: () => false);
      final record = await rig.capture.deliverReply('kid', _overCapBody);
      expect(record, isNull);
      expect(rig.writes.paths, isEmpty);
    });

    test('redaction runs before the file write (AC7)', () async {
      final rig = _rig(
        cap: 200,
        redact: (t) => t.replaceAll('sk-live', '[MASK]'),
      );
      await rig.capture.deliverReply('kid', '${_overCapBody}sk-live-canary');
      expect(rig.writes.contents.single, isNot(contains('sk-live')));
      expect(rig.writes.contents.single, contains('[MASK]'));
    });

    test(
      'two spills in one child get distinct paths (UT-CONCURRENT-PATHS)',
      () async {
        final rig = _rig(cap: 200);
        final first = await rig.capture.deliverReply('kid', _overCapBody);
        final second = await rig.capture.deliverReply(
          'kid',
          '${_overCapBody}2',
        );
        expect(first!.filePath, isNot(second!.filePath));
        expect(rig.writes.paths, hasLength(2));
        expect(rig.writes.paths.toSet(), hasLength(2));
      },
    );

    test(
      'durable row carries filePath and restore re-threads it (AC5)',
      () async {
        final rows = <Map<String, dynamic>>[];
        final rig = _rig(
          cap: 200,
          persistArtifact: (row) async => rows.add(row),
        );
        final record = await rig.capture.deliverReply('kid', _overCapBody);
        expect(rows.single['filePath'], record!.filePath);
        // A fresh capture over the same store re-seeds from the rows.
        final manager2 = SubagentManager(
          parentSessionId: 'p',
          maxReplyChars: 200,
        );
        manager2.register(id: 'kid', name: 'kid', agentType: 'task', task: 't');
        final capture2 = DeliverableCapture(
          store: rig.store,
          manager: manager2,
          restoreArtifacts: () async => rows,
        );
        await capture2.ensureRestored();
        expect(
          rig.store.artifactMeta(record.outputId!)!.filePath,
          record.filePath,
        );
      },
    );

    test('chunk spill writes a distinct sanitized file', () async {
      final rig = _rig(cap: 200);
      final record = await rig.capture.deliverAgentMessage(
        childId: 'kid',
        target: 'main',
        body: _overCapBody,
        reportId: 'r1',
        partIndex: 0,
      );
      expect(record, isNotNull);
      expect(
        record!.filePath,
        endsWith('/.fah/deliverables/sess1/kid-chunk.md'),
      );
    });
  });

  group('E13 — partial salvage and carried replies also spill to files', () {
    test(
      'captureSalvaged writes the file and keeps PARTIAL distinct',
      () async {
        final rig = _rig(cap: 200);
        await rig.capture.captureSalvaged(
          'kid',
          _call('reply', {'message': _overCapBody}),
        );
        final record = rig.manager['kid']!.deliverables.single;
        expect(record.status, AgentArtifactStatus.partial);
        expect(record.filePath, isNotNull);
        expect(
          record.filePath,
          endsWith('/.fah/deliverables/sess1/kid-report.md'),
        );
        expect(rig.writes.contents.single, _overCapBody);
        // The envelope for a partial record keeps the PARTIAL wording and
        // names the path.
        final envelope = rig.capture.envelopeText(record);
        expect(envelope, contains('PARTIAL'));
        expect(envelope, contains('[full report: ${record.filePath}'));
      },
    );

    test(
      'persistCarriedReply writes the file on the carried artifact',
      () async {
        final rig = _rig(cap: 200);
        final record = await rig.capture.persistCarriedReply(
          'kid',
          _overCapBody,
        );
        expect(record.status, AgentArtifactStatus.complete);
        expect(
          record.filePath,
          endsWith('/.fah/deliverables/sess1/kid-report.md'),
        );
        expect(rig.writes.contents.single, _overCapBody);
      },
    );
  });

  group('T3 — envelope path line (UT-ENVELOPE-PATH)', () {
    test('file-backed envelope names the absolute path once', () async {
      final rig = _rig(cap: 200, redact: (t) => t.replaceAll('secret', '***'));
      final record = await rig.capture.deliverReply(
        'kid',
        '$_overCapBody secret tail',
      );
      final envelope = rig.capture.envelopeText(record!);
      final lines = envelope
          .split('\n')
          .where((l) => l.contains('full report'));
      expect(lines, hasLength(1));
      expect(
        lines.single,
        '[full report: ${record.filePath} '
        '(${record.chars} chars, ${record.bytes} bytes)]',
      );
      expect(envelope.startsWith('…'), isFalse, reason: 'head excerpt kept');
      expect(envelope.contains('…'), isTrue, reason: 'truncation marked');
      expect(envelope.length, lessThanOrEqualTo(rig.capture.cap));
    });

    test('pathless envelope stays the legacy agent:// shape', () async {
      final rig = _rig(cap: 200, withWriter: false);
      final record = await rig.capture.deliverReply('kid', _overCapBody);
      final envelope = rig.capture.envelopeText(record!);
      expect(envelope.contains('full report'), isFalse);
      expect(envelope.contains('agent://${record.outputId}'), isTrue);
    });

    test('render names the path as the primary reference', () async {
      final rig = _rig(cap: 200);
      final record = await rig.capture.deliverReply('kid', _overCapBody);
      expect(record!.render(), contains('; full report: ${record.filePath}'));
      expect(record.render(), contains('agent://${record.outputId}'));
    });

    test(
      'path too long for the envelope → StateError, nothing recorded',
      () async {
        final rig = _rig(
          cap: 200,
          writeAnswer: (_, id) => '/work/${'p' * 500}/$id.md',
        );
        await expectLater(
          rig.capture.deliverReply('kid', _overCapBody),
          throwsA(isA<StateError>()),
        );
        expect(
          rig.store.availableIds,
          isEmpty,
          reason: 'refusal must leave nothing recorded',
        );
        expect(rig.manager['kid']!.deliverables, isEmpty);
      },
    );
  });
}
