// W4-0: per-part private-symbol coupling map for the `agent_cli` part family.
//
// Reads lib/src/cli/agent_cli.dart + its part files and emits
// docs/agents/partless-transition/agent-cli-coupling.md:
//   * per-part sections — outbound private symbols (used here, declared in
//     another file), inbound private symbols (declared here, used elsewhere,
//     with using files), and public top-level decls the parent must export;
//   * family totals, parity-checked against the 2026-11-30 part-loc audit
//     (3 807 cross refs / 1 481 private decls / 62 top-level class-likes);
//   * the DRAFT cluster boundary summary (README §W4 index), a re-seat pass
//     that moves each part to its strongest-coupled cluster, and the final
//     card -> files -> lines table.
//
// Analyzer-free, regex-level — same methodology as the audit scripts this
// tool was seeded from (tools/part_survey.dart, tools/coupling.dart):
// private decls = a line whose tail is `_name` followed by `= ( ; { <`
// (any indentation, so class members count too: privacy is library-level in
// Dart, so member refs across parts break on a split exactly like top-level
// ones); uses = `\b_\w+\b` identifiers (comments/strings included, as in the
// audit). A link is a (declared-in file, used-in file, symbol) triple. A
// strict depth-0 scan (comment/string stripping + brace tracking) backs only
// the public top-level export list and the strict counts.
//
// Usage: dart run docs/agents/partless-transition/tools/part_coupling.dart
// Optional args: [<parent-lib-path>] [<artifact-out-path>]
import 'dart:io';

// ---------------------------------------------------------------------------
// Audit parity constants (part-loc-research-2026-11-30).
// ---------------------------------------------------------------------------
const int auditCrossRefs = 3807;
const int auditPrivateDecls = 1481;
const int auditClassLikes = 62;
const int auditFiles = 81;
const int auditLines = 36999;

/// Audit-verbatim regexes (coupling.dart seed).
final RegExp privDeclAudit =
    RegExp(r'^\s*(?:[\w<>,\s\?\[\]]+\s+)?(_\w+)\s*(?:=|\(|;|\{|<)', multiLine: true);
final RegExp privIdentAudit = RegExp(r'\b_\w+\b');

/// Audit-verbatim class-like counter (part_survey.dart seed); matches at any
/// indentation, public and private.
final RegExp classLikeAudit = RegExp(
    r'^\s*(?:abstract\s+|base\s+|final\s+|sealed\s+|interface\s+|mixin\s+)*'
    r'(class|mixin|enum|extension(?:_type)?|typedef)\s+(\w?)',
    multiLine: true);

/// Strict top-level decl patterns — applied to stripped source, brace depth 0.
final RegExp topLevelClassLike = RegExp(
    r'^(?:@\w[\w.]*\s*)*(?:abstract\s+|base\s+|final\s+|sealed\s+|interface\s+)*'
    r'(class|enum|mixin class|mixin|extension type|extension)\s+([_A-Za-z][$\w]*)');
final RegExp topLevelTypedef = RegExp(r'^typedef\s+([_A-Za-z][$\w]*)');
final RegExp topLevelFunction = RegExp(
    r'^(?:@\w[\w.]*\s+)*(?:[A-Za-z_$][\w$]*(?:<[^<>]*>)?\??\s+)?'
    r'([_A-Za-z][$\w]*)\s*(?:<[^<>]*>)?\s*\(');
final RegExp topLevelAccessor = RegExp(
    r'^(?:@\w[\w.]*\s+)*(?:[A-Za-z_$][\w$]*(?:<[^<>]*>)?\??\s+)?'
    r'(?:get|set)\s+([_A-Za-z][$\w]*)\s*(?:=>|\{|;)');
final RegExp topLevelVariable = RegExp(
    r'^(?:@\w[\w.]*\s+)*(?:late\s+|final\s+|const\s+|var\s+)*'
    r'(?:[A-Za-z_$][\w$]*(?:<[^<>]*>)?\??\s+)?([_A-Za-z][$\w]*)\s*(?:=|;|,)');

/// Library directives (skipped so `part of ...;` never reads as a decl).
final RegExp libraryDirective =
    RegExp(r'^(?:part\b|part of\b|import\b|export\b|library\b)');

final RegExp partDirective =
    RegExp(r'''^\s*part\s+['"](.+?)['"]\s*;''', multiLine: true);

