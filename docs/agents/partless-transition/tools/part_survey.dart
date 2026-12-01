// Survey: library aggregation via `part` in a Dart codebase.
// Usage: dart run /tmp/part_survey.dart <root-dir> [limit]
import 'dart:io';

final partRe = RegExp(r'''^\s*part\s+['"](.+?)['"]\s*;''', multiLine: true);
final declRe = RegExp(r'^\s*(?:abstract\s+|base\s+|final\s+|sealed\s+|interface\s+|mixin\s+)*'
    r'(class|mixin|enum|extension(?:_type)?|typedef)\s+(\w?)');

int linesOf(String p) => File(p).readAsLinesSync().length;

void main(List<String> args) {
  final root = Directory(args[0]);
  final limit = args.length > 1 ? int.parse(args[1]) : 800;
  final all = <File>[];
  for (final e in root.listSync(recursive: true)) {
    if (e is File && e.path.endsWith('.dart')) all.add(e);
  }
  final byPath = {for (final f in all) f.path: f};

  // Group: parent library -> part files (resolve relative to parent dir).
  final groups = <String, List<String>>{};
  final isPart = <String>{};
  for (final f in all) {
    final src = f.readAsStringSync();
    for (final m in partRe.allMatches(src)) {
      final p = File('${f.parent.path}/${m.group(1)}').path;
      if (byPath.containsKey(p)) {
        groups.putIfAbsent(f.path, () => []).add(p);
        isPart.add(p);
      }
    }
  }
  // Nested parts (parent itself is a part) -> attach to top parent.
  for (final parent in groups.keys.toList()) {
    if (isPart.contains(parent)) {
      final top = groups.keys.firstWhere((k) => groups[k]!.contains(parent),
          orElse: () => parent);
      if (top != parent) {
        (groups[top] ??= []).addAll(groups[parent]!);
        groups.remove(parent);
      }
    }
  }

  final parents = groups.keys.where((k) => !isPart.contains(k)).toList()..sort();
  print('files scanned: ${all.length}, part files: ${isPart.length}, '
      'libraries with parts: ${parents.length}');

  final rows = <List<Object>>[]; // [total, maxFile, nfiles, parent, libName]
  int passAll = 0, overTotal = 0;
  for (final p in parents) {
    final files = [p, ...groups[p]!];
    final sizes = files.map(linesOf).toList();
    final total = sizes.reduce((a, b) => a + b);
    final maxF = sizes.reduce((a, b) => a > b ? a : b);
    if (total > limit) overTotal++;
    if (maxF <= limit) passAll++;
    if (total > limit && maxF <= limit) {
      // "bypass" candidate: every file passes, aggregate doesn't.
      var decls = 0;
      for (final f in files) {
        decls += declRe.allMatches(File(f).readAsStringSync()).length;
      }
      rows.add([total, maxF, files.length, decls, p]);
    }
  }

  print('libraries with parts: ${parents.length}');
  print('aggregate > $limit: $overTotal');
  print('BYPASS cases (every file <= $limit but aggregate > $limit): ${rows.length}');
  rows.sort((a, b) => (b[0] as int).compareTo(a[0] as int));
  print('${'total'.padLeft(6)} ${'maxFile'.padLeft(7)} ${'files'.padLeft(5)} ${'decls'.padLeft(5)}  library');
  for (final r in rows.take(25)) {
    final rel = (r[4] as String).replaceAll(RegExp(r'.*/lib/src/'), '');
    print('${(r[0] as int).toString().padLeft(6)} ${(r[1] as int).toString().padLeft(7)} '
        '${(r[2] as int).toString().padLeft(5)} ${(r[3] as int).toString().padLeft(5)}  $rel');
  }
  // distribution of bypass aggregates
  if (rows.isNotEmpty) {
    final t = rows.map((r) => r[0] as int).toList();
    final buckets = [400, 800, 1200, 1600, 2400, 3200, 1 << 30];
    print('\nbypass aggregate distribution:');
    var prev = 0;
    for (final b in buckets) {
      final n = t.where((x) => x > prev && x <= b).length;
      if (n > 0) print('  ${prev + 1}-$b: $n');
      prev = b;
    }
  }
}
