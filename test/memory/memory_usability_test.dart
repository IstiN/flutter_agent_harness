// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
// Owner feedback 2026-12-17: memory entries had no id in tool output, no
// update path, delete was id-only, and "show everything" / sensitive-tag
// filters did not exist. These pin phase 1 (ids/update/delete-by-text) and
// the 0.2.6/0.3.0 phase: honest duplicate results, preview, merge,
// first-class sensitive and BM25/alias retrieval.

@TestOn('vm')
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_memory/flutter_agent_memory.dart'
    show MemoryCapabilities;
import 'package:test/test.dart';

String _text(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((b) => b.text).join();

AgentTool _tool(List<AgentTool> tools, String name) =>
    tools.singleWhere((t) => t.name == name);

void main() {
  test('search and list print stable ids (feedback item 2)', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    final added = await controller.add(text: 'durable id fact');
    final tools = memoryTools(controller);

    final search = await _tool(
      tools,
      'memory_search',
    ).execute({'query': 'durable'}, null, null);
    expect(_text(search), contains('id=${added.id}'));

    final list = await _tool(
      tools,
      'memory_list',
    ).execute({'limit': 10}, null, null);
    expect(_text(list), contains('id=${added.id}'));

    final add = await _tool(
      tools,
      'memory_add',
    ).execute({'text': 'another durable fact'}, null, null);
    expect(_text(add), matches(RegExp(r'saved memory \(project\) id=n_')));
  });

  test(
    'memory_update updates text/tags in place and fires onChanged',
    () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      var changed = 0;
      final tools = memoryTools(controller, onChanged: () => changed++);
      final added = await controller.add(text: 'old fact', tags: ['old']);

      final updated = await _tool(tools, 'memory_update').execute(
        {
          'id': added.id,
          'text': 'new fact',
          'tags': ['sensitive', 'person'],
        },
        null,
        null,
      );

      expect(_text(updated), contains('updated memory (project)'));
      expect(_text(updated), contains('id=${added.id}'));
      expect(_text(updated), contains('new fact'));
      expect(changed, 1);

      final listed = await controller.list(limit: 10);
      expect(listed.single.id, added.id, reason: 'update must keep the id');
      expect(listed.single.text, 'new fact');
      expect(listed.single.tags, containsAll(['sensitive', 'person']));

      final missing = await _tool(
        tools,
        'memory_update',
      ).execute({'id': 'n_missing', 'text': 'nope'}, null, null);
      expect(_text(missing), contains('error: no memory entry'));
    },
  );

  test('memory_update needs id and at least one field', () async {
    final controller = MemoryController(env: MemoryExecutionEnv());
    final update = _tool(memoryTools(controller), 'memory_update');

    expect(
      _text(await update.execute({}, null, null)),
      contains('id is required'),
    );
    expect(
      _text(await update.execute({'id': 'n_0001_abcd'}, null, null)),
      contains('text, tags, or sensitive is required'),
    );
  });

  test(
    'memory_delete accepts exact text as well as id (feedback item 5)',
    () async {
      final env = MemoryExecutionEnv();
      final controller = MemoryController(env: env);
      final tools = memoryTools(controller);
      final doomed = await controller.add(text: 'forget this address exactly');
      final survivor = await controller.add(text: 'keep this fact');

      final bad = await _tool(
        tools,
        'memory_delete',
      ).execute({'id': doomed.id, 'text': doomed.text}, null, null);
      expect(_text(bad), contains('error: exactly one of id or text'));

      final byText = await _tool(
        tools,
        'memory_delete',
      ).execute({'text': doomed.text}, null, null);
      expect(_text(byText), contains('deleted memory (project)'));
      expect(_text(byText), contains(doomed.id));
      expect(_text(byText), contains('by text'));

      final remaining = (await controller.list(limit: 10)).map((e) => e.id);
      expect(remaining, isNot(contains(doomed.id)));
      expect(remaining, contains(survivor.id));

      final miss = await _tool(
        tools,
        'memory_delete',
      ).execute({'text': 'not stored anywhere'}, null, null);
      expect(_text(miss), contains('error: no memory entry'));
    },
  );

  test('memory_list shows everything and filters by tags/scope', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env, userRoot: '/user');
    await controller.add(text: 'project plain');
    await controller.add(
      text: 'project sensitive address',
      tags: ['sensitive'],
    );
    await controller.add(
      text: 'user sensitive phone',
      tags: ['sensitive'],
      scope: 'user',
    );

    final tools = memoryTools(controller);
    final all = await _tool(
      tools,
      'memory_list',
    ).execute({'all': true}, null, null);
    expect(_text(all), contains('project plain'));
    expect(_text(all), contains('project sensitive address'));
    expect(_text(all), contains('user sensitive phone'));
    expect(_text(all), contains('3 memories'));

    final sensitive = await _tool(tools, 'memory_list').execute(
      {
        'all': true,
        'tags': ['sensitive'],
      },
      null,
      null,
    );
    expect(_text(sensitive), contains('project sensitive address'));
    expect(_text(sensitive), contains('user sensitive phone'));
    expect(_text(sensitive), isNot(contains('project plain')));

    final userOnly = await _tool(
      tools,
      'memory_list',
    ).execute({'scope': 'user'}, null, null);
    expect(_text(userOnly), contains('user sensitive phone'));
    expect(_text(userOnly), isNot(contains('project plain')));
  });

  test('memory_update tags-only in the user scope preserves text/id', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env, userRoot: '/user');
    final added = await controller.add(
      text: 'user home address',
      tags: ['private'],
      scope: 'user',
    );

    final updated = await controller.update(
      added.id,
      tags: ['sensitive'],
      scope: 'user',
    );
    expect(updated!.id, added.id);
    expect(updated.text, 'user home address');
    expect(updated.tags, contains('sensitive'));
    expect(updated.tags, isNot(contains('private')));
  });

  test('delete-by-text can be restricted to the user scope', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env, userRoot: '/user');
    final user = await controller.add(
      text: 'user forgettable exact text',
      scope: 'user',
    );
    final project = await controller.add(text: 'project survivor fact');

    final deleted = await controller.deleteByText(user.text, scope: 'user');
    expect(deleted!.ids, contains(user.id));
    expect(deleted.scopes, ['user']);

    final remaining = await controller.list(limit: null);
    expect(remaining.map((e) => e.id), isNot(contains(user.id)));
    expect(remaining.map((e) => e.id), contains(project.id));
  });

  test('list keeps an explicit limit even when all is false', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    await controller.add(text: 'first fact');
    await controller.add(text: 'second fact');
    final tools = memoryTools(controller);
    final one = await _tool(
      tools,
      'memory_list',
    ).execute({'limit': 1}, null, null);
    expect(_text(one), contains('1 memory:'));
  });

  test('the package capabilities this surface relies on are present', () {
    // gh-2878 Tier 2 drop: ^0.3.1 → ^0.4.0 (IstiN-owned package). 0.4.0 is
    // additive over the surface relied on below — opt-in embeddings (no
    // host provider configured → behavior unchanged), the Memory HTTP
    // service, and new capability flags (embeddings/server/httpClient).
    expect(MemoryCapabilities.version, startsWith('0.4.'));
    expect(MemoryCapabilities.writeResults, isTrue);
    expect(MemoryCapabilities.preview, isTrue);
    expect(MemoryCapabilities.merge, isTrue);
    expect(MemoryCapabilities.sensitive, isTrue);
    expect(MemoryCapabilities.search, isTrue);
    expect(MemoryCapabilities.aliases, isTrue);
  });

  test('memory_add warns honestly when the fact already exists', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    final tools = memoryTools(controller);
    final first = await _tool(
      tools,
      'memory_add',
    ).execute({'text': 'duplicate durable fact'}, null, null);
    final second = await _tool(
      tools,
      'memory_add',
    ).execute({'text': 'duplicate durable fact'}, null, null);

    expect(_text(first), contains('saved memory'));
    final body = _text(second);
    expect(body, contains('already stored'));
    expect(body, contains('fingerprint'));
    expect(body, contains(RegExp(r'id=n_')));
    final listed = await controller.list(limit: null);
    expect(listed, hasLength(1), reason: 'no phantom second record');
  });

  test('memory_preview writes nothing and predicts the duplicate', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    final tools = memoryTools(controller);

    final preview = await _tool(
      tools,
      'memory_preview',
    ).execute({'text': 'future durable fact'}, null, null);
    expect(_text(preview), contains('would save memory'));
    expect(await controller.list(limit: null), isEmpty);

    await controller.add(text: 'future durable fact');
    final duplicate = await _tool(
      tools,
      'memory_preview',
    ).execute({'text': 'future durable fact'}, null, null);
    expect(_text(duplicate), contains('would match existing'));
    expect(_text(duplicate), contains('fingerprint'));
  });

  test('memory_merge unions tags and tombstones the duplicates', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    final keep = await controller.add(text: 'Tesla tyre fact', tags: ['tesla']);
    final drop = await controller.add(
      text: 'duplicate tyre fact',
      tags: ['tyres'],
    );
    final tools = memoryTools(controller);

    final merged = await _tool(tools, 'memory_merge').execute(
      {
        'keep_id': keep.id,
        'drop_ids': [drop.id, 'n_missing'],
      },
      null,
      null,
    );
    final body = _text(merged);
    expect(body, contains('merged memory (project)'));
    expect(body, contains(keep.id));
    expect(body, contains(drop.id));
    expect(body, isNot(contains('n_missing')), reason: 'honest removal list');

    final remaining = await controller.list(limit: null);
    expect(remaining.map((e) => e.id), contains(keep.id));
    expect(remaining.map((e) => e.id), isNot(contains(drop.id)));
    final kept = remaining.singleWhere((e) => e.id == keep.id);
    expect(kept.tags, containsAll(['tesla', 'tyres']));

    final ledger = await env.readTextFile('/.fah/memory/DELETIONS.md');
    expect(ledger.valueOrNull ?? '', contains(drop.id));
  });

  test('memory_merge honors an explicit project scope', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env, userRoot: '/user');
    final keep = await controller.add(text: 'project keeper fact');
    final drop = await controller.add(text: 'project duplicate fact');
    final user = await controller.add(
      text: 'user-scope bystander fact',
      scope: 'user',
    );
    final tools = memoryTools(controller);

    final merged = await _tool(tools, 'memory_merge').execute(
      {
        'keep_id': keep.id,
        'drop_ids': [drop.id],
        'scope': 'project',
      },
      null,
      null,
    );
    expect(_text(merged), contains('merged memory (project)'));
    expect(_text(merged), contains(keep.id));
    expect(_text(merged), contains(drop.id));

    final remaining = await controller.list(limit: null);
    expect(remaining.map((e) => e.id), contains(keep.id));
    expect(remaining.map((e) => e.id), isNot(contains(drop.id)));
    expect(remaining.map((e) => e.id), contains(user.id));
  });

  test('memory_merge folds duplicates inside the user scope', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env, userRoot: '/user');
    final keep = await controller.add(
      text: 'user keeper fact',
      tags: ['personal'],
      scope: 'user',
    );
    final drop = await controller.add(
      text: 'user duplicate fact',
      tags: ['private'],
      scope: 'user',
    );
    final tools = memoryTools(controller);

    final merged = await _tool(tools, 'memory_merge').execute(
      {
        'keep_id': keep.id,
        'drop_ids': [drop.id, 'n_missing'],
        'scope': 'user',
      },
      null,
      null,
    );
    expect(_text(merged), contains('merged memory (user)'));
    expect(_text(merged), contains(keep.id));
    expect(_text(merged), contains(drop.id));
    expect(
      _text(merged),
      isNot(contains('n_missing')),
      reason: 'honest removal list',
    );

    final remaining = await controller.list(limit: null);
    expect(remaining.map((e) => e.id), contains(keep.id));
    expect(remaining.map((e) => e.id), isNot(contains(drop.id)));
    final kept = remaining.singleWhere((e) => e.id == keep.id);
    expect(kept.tags, containsAll(['personal', 'private']));
  });

  test('first-class sensitive survives list/search/update', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    final tools = memoryTools(controller);
    final added = await _tool(tools, 'memory_add').execute(
      {'text': 'home address is 1 Secret Street', 'sensitive': true},
      null,
      null,
    );
    expect(_text(added), contains('(sensitive)'));

    final onlySensitive = await _tool(
      tools,
      'memory_list',
    ).execute({'all': true, 'sensitive': true}, null, null);
    expect(_text(onlySensitive), contains('Secret Street'));
    final withoutSensitive = await _tool(
      tools,
      'memory_list',
    ).execute({'all': true, 'sensitive': false}, null, null);
    expect(_text(withoutSensitive), isNot(contains('Secret Street')));

    final search = await _tool(
      tools,
      'memory_search',
    ).execute({'query': 'Secret Street', 'sensitive': true}, null, null);
    expect(_text(search), contains('Secret Street'));

    final kept = (await controller.list(limit: null)).single;
    final cleared = await controller.update(kept.id, sensitive: false);
    expect(cleared!.sensitive, isFalse);
    final after = await _tool(
      tools,
      'memory_list',
    ).execute({'all': true, 'sensitive': true}, null, null);
    expect(_text(after), contains('no memories stored yet'));
  });

  test('retrieval reaches a stored name from «как меня зовут»', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    await controller.add(text: 'Владимир — это моё имя');

    final search = await _tool(
      memoryTools(controller),
      'memory_search',
    ).execute({'query': 'как меня зовут'}, null, null);
    final body = _text(search);
    expect(body, contains('Владимир'));
    expect(body, contains('[match='));
  });

  test('memory_search can be restricted to sensitive tags', () async {
    final env = MemoryExecutionEnv();
    final controller = MemoryController(env: env);
    await controller.add(text: 'home address line', tags: ['sensitive']);
    await controller.add(text: 'home address preference');

    final search = await _tool(memoryTools(controller), 'memory_search')
        .execute(
          {
            'query': 'home address',
            'tags': ['sensitive'],
          },
          null,
          null,
        );
    final body = _text(search);
    expect(body, contains('home address line'));
    expect(body, isNot(contains('home address preference')));
  });
}
