import 'dart:convert';
import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import '../site_test_support.dart';

/// Guard (issue #113): fa1.dev must mention every shipped surface — every
/// agent tool from every platform, the CLI entry points, and the
/// downloadable artifacts. `site/llms.txt` is the machine-readable full
/// list; `site/index.html` carries the human-facing copy and artifact
/// links.
///
/// All files are read from the resolved site root (see
/// test/site_test_support.dart): llms.txt/index.html/robots.txt are
/// committed statics; sitemap.xml is a deploy-time generated artifact —
/// on a fresh checkout the harness builds it (and the rest of the GEO
/// layer) to a temp dir on the fly.
///
/// When you add a tool, a host surface, or an artifact, mention it in
/// site/llms.txt (and site/index.html where user-visible) AND add its id
/// to the matching list below — this guard fails until both exist.
void main() {
  late Directory siteRoot;
  late String llms;
  late String index;
  late String robots;
  late String sitemap;

  setUpAll(() async {
    siteRoot = await resolveSiteRoot();
    llms = File('${siteRoot.path}/llms.txt').readAsStringSync();
    index = File('${siteRoot.path}/index.html').readAsStringSync();
    robots = File('${siteRoot.path}/robots.txt').readAsStringSync();
    sitemap = File('${siteRoot.path}/sitemap.xml').readAsStringSync();
  });

  /// Core tools registered on every platform (lib/src/tools/, lib/src/lsp/,
  /// lib/src/task/, lib/src/messaging/, lib/src/web_search/, lib/src/model_roles/).
  const coreTools = [
    'read', 'write', 'edit', 'ls', 'bash', 'bash_job', //
    'web_search', 'web_fetch', 'task', 'task_status', 'task_send', //
    'task_observe', 'task_cancel', 'lsp', //
    'memory_add', 'memory_delete', 'memory_list', 'memory_search', //
    'checkpoint', 'rewind', 'ask', 'request_secret', 'config', //
    'agent_message', 'agent_directory', 'schedule_message', 'reply', //
    'transcribe_audio', 'inspect_image', 'generate_image', 'generate_video',
  ];

  /// The 32 core Chrome-extension tools
  /// (browser_ext/dart/src/browser_api_tools.dart).
  const extensionTools = [
    'tabs_open', 'tabs_close', 'tabs_update', 'tabs_query', 'tabs_move', //
    'tabs_group', 'tabs_ungroup', 'tabs_reload', 'tabs_discard', //
    'windows_open', 'windows_update', 'windows_close', 'windows_list', //
    'groups_update', 'groups_close', //
    'sessions_recent', 'sessions_restore', 'history_search', //
    'bookmarks_list', 'bookmarks_add', 'bookmarks_update', 'bookmarks_remove',
    'download', // gh-1630 F2′: the `downloads` permission's call site
    'cookies_get', 'cookies_set', 'cookies_remove', //
    'inject_js', 'inject_css', 'cdp_eval', 'page_screenshot', //
    'app_screenshot', 'nav_wait',
  ];

  /// The 4 Settings-gated second-tier extension tools
  /// (browser_ext/dart/src/browser_api_tools.dart, BrowserToolVisibility.secondTier
  /// — registered only once the user enables them).
  const extensionSecondTierTools = [
    'browser_search',
    'top_sites',
    'reading_list',
    'page_capture',
  ];

  /// CLI browser-bridge tools (lib/src/browser/browser_tools.dart), driven
  /// through `fa serve --bridge` + `/browser connect`.
  const bridgeTools = [
    'browser_navigate', 'browser_click', 'browser_type', //
    'browser_press_key', 'browser_select', 'browser_tabs', //
    'browser_switch_tab', 'browser_read_dom', 'browser_screenshot', //
    'browser_eval', 'browser_wait_for',
  ];

  /// Outlook add-in mail tools (office_addin/dart/src/outlook_tools.dart).
  const outlookTools = [
    'outlook.read_current_item',
    'outlook.read_attachment',
    'outlook.insert_draft_body',
  ];

  bool mentionsWord(String haystack, String needle) =>
      RegExp('\\b${RegExp.escape(needle)}\\b').hasMatch(haystack);

  void expectMentioned(String haystack, List<String> names, String where) {
    for (final name in names) {
      expect(
        mentionsWord(haystack, name),
        isTrue,
        reason:
            '$where must mention tool `$name` — add it to the site '
            '(llms.txt / index.html) whenever a tool surface changes',
      );
    }
  }

  test('llms.txt lists every core agent tool', () {
    expectMentioned(llms, coreTools, 'site/llms.txt');
  });

  test('llms.txt lists every Chrome-extension tool', () {
    expectMentioned(llms, extensionTools, 'site/llms.txt');
    expect(
      llms,
      contains('32'),
      reason: 'llms.txt should state the tool count',
    );
  });

  test('llms.txt lists every second-tier extension tool', () {
    expectMentioned(llms, extensionSecondTierTools, 'site/llms.txt');
    expect(
      llms,
      contains('yolo drops that guard'),
      reason:
          'the inject_js always-prompt claim must stay qualified — yolo '
          'clears the override (agent_host.dart applyModePromptOverrides)',
    );
  });

  test('llms.txt lists every CLI browser-bridge tool', () {
    expect(llms, contains('fa serve --bridge'));
    expect(llms, contains('/browser connect'));
    expectMentioned(llms, bridgeTools, 'site/llms.txt');
  });

  test('llms.txt lists the Outlook mail tools and manifest', () {
    expectMentioned(llms, outlookTools, 'site/llms.txt');
    expect(llms, contains('https://fa1.dev/outlook/manifest.xml'));
  });

  test('llms.txt explains MCP tool naming', () {
    expect(llms, contains('mcp__<server>__<tool>'));
  });

  test('llms.txt mentions the CLI entry points', () {
    expect(llms, contains('`fah`'));
    expect(llms, contains('https://fa1.dev/install.sh'));
    expect(llms, contains('dart pub global activate flutter_agent_harness'));
  });

  test('llms.txt lists every published blog post', () {
    final posts =
        jsonDecode(File('${siteRoot.path}/blog/posts.json').readAsStringSync())
            as List;
    expect(posts, isNotEmpty);
    for (final post in posts) {
      final slug = (post as Map)['slug'] as String;
      expect(
        llms,
        contains('https://fa1.dev/blog/$slug/'),
        reason:
            'site/llms.txt must link every blog post so LLM indexers see it '
            '(missing $slug)',
      );
    }
  });

  test('llms.txt links the Android APKs (issue #1864)', () {
    expect(llms, contains('Android: direct APKs'));
    expect(llms, contains(defaultApkGodUrl));
    expect(llms, contains(defaultApkStandardUrl));
    expect(llms, isNot(contains('coming soon')));
  });

  test('landing page links both downloadable artifacts and names the hosts', () {
    expect(
      index,
      contains(
        'https://github.com/IstiN/flutter_agent_harness/releases/latest/download/fa-extension.zip',
      ),
    );
    expect(index, contains('./outlook/manifest.xml'));
    expectMentioned(index, outlookTools, 'site/index.html');
    expect(
      index,
      contains('id="addons"'),
      reason: 'the add-ons section anchors the nav + hero links',
    );
    expect(index, contains('href="#addons"'));
  });

  test('robots.txt stays open and points at the sitemap', () {
    expect(robots, contains('User-agent: *'));
    expect(robots, contains('Allow: /'));
    expect(robots, contains('Sitemap: https://fa1.dev/sitemap.xml'));
  });

  test('robots.txt welcomes the named AI crawlers (gh-1476 D2)', () {
    for (final bot in [
      'GPTBot',
      'OAI-SearchBot',
      'ChatGPT-User',
      'Google-Extended',
      'ClaudeBot',
      'anthropic-ai',
      'PerplexityBot',
      'Perplexity-User',
      'CCBot',
      'Applebot-Extended',
      'Meta-ExternalAgent',
    ]) {
      expect(
        robots,
        contains('User-agent: $bot\nAllow: /\n'),
        reason: '$bot must be welcomed by name (marinamogilko.co parity)',
      );
    }
    expect(robots, contains('https://fa1.dev/llms.txt'));
    expect(robots, contains('https://fa1.dev/llms-full.txt'));
  });

  test('sitemap.xml covers the landing page', () {
    expect(sitemap, contains('<loc>https://fa1.dev/</loc>'));
  });
}
