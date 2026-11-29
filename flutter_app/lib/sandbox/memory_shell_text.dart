part of 'memory_shell.dart';

extension _MemoryShellText on MemoryShell {
  _StageResult _printf(_Context ctx) {
    if (ctx.args.isEmpty) {
      return _error('usage: printf format [arguments...]\n');
    }
    final format = _unescapePrintf(ctx.args.first);
    final args = ctx.args.sublist(1);
    final out = StringBuffer();
    var argIndex = 0;
    // The format string is reused until every argument is consumed (POSIX).
    while (true) {
      final consumedBefore = argIndex;
      argIndex = _formatPrintfPass(format, args, out, argIndex);
      if (argIndex >= args.length || argIndex == consumedBefore) break;
    }
    return _text(out.toString());
  }

  /// One reuse pass of the printf format string over [args], appending to
  /// [out] and returning the advanced argument index.
  int _formatPrintfPass(
    String format,
    List<String> args,
    StringBuffer out,
    int argIndex,
  ) {
    for (var i = 0; i < format.length; i++) {
      final ch = format[i];
      if (ch == '%' && i + 1 < format.length) {
        final spec = format[i + 1];
        if (spec == '%') {
          out.write('%');
          i++;
          continue;
        }
        argIndex = _writePrintfSpec(out, spec, args, argIndex);
        i++;
        continue;
      }
      out.write(ch);
    }
    return argIndex;
  }

  /// Writes one `%` directive ([spec]) with the next argument (empty once
  /// exhausted) to [out]; unknown directives pass through literally and
  /// consume no argument. Returns the advanced argument index.
  int _writePrintfSpec(
    StringBuffer out,
    String spec,
    List<String> args,
    int argIndex,
  ) {
    final arg = argIndex < args.length ? args[argIndex] : '';
    switch (spec) {
      case 's':
        argIndex++;
        out.write(arg);
      case 'd' || 'i':
        argIndex++;
        out.write(int.tryParse(arg) ?? 0);
      case 'c':
        argIndex++;
        if (arg.isNotEmpty) out.write(arg[0]);
      default:
        out.write('%');
        out.write(spec);
    }
    return argIndex;
  }

  _StageResult _echo(List<String> args) {
    var newline = true;
    var interpretEscapes = false;
    var i = 0;
    while (i < args.length) {
      if (args[i] == '-n') {
        newline = false;
      } else if (args[i] == '-e') {
        interpretEscapes = true;
      } else if (args[i] == '-E') {
        interpretEscapes = false;
      } else {
        break;
      }
      i++;
    }
    var out = args.sublist(i).join(' ');
    if (interpretEscapes) out = _interpretEchoEscapes(out);
    return _text(newline ? '$out\n' : out);
  }

  Future<_StageResult> _cat(_Context ctx) async {
    final split = splitArgs(ctx.args);
    final number = split.flags.contains('-n');
    String? errorPath;
    final input = await readCommandInput(
      _fs,
      ctx.cwd,
      split.paths,
      ctx.stdin,
      (path) => errorPath = path,
    );
    if (input == null) {
      return _error('cat: $errorPath: No such file or directory\n');
    }
    if (!number) return _text(input);
    final lines = input.split('\n');
    if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
    final numbered = [
      for (var i = 0; i < lines.length; i++) '     ${i + 1}\t${lines[i]}',
    ].join('\n');
    return _text(numbered.isEmpty ? '' : '$numbered\n');
  }

  Future<_StageResult> _wc(_Context ctx) async {
    final split = splitArgs(ctx.args);
    final showLines =
        split.flags.isEmpty || split.flags.any((f) => f.contains('l'));
    final showWords =
        split.flags.isEmpty || split.flags.any((f) => f.contains('w'));
    final showBytes =
        split.flags.isEmpty || split.flags.any((f) => f.contains('c'));

    final out = StringBuffer();
    var totalLines = 0;
    var totalWords = 0;
    var totalBytes = 0;

    void wcContent(String content, String? label) {
      final lines = content.isEmpty ? 0 : '\n'.allMatches(content).length;
      final words = content
          .split(RegExp(r'\s+'))
          .where((w) => w.isNotEmpty)
          .length;
      final bytes = utf8.encode(content).length;
      totalLines += lines;
      totalWords += words;
      totalBytes += bytes;
      final parts = <String>[
        if (showLines) '$lines',
        if (showWords) '$words',
        if (showBytes) '$bytes',
        ?label,
      ];
      out.writeln(parts.join(' '));
    }

    if (split.paths.isEmpty) {
      wcContent(ctx.stdin ?? '', null);
    } else {
      for (final arg in split.paths) {
        final content = await _fs.readTextFile(
          resolveSandboxPath(arg, ctx.cwd),
        );
        if (content.isErr) {
          return _error('wc: $arg: No such file or directory\n');
        }
        wcContent(content.valueOrNull!, arg);
      }
      if (split.paths.length > 1) {
        final parts = <String>[
          if (showLines) '$totalLines',
          if (showWords) '$totalWords',
          if (showBytes) '$totalBytes',
          'total',
        ];
        out.writeln(parts.join(' '));
      }
    }
    return _text(out.toString());
  }
}
