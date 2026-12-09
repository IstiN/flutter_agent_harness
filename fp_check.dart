// Throwaway: compute the content-addressed fingerprint of a note file.
import 'dart:io';
import 'package:flutter_agent_memory/flutter_agent_memory.dart';

void main(List<String> args) {
  final content = File(args[0]).readAsStringSync();
  final parser = KbFileParser();
  final text = parser.entityText('note', content);
  if (text == null) {
    stderr.writeln('unparseable note content');
    exitCode = 1;
    return;
  }
  stdout.writeln(memoryTextFingerprint(text).substring(0, 8));
}
