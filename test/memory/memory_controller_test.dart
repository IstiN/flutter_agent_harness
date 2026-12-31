@TestOn('vm')
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/src/memory/execution_env_kb_storage.dart';
import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

/// Minimal fake KBStorage so we don't need the full memory backend in tests.

void main() {
  group('MemoryController', () {
    test('add stores and returns a MemoryEntry', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      final entry = await controller.add(text: 'hello world');
      expect(entry.text, 'hello world');
      expect(entry.type, 'note');
      expect(entry.scope, 'project');
    });

    test(
      'the storage adapter is append-capable (ledger race fix 0.2.1)',
      () async {
        // flutter_agent_memory 0.2.1: parallel deletes append tombstones via
        // KbAppendCapable — the read-modify-write race that clobbered our
        // 144-entry ledger is closed for storages implementing it.
        final env = MemoryExecutionEnv();
        final storage = ExecutionEnvKbStorage(env, '/mem');
        await storage.initialize();
        expect(storage, isA<KbAppendCapable>());
        await (storage as KbAppendCapable).appendFile('DELETIONS.md', '- a\n');
        await (storage as KbAppendCapable).appendFile('DELETIONS.md', '- b\n');
        final content =
            (await env.readTextFile('/mem/DELETIONS.md')).valueOrNull ?? '';
        expect(content, '- a\n- b\n');
      },
    );

    test('the project store gets git support files (idempotent)', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      await controller.add(text: 'git support probe');
      final gitignore =
          (await env.readTextFile('/.fah/memory/.gitignore')).valueOrNull ?? '';
      expect(gitignore, contains('GRAPH.md'));
      expect(gitignore, contains('MEMORY.revision'));
      final gitattributes =
          (await env.readTextFile('/.fah/memory/.gitattributes')).valueOrNull ??
          '';
      expect(gitattributes, contains('DELETIONS.md merge=union'));
      // A second store init keeps user content (append-only ensure).
      await controller.add(text: 'second probe');
      final after =
          (await env.readTextFile('/.fah/memory/.gitignore')).valueOrNull ?? '';
      expect(after, contains('GRAPH.md'));
    });

    test('sequential adds allocate incrementing note ids', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      final first = await controller.add(text: 'first note');
      final second = await controller.add(text: 'second note');
      // flutter_agent_memory 0.2.0: merge-friendly ids carry a 4-hex
      // content-hash suffix (git-backed memory) — the sequential index
      // stays, the suffix varies with the text.
      expect(first.id, matches(r'^n_0001_[0-9a-f]{4}$'));
      expect(second.id, matches(r'^n_0002_[0-9a-f]{4}$'));
      final entries = await controller.list(limit: 10);
      expect(entries.length, 2);
    });

    test(
      'add with user scope and no userRoot returns no-store entry',
      () async {
        final env = MemoryExecutionEnv();
        final controller = MemoryController(env: env);
        final entry = await controller.add(text: 'user note', scope: 'user');
        expect(entry.id, 'no-store');
        expect(entry.scope, 'user');
      },
    );

    test('list returns entries from project storage', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      await controller.add(text: 'first note');
      final entries = await controller.list(limit: 10);
      expect(entries.length, 1);
      expect(entries.every((e) => e.scope == 'project'), isTrue);
    });

    test('list returns empty when storage has no notes', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      final entries = await controller.list();
      expect(entries, isEmpty);
    });

    test('formatPromptSection returns empty string with no entries', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      final section = await controller.formatPromptSection();
      expect(section, isEmpty);
    });

    test('formatPromptSection returns memory block with entries', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      await controller.add(text: 'test fact');
      final section = await controller.formatPromptSection();
      expect(section, contains('<memory>'));
      expect(section, contains('(note)'));
      expect(section, contains('</memory>'));
    });

    test('search falls back to keywords without LLM provider', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      await controller.add(text: 'test note');
      // The 0.3.0 store.search path is local (no LLM provider needed); the
      // same query must still find the note.
      final results = await controller.search('test');
      expect(results, hasLength(1));
      expect(results.single.text, 'test note');
    });

    test('MemoryEntry.displayLine formats tags and text', () {
      const entry = MemoryEntry(
        id: 'x',
        type: 'note',
        text: 'hello',
        tags: ['a', 'b'],
      );
      expect(entry.displayLine, '(note) hello [a,b]');
    });

    test('MemoryEntry.displayLine without tags', () {
      const entry = MemoryEntry(id: 'x', type: 'note', text: 'hello');
      expect(entry.displayLine, '(note) hello');
    });

    test('list and the prompt section include the USER scope', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env, userRoot: '/user');
      await controller.add(text: 'project fact');
      await controller.add(text: 'global user fact', scope: 'user');

      final entries = await controller.list(limit: 10);
      expect(entries, hasLength(2));
      expect(entries.map((e) => e.scope), containsAll(['project', 'user']));
      expect(
        entries.map((e) => e.text),
        containsAll(['project fact', 'global user fact']),
      );

      // The prompt section carries both scopes plus the search hint.
      final section = await controller.formatPromptSection();
      expect(section, contains('global user fact'));
      expect(section, contains('project fact'));
      expect(section, contains('memory_search'));
    });

    test('gh-1276 AC1: user add → list → search round-trip', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env, userRoot: '/user');
      const note =
          'User prefers running flutter tests with --concurrency 1 on CI';
      await controller.add(text: note, scope: 'user');

      final entries = await controller.list(limit: 10);
      expect(entries.map((e) => e.text), contains(note));
      expect(entries.single.scope, 'user');

      // Keyword fallback (no LLM provider) must still rank the note for
      // its own keywords — the iOS session's search never saw it.
      final results = await controller.search('flutter test concurrency');
      expect(results.map((e) => e.text), contains(note));
    });

    test(
      'config source hot-swaps the project store without a restart',
      () async {
        final env = MemoryExecutionEnv();
        var config = const MemoryConfig(projectPath: '/mem-a');
        final controller = MemoryController(
          env: env,
          configSource: () async => config,
        );
        await controller.add(text: 'in-a');

        // The user edits .fah/config.yaml mid-session: the next memory op
        // must land in the NEW store.
        config = const MemoryConfig(projectPath: '/mem-b');
        await controller.add(text: 'in-b');

        Future<List<String>> textsIn(String path) async {
          final probe = MemoryController(env: env, projectStoragePath: path);
          return (await probe.list(limit: 50)).map((e) => e.text).toList();
        }

        expect(await textsIn('/mem-a'), contains('in-a'));
        expect(await textsIn('/mem-a'), isNot(contains('in-b')));
        expect(await textsIn('/mem-b'), contains('in-b'));
        expect(await textsIn('/mem-b'), isNot(contains('in-a')));
      },
    );

    test('a throwing config source keeps the current store', () async {
      final env = MemoryExecutionEnv();
      var fail = false;
      final controller = MemoryController(
        env: env,
        configSource: () async {
          if (fail) throw const ConfigException('broken yaml');
          return null;
        },
      );
      await controller.add(text: 'before');
      fail = true;
      final entry = await controller.add(text: 'after');
      expect(entry.text, 'after');
      final texts = (await controller.list(limit: 50)).map((e) => e.text);
      expect(texts, containsAll(['before', 'after']));
    });

    test('onConfigChanged fires once per actual swap', () async {
      final env = MemoryExecutionEnv();
      var config = const MemoryConfig(projectPath: '/mem-a');
      var swaps = 0;
      // The constructor starts on /mem-a too: only a RESOLVED difference
      // may count as a swap.
      final controller = MemoryController(
        env: env,
        projectStoragePath: '/mem-a',
        configSource: () async => config,
        onConfigChanged: () => swaps++,
      );
      await controller.add(text: 'one');
      expect(swaps, 0, reason: 'same config — no swap');
      config = const MemoryConfig(projectPath: '/mem-a');
      await controller.add(text: 'two');
      expect(swaps, 0, reason: 'equal resolution — still no swap');
      config = const MemoryConfig(projectPath: '/mem-b');
      await controller.add(text: 'three');
      expect(swaps, 1);
    });

    test(
      'gh-290 IT-1: searchByTags retrieves by tag without keyword overlap',
      () async {
        final env = MemoryExecutionEnv();
        final controller = MemoryController(env: env, userRoot: '/user');
        final watch = await controller.add(
          text: 'always reseed the size budget before the train',
          tags: ['review-watch', 'ci'],
        );
        final timers = await controller.add(
          text: 'timers drain zero tokens when idle',
          tags: ['test-gap', 'timers'],
        );
        final global = await controller.add(
          text: 'global tag fact',
          tags: ['ci'],
          scope: 'user',
        );

        // One call, no shared keywords between the two notes.
        final hits = await controller.searchByTags(['review-watch']);
        expect(hits, hasLength(1));
        expect(hits.single.id, watch.id);
        expect(hits.single.matchKind, 'tag');
        expect(hits.single.searchLine, contains('[match=tag]'));
        expect(hits.single.text, isNot(contains('timers')));

        // any-of across tags and scopes, project entries first.
        final both = await controller.searchByTags(['review-watch', 'ci']);
        expect(both.map((e) => e.id), containsAll([watch.id, global.id]));
        expect(
          both.indexWhere((e) => e.id == watch.id),
          lessThan(both.indexWhere((e) => e.id == global.id)),
          reason: 'project scope is scanned first',
        );
        expect(both.map((e) => e.id), isNot(contains(timers.id)));

        // An empty tag set retrieves nothing (never "list all").
        expect(await controller.searchByTags([]), isEmpty);
      },
    );

    test('gh-290 AC3: #-prefixed query tags match bare stored tags on search '
        'and list', () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      final note = await controller.add(
        text: 'reseed the budget',
        tags: ['review-watch', 'ci'],
      );

      // BM25 path: the query still must hit the text, the #-prefixed
      // tag filter must not hide the note.
      final searched = await controller.search(
        'reseed',
        tags: ['#review-watch'],
      );
      expect(searched.map((e) => e.id), contains(note.id));

      // Tag-only listing path (what memory_list passes through).
      final listed = await controller.list(tags: ['#review-watch']);
      expect(listed.map((e) => e.id), contains(note.id));

      // Case-insensitivity parity on both paths.
      expect(
        (await controller.search('reseed', tags: ['REVIEW-WATCH'])).single.id,
        note.id,
      );
      expect(
        (await controller.list(tags: ['Review-Watch'])).single.id,
        note.id,
      );
    });
  });
}
