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
  test('cut handles fields, attached options, and end of options', () async {
    await env.writeFile('/fields.txt', 'a:b:c\nd:e:f\n');
    var result = await run('cut -d : -f 1,3 /fields.txt');
    expect(result.stdout, 'a:c\nd:f\n');
    result = await run('cut -d: -f2- -- /fields.txt');
    expect(result.stdout, 'b:c\ne:f\n');
    result = await run('cut -b -1 /fields.txt');
    expect(result.stdout, 'a\nd\n');
    result = await run('cut -b 1 /fields.txt');
    expect(result.stdout, 'a\nd\n');
    result = await run('cut -c ,2 /fields.txt');
    expect(result.stderr, contains('invalid byte, character or field list'));
    for (final spec in ['0', '3-2', '1-2-3', 'x', '1-x']) {
      result = await run('cut -c $spec /fields.txt');
      expect(result.exitCode, 1, reason: spec);
    }
  });

  test('cut and uniq report invalid arguments and missing files', () async {
    final cases = <String, String>{
      'cut -f': 'option requires an argument',
      'cut -z /a': 'unrecognized option',
      'cut /a': 'you must specify',
      'cut -f 1 /missing': 'No such file or directory',
      'uniq -z': 'unrecognized option',
      'uniq /a /b': 'extra operand',
      'uniq /missing': 'No such file or directory',
    };
    for (final entry in cases.entries) {
      final result = await run(entry.key);
      expect(result.exitCode, isNot(0), reason: entry.key);
      expect(result.stderr, contains(entry.value), reason: entry.key);
    }
    await env.writeFile('/u.txt', 'a\na\nb\na\n');
    final result = await run('uniq /u.txt');
    expect(result.stdout, 'a\nb\na\n');
  });
}
