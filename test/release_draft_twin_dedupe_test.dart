// gh-2372 — twin-draft race reproduction + self-dedupe contract.
//
// Root cause (outputs/rca.md): inside ONE build-macos.yml run the sibling
// jobs (build-macos-cli-arm64/x64 + build-extension) race
// release_lazy_draft.sh / release_attach_or_create.sh for the same tag.
// When their view→create calls interleave inside the race window (same
// second in production), BOTH `gh release create --draft` calls SUCCEED —
// GitHub does not enforce one release per tag for drafts — and two twin
// drafts are born. The tag train publishes exactly one; the twin rots
// 24h+ until the daily sweeper deletes it and re-files the recurring
// "[daily-publish] stale release drafts swept" issue (v1.0.760 swept by
// gh-2372; v1.0.763's live twin 454339915 carried ZERO assets).
//
// No existing guard covers the shape: every creating job SUCCEEDED (the
// failure-path guards never fire) and release_draft_dedupe.sh matches
// only twins stamped with the TRAIN's run id — child-run twins are
// invisible to it. The fix: after a successful draft create the creator
// self-deletes its OWN just-created draft when an OLDER pipeline-created
// release for the same tag exists (deterministic winner: lowest id =
// first created keeps the tag; the loser attaches into the winner by
// tag — the gh-1801 tolerance contract, now actually true).
//
// Fixture style follows release_mint_test_support.dart: bare origin +
// work clone (tag seeded so no mint path), a stateful `gh` stub serving
// the release roster, and a pass-through git shim.
import 'dart:convert';
import 'dart:io';

import 'package:test/test.dart';

final _fixtureRoot = Directory.systemTemp.createTempSync('release-twin-');

String _resolveRealGit() {
  for (final dir in (Platform.environment['PATH'] ?? '').split(':')) {
    if (dir.isEmpty) continue;
    final cand = '$dir/git';
    if (!File(cand).existsSync()) continue;
    final resolved = File(cand).resolveSymbolicLinksSync();
    if (resolved.endsWith('git-push-guard.sh')) continue;
    return resolved;
  }
  return '/usr/bin/git';
}

/// A release object for the stub roster.
Map<String, Object> release(
  int id, {
  required String tag,
  required bool draft,
  String? marker,
  String authorLogin = 'IstiN',
  String authorType = 'User',
}) => {
  'id': id,
  'tag_name': tag,
  'draft': draft,
  'created_at': '2026-11-21T05:29:27Z',
  'author': {'login': authorLogin, 'type': authorType},
  'body':
      'Release $tag\n'
      '${marker == null ? '' : '<!-- release-draft-owner: $marker -->'}',
};

class TwinRun {
  TwinRun(this.exitCode, this.output, this.log);
  final int exitCode;
  final String output;
  final List<String> log;
}

