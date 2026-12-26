import 'package:flutter_agent_harness/src/env/memory_execution_env.dart';
import 'package:flutter_agent_harness/src/prompts/project_context.dart';
import 'package:test/test.dart';

void main() {
  test(
    'VOICE.md rides the project context and the dedicated voice loader',
    () async {
      final env = MemoryExecutionEnv(cwd: '/work/app');
      await env.writeFile('/work/VOICE.md', 'Project voice rule');
      await env.writeFile('/work/app/VOICE.md', 'App voice rule');
      await env.writeFile('/home/u/.fah/VOICE.md', 'User voice rule');
      final loaded = await loadProjectContextFiles(
        env,
        userFile: '/home/u/.fah/AGENTS.md',
      );
      expect(
        loaded.files.map((f) => f.path),
        containsAll(['/work/VOICE.md', '/work/app/VOICE.md']),
      );
      final voice = await loadVoiceMdInstructions(env, homeDir: '/home/u');
      expect(voice, contains('User voice rule'));
      expect(voice, contains('Project voice rule'));
      expect(voice, contains('App voice rule'));
      expect(
        voice.indexOf('User voice rule'),
        lessThan(voice.indexOf('App voice rule')),
      );
    },
  );

  test('no VOICE.md renders an empty voice section', () async {
    final env = MemoryExecutionEnv(cwd: '/work');
    expect(await loadVoiceMdInstructions(env), isEmpty);
  });
}