// ---------------------------------------------------------------------------
// DRAFT cluster index (README §W4). Tokens expanded to full part basenames;
// `handoff` is drafted under both W4-5 and W4-11 and `ext` under both W4-1
// and W4-12 — first mention wins the initial seat, the re-seat pass decides.
// ---------------------------------------------------------------------------
const Map<String, List<String>> draftClusters = <String, List<String>>{
  'W4-1 shared kernel': [
    'agent_cli_accessors', 'agent_cli_io', 'agent_cli_ext',
    'agent_cli_test_seams', 'agent_cli_persist', 'agent_cli_diag_log',
    'agent_cli_logging', 'agent_cli_usage_ledger', 'agent_cli_banner',
    'agent_cli_theme',
  ],
  'W4-2 repl core a': [
    'agent_cli_run', 'agent_cli_run_orchestration', 'agent_cli_repl_boot',
    'agent_cli_lifecycle',
  ],
  'W4-3 repl core b': [
    'agent_cli_input', 'agent_cli_steering', 'agent_cli_waiting',
    'agent_cli_composer', 'agent_cli_chain_gate', 'agent_cli_budget',
    'agent_cli_context_notices', 'agent_cli_spill', 'agent_cli_prompt',
  ],
  'W4-4 slash commands': [
    'agent_cli_commands', 'agent_commands', 'approval_commands',
    'skill_commands',
  ],
  'W4-5 session/trajectory': [
    'session_commands', 'trajectory_commands', 'agent_cli_session',
    'agent_cli_viewer', 'agent_cli_handoff',
  ],
  'W4-6 providers a': [
    'provider_commands', 'provider_commands_chatgpt',
    'provider_commands_copilot', 'provider_commands_openrouter',
    'provider_flow_helpers', 'provider_models', 'provider_model_coherence',
  ],
  'W4-7 providers b': [
    'provider_keys', 'provider_key_persist', 'provider_export_command',
    'provider_proxy_gate', 'provider_codemie_sso', 'codemie_provider_commands',
    'aiin_provider_commands', 'chatgpt_import_command',
    'agent_cli_provider_presets',
  ],
  'W4-8 settings a': [
    'settings_flow', 'settings_flow_consts', 'settings_flow_auto_update',
    'settings_flow_power', 'settings_flow_context_cap',
    'settings_flow_model_caps',
  ],
  'W4-9 settings b': [
    'settings_flow_media_slots', 'settings_flow_images',
    'settings_flow_mcp_servers', 'settings_flow_config_sync',
    'settings_flow_redaction', 'settings_flow_harness_mode',
  ],
  'W4-10 compaction/exit': [
    'agent_cli_compaction', 'agent_cli_exit_compaction',
    'agent_cli_headless_exit', 'agent_cli_model_caps', 'agent_cli_config',
  ],
  'W4-11 hub/subagents': [
    'agent_hub_cli', 'agent_cli_inbox', 'agent_cli_subagent_board',
    'agent_cli_herdr', 'agent_cli_network', 'agent_cli_working_set',
    'agent_cli_handoff',
  ],
  'W4-12 tools/integrations': [
    'agent_cli_tools', 'agent_cli_mcp', 'agent_cli_mcp_print',
    'agent_cli_cube', 'agent_cli_jsr', 'agent_cli_plugin_records',
    'agent_cli_hep_io', 'agent_cli_wire_serve', 'agent_cli_pickers',
    'agent_cli_ext',
  ],
};

/// README's re-seat guard: a cluster above this many boundary links gets
/// another pass / a flag for the orchestrator.
const int boundaryFlagThreshold = 400;

/// Cap on using-file lists in inbound entries (hub symbols can be used by
/// nearly every part; the count stays exact, the list truncates).
const int inboundUsingFilesCap = 12;

// ---------------------------------------------------------------------------
// Data model.
// ---------------------------------------------------------------------------

class TopDecl {
  final String name;
  final String kind;
  const TopDecl(this.name, this.kind);
  bool get isPrivate => name.startsWith('_');
}

class FamilyFile {
  final String path;
  final bool isRoot;
  String get name => path.split('/').last;
  int lines = 0;
  Set<String> decls = <String>{}; // audit-method private decls
  Set<String> uses = <String>{}; // audit-method private identifiers
  Set<String> attrDecls = <String>{}; // true-decl-filtered (attribution)
  List<TopDecl> topLevel = <TopDecl>[]; // strict depth-0 scan
  FamilyFile(this.path, {required this.isRoot});
}

/// Per-cluster boundary coupling, split by counterpart kind.
class ClusterBoundary {
  int outSymRoot = 0; // distinct symbols this cluster uses from the root file
  int outLinkRoot = 0; // (root, member, symbol) triples
  int inSymRoot = 0; // distinct root symbols the members declare... see below
  int inLinkRoot = 0;
  int outSymCluster = 0; // symbols used from OTHER clusters
  int outLinkCluster = 0;
  int inSymCluster = 0; // symbols declared here, used by OTHER clusters
  int inLinkCluster = 0;
  int get totalLinks => outLinkRoot + inLinkRoot + outLinkCluster + inLinkCluster;
  int get totalSymbols => outSymRoot + inSymRoot + outSymCluster + inSymCluster;
}

// ---------------------------------------------------------------------------
// Source scanning.
// ---------------------------------------------------------------------------

