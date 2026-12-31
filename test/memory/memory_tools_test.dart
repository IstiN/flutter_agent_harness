// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

@TestOn('vm')
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_memory/flutter_agent_memory.dart';
import 'package:test/test.dart';

void main() {
  group('memory tool governance', () {
    test('memory_add description IS the memory repo policy', () {
      final env = MemoryExecutionEnv();
      final tools = memoryTools(MemoryController(env: env));
      final add = tools.singleWhere((t) => t.name == 'memory_add');
      // The governance text comes from flutter_agent_memory
      // (docs/memory/memory_add_policy.md) — one source of truth.
      expect(add.description, MemoryPolicy.memoryAddPolicy);
      expect(add.description, contains('supersede'));
      expect(add.description, contains('durable'));
      expect(add.description, contains('public'));
    });
  });

  group('memoryTools', () {
    test('memory_add fires onChanged after a successful save', () async {
      final controller = MemoryController(env: MemoryExecutionEnv());
      var changed = 0;
      final tools = memoryTools(controller, onChanged: () => changed++);
      final add = tools.singleWhere((t) => t.name == 'memory_add');

      final result = await add.execute({'text': 'a durable fact'}, null, null);
      expect(_text(result), contains('saved memory'));
      expect(changed, 1);

      // A rejected (empty) add must NOT fire the callback.
      final rejected = await add.execute({'text': '   '}, null, null);
      expect(_text(rejected), contains('error'));
      expect(changed, 1);
    });

    test('memoryTools without onChanged still works', () async {
      final controller = MemoryController(env: MemoryExecutionEnv());
      final tools = memoryTools(controller);
      final add = tools.singleWhere((t) => t.name == 'memory_add');
      final result = await add.execute({'text': 'fact'}, null, null);
      expect(_text(result), contains('saved memory'));
    });
  });

  group('memory_search tags-only (gh-290)', () {
    AgentTool searchOf(MemoryController controller) =>
        memoryTools(controller).singleWhere((t) => t.name == 'memory_search');

    test(
      'UT-1: tag-only search returns tagged entries without a query',
      () async {
        final controller = MemoryController(env: MemoryExecutionEnv());
        final tagged = await controller.add(
          text: 'watch the review gate',
          tags: ['review-watch'],
        );
        await controller.add(text: 'an untagged cousin');

        final search = searchOf(controller);
        final omitted = await search.execute(
          {
            'tags': ['review-watch'],
          },
          null,
          null,
        );
        final body = _text(omitted);
        expect(body, contains('1 memory found'));
        expect(body, contains('id=${tagged.id}'));
        expect(body, contains('watch the review gate'));
        expect(body, contains('[match=tag]'));
        expect(body, isNot(contains('untagged cousin')));

        // An explicit blank query takes the same tag-only path.
        final blank = await search.execute(
          {
            'query': '',
            'tags': ['review-watch'],
          },
          null,
          null,
        );
        expect(_text(blank), body);
      },
    );

    test('UT-2: no query AND no usable tags is rejected cleanly', () async {
      final controller = MemoryController(env: MemoryExecutionEnv());
      final search = searchOf(controller);
      for (final args in <Map<String, Object?>>[
        {},
        {'query': '  '},
        {
          'tags': ['', ' '],
        },
        {
          'query': ' ',
          'tags': ['', ' '],
        },
      ]) {
        final result = await search.execute(args, null, null);
        expect(
          _text(result),
          'error: query or tags is required',
          reason: 'args: $args',
        );
      }
    });

    test(
      'UT-3: #-prefixed and differently-cased tags match stored tags',
      () async {
        final controller = MemoryController(env: MemoryExecutionEnv());
        final tagged = await controller.add(
          text: 'ci quarantine recipe',
          tags: ['review-watch', 'ci'],
        );
        final search = searchOf(controller);
        for (final tags in [
          ['review-watch'],
          ['#review-watch'],
          ['REVIEW-WATCH'],
        ]) {
          final body = _text(await search.execute({'tags': tags}, null, null));
          expect(body, contains('id=${tagged.id}'), reason: 'tags: $tags');
          expect(body, contains('[match=tag]'), reason: 'tags: $tags');
        }
      },
    );

    test(
      'UT-4: scope, sensitive and limit are honored on the tag-only path',
      () async {
        final controller = MemoryController(
          env: MemoryExecutionEnv(),
          userRoot: '/user',
        );
        final project = await controller.add(
          text: 'project fact',
          tags: ['tg'],
        );
        final user = await controller.add(
          text: 'user fact',
          tags: ['tg'],
          scope: 'user',
        );
        final secret = await controller.add(
          text: 'secret fact',
          tags: ['tg'],
          sensitive: true,
        );
        await controller.add(text: 'other-tag fact', tags: ['other']);
        for (var i = 0; i < 2; i++) {
          await controller.add(text: 'bulk fact $i', tags: ['bulk']);
        }

        final search = searchOf(controller);

        // No scope: both scopes, project first.
        final both = _text(
          await search.execute(
            {
              'tags': ['tg'],
            },
            null,
            null,
          ),
        );
        expect(
          both.indexOf('id=${project.id}'),
          lessThan(both.indexOf('id=${user.id}')),
          reason: 'project scope is scanned first',
        );

        // scope: project restricts the scan.
        final proj = _text(
          await search.execute(
            {
              'tags': ['tg'],
              'scope': 'project',
            },
            null,
            null,
          ),
        );
        expect(proj, contains('id=${project.id}'));
        expect(proj, isNot(contains('id=${user.id}')));

        // sensitive: false excludes; sensitive: true keeps only sensitive.
        final noSecret = _text(
          await search.execute(
            {
              'tags': ['tg'],
              'sensitive': false,
            },
            null,
            null,
          ),
        );
        expect(noSecret, contains('id=${project.id}'));
        expect(noSecret, isNot(contains('secret fact')));
        final onlySecret = _text(
          await search.execute(
            {
              'tags': ['tg'],
              'sensitive': true,
            },
            null,
            null,
          ),
        );
        expect(onlySecret, contains('id=${secret.id}'));
        expect(onlySecret, isNot(contains('project fact')));

        // limit: clamped into 1..100 (default 20 on the tag-only path).
        final two = _text(
          await search.execute(
            {
              'tags': ['bulk'],
              'limit': 2,
            },
            null,
            null,
          ),
        );
        expect(two, contains('2 memories found'));
        final zero = _text(
          await search.execute(
            {
              'tags': ['bulk'],
              'limit': 0,
            },
            null,
            null,
          ),
        );
        expect(zero, contains('1 memory found'));
        final capped = _text(
          await search.execute(
            {
              'tags': ['bulk'],
              'limit': 500,
            },
            null,
            null,
          ),
        );
        expect(capped, contains('2 memories found'));
      },
    );

    test('UT-4b: empty hit names the requested tags', () async {
      final controller = MemoryController(env: MemoryExecutionEnv());
      final body = _text(
        await searchOf(controller).execute(
          {
            'tags': ['missing'],
          },
          null,
          null,
        ),
      );
      expect(body, 'no memories found for tags [missing]');
    });

    test('E2: schema stays strict-provider valid without required query', () {
      final schema = searchOf(
        MemoryController(env: MemoryExecutionEnv()),
      ).parameters;
      expect(schema['required'], anyOf(isNull, isEmpty));
      final properties = schema['properties']! as Map;
      expect(properties['query'], containsPair('type', 'string'));
      expect(properties['tags'], containsPair('type', 'array'));
      expect(properties['scope'], containsPair('type', 'string'));
      expect(properties['sensitive'], containsPair('type', 'boolean'));
      expect(properties['limit'], containsPair('type', 'integer'));
    });
  });
}

String _text(ToolExecutionResult result) {
  return result.content.whereType<TextContent>().map((b) => b.text).join();
}
