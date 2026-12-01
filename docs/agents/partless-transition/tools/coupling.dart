import 'dart:io';
// For each part-group: private decls in one file referenced in another.
final privDecl = RegExp(r'^\s*(?:[\w<>,\s\?\[\]]+\s+)?(_\w+)\s*(?:=|\(|;|\{|<)', multiLine: true);
final ident = RegExp(r'\b_\w+\b');
void main(List<String> a) {
  final parent = File(a[0]);
  final partNames = RegExp(r'''^\s*part\s+['"](.+?)['"]\s*;''', multiLine: true)
      .allMatches(parent.readAsStringSync()).map((m) => m.group(1)!).toList();
  final files = [a[0], ...partNames.map((p) => '${parent.parent.path}/$p')];
  final decls = <String, Set<String>>{};
  final uses = <String, Set<String>>{};
  for (final f in files) {
    final src = File(f).readAsStringSync();
    decls[f] = privDecl.allMatches(src).map((m) => m.group(1)!).toSet();
    uses[f] = ident.allMatches(src).map((m) => m.group(0)!).toSet();
  }
  var cross = 0;
  final examples = <String>[];
  for (final f1 in files) {
    for (final f2 in files) {
      if (f1 == f2) continue;
      final shared = decls[f1]!.intersection(uses[f2]!);
      for (final s in shared) {
        cross++;
        if (examples.length < 12) {
          examples.add('${f1.split('/').last}::${s}  <- используется в ${f2.split('/').last}');
        }
      }
    }
  }
  final name = a[0].split('/').last;
  print('$name: ${files.length} файлов, ${decls.values.expand((s) => s).toSet().length} приватных деклараций, кросс-файловых связей: $cross');
  for (final e in examples) print('   $e');
}