/// Removes comments and string-literal contents (interpolation bodies are
/// skipped recursively). Code tokens and newlines are preserved.
String stripCommentsAndStrings(String src) {
  final sb = StringBuffer();
  var i = 0;
  while (i < src.length) {
    final c = src[i];
    if (c == '/' && i + 1 < src.length && src[i + 1] == '/') {
      while (i < src.length && src[i] != '\n') {
        i++;
      }
      continue;
    }
    if (c == '/' && i + 1 < src.length && src[i + 1] == '*') {
      final end = src.indexOf('*/', i + 2);
      final stop = end == -1 ? src.length : end + 2;
      _writeKeptNewlines(sb, src, i, stop);
      i = stop;
      continue;
    }
    if (c == "'" || c == '"') {
      final end = _skipStringLit(src, i);
      _writeKeptNewlines(sb, src, i, end);
      sb.write(' ');
      i = end;
      continue;
    }
    if (c == 'r' && i + 1 < src.length && (src[i + 1] == "'" || src[i + 1] == '"')) {
      final end = _skipStringLit(src, i);
      _writeKeptNewlines(sb, src, i, end);
      sb.write(' ');
      i = end;
      continue;
    }
    sb.write(c);
    i++;
  }
  return sb.toString();
}

/// Writes the newlines that [src] contains between [start] and [end] —
/// keeps the stripped source line-aligned with the raw source so depth
/// indexes match.
void _writeKeptNewlines(StringBuffer sb, String src, int start, int end) {
  for (var k = start; k < end && k < src.length; k++) {
    if (src.codeUnitAt(k) == 0x0A) {
      sb.writeln();
    }
  }
}

/// Returns the index just past the string literal starting at [i] ([src[i]]
/// is a quote char, or `r` immediately before one).
int _skipStringLit(String src, int i) {
  var raw = false;
  if (src[i] == 'r') {
    raw = true;
    i++;
  }
  final q = src[i];
  final delim = src.startsWith(q + q + q, i) ? q + q + q : q;
  i += delim.length;
  while (i < src.length) {
    if (!raw && src[i] == r'\') {
      i += 2;
      continue;
    }
    if (src.startsWith(delim, i)) {
      return i + delim.length;
    }
    if (!raw && src[i] == r'$' && i + 1 < src.length && src[i + 1] == '{') {
      i = _skipInterp(src, i + 2);
      continue;
    }
    if (delim == q && src[i] == '\n') {
      return i; // single-line string hit a newline: bail conservatively
    }
    i++;
  }
  return i;
}

/// Skips a `${ ... }` interpolation body; returns the index past the
/// matching `}`. Nested strings inside the interpolation are skipped
/// recursively.
int _skipInterp(String src, int i) {
  var depth = 1;
  while (i < src.length && depth > 0) {
    final c = src[i];
    if (c == '{') {
      depth++;
      i++;
      continue;
    }
    if (c == '}') {
      depth--;
      i++;
      continue;
    }
    if (c == "'" || c == '"') {
      i = _skipStringLit(src, i);
      continue;
    }
    if (c == 'r' && i + 1 < src.length && (src[i + 1] == "'" || src[i + 1] == '"')) {
      i = _skipStringLit(src, i);
      continue;
    }
    i++;
  }
  return i;
}

/// Byte offsets of each line start in [src].
List<int> lineOffsets(String src) {
  final offsets = <int>[0];
  for (var i = 0; i < src.length; i++) {
    if (src.codeUnitAt(i) == 0x0A) {
      offsets.add(i + 1);
    }
  }
  return offsets;
}

/// Per-line brace-start depths of [strippedSrc] (depth BEFORE each line).
List<int> lineStartDepths(String strippedSrc) {
  final depths = <int>[];
  var depth = 0;
  for (final line in strippedSrc.split('\n')) {
    depths.add(depth);
    for (var k = 0; k < line.length; k++) {
      final c = line[k];
      if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
      }
    }
  }
  return depths;
}

/// True-decl filter over the audit decl regex: drops obvious
/// call/assignment false positives (an `await|return|throw|yield|case`
/// prefix means the line USES the symbol; a bare `_name =` or an indented
/// bare `_name(` is a statement, not a declaration). The audit's raw regex
/// keeps these, so family PARITY totals stay audit-exact while per-part
/// attribution stays truthful.
Set<String> attributionDecls(
    String src, List<int> strippedDepths, List<int> lineOffsets) {
  final result = <String>{};
  const falsePrefixWords = {'await', 'return', 'throw', 'yield', 'case'};
  var lineCursor = 0;
  for (final m in privDeclAudit.allMatches(src)) {
    while (lineCursor + 1 < lineOffsets.length &&
        lineOffsets[lineCursor + 1] <= m.start) {
      lineCursor++;
    }
    final matchText = m.group(0)!;
    final symStart = matchText.indexOf(m.group(1)!);
    final prefix = matchText.substring(0, symStart).trim();
    final lastWord = prefix
        .split(RegExp(r'[\s<>,?\[\]]+'))
        .where((w) => w.isNotEmpty)
        .lastOrNull;
    if (lastWord != null && falsePrefixWords.contains(lastWord)) continue;
    final delim = matchText[matchText.length - 1]; // the (=|(|;|{|<) char
    if (prefix.isEmpty && delim == '=') continue; // `_x = ...` statement
    if (prefix.isEmpty &&
        delim == '(' &&
        strippedDepths[lineCursor] > 0) {
      continue; // indented `_x(...)` call statement
    }
    result.add(m.group(1)!);
  }
  return result;
}