/// Runs [script] over the twin fixture: bare origin + clone with [tag]
/// seeded (ls-remote rc 0 — the mint path is skipped), a `gh` stub whose
/// view always MISSES (the race window: the sibling's draft is not
/// visible yet) and whose create SUCCEEDS, with the post-create roster
/// served from releases.json.
TwinRun runTwinFixture(
  String script, {
  required List<String> args,
  required String name,
  required String tag,
  required List<Map<String, Object>> roster,
  String githubRunId = '222',
  String githubJob = 'build-macos-cli-arm64',
  String? identity = 'run/222/job/build-macos-cli-arm64',
  bool deleteFails = false,
  List<String> viewSeq = const [],
  String? winnerBody,
  String? releaseState,
  List<String> resolvedAssets = const [],
  // gh-2746: `gh release create` fails (HTTP 500) — the landed-500 ghost
  // shape: the create fails but the draft lands server-side invisible.
  bool createFails = false,
  // gh-2746: roster snapshots for the LISTING calls (`gh api
  // .../releases`), popped per call before releases.json serves. Models
  // the stale post-create index: sample 1 can miss the same-second
  // drafts that sample 2 (the settled roster = releases.json) reveals.
  List<List<Map<String, Object>>> rosterSeq = const [],
  // Extra env for the script under test (e.g. the gh-2746 sampling
  // knobs) — merged last, so these win over the fixed hermetic set.
  Map<String, String> env = const {},
}) {
  final dir = Directory(
    '${_fixtureRoot.path}/twin-$name-${DateTime.now().microsecondsSinceEpoch}',
  )..createSync(recursive: true);
  final bin = Directory('${dir.path}/bin')..createSync(recursive: true);
  final realGit = _resolveRealGit();

  File('${dir.path}/releases.json').writeAsStringSync(_rosterJson(roster));
  if (deleteFails) File('${dir.path}/delete-fails').writeAsStringSync('x');
  if (createFails) {
    File('${dir.path}/create-fails').writeAsStringSync('x');
  }
  if (rosterSeq.isNotEmpty) {
    final seq = Directory('${dir.path}/roster-seq')
      ..createSync(recursive: true);
    for (var i = 0; i < rosterSeq.length; i++) {
      File(
        '${seq.path}/${i + 1}.json',
      ).writeAsStringSync(_rosterJson(rosterSeq[i]));
    }
  }
  // Post-create view world (gh-2372 rework): the scripted plain-view
  // sequence models the race window (missing = the pre-create view, the
  // sibling's object is not visible yet) and the structured answers model
  // the release the tag resolves to AFTER the create + dedupe (the
  // election winner — body/state/assets the fall-through attach reads).
  if (viewSeq.isNotEmpty) {
    File(
      '${dir.path}/view-seq.txt',
    ).writeAsStringSync(viewSeq.map((w) => '$w\n').join());
  }
  if (winnerBody != null) {
    File('${dir.path}/release-body.txt').writeAsStringSync(winnerBody);
  }
  if (releaseState != null) {
    File('${dir.path}/release-state.txt').writeAsStringSync(releaseState);
  }
  if (resolvedAssets.isNotEmpty) {
    File(
      '${dir.path}/asset-names.txt',
    ).writeAsStringSync(resolvedAssets.map((a) => '$a\n').join());
  }

  File('${bin.path}/gh').writeAsStringSync(r'''
#!/usr/bin/env bash
echo "$*" >> "$GH_LOG_FILE"
if [ "$1" = "release" ] && [ "$2" = "view" ]; then
  # Scripted plain-view sequence (one word per call, popped off the top):
  # "missing" models the race window (the pre-create view), "exists" a
  # resolving release. An exhausted/absent sequence falls through to the
  # structured answers below — the post-create attach flow asks
  # body / isDraft+assets / assets about the release the tag resolves to.
  if [ -s "$GH_STUB_DIR/view-seq.txt" ]; then
    w=$(head -1 "$GH_STUB_DIR/view-seq.txt")
    sed -i.bak '1d' "$GH_STUB_DIR/view-seq.txt" && rm -f "$GH_STUB_DIR/view-seq.txt.bak"
    [ "$w" = "exists" ] && exit 0
    echo "release not found (stub: race window — the sibling's draft is not visible)" >&2
    exit 1
  fi
  case " $*" in
    *--json\ body*)
      if [ -s "$GH_STUB_DIR/release-body.txt" ]; then
        cat "$GH_STUB_DIR/release-body.txt"
      else
        echo ""
      fi
      ;;
    *--json\ isDraft,assets*)
      st="true"
      [ -s "$GH_STUB_DIR/release-state.txt" ] && st="$(cat "$GH_STUB_DIR/release-state.txt")"
      objs=""
      if [ -s "$GH_STUB_DIR/asset-names.txt" ]; then
        while IFS= read -r n; do
          [ -n "$n" ] && objs="$objs{\"name\":\"$n\"},"
        done < "$GH_STUB_DIR/asset-names.txt"
      fi
      objs="${objs%,}"
      printf '{"isDraft":%s,"assets":[%s]}\n' "$st" "$objs"
      ;;
    *--json\ assets*) cat "$GH_STUB_DIR/asset-names.txt" 2>/dev/null || echo "" ;;
    *)
      if [ -s "$GH_STUB_DIR/release-state.txt" ]; then exit 0; fi
      echo "release not found (stub: race window — the sibling's draft is not visible)" >&2
      exit 1
      ;;
  esac
  exit 0
fi
if [ "$1" = "release" ] && [ "$2" = "create" ]; then
  if [ -s "$GH_STUB_DIR/create-fails" ]; then
    # gh-2746: the landed-500 shape — the API errors but the draft may
    # still land server-side (invisible to the views until it settles).
    echo "gh: HTTP 500 (stub: create server error)" >&2
    exit 1
  fi
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--notes-file" ] && [ -f "$a" ]; then
      cp "$a" "$GH_STUB_DIR/notes-capture.md" 2>/dev/null || true
    fi
    prev="$a"
  done
  exit 0
fi
if [ "$1" = "api" ] && [ "$2" = "-X" ] && [ "$3" = "DELETE" ]; then
  if [ -f "$GH_STUB_DIR/delete-fails" ]; then
    echo "gh: HTTP 502 (stub: delete blip)" >&2
    exit 1
  fi
  exit 0
fi
if [ "$1" = "api" ]; then
  case "$*" in
    *repos/OWNER/REPO/releases*)
      # gh-2746: sequenced roster snapshots — one file per listing call,
      # popped in order; exhausted/absent falls back to releases.json
      # (the settled roster).
      seq_first=$(ls "$GH_STUB_DIR"/roster-seq/*.json 2>/dev/null | sort | head -1)
      if [ -n "$seq_first" ]; then
        cat "$seq_first"
        rm -f "$seq_first"
      else
        cat "$GH_STUB_DIR/releases.json"
      fi
      ;;
    *) : ;;
  esac
  exit 0
fi
exit 0
''');
  Process.runSync('chmod', ['+x', '${bin.path}/gh']);

  final origin = '${dir.path}/origin.git';
  final work = '${dir.path}/work';
  void git(List<String> gitArgs, {String? cwd}) {
    final r = Process.runSync(realGit, gitArgs, workingDirectory: cwd ?? work);
    expect(r.exitCode, 0, reason: 'fixture git $gitArgs failed: ${r.stderr}');
  }

  git(['init', '-q', '--bare', '-b', 'main', origin], cwd: dir.path);
  git(['clone', '-q', origin, work], cwd: dir.path);
  git(['config', 'user.email', 't@t']);
  git(['config', 'user.name', 't']);
  File('$work/README.md').writeAsStringSync('seed\n');
  git(['add', '-A']);
  git(['commit', '-q', '-m', 'seed']);
  git(['push', '-q', 'origin', 'main']);
  git(['tag', '-a', tag, '-m', tag]);
  git(['push', '-q', 'origin', 'refs/tags/$tag']);
  // An attach-path asset (the zero-asset refusal demands at least one).
  File('$work/fa-fake.tar.gz').writeAsStringSync('fake\n');

  File('${bin.path}/git').writeAsStringSync(
    '#!/usr/bin/env bash\n'
    'echo "\$*" >> "\${FA_TWIN_GIT_LOG:-/dev/null}"\n'
    'exec "\$FA_REAL_GIT" "\$@"\n',
  );
  Process.runSync('chmod', ['+x', '${bin.path}/git']);

  File('${dir.path}/gh.log').writeAsStringSync('');
  // gh-2372 fixtures pass an explicit leg-suffixed identity; null falls
  // back to the script's own run/job default (mirrors production).
  final draftIdentity = identity ?? 'run/$githubRunId/job/$githubJob';
  final scriptEnv = <String, String>{
    'PATH': '${bin.path}:${Platform.environment['PATH']!}',
    'HOME': dir.path,
    'GITHUB_REPOSITORY': 'OWNER/REPO',
    'GITHUB_RUN_ID': githubRunId,
    'GITHUB_JOB': githubJob,
    'GH_LOG_FILE': '${dir.path}/gh.log',
    'GH_STUB_DIR': dir.path,
    'FA_REAL_GIT': realGit,
    'FA_TWIN_GIT_LOG': '${dir.path}/git.log',
    'RELEASE_DRAFT_IDENTITY': draftIdentity,
    // This session exports a real GH_TOKEN; keep fixtures hermetic.
    'GH_TOKEN': 'pat-token-for-test',
    ...env,
  };
  final scriptPath = File(script).absolute.path;
  final res = Process.runSync(
    'bash',
    [scriptPath, ...args],
    workingDirectory: work,
    environment: scriptEnv,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  final log = File('${dir.path}/gh.log').readAsLinesSync();
  return TwinRun(res.exitCode, '${res.stdout}${res.stderr}', log);
}

String _rosterJson(List<Map<String, Object>> roster) {
  final items = roster
      .map(
        (r) =>
            '{"id":${r['id']},"tag_name":"${r['tag_name']}","draft":${r['draft']}'
            ',"created_at":"${r['created_at']}","author":{"login":"${(r['author'] as Map)['login']}","type":"${(r['author'] as Map)['type']}"}'
            ',"body":${jsonBody(r['body'] as String)}}',
      )
      .join(',');
  return '[$items]';
}

/// Minimal JSON string encoder for the fixed bodies the fixture writes.
String jsonBody(String s) =>
    '"${s.replaceAll(r'\', r'\\').replaceAll('"', r'\"').replaceAll('\n', r'\n')}"';

void main() {
  const tag = 'v1.2.3';
  const mine = 'run/222/job/build-macos-cli-arm64';
  const winnerMarker = 'run/77/job/build-extension';

  test(
    'gh-2372: the lazy-draft LOSER self-deletes its own twin when an older pipeline draft owns the tag',
    () {
      final r = runTwinFixture(
        'scripts/release_lazy_draft.sh',
        args: const [tag],
        name: 'lazy-loser',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason: 'OUR twin (id 1001, our exact marker) is deleted by id',
      );
      expect(
        r.log.join('\n'),
        isNot(contains('releases/500')),
        reason: 'the older winner draft (id 500) is never touched',
      );
      expect(
        r.output,
        contains('✅ lazy draft ready'),
        reason:
            'the tolerant contract holds — the caller attaches into the winner',
      );
    },
  );

  test(
    'gh-2372: the WINNER (no older pipeline release on the tag) keeps its draft',
    () {
      final r = runTwinFixture(
        'scripts/release_lazy_draft.sh',
        args: const [tag],
        name: 'lazy-winner',
        tag: tag,
        roster: [release(1001, tag: tag, draft: true, marker: mine)],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.where((l) => l.contains('-X DELETE')),
        isEmpty,
        reason: 'no twin — nothing may be deleted',
      );
    },
  );

  test(
    'gh-2372: an older HUMAN (unmarked) draft never triggers a self-delete and is never touched (E1)',
    () {
      final r = runTwinFixture(
        'scripts/release_lazy_draft.sh',
        args: const [tag],
        name: 'lazy-human',
        tag: tag,
        roster: [
          release(900, tag: tag, draft: true, authorType: 'User'),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.where((l) => l.contains('-X DELETE')),
        isEmpty,
        reason:
            'human drafts never win the election (no marker) and the '
            'pipeline never deletes them — our draft stays',
      );
    },
  );

  test(
    'gh-2372: an older PUBLISHED release on the tag (the train flipped the sibling) wins — ours is deleted',
    () {
      final r = runTwinFixture(
        'scripts/release_lazy_draft.sh',
        args: const [tag],
        name: 'lazy-published',
        tag: tag,
        roster: [
          release(300, tag: tag, draft: false, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason:
            'a draft created after the tag is already published is a '
            'proven orphan — uploads resolve the published object',
      );
    },
  );

  test(
    'gh-2372: a twin-delete API blip stays best-effort — the create path stays green',
    () {
      final r = runTwinFixture(
        'scripts/release_lazy_draft.sh',
        args: const [tag],
        name: 'lazy-delete-blip',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        deleteFails: true,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.output, contains('::warning::'));
      expect(
        r.output,
        contains('✅ lazy draft ready'),
        reason:
            'a cleanup blip must never red a green leg (gh-1899 convention)',
      );
    },
  );

  test(
    'gh-2372 rework: the attach-path LOSER lands its assets on the winner IN THE SAME RUN — the self-delete must not bury the create-carried uploads',
    () {
      final r = runTwinFixture(
        'scripts/release_attach_or_create.sh',
        args: const [tag, 'fa-fake.tar.gz'],
        name: 'attach-loser-same-run',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        // The race window: the pre-create view misses (the sibling's
        // object is not visible yet), so the script takes the create path.
        viewSeq: const ['missing'],
        // After create + dedupe the tag resolves to the WINNER (sibling
        // draft, zero assets on it).
        winnerBody: 'Release $tag\n<!-- release-draft-owner: $winnerMarker -->',
        resolvedAssets: const [],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason: 'our twin is self-deleted — the election loser',
      );
      expect(
        r.log.join('\n'),
        contains('release upload $tag fa-fake.tar.gz'),
        reason:
            'the create carried the assets onto OUR twin — once the twin is '
            'self-deleted they exist on the winner only if this leg '
            're-attaches them in the SAME run (the gh-1801 tolerance '
            'contract docs/ci.md claims); before the rework they silently '
            'waited for a rerun-attach',
      );
      expect(r.output, contains('lost the twin election'));
      expect(
        r.output,
        isNot(contains('✅ created draft release $tag')),
        reason: 'our draft is gone — reporting a created draft would be a lie',
      );
    },
  );

  test(
    'gh-2372 rework: the attach-path WINNER (our draft survived the dedupe) keeps the create-carried assets — no double attach',
    () {
      final r = runTwinFixture(
        'scripts/release_attach_or_create.sh',
        args: const [tag, 'fa-fake.tar.gz'],
        name: 'attach-winner-keeps',
        tag: tag,
        roster: [release(1001, tag: tag, draft: true, marker: mine)],
        viewSeq: const ['missing'],
        // The tag resolves to OUR OWN draft (its body carries our marker).
        winnerBody: 'Release $tag\n<!-- release-draft-owner: $mine -->',
        resolvedAssets: const ['fa-fake.tar.gz'],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.log.where((l) => l.contains('-X DELETE')), isEmpty);
      expect(
        r.log.where((l) => l.contains('release upload')),
        isEmpty,
        reason:
            'the create already carried the assets onto our draft — the '
            'fall-through attach must not re-run for our own release '
            '(the happy path stays free of a full asset re-upload)',
      );
      expect(r.output, contains('✅ created draft release $tag'));
    },
  );

  test(
    'gh-2372: the dedupe script alone is a no-op when our draft is already gone',
    () {
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-noop',
        tag: tag,
        roster: [release(500, tag: tag, draft: true, marker: winnerMarker)],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.log.where((l) => l.contains('-X DELETE')), isEmpty);
    },
  );

  test(
    'gh-2372: a malformed RELEASE_DRAFT_IDENTITY fails loud — the marker could never be matched',
    () {
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-bad-identity',
        tag: tag,
        identity: 'run/222/job/has spaces',
        roster: [release(1001, tag: tag, draft: true, marker: mine)],
      );
      expect(r.exitCode, isNot(0), reason: r.output);
      expect(r.output, contains('::error::'));
    },
  );

  test(
    'gh-2372: both creator scripts invoke the twin dedupe right after their successful creates',
    () {
      final lazy = File('scripts/release_lazy_draft.sh').readAsStringSync();
      final attach = File(
        'scripts/release_attach_or_create.sh',
      ).readAsStringSync();
      final dedupe = File(
        'scripts/release_draft_twin_dedupe.sh',
      ).readAsStringSync();
      expect(dedupe, contains('release-draft-owner'));
      for (final entry in {'lazy': lazy, 'attach': attach}.entries) {
        final src = entry.value;
        final createIdx = src.indexOf('gh release create');
        final dedupeIdx = src.indexOf('release_draft_twin_dedupe.sh');
        expect(
          dedupeIdx,
          greaterThan(createIdx),
          reason:
              '${entry.key}: the self-dedupe must run after the create '
              '(a create that never happened has nothing of ours to clean)',
        );
        expect(
          src.indexOf('exit 0', dedupeIdx),
          greaterThan(dedupeIdx),
          reason: '${entry.key}: the dedupe runs before the create-path exit',
        );
      }
      // gh-2372 rework: the attach create CARRIED the assets — after the
      // dedupe self-deletes our lost twin, the SAME run must re-attach
      // them into the winner (the E3 upload_all block), not exit green
      // with the assets buried in the deleted draft. The E3 block's own
      // upload_all only covers a FAILED create — the fall-through must
      // live INSIDE the create-success branch (before the E3 comment).
      final attachAfterCreate = attach.substring(
        attach.indexOf('gh release create "\$tag"'),
      );
      final dedupeAt = attachAfterCreate.indexOf(
        'release_draft_twin_dedupe.sh',
      );
      final e3At = attachAfterCreate.indexOf('# E3 idempotency');
      expect(dedupeAt, greaterThan(-1));
      expect(e3At, greaterThan(dedupeAt));
      expect(
        attachAfterCreate.indexOf('upload_all', dedupeAt),
        inInclusiveRange(dedupeAt, e3At),
        reason:
            'attach: after the create-success dedupe the loser must fall '
            'through to upload_all — the assets it just uploaded die with '
            'the self-deleted twin otherwise (the E3 upload_all only '
            'covers a FAILED create)',
      );
    },
  );

  test(
    'gh-2432 rework: two OWN-MARKER twins with no external winner — the oldest own draft wins, the newer twin is deleted by id',
    () {
      // The landed-500 retry shape (review thread on #2434,
      // release_lazy_draft.sh:163): attempt 1 got HTTP 500 but LANDED
      // server-side (D1, our exact marker) and stayed invisible past the
      // retry boundary, so attempt 2's create succeeded and minted D2.
      // Nothing external precedes us, so the existing election (any
      // same-tag release with a lower id) cannot fire and BOTH drafts
      // survive — the tag resolves ambiguously for the attach gates and
      // the twin rots into the daily sweep. Elect the OLDEST own draft
      // (lowest id — first-created) and delete our newer twins by id:
      // both carry this job's exact marker, so the delete stays inside
      // the "a job only ever deletes drafts it just created" invariant.
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-own-twins-oldest-wins',
        tag: tag,
        roster: [
          release(100, tag: tag, draft: true, marker: mine),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
      );
      expect(r.exitCode, 0, reason: r.output);
      final deletes = r.log
          .where((l) => l.contains('-X DELETE repos/OWNER/REPO/releases/'))
          .toList();
      expect(
        deletes.join('\n'),
        contains('releases/1001'),
        reason: 'the newer same-marker twin (the retry mint) is deleted by id',
      );
      expect(deletes, hasLength(1), reason: r.log.join('\n'));
      expect(
        deletes.single.endsWith('/1001'),
        isTrue,
        reason:
            'the oldest own draft (id 100, first-created) is never '
            'touched — only the newer twin dies',
      );
    },
  );

  test(
    'gh-2432 rework: an own-twin delete API blip stays best-effort — the leg stays green, the sweeper is the backstop',
    () {
      // Same gh-1899 convention as the external-winner path: a failed
      // DELETE inside the own-twin election must never red a green
      // create path — both twins then survive for the daily sweeper,
      // and the warning says so.
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-own-twin-delete-blip',
        tag: tag,
        roster: [
          release(100, tag: tag, draft: true, marker: mine),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        deleteFails: true,
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.output, contains('::warning::'));
      expect(r.output, contains('kept the oldest own draft'));
    },
  );

  test(
    'gh-2432 rework: an external winner still deletes ALL own-marker drafts — the own-twin keep never overrides the external election',
    () {
      // The own-twin election must live INSIDE the no-external-winner
      // path: when an older published/pipeline release owns the tag, the
      // existing contract (delete every draft carrying our exact
      // marker) holds unchanged.
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-external-wins-over-own-twins',
        tag: tag,
        roster: [
          release(300, tag: tag, draft: false, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
          release(1002, tag: tag, draft: true, marker: mine),
        ],
      );
      expect(r.exitCode, 0, reason: r.output);
      final deletes = r.log
          .where((l) => l.contains('-X DELETE repos/OWNER/REPO/releases/'))
          .toList();
      expect(deletes, hasLength(2), reason: r.log.join('\n'));
      expect(
        deletes.join('\n'),
        contains('releases/1001'),
        reason: 'our first own twin dies against an external winner',
      );
      expect(
        deletes.join('\n'),
        contains('releases/1002'),
        reason: 'our newer own twin dies against an external winner too',
      );
      expect(
        deletes.join('\n'),
        isNot(contains('releases/300')),
        reason: 'the external winner is never touched',
      );
    },
  );

  test(
    'gh-2432 rework: the attach path re-attaches its assets when the dedupe kept an OLDER own twin — a same-marker body must not mask a zero-asset survivor',
    () {
      // The attach create CARRIES the assets onto its draft (the newer
      // twin). When the own-twin election keeps the OLDER same-marker
      // twin and deletes the create-carried draft, the fall-through
      // check "resolved body carries our marker" is no longer proof the
      // assets survived — the kept twin is OUR object with our exact
      // marker and zero assets. The gh-2372 rework contract ("the loser
      // lands its assets on the winner IN THE SAME RUN") must hold: the
      // attach path re-attaches unless every asset of this call is
      // already on the resolved object.
      final r = runTwinFixture(
        'scripts/release_attach_or_create.sh',
        args: const [tag, 'fa-fake.tar.gz'],
        name: 'attach-own-twin-reattaches',
        tag: tag,
        roster: [
          release(100, tag: tag, draft: true, marker: mine),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        // The race window: the pre-create view misses (the landed-500
        // twin is not visible yet), so the script takes the create path.
        viewSeq: const ['missing'],
        // After create + dedupe the tag resolves to OUR KEPT twin (id
        // 100) — its body carries our exact marker.
        winnerBody: 'Release $tag\n<!-- release-draft-owner: $mine -->',
        // ...and the kept twin carries NOTHING — the create-carried
        // assets died with the deleted newer twin.
        resolvedAssets: const [],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason: 'the newer twin (the create-carried draft) is self-deleted',
      );
      expect(
        r.log.join('\n'),
        contains('release upload $tag fa-fake.tar.gz'),
        reason:
            'the assets must land on the kept own twin in the SAME run — '
            'exiting green with them buried in the deleted draft regresses '
            'the gh-2372 rework attach contract',
      );
    },
  );

  // ── gh-2746: the post-create listing is not read-after-write fresh ──────
  // Three same-second sibling creates of one run (v1.0.871: 3 drafts, one
  // second) each judged a STALE roster: the election never saw the sibling
  // drafts, every job kept its twin, and the daily sweep had to reclaim all
  // three (re-filing the recurring sweep issue). The dedupe must sample the
  // roster until it shows the job's OWN create plus at least one settle
  // before judging, and judge on the union of the samples.
  test(
    'gh-2746: the first sample misses our OWN create (stale index) — the settle samples must surface it before any judgment',
    () {
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-stale-sample-own-invisible',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        // Sample 1: the stale roster — our create is not visible yet.
        rosterSeq: const [[]],
      );
      expect(r.exitCode, 0, reason: r.output);
      final listings = r.log
          .where(
            (l) =>
                l.contains('repos/OWNER/REPO/releases') &&
                !l.contains('-X DELETE'),
          )
          .toList();
      expect(
        listings.length,
        greaterThanOrEqualTo(2),
        reason:
            'a single immediate listing is the gh-2746 hole — at least '
            'two samples (a settle) must precede any twin judgment',
      );
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason:
            'once the settled roster surfaces the older pipeline winner '
            '(id 500), OUR twin is self-deleted',
      );
      expect(
        r.log.join('\n'),
        isNot(contains('releases/500')),
        reason: 'the winner is never touched',
      );
    },
  );

  test(
    'gh-2746: the first sample misses the SIBLING (same-second create) — the election must judge the settled roster',
    () {
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-stale-sample-sibling-invisible',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        // Sample 1: only OUR draft is visible — the sibling's (the older
        // winner, id 500) has not surfaced yet.
        rosterSeq: [
          [release(1001, tag: tag, draft: true, marker: mine)],
        ],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason:
            'the settled roster shows the older pipeline draft — we lost '
            'the election and self-delete; the v1.0.871 twins all kept '
            'themselves because each first sample showed only its own '
            'draft',
      );
      expect(
        r.log.join('\n'),
        isNot(contains('releases/500')),
        reason: 'the winner is never touched',
      );
    },
  );

  test(
    'gh-2746 rework: RELEASE_TWIN_DEDUPE_TRIES=1 is clamped to the documented two-sample floor — a tuned-down budget can never re-arm the single-sample judgment',
    () {
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-tries-floor-clamped',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        // Sample 1: only OUR draft is visible — the sibling (the older
        // winner, id 500) has not surfaced yet. This is exactly the
        // v1.0.871 shape a single-sample judgment misjudges as "keep".
        rosterSeq: [
          [release(1001, tag: tag, draft: true, marker: mine)],
        ],
        // The tuning hazard from the review thread: a caller pins the
        // sampling budget below the documented two-sample contract
        // floor (docs/ci.md: "two samples were taken").
        env: const {
          'RELEASE_TWIN_DEDUPE_TRIES': '1',
          'RELEASE_TWIN_DEDUPE_SLEEP': '0',
        },
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.output,
        contains('::warning::'),
        reason:
            'the clamp must be loud — a silently repaired budget is the '
            '"no warning anywhere" half of the finding',
      );
      final listings = r.log
          .where(
            (l) =>
                l.contains('repos/OWNER/REPO/releases') &&
                !l.contains('-X DELETE'),
          )
          .toList();
      expect(
        listings.length,
        greaterThanOrEqualTo(2),
        reason:
            'the clamped floor must still take the settle sample — a '
            'single listing is the gh-2746 hole',
      );
      expect(
        r.log.join('\n'),
        contains('api -X DELETE repos/OWNER/REPO/releases/1001'),
        reason:
            'the settled roster surfaces the older pipeline winner — we '
            'lose the election and self-delete; a single-sample judgment '
            'would have kept our draft (the exact v1.0.871 hole)',
      );
      expect(
        r.log.join('\n'),
        isNot(contains('releases/500')),
        reason: 'the winner is never touched',
      );
    },
  );

  test(
    'gh-2746: our own draft never surfacing in any sample is a stale roster — keep everything, warn loud, stay best-effort',
    () {
      // A roster without our own just-created draft can never support a
      // twin judgment (the old script silently concluded "nothing to
      // clean" on exactly these calls). Keep the draft for the sweeper,
      // but say why.
      final r = runTwinFixture(
        'scripts/release_draft_twin_dedupe.sh',
        args: const [tag],
        name: 'dedupe-own-never-surfaces',
        tag: tag,
        roster: [release(500, tag: tag, draft: true, marker: winnerMarker)],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(
        r.output,
        contains('::warning::'),
        reason:
            'a roster that never shows our own create is stale — a silent '
            'success here is the gh-2746 early-exit hole',
      );
      expect(
        r.log.where((l) => l.contains('-X DELETE')),
        isEmpty,
        reason: 'never delete off a roster that cannot see our own create',
      );
    },
  );

  test(
    'gh-2746: the lazy-draft race-loss exit (a FAILED create that landed) runs the twin dedupe — landed-500 ghost twins are deduped there too',
    () {
      // Both create attempts 500 (each landed server-side, invisible);
      // the failure-boundary re-view then finds the release and the old
      // script exited green WITHOUT ever calling the dedupe — every
      // landed ghost twin survived (the v1.0.871 shape).
      final r = runTwinFixture(
        'scripts/release_lazy_draft.sh',
        args: const [tag],
        name: 'lazy-race-loss-dedupes-ghosts',
        tag: tag,
        roster: [
          release(100, tag: tag, draft: true, marker: mine),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        rosterSeq: const [[]],
        createFails: true,
        viewSeq: const ['missing', 'exists'],
      );
      expect(r.exitCode, 0, reason: r.output);
      expect(r.output, contains('✅ lazy draft ready'));
      final deletes = r.log
          .where((l) => l.contains('-X DELETE repos/OWNER/REPO/releases/'))
          .toList();
      expect(deletes, hasLength(1), reason: r.log.join('\n'));
      expect(
        deletes.single.endsWith('/1001'),
        isTrue,
        reason:
            'the newer landed ghost twin is self-deleted on the '
            'race-loss exit (the gh-2432 own-marker election); the '
            'oldest own draft (id 100, first-created) stays the vessel',
      );
    },
  );

  test(
    'gh-2746: the attach-path lost-create (FAILED create that landed) dedupes its ghost BEFORE attaching — assets never bury in a doomed draft',
    () {
      final r = runTwinFixture(
        'scripts/release_attach_or_create.sh',
        args: const [tag, 'fa-fake.tar.gz'],
        name: 'attach-race-loss-dedupes-ghost-first',
        tag: tag,
        roster: [
          release(500, tag: tag, draft: true, marker: winnerMarker),
          release(1001, tag: tag, draft: true, marker: mine),
        ],
        rosterSeq: const [[]],
        createFails: true,
        viewSeq: const ['missing', 'exists'],
        winnerBody: 'Release $tag\n<!-- release-draft-owner: $winnerMarker -->',
        resolvedAssets: const [],
      );
      expect(r.exitCode, 0, reason: r.output);
      final deleteIdx = r.log.indexWhere(
        (l) => l.contains('-X DELETE repos/OWNER/REPO/releases/1001'),
      );
      final uploadIdx = r.log.indexWhere(
        (l) => l.contains('release upload $tag fa-fake.tar.gz'),
      );
      expect(
        deleteIdx,
        greaterThanOrEqualTo(0),
        reason: 'our landed ghost dies against the older pipeline winner',
      );
      expect(
        uploadIdx,
        greaterThanOrEqualTo(0),
        reason: 'the assets land on the winner (upload_all runs)',
      );
      expect(
        deleteIdx,
        lessThan(uploadIdx),
        reason:
            'the dedupe must run BEFORE upload_all — assets uploaded '
            'into the ghost would die with it',
      );
      expect(r.output, contains('lost the create race'));
    },
  );
}
