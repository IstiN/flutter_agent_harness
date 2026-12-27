import 'package:fa/sandbox/memory_shell.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late MemoryExecutionEnv env;

  setUp(() {
    final shell = MemoryShell();
    env = MemoryExecutionEnv(cwd: '/', shell: shell);
    shell.attach(env);
  });

  Future<ShellExecResult> run(String command) async {
    final result = await env.exec(command);
    expect(result.isOk, isTrue, reason: result.errorOrNull.toString());
    return result.valueOrNull!;
  }

  test('cut -c keeps a character range', () async {
    await env.writeFile('/a.txt', 'abcdef\nxyz\n');
    final result = await run('cut -c1-3 /a.txt');
    expect(result.exitCode, 0);
    expect(result.stdout, 'abc\nxyz\n');
  });

  test('uniq -c counts adjacent duplicates', () async {
    final result = await run("printf 'a\\na\\nb\\n' | sort | uniq -c");
    expect(result.exitCode, 0);
    expect(result.stdout, contains('a'));
    expect(result.stdout, contains('2'));
  });

  test('head -c and tail -c count bytes', () async {
    await env.writeFile('/a.txt', 'abcdef');
    final head = await run('head -c 3 /a.txt');
    final tail = await run('tail -c 2 /a.txt');
    expect(head.stdout, 'abc');
    expect(tail.stdout, 'ef');
  });

  test('grep treats /dev/null as an empty file', () async {
    final result = await run("grep -o 'x' /dev/null");
    expect(result.stderr, isNot(contains('No such file')));
    expect(result.exitCode, 1);
  });
}