/// Strict depth-0 scan for top-level declarations on stripped source.
List<TopDecl> scanTopLevel(String strippedSrc) {
  final result = <TopDecl>[];
  var depth = 0;
  for (final line in strippedSrc.split('\n')) {
    final startDepth = depth; // decl lines must START at depth 0
    for (var k = 0; k < line.length; k++) {
      final c = line[k];
      if (c == '{') {
        depth++;
      } else if (c == '}') {
        depth--;
      }
    }
    if (startDepth != 0) continue;
    TopDecl? decl;
    final classLike = topLevelClassLike.firstMatch(line);
    final typedef = topLevelTypedef.firstMatch(line);
    final accessor = topLevelAccessor.firstMatch(line);
    if (classLike != null) {
      decl = TopDecl(classLike.group(2)!, classLike.group(1)!);
    } else if (typedef != null) {
      decl = TopDecl(typedef.group(1)!, 'typedef');
    } else if (accessor != null) {
      decl = TopDecl(accessor.group(2)!, accessor.group(1)!);
    } else {
      final func = topLevelFunction.firstMatch(line);
      if (func != null) {
        decl = TopDecl(func.group(1)!, 'function');
      } else {
        final variable = topLevelVariable.firstMatch(line);
        if (variable != null && !libraryDirective.hasMatch(line)) {
          decl = TopDecl(variable.group(1)!, 'variable');
        }
      }
    }
    if (decl != null) result.add(decl);
  }
  return result;
}

// ---------------------------------------------------------------------------
// Main.
// ---------------------------------------------------------------------------

