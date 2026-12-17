// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.
//
// Owner feedback 2026-12-17: memory entries had no id in tool output, no
// update path, delete was id-only, and "show everything" / sensitive-tag
// filters did not exist. These pin the add-only 0.2.5-compatible surface;
// preview/duplicate-honesty waits for flutter_agent_memory 0.2.6.

@TestOn('vm')
library;

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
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
      contains('text or tags is required'),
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