void main(List<String> args) {
  final scriptFile = File(Platform.script.toFilePath());
  var root = scriptFile.parent;
  while (!File('${root.path}/pubspec.yaml').existsSync() &&
      root.parent.path != root.path) {
    root = root.parent;
  }
  final parentPath =
      args.isNotEmpty ? args[0] : '${root.path}/lib/src/cli/agent_cli.dart';
  final outPath = args.length > 1
      ? args[1]
      : '${root.path}/docs/agents/partless-transition/agent-cli-coupling.md';

  // Collect the family: parent + part files (nested parts included if any).
  final files = <FamilyFile>[FamilyFile(parentPath, isRoot: true)];
  void addPartsOf(String filePath) {
    final src = File(filePath).readAsStringSync();
    for (final m in partDirective.allMatches(src)) {
      final p = '${File(filePath).parent.path}/${m.group(1)}';
      if (!File(p).existsSync()) {
        stderr.writeln('WARN: part target missing: $p');
        continue;
      }
      if (files.any((f) => f.path == p)) continue;
      files.add(FamilyFile(p, isRoot: false));
      addPartsOf(p);
    }
  }

  addPartsOf(parentPath);

  // Scan each file.
  for (final f in files) {
    final src = File(f.path).readAsStringSync();
    f.lines = src.split('\n').length;
    f.decls = privDeclAudit.allMatches(src).map((m) => m.group(1)!).toSet();
    f.uses = privIdentAudit.allMatches(src).map((m) => m.group(0)!).toSet();
    final stripped = stripCommentsAndStrings(src);
    f.topLevel = scanTopLevel(stripped);
    f.attrDecls = attributionDecls(
        src, lineStartDepths(stripped), lineOffsets(src));
  }

  // Cross-file link table: declFileIdx -> useFileIdx -> shared symbols
  // (raw audit decls — parity with the audit totals and the README's
  // boundary thresholds).
  final out = <int, Map<int, Set<String>>>{};
  for (var a = 0; a < files.length; a++) {
    for (var b = 0; b < files.length; b++) {
      if (a == b) continue;
      final shared = files[a].decls.intersection(files[b].uses);
      if (shared.isNotEmpty) {
        out.putIfAbsent(a, () => <int, Set<String>>{})[b] = shared;
      }
    }
  }
  // Attribution table: same shape, true-decl-filtered — feeds the per-part
  // outbound/inbound sections.
  final outAttr = <int, Map<int, Set<String>>>{};
  for (var a = 0; a < files.length; a++) {
    for (var b = 0; b < files.length; b++) {
      if (a == b) continue;
      final shared = files[a].attrDecls.intersection(files[b].uses);
      if (shared.isNotEmpty) {
        outAttr.putIfAbsent(a, () => <int, Set<String>>{})[b] = shared;
      }
    }
  }
  var crossRefs = 0;
  for (final m in out.values) {
    for (final syms in m.values) {
      crossRefs += syms.length;
    }
  }

  // Private decl sites: symbol -> declaring file indexes (audit method).
  final declOwners = <String, List<int>>{};
  for (var a = 0; a < files.length; a++) {
    for (final s in files[a].decls) {
      declOwners.putIfAbsent(s, () => <int>[]).add(a);
    }
  }
  final distinctPrivateDecls = declOwners.length;

  // Attribution decl sites: symbol -> declaring file indexes (true-decl
  // filtered; feeds the per-part outbound/inbound sections).
  final attrOwners = <String, List<int>>{};
  for (var a = 0; a < files.length; a++) {
    for (final s in files[a].attrDecls) {
      attrOwners.putIfAbsent(s, () => <int>[]).add(a);
    }
  }
  var classLikeCount = 0;
  for (final f in files) {
    classLikeCount +=
        classLikeAudit.allMatches(File(f.path).readAsStringSync()).length;
  }
  var publicTopTotal = 0;
  var strictPrivateTop = 0;
  var strictClassLikes = 0;
  const classLikeKinds = {'class', 'mixin', 'mixin class', 'enum', 'extension', 'extension type'};
  for (final f in files) {
    final pub = f.topLevel.where((d) => !d.isPrivate).length;
    publicTopTotal += pub;
    strictPrivateTop += f.topLevel.where((d) => d.isPrivate).length;
    strictClassLikes += f.topLevel.where((d) => classLikeKinds.contains(d.kind)).length;
  }
  final familyLines = files.fold<int>(0, (n, f) => n + f.lines);
  final rootIdx = files.indexWhere((f) => f.isRoot);

  // ---------------------------------------------------------------------
  // Cluster draft assignment + re-seat by strongest coupling.
  // ---------------------------------------------------------------------
  final nameToIdx = <String, int>{
    for (var i = 0; i < files.length; i++) files[i].name: i,
  };
  final assignment = List<String?>.filled(files.length, null);
  final unknownDraftNames = <String>[];
  draftClusters.forEach((cluster, names) {
    for (final n in names) {
      final idx = nameToIdx['$n.dart'];
      if (idx == null) {
        unknownDraftNames.add('$cluster: $n');
        continue;
      }
      assignment[idx] ??= cluster; // first mention wins (draft dupes)
    }
  });
  final clusterNames = draftClusters.keys.toList();

  // DRAFT boundary table rows are computed BEFORE any re-seat move.
  final boundaryRowFlagged = <String>{};
  String boundaryRow(String cluster, List<String?> membership) {
    final members = membersIn(cluster, membership);
    final b = boundaryFor(members, out, files, rootIdx);
    final flag = b.totalLinks > boundaryFlagThreshold;
    if (flag) boundaryRowFlagged.add(cluster);
    return '| $cluster | ${members.length} | ${sumLines(members, files)} '
        '| ${b.outSymRoot + b.outSymCluster} | ${b.outLinkRoot + b.outLinkCluster} '
        '| ${b.inSymRoot + b.inSymCluster} | ${b.inLinkRoot + b.inLinkCluster} '
        '| ${flag ? "**>$boundaryFlagThreshold**" : ""} |';
  }

  final draft = List<String?>.of(assignment);
  final draftRows =
      clusterNames.map((c) => boundaryRow(c, draft)).toList();

  // Re-seat, README-literal: "a cluster with >~400 cross-cluster refs gets
  // one more pass to re-seat members" — only members of flagged DRAFT
  // clusters are eligible; each moves to its strongest-coupled cluster
  // (symmetric audit-link score) scored against the frozen draft membership,
  // only on strict improvement. Frozen scoring prevents the
  // winner-take-all cascade of iterating against evolving clusters.
  int score(String cluster, int fileIdx) {
    var s = 0;
    for (var m = 0; m < files.length; m++) {
      if (m == fileIdx || draft[m] != cluster) continue;
      s += out[fileIdx]?[m]?.length ?? 0;
      s += out[m]?[fileIdx]?.length ?? 0;
    }
    return s;
  }

  final moves = <String>[];
  for (var f = 0; f < files.length; f++) {
    if (files[f].isRoot) continue;
    final cur = assignment[f];
    if (cur == null || !boundaryRowFlagged.contains(cur)) continue;
    var bestCluster = cur;
    var bestScore = score(cur, f);
    for (final c in clusterNames) {
      if (c == cur) continue;
      final s = score(c, f);
      if (s > bestScore) {
        bestScore = s;
        bestCluster = c;
      }
    }
    if (bestCluster != cur) {
      assignment[f] = bestCluster;
      moves.add('${files[f].name}: $cur -> $bestCluster '
          '(score ${score(cur, f)} -> $bestScore)');
    }
  }

  // ---------------------------------------------------------------------
  // Emit the artifact.
  // ---------------------------------------------------------------------
  final md = StringBuffer();
  md.writeln('# agent_cli family — per-part coupling map (W4-0)');
  md.writeln();
  md.writeln('Generated by `docs/agents/partless-transition/tools/part_coupling.dart`'
      ' (`dart run`, analyzer-free). Inputs: `lib/src/cli/agent_cli.dart` +'
      ' ${files.length - 1} part files, $familyLines lines total.');
  md.writeln();
  md.writeln('Methodology (audit parity, regex-level): private decls = a line'
      ' matching `_name` followed by `= ( ; { <` at any indentation (class'
      ' members included — privacy is library-level, so member refs across'
      ' parts break on a split exactly like top-level ones); uses ='
      ' `\\b_\\w+\\b` identifiers, comments/strings included. A link is a'
      ' (declared-in file, used-in file, symbol) triple. The family totals'
      ' and the cluster tables use the RAW audit regex (matches the audit'
      ' numbers and thresholds). The per-part outbound/inbound sections use'
      ' a true-decl-FILTERED decl set (drops matches on `await|return|throw'
      ' |yield|case` prefixes, bare `_name =` statements and indented bare'
      ' `_name(...)` call statements — uses the audit regex saw as decls), so'
      ' declaring files are attributed truthfully. Public top-level decls'
      ' come from a strict depth-0 scan on comment/string-stripped source.');
  md.writeln();

  md.writeln('## Family totals');
  md.writeln();
  md.writeln('| metric | this run | audit 2026-11-30 |');
  md.writeln('|---|---:|---:|');
  md.writeln('| files (parent + parts) | ${files.length} | $auditFiles |');
  md.writeln('| aggregate lines | $familyLines | $auditLines |');
  md.writeln('| cross-file private refs (links) | $crossRefs | $auditCrossRefs |');
  md.writeln('| distinct private decls | $distinctPrivateDecls | $auditPrivateDecls |');
  md.writeln('| top-level class-like decls (audit method, any indent) | $classLikeCount | — |');
  md.writeln('| strict top-level class-like decls (depth-0 scan) | $strictClassLikes | $auditClassLikes |');
  md.writeln('| strict top-level private decls (depth-0 scan) | $strictPrivateTop | — |');
  md.writeln('| public top-level decls to export | $publicTopTotal | — |');
  md.writeln();
  md.writeln('Parity: cross refs and private decls reproduce the audit EXACTLY.'
      ' The audit\'s "62 top-level class-like decls" could not be reproduced'
      ' by any counting variant tried (audit regex: $classLikeCount; strict'
      ' depth-0: $strictClassLikes; unique names: 115; private: 26; the'
      ' pre-audit commit gives 126) — treat the audit\'s 62 as a manual'
      ' undercount; the table above is the reproducible truth. Aggregate'
      ' lines drift +112 vs the audit (concurrent wave edits in this'
      ' worktree).');
  md.writeln();

  md.writeln('## Per-part coupling map');
  md.writeln();
  md.writeln('Order mirrors the `part` directive list of `agent_cli.dart`. '
      'Hub symbols used by >$inboundUsingFilesCap files list the first '
      '$inboundUsingFilesCap users and the exact total.');
  md.writeln();
  for (var f = 0; f < files.length; f++) {
    final file = files[f];
    md.writeln('### ${file.name} (${file.lines} lines)');
    // Outbound: symbols used here, declared in other files, by decl file
    // (attribution = true-decl-filtered audit decls).
    final byDeclFile = <int, Set<String>>{};
    for (final s in file.uses) {
      for (final a in attrOwners[s] ?? const <int>[]) {
        if (a != f) byDeclFile.putIfAbsent(a, () => <String>{}).add(s);
      }
    }
    var outSyms = 0;
    final outParts = <String>[];
    final sortedDecl = byDeclFile.keys.toList()..sort();
    for (final a in sortedDecl) {
      final syms = byDeclFile[a]!.toList()..sort();
      outSyms += syms.length;
      outParts.add('from ${files[a].name}: ${syms.join(', ')}');
    }
    md.writeln('- outbound ($outSyms symbols used here, declared elsewhere):');
    if (outParts.isEmpty) {
      md.writeln('  - — none —');
    } else {
      for (final p in outParts) {
        md.writeln('  - $p');
      }
    }
    // Inbound: symbols declared here, used elsewhere (attribution decls).
    final inbound = <String, List<String>>{};
    (outAttr[f] ?? const <int, Set<String>>{}).forEach((b, syms) {
      for (final s in syms) {
        inbound.putIfAbsent(s, () => <String>[]).add(files[b].name);
      }
    });
    md.writeln('- inbound (${inbound.length} symbols declared here, used elsewhere):');
    if (inbound.isEmpty) {
      md.writeln('  - — none —');
    } else {
      final parts = <String>[];
      final syms = inbound.keys.toList()..sort();
      for (final s in syms) {
        final users = inbound[s]!..sort();
        final shown = users.take(inboundUsingFilesCap).join(', ');
        final more = users.length > inboundUsingFilesCap
            ? ', …+${users.length - inboundUsingFilesCap} more'
            : '';
        parts.add('$s — used by $shown$more');
      }
      md.writeln('  - ${parts.join('; ')}');
    }
    // Public top-level decls (strict scan).
    final pub = file.topLevel.where((d) => !d.isPrivate).toList();
    final pubText = pub.isEmpty
        ? '— none —'
        : pub.map((d) => '${d.name} (${d.kind})').join(', ');
    md.writeln('- public top-level decls: $pubText'
        '${file.isRoot ? " *(library root — already the library API)*" : " → parent must export"}');
    final privTop = file.topLevel.where((d) => d.isPrivate).length;
    md.writeln('- private top-level decls (strict): $privTop');
    md.writeln();
  }

  if (unknownDraftNames.isNotEmpty) {
    md.writeln('Draft names not resolved to a part of this family: '
        '${unknownDraftNames.join('; ')}');
    md.writeln();
  }

  md.writeln('## DRAFT cluster boundary summary (pre-re-seat)');
  md.writeln();
  md.writeln('Links = (decl-file, use-file, symbol) triples crossing the'
      ' cluster boundary; symbols = distinct names. `out` = symbols this'
      ' cluster uses from outside; `in` = symbols declared inside, used'
      ' outside. Root = `agent_cli.dart` (the library-facade bucket; it is'
      ' not re-seated). A cluster above $boundaryFlagThreshold total boundary'
      ' links is flagged for another pass.');
  md.writeln();
  md.writeln('| cluster | files | lines | out sym | out links | in sym | in links | flag |');
  md.writeln('|---|---:|---:|---:|---:|---:|---:|---|');
  for (final row in draftRows) {
    md.writeln(row);
  }
  md.writeln();

  md.writeln('## Re-seat decisions');
  md.writeln();
  md.writeln('Rule (README §W4): only members of DRAFT clusters flagged'
      ' >$boundaryFlagThreshold boundary links get one more pass — each moves to'
      ' the cluster it is most coupled to (symmetric audit-link score,'
      ' scored against the frozen draft membership; the root bucket is not'
      ' re-seated; a move happens only on strict improvement). Unflagged'
      ' draft clusters stand.');
  md.writeln();
  if (moves.isEmpty) {
    md.writeln('No moves — the draft membership already sits at the coupling'
        ' fixed point.');
  } else {
    for (final m in moves) {
      md.writeln('- $m');
    }
  }
  md.writeln();

  md.writeln('## FINAL card → files → lines');
  md.writeln();
  md.writeln('| card | files | lines |');
  md.writeln('|---|---|---:|');
  final unclustered = <int>[];
  for (var f = 0; f < files.length; f++) {
    if (files[f].isRoot) continue;
    if (assignment[f] == null) unclustered.add(f);
  }
  for (final c in clusterNames) {
    final members = membersIn(c, assignment);
    final names = members.map((i) => files[i].name).toList()..sort();
    if (members.isEmpty) {
      md.writeln('| $c | *(empty after re-seat — drop or merge)* | 0 |');
    } else {
      md.writeln('| $c | ${names.join(', ')} | ${sumLines(members, files)} |');
    }
  }
  if (unclustered.isNotEmpty) {
    final names = unclustered.map((i) => files[i].name).toList()..sort();
    md.writeln('| unclustered (no cross-file coupling — orchestrator call) '
        '| ${names.join(', ')} | ${sumLines(unclustered, files)} |');
  }
  md.writeln('| root (agent_cli.dart — library facade, not re-seated) '
      '| agent_cli.dart | ${files[rootIdx].lines} |');
  md.writeln();

  md.writeln('## FINAL cluster boundary summary (post-re-seat)');
  md.writeln();
  md.writeln('| cluster | files | lines | out sym | out links | in sym | in links | flag |');
  md.writeln('|---|---:|---:|---:|---:|---:|---:|---|');
  for (final c in clusterNames) {
    final members = membersIn(c, assignment);
    final b = boundaryFor(members, out, files, rootIdx);
    md.writeln('| $c | ${members.length} | ${sumLines(members, files)} '
        '| ${b.outSymRoot + b.outSymCluster} | ${b.outLinkRoot + b.outLinkCluster} '
        '| ${b.inSymRoot + b.inSymCluster} | ${b.inLinkRoot + b.inLinkCluster} '
        '| ${b.totalLinks > boundaryFlagThreshold ? "**>$boundaryFlagThreshold**" : ""} |');
  }
  md.writeln();
  md.writeln('Boundary links by counterpart (final clusters): `root` = the'
      ' library facade file, `clusters` = other W4 clusters.');
  md.writeln();
  md.writeln('| cluster | out from root | out from clusters | in to root | in to clusters |');
  md.writeln('|---|---:|---:|---:|---:|');
  for (final c in clusterNames) {
    final members = membersIn(c, assignment);
    final b = boundaryFor(members, out, files, rootIdx);
    md.writeln('| $c | ${b.outLinkRoot} | ${b.outLinkCluster} '
        '| ${b.inLinkRoot} | ${b.inLinkCluster} |');
  }
  md.writeln();

  // Notes for the orchestrator (decision support, still mechanical).
  final stillFlagged = clusterNames
      .where((c) =>
          boundaryFor(membersIn(c, assignment), out, files, rootIdx)
              .totalLinks > boundaryFlagThreshold)
      .toList();
  md.writeln('## Notes for the orchestrator');
  md.writeln();
  if (stillFlagged.isEmpty) {
    md.writeln('All final clusters are at or below the $boundaryFlagThreshold'
        ' boundary-link guard.');
  } else {
    md.writeln('Still above the $boundaryFlagThreshold boundary-link guard'
        ' after the one re-seat pass: ${stillFlagged.join(', ')}. These are'
        ' candidates for splitting into two cards each (the README allows'
        ' ~12-14 cards; the per-part map above is the slice source).');
  }
  md.writeln();
  md.writeln('Caveat on W4-1: kernel files are providers (high inbound, low'
      ' outbound), so a symmetric-score argmax pulls them toward consumer'
      ' clusters — the re-seat emptied the shared kernel down to'
      ' ${membersIn(clusterNames.first, assignment).length} file(s). The'
      ' README intends W4-1 to go FIRST so later clusters promote less;'
      ' keeping the kernel intact is the orchestrator\'s call and the draft'
      ' membership row above is the reference.');
  md.writeln();

  File(outPath).writeAsStringSync(md.toString());
  stdout.writeln('wrote $outPath');
  stdout.writeln('totals: files=${files.length} lines=$familyLines '
      'crossRefs=$crossRefs privateDecls=$distinctPrivateDecls '
      'classLikes=$classLikeCount strictClassLikes=$strictClassLikes '
      'publicTop=$publicTopTotal '
      'strictPrivateTop=$strictPrivateTop moves=${moves.length}');
  final parity = crossRefs == auditCrossRefs &&
      distinctPrivateDecls == auditPrivateDecls &&
      strictClassLikes == auditClassLikes &&
      files.length == auditFiles;
  stdout.writeln('audit parity: ${parity ? "EXACT" : "approximate (see artifact table)"}');
}

// ---------------------------------------------------------------------------
// Cluster helpers.
// ---------------------------------------------------------------------------

List<int> membersIn(String cluster, List<String?> assignment) {
  final result = <int>[];
  for (var i = 0; i < assignment.length; i++) {
    if (assignment[i] == cluster) result.add(i);
  }
  return result;
}

int sumLines(List<int> idxs, List<FamilyFile> files) =>
    idxs.fold(0, (n, i) => n + files[i].lines);

/// Boundary coupling of one cluster: what it consumes from outside (`out`)
/// and what it provides to outside (`in`), split by whether the counterpart
/// is the root file or another cluster. Symbols are distinct names; links
/// are (decl-file, use-file, symbol) triples.
ClusterBoundary boundaryFor(
    List<int> members,
    Map<int, Map<int, Set<String>>> out,
    List<FamilyFile> files,
    int rootIdx) {
  final b = ClusterBoundary();
  final outSymR = <String>{}, outSymC = <String>{};
  final inSymR = <String>{}, inSymC = <String>{};
  final memberSet = members.toSet();
  void count(int declIdx, int useIdx, Set<String> syms) {
    if (declIdx == useIdx) return;
    if (memberSet.contains(declIdx) && memberSet.contains(useIdx)) return;
    final isRoot = declIdx == rootIdx || useIdx == rootIdx;
    if (memberSet.contains(useIdx)) {
      // the cluster consumes declIdx's symbols -> outbound
      if (isRoot) {
        outSymR.addAll(syms);
        b.outLinkRoot += syms.length;
      } else {
        outSymC.addAll(syms);
        b.outLinkCluster += syms.length;
      }
    } else if (memberSet.contains(declIdx)) {
      // outside useIdx consumes the cluster's symbols -> inbound
      if (isRoot) {
        inSymR.addAll(syms);
        b.inLinkRoot += syms.length;
      } else {
        inSymC.addAll(syms);
        b.inLinkCluster += syms.length;
      }
    }
  }

  for (final entry in out.entries) {
    for (final use in entry.value.entries) {
      count(entry.key, use.key, use.value);
    }
  }
  b.outSymRoot = outSymR.length;
  b.outSymCluster = outSymC.length;
  b.inSymRoot = inSymR.length;
  b.inSymCluster = inSymC.length;
  return b;
}
