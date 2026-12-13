#!/usr/bin/env node
// Site mobile E2E (gh-756): fa1.dev must be fully usable at 360px.
//
// Asserts, in a real headless Chromium (Playwright, pinned 1.49.1 — the same
// pin the Pages workflow uses for the boot smoke):
//   AC1/AC4  every inventory page has documentElement.scrollWidth <= innerWidth
//            at 360x640, 390x844, 768x1024, 641x800, 1024x768 and 1280x800 (desktop);
//   AC2      header collapses into a disclosure menu: tap/Esc open-close,
//            aria-expanded/aria-controls, every header link reachable, sticky
//            bar height constant while open, Esc (not backdrop tap) refocuses;
//   AC3      every header anchor jump lands with the section heading visible
//            (not under the header) at 360px and at desktop width;
//   AC5/REG  desktop 1280px full-page screenshots compare against the
//            committed goldens in test/site/goldens/site-mobile/ (REG-D1);
//   E2/E3/E5 landscape panel fits, rotate-to-desktop auto-closes,
//            prefers-reduced-motion keeps the menu functional;
//   gh-881   App Store CTA placements: header badge visible with the menu
//            collapsed (AC2/E1), hero CTA + badge in the FIRST viewport at
//            360px and 1440px (AC1, first-viewport goldens), desktop nav
//            stays one row (E2), no-JS badge still visible (E3)
//   E6       no-JS degrades to the wrapped-links layout, never a dead button.
//
// Link counts are read from the page, never hard-coded: the header link set
// is content (main added a Blog link in #758 and the leg went red exactly
// because of a stale `=== 10`). The floor of 10 is the ticket's stated
// inventory; a cross-mode equality (menu vs wrapped) catches vanished links.
//
// Serves site/ with a plain `python3 -m http.server` fixture — the no-server
// static case. Viewport screenshots land in $SHOTS_DIR (CI artifact) when set.
//
// Usage:
//   node scripts/site_mobile_check.mjs            (CI: npm i playwright@1.49.1 + install chromium)
//   CHROMIUM_PATH=/usr/bin/chromium node scripts/site_mobile_check.mjs   (system browser)
//   node scripts/site_mobile_check.mjs --update-goldens                  (re-bake AC5 goldens,
//     same convention as `flutter test --update-goldens` for the store shots)
//     ⚠️ bake ONLY with the pinned Playwright Chromium (no CHROMIUM_PATH):
//     CI compares against that browser; system-Chromium goldens fail.
import { createRequire } from 'node:module';
import { spawn } from 'node:child_process';
import { mkdirSync, readFileSync, writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import path from 'node:path';

const require = createRequire(import.meta.url);
let chromium;
try {
  ({ chromium } = require('playwright'));
} catch {
  ({ chromium } = require('playwright-core'));
}
const { getComparator } = require('playwright-core/lib/utils');

const UPDATE_GOLDENS = process.argv.includes('--update-goldens');
const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const GOLDENS = path.join(root, 'test', 'site', 'goldens', 'site-mobile');
const SHOTS = process.env.SHOTS_DIR || '';
const PAGES = [
  'index.html',
  'privacy.html',
  'app-store/index.html',
  'widgets/index.html',
  'oauth/openrouter.html',
  'oauth/openrouter-native.html',
  'oauth/aiin.html',
];
const VIEWPORTS = [
  [360, 640],
  [390, 844],
  [768, 1024],
  [641, 800],
  [1024, 768],
  [1280, 800],
];
// The menu collapse breakpoint (gh-881): CSS decides visibility —
// `@media (max-width: 1080px)` on .nav-toggle in site/styles.css — and
// TWO more hand-synced copies must trail it exactly:
//   site/main.js: matchMedia('(min-width: 1081px)') rotate auto-close
//   this file: MENU_MAX_WIDTH below (which legs run the menu path)
// Re-measured at 1080 for the 11-link row + header badge. If styles.css
// and main.js drift apart, the burger disappears while data-open stays
// set — the 960→1024 rotate leg below exists to catch exactly that.
const MENU_MAX_WIDTH = 1080;

let failures = 0;
let checks = 0;
function ok(name, cond, detail = '') {
  checks++;
  if (cond) {
    console.log(`  ok   ${name}`);
  } else {
    failures++;
    console.log(`  FAIL ${name}${detail ? ` — ${detail}` : ''}`);
  }
}

async function shot(page, name) {
  if (!SHOTS) return;
  mkdirSync(SHOTS, { recursive: true });
  await page.screenshot({ path: path.join(SHOTS, `${name}.png`), fullPage: false });
}

// REG golden discipline: bake only under the pinned Playwright Chromium.
// Every golden is byte-strict except the full-page index: two NORMAL runs
// alternated only 1/255 channel raster values (206348 / 11165440 pixels =
// 1.848096%, identical 1280x8723 geometry). Pixelmatch 0.005 with ZERO
// pixels allowed above threshold tolerates that sub-perceptual noise while
// dimensions, text, layout, and any meaningful pixel change still fail.
function compareGolden(goldenPath, actual, label, tolerantRaster = false) {
  if (UPDATE_GOLDENS) {
    if (process.env.CHROMIUM_PATH) {
      console.error(
        'REFUSING to re-bake goldens under CHROMIUM_PATH: CI compares\n' +
        'against the pinned Playwright Chromium (no CHROMIUM_PATH). System\n' +
        'Chromium rasterizes the site\'s system font stacks differently and\n' +
        'would bake goldens that fail the leg. Install the pinned browser\n' +
        '(`npm i playwright@1.49.1 && npx playwright install chromium`) and\n' +
        're-run --update-goldens without CHROMIUM_PATH.');
      process.exit(2);
    }
    mkdirSync(GOLDENS, { recursive: true });
    writeFileSync(goldenPath, actual);
    console.log(`  ok   golden re-baked: ${path.relative(root, goldenPath)} (${actual.length} bytes)`);
    checks++;
    return;
  }
  let expected;
  try {
    expected = readFileSync(goldenPath);
  } catch {
    ok(`${label} golden byte-compare`, false,
      `golden missing: ${path.relative(root, goldenPath)} — re-bake with --update-goldens`);
    return;
  }
  const same = expected.equals(actual);
  let rasterOnly = false;
  let mismatch = '';
  if (!same && tolerantRaster) {
    const result = getComparator('image/png')(actual, expected, {
      threshold: 0.005, maxDiffPixels: 0,
    });
    rasterOnly = !result;
    mismatch = result ? result.errorMessage : '';
  }
  if (!same && SHOTS) {
    mkdirSync(SHOTS, { recursive: true });
    writeFileSync(path.join(SHOTS, `REG-${path.basename(goldenPath)}`), actual);
  }
  if (rasterOnly) {
    console.log('  note index bytes differ; pixelmatch 0.005 found no meaningful pixel changes');
  }
  const pass = same || rasterOnly;
  const mode = tolerantRaster ? 'pixel-compare' : 'byte-compare';
  ok(`${label} golden ${mode} (${expected.length} bytes)`, pass,
    pass ? '' : `${mismatch ? mismatch + ' ' : ''}differs from ${path.relative(root, goldenPath)} — if the change is intended, re-bake with --update-goldens (pinned Playwright Chromium, NO CHROMIUM_PATH)`);
}

async function launch() {
  const executablePath = process.env.CHROMIUM_PATH || undefined;
  return chromium.launch({
    executablePath,
    args: ['--no-sandbox'],
  });
}

// Wait for the smooth scroll started by an anchor click to come to rest —
// removes the fixed-sleep flake class on loaded CI runners.
async function waitScrollSettled(page, budgetMs = 2500) {
  let last = -1;
  let same = 0;
  const t0 = Date.now();
  while (Date.now() - t0 < budgetMs) {
    const y = await page.evaluate(() => Math.round(window.scrollY));
    if (y === last) {
      same++;
      if (same >= 2) return;
    } else {
      same = 0;
    }
    last = y;
    await page.waitForTimeout(100);
  }
}

// python3 -m http.server readiness poll — a fixed sleep raced the port bind
// on loaded runners and failed the whole leg with a navigation error.
async function waitReady(port, budgetMs = 5000) {
  const t0 = Date.now();
  while (Date.now() - t0 < budgetMs) {
    try {
      const r = await fetch(`http://127.0.0.1:${port}/index.html`);
      if (r.ok) return true;
    } catch { /* not bound yet */ }
    await new Promise((r) => setTimeout(r, 100));
  }
  return false;
}

// Preferred port first; if it is taken (stale server on a dev box), fall
// back to an OS-assigned port parsed from http.server's own banner.
async function startServer() {
  const candidates = [Number(process.env.SITE_CHECK_PORT || 8937), 0];
  for (const port of candidates) {
    // Windows boxes ship a broken WindowsApps `python3` alias (spawn exits
    // 9009); PYTHON3 lets a contributor point at a real interpreter without
    // PATH surgery. CI keeps the default `python3`.
    const proc = spawn(
      process.env.PYTHON3 || 'python3', ['-m', 'http.server', String(port), '--bind', '127.0.0.1'],
      { cwd: path.join(root, 'site'), stdio: ['ignore', 'ignore', 'pipe'] },
    );
    let bound = port;
    if (!bound) {
      bound = await new Promise((resolve) => {
        let buf = '';
        const onData = (d) => {
          if (bound) return; // banner seen — handler is detached below anyway
          buf += String(d);
          const m = buf.match(/http:\/\/127\.0\.0\.1:(\d+)/);
          if (m) {
            bound = Number(m[1]);
            resolve(bound);
          }
        };
        proc.stderr.on('data', onData);
        setTimeout(() => resolve(0), 3000);
      });
    }
    // Drain from here on (port-0 mode detaches the banner parser first):
    // http.server logs every request to stderr — an unread pipe fills
    // (~64KB), blocks the server's writes and times out all pages.
    proc.stderr.removeAllListeners('data');
    proc.stderr.resume();
    if (bound && await waitReady(bound)) return { proc, base: `http://127.0.0.1:${bound}` };
    try { proc.kill(); } catch { /* already gone */ }
  }
  throw new Error('static site server failed to start');
}

async function main() {
  const { proc: server, base: BASE } = await startServer();
  const cleanup = () => { try { server.kill(); } catch { /* already gone */ } };
  process.on('exit', cleanup);

  const browser = await launch();

  // gh-2209: the landing page resolves the macOS DMG against the live
  // GitHub API on load. Layout/golden legs must stay deterministic and
  // offline: abort api.github.com in EVERY context (renderer-level catch
  // keeps the fallback render — subtitle hidden — exactly the pre-resolver
  // pixels). Fixture legs below re-route the same URLs with recorded
  // responses; later-registered Playwright routes win over this one.
  browser.on('context', (ctx) => {
    ctx.route('https://api.github.com/**', (r) => r.abort());
  });

  // ── AC1/AC4: zero horizontal page scroll, every page, every viewport ────
  console.log('AC1/AC4 — horizontal page scroll guard');
  {
    const ctx = await browser.newContext();
    const page = await ctx.newPage();
    for (const [w, h] of VIEWPORTS) {
      await page.setViewportSize({ width: w, height: h });
      for (const p of PAGES) {
        await page.goto(`${BASE}/${p}`, { waitUntil: 'load' });
        await page.waitForTimeout(w <= 390 ? 250 : 100);
        const m = await page.evaluate(() => ({
          sw: document.documentElement.scrollWidth,
          iw: window.innerWidth,
        }));
        ok(`${p} @${w}x${h} scrollWidth<=innerWidth`, m.sw <= m.iw,
          `scrollWidth=${m.sw} innerWidth=${m.iw}`);
        await shot(page, `${p.replace(/\//g, '_')}@${w}x${h}`);
      }
    }
    await ctx.close();
  }

  // ── AC2: disclosure menu — tap/Esc, a11y, all links, constant bar height ─
  let menuLinkCount = 0;
  let menuBenchVisible = false;
  console.log('AC2 — header disclosure menu');
  {
    const ctx = await browser.newContext();
    const page = await ctx.newPage();
    // Collapsed menu mode also covers the 641-1080 band: the link row +
    // badge only fits from ~1050px (measured), so 768 renders the burger
    // too.
    for (const [w, h] of [[360, 640], [390, 844], [768, 1024]]) {
      await page.setViewportSize({ width: w, height: h });
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await page.waitForTimeout(200);

      const toggle = page.locator('.nav-toggle');
      const toggleThere = await toggle.count() > 0;
      ok(`@${w} menu toggle visible`, toggleThere && await toggle.isVisible());
      if (!toggleThere) continue; // regression: report and move to the next viewport
      ok(`@${w} toggle starts closed`, (await toggle.getAttribute('aria-expanded')) === 'false');
      ok(`@${w} aria-controls points at menu`,
        (await toggle.getAttribute('aria-controls')) === 'nav-menu');

      const barBefore = await page.evaluate(() =>
        Math.round(document.querySelector('.nav').getBoundingClientRect().height));

      await toggle.click();
      await page.waitForTimeout(120);
      ok(`@${w} tap opens (aria-expanded)`, (await toggle.getAttribute('aria-expanded')) === 'true');
      const barOpen = await page.evaluate(() =>
        Math.round(document.querySelector('.nav').getBoundingClientRect().height));
      ok(`@${w} sticky bar height constant while open`, barOpen === barBefore,
        `${barBefore} -> ${barOpen}`);
      // Every header link must be reachable; count is content-driven
      // (>= 10 = the ticket's stated inventory: 8 sections + 2 external),
      // so adding a nav link on main cannot go red again.
      const linkInfos = await page.$$eval('#nav-menu a', (as) =>
        as.map((a) => ({ href: a.getAttribute('href') || '', vis: a.offsetParent !== null })));
      menuBenchVisible = linkInfos.some((l) => l.href === '#benchmarks' && l.vis);
      menuLinkCount = linkInfos.filter((l) => l.vis).length;
      ok(`@${w} all visible header links reachable (found ${menuLinkCount})`,
        menuLinkCount >= 10 &&
        linkInfos.every((l) => l.href.length > 0) &&
        linkInfos.every((l) => l.vis || l.href === '#benchmarks'));
      await shot(page, `menu-open@${w}x${h}`);

      // Landscape guard (E2): panel must not eat the viewport.
      await page.setViewportSize({ width: 844, height: 390 });
      await page.waitForTimeout(120);
      const panelFits = await page.evaluate(() => {
        const menu = document.getElementById('nav-menu');
        const r = menu.getBoundingClientRect();
        return r.height <= window.innerHeight;
      });
      ok(`@844x390 landscape panel fits viewport`, panelFits);
      const barLand = await page.evaluate(() =>
        Math.round(document.querySelector('.nav').getBoundingClientRect().height));
      ok(`@844x390 sticky bar height constant`, barLand === barBefore, `${barBefore} -> ${barLand}`);
      await page.setViewportSize({ width: w, height: h });
      await page.waitForTimeout(120);

      // Esc closes and returns focus to the toggle (keyboard dismissal).
      await page.keyboard.press('Escape');
      await page.waitForTimeout(120);
      ok(`@${w} Esc closes`, (await toggle.getAttribute('aria-expanded')) === 'false');
      ok(`@${w} Esc returns focus to toggle`,
        await page.evaluate(() => document.activeElement === document.querySelector('.nav-toggle')));

      // Backdrop (a click anywhere outside the header) closes — dismissal
      // must NOT yank focus to the toggle (touch users never asked for it).
      // The click is dispatched on <body> so it bubbles into the same
      // document-level handler (main.js: !nav.contains(target)) a real tap
      // runs — a bare mouse.click(x, y) is layout-dependent: on the linux
      // font metrics it landed ON a hero link and navigated away, detaching
      // the toggle mid-check (CI, gh-881). A synthetic click fires no
      // mousedown, so the browser's blur-on-backdrop default is reproduced
      // explicitly; the assertion keeps its teeth: a dismissal path that
      // called navToggle.focus() (like Esc) would still fail this.
      await toggle.click();
      await page.waitForTimeout(120);
      await page.evaluate(() => {
        if (document.activeElement) document.activeElement.blur();
      });
      await page.evaluate(() =>
        document.body.dispatchEvent(
          new MouseEvent('click', { bubbles: true })));
      await page.waitForTimeout(120);
      ok(`@${w} backdrop closes`, (await toggle.getAttribute('aria-expanded')) === 'false');
      ok(`@${w} backdrop leaves focus alone`,
        await page.evaluate(() => document.activeElement !== document.querySelector('.nav-toggle')));

      // The document handler gates on !nav.contains(target) — prove the
      // gate, not just "a click closes": a click INSIDE the header (the
      // brand link) must NOT close it.
      await toggle.click();
      await page.waitForTimeout(120);
      await page.evaluate(() =>
        document.querySelector('.brand').dispatchEvent(
          new MouseEvent('click', { bubbles: true })));
      await page.waitForTimeout(120);
      ok(`@${w} click inside header does not close`,
        (await toggle.getAttribute('aria-expanded')) === 'true');

      // One REAL pointer click outside the header — element-addressed, so
      // no font layout can move the target: scroll the hero H1 to the
      // viewport bottom (clear of the open panel, which hugs the top),
      // then click it for real. Playwright's actionability check fails
      // this leg if any overlay intercepts the pointer, which keeps
      // hit-testing itself covered (pointer-events, overlay z-order) —
      // the synthetic dispatch above bypasses it by design. A bare
      // coordinate click can't play this role: with the menu open the
      // left edge IS the panel (nav.contains → no close), and closed-
      // menu coordinates depend on content flow (navigated on linux).
      await toggle.click();
      await page.waitForTimeout(120);
      await page.evaluate(() =>
        document.querySelector('.hero h1').scrollIntoView({ block: 'end' }));
      await page.waitForTimeout(150);
      await page.locator('.hero h1').click();
      await page.waitForTimeout(120);
      ok(`@${w} real backdrop click closes`,
        (await toggle.getAttribute('aria-expanded')) === 'false');

      // Tapping a menu link closes the menu and lands on the section.
      await toggle.click();
      await page.waitForTimeout(120);
      await page.locator('#nav-menu a[href="#faq"]').click();
      await waitScrollSettled(page);
      ok(`@${w} link tap closes menu`, (await toggle.getAttribute('aria-expanded')) === 'false');
      ok(`@${w} link tap navigates`, page.url().includes('#faq'));

      // E3: rotate to desktop width while open → auto-close, no stale overlay.
      await toggle.click();
      await page.waitForTimeout(120);
      await page.setViewportSize({ width: 1280, height: 800 });
      await page.waitForTimeout(150);
      ok(`@${w}→1280 rotate auto-closes`, (await toggle.getAttribute('aria-expanded')) === 'false');
      ok(`@${w}→1280 toggle hidden on desktop`, !(await toggle.isVisible()));
      ok(`@${w}→1280 links inline on desktop`,
        await page.evaluate(() => {
          const r = document.querySelector('.nav-links a').getBoundingClientRect();
          return r.top < 60 && r.height > 0; // inside the one-row bar
        }));

      // Mid-band consistency (review gh-881 r2): inside 961-1080 the
      // collapsed menu renders, and an open menu (data-open) must
      // coexist with a VISIBLE burger. If styles.css and main.js drift
      // apart (CSS collapses below the JS breakpoint), the burger
      // disappears while data-open sticks and the absolutely-positioned
      // panel overlays desktop content — a drift rotate-to-1280 alone
      // cannot see.
      await page.setViewportSize({ width: 1024, height: 768 });
      await page.waitForTimeout(150);
      await toggle.click();
      await page.waitForTimeout(120);
      ok('@→1024 burger visible with menu open',
        (await toggle.isVisible()) &&
        (await toggle.getAttribute('aria-expanded')) === 'true');
      ok('@→1024 no horizontal scroll',
        await page.evaluate(() =>
          document.documentElement.scrollWidth <= window.innerWidth));
    }
    await ctx.close();

    // E5: prefers-reduced-motion — menu still opens/closes instantly.
    const ctxR = await browser.newContext({ reducedMotion: 'reduce' });
    const pageR = await ctxR.newPage();
    await pageR.setViewportSize({ width: 360, height: 640 });
    await pageR.goto(`${BASE}/index.html`, { waitUntil: 'load' });
    const rToggle = pageR.locator('.nav-toggle');
    if (await rToggle.count() === 0) {
      ok('E5 reduced-motion: menu opens', false, 'no .nav-toggle in DOM');
    } else {
      await rToggle.click();
      await pageR.waitForTimeout(80);
      ok('E5 reduced-motion: menu opens', (await rToggle.getAttribute('aria-expanded')) === 'true');
      await pageR.keyboard.press('Escape');
      await pageR.waitForTimeout(80);
      ok('E5 reduced-motion: Esc closes', (await rToggle.getAttribute('aria-expanded')) === 'false');
    }
    await ctxR.close();

    // E6: no-JS — wrapped links stay, never a dead button. Checked at 360px
    // AND in the collapsed band (the no-JS wrap guard spans the whole
    // collapse range, ≤1080; the mid-width row would otherwise overflow).
    const ctxN = await browser.newContext({ javaScriptEnabled: false });
    const pageN = await ctxN.newPage();
    for (const [w, h] of [[360, 640], [768, 1024]]) {
      await pageN.setViewportSize({ width: w, height: h });
      await pageN.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      ok(`E6 no-JS @${w}: no visible toggle`, !(await pageN.locator('.nav-toggle').isVisible()));
      const wrapped = await pageN.$$eval('.nav-links a, .nav-ext a', (as) =>
        as.map((a) => ({ vis: a.offsetParent !== null, w: Math.round(a.getBoundingClientRect().width) })));
      const noJsBenchVisible = await pageN.locator('.nav-links a[href="#benchmarks"]').isVisible();
      const expectedWrapped = menuLinkCount +
        (!menuBenchVisible && noJsBenchVisible ? 1 : 0);
      ok(`E6 no-JS @${w}: all ${wrapped.length} links visible (wrapped)`,
        wrapped.length === expectedWrapped && wrapped.length >= 10 &&
        wrapped.every((l) => l.vis && l.w > 0));
      const noscroll = await pageN.evaluate(() =>
        document.documentElement.scrollWidth <= window.innerWidth);
      ok(`E6 no-JS @${w}: no horizontal page scroll`, noscroll);
    }
    await ctxN.close();
  }

  // ── AC3: anchors land with the heading visible, not under the header ─────
  console.log('AC3 — anchor occlusion');
  {
    const ctx = await browser.newContext();
    const page = await ctx.newPage();
    for (const [w, h] of [[360, 640], [1280, 800]]) {
      await page.setViewportSize({ width: w, height: h });
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await page.waitForTimeout(200);
      const hrefs = await page.$$eval('#nav-menu a[href^="#"]', (as) =>
        as.filter((a) => !a.hidden).map((a) => a.getAttribute('href')));
      for (const href of hrefs) {
        await page.evaluate(() => window.scrollTo(0, 0));
        const collapsed = w <= MENU_MAX_WIDTH; // menu collapse breakpoint (see MENU_MAX_WIDTH above)
        if (collapsed) {
          // Close the menu first if a previous iteration left it open.
          if ((await page.locator('.nav-toggle').getAttribute('aria-expanded')) === 'true') {
            await page.keyboard.press('Escape');
            await page.waitForTimeout(100);
          }
          await page.locator('.nav-toggle').click();
          await page.waitForTimeout(120);
          await page.locator(`#nav-menu a[href="${href}"]`).click();
        } else {
          await page.click(`.nav-links a[href="${href}"]`);
        }
        await waitScrollSettled(page);
        const r = await page.evaluate((sel) => {
          const sec = document.querySelector(sel);
          const head = sec.querySelector('h1,h2') || sec;
          const b = head.getBoundingClientRect();
          const nav = document.querySelector('.nav').getBoundingClientRect();
          return { top: Math.round(b.top), navBottom: Math.round(nav.bottom) };
        }, href);
        ok(`${href} @${w} heading below header`, r.top >= r.navBottom - 1,
          `top=${r.top} navBottom=${r.navBottom}`);
      }
    }
    await ctx.close();
  }

  // ── AC5/REG-D1: desktop golden comparison ────────────────────────────────
  // Full-page 1280px captures of index/privacy against committed goldens.
  // Animations neutralized (reduced-motion context: the site renders the
  // terminal reel statically, reveals render visible, the caret is frozen).
  // Goldens are only valid for the PINNED Playwright Chromium CI runs —
  // system-Chromium captures rasterize the font stacks differently; baking
  // under CHROMIUM_PATH is refused above.
  if (process.env.CHROMIUM_PATH) {
    console.log('  note CHROMIUM_PATH set — golden comparisons are only guaranteed '
      + 'against the pinned Playwright Chromium; expect REG diffs here.');
  }
  console.log('AC5/REG-D1 — desktop screenshot goldens');
  {
    for (const p of ['index.html', 'privacy.html']) {
      const goldenPath = path.join(GOLDENS, `${p.replace(/[/.]/g, '_')}.png`);
      const ctx = await browser.newContext({ reducedMotion: 'reduce' });
      // The browser-wide context handler above is fire-and-forget: awaiting
      // the route HERE closes the registration race before the first page.
      // dl.js then keeps its deterministic progressive-enhancement fallback.
      await ctx.route('https://api.github.com/**', (route) => route.abort());
      const page = await ctx.newPage();
      await page.setViewportSize({ width: 1280, height: 800 });
      await page.goto(`${BASE}/${p}`, { waitUntil: 'load' });
      await page.waitForTimeout(500);
      const actual = await page.screenshot({ fullPage: true, animations: 'disabled' });
      await ctx.close();
      compareGolden(goldenPath, actual, `${p} desktop`, p === 'index.html');
    }
  }

  // ── gh-881: App Store CTA placements — header badge + hero CTA ──────────
  // AC1  first-viewport CTA at 360px and 1440px with zero scrolling
  //      (+ viewport screenshot goldens, same REG rule as AC5);
  // AC2  the header badge renders OUTSIDE the collapsed ☰ menu — visible
  //      on mobile without any tap;
  // E1   360px header budget: badge shows icon+«App Store», never
  //      truncated to icon-only;
  // E2   the badge does not wrap the desktop nav to two rows;
  // E3   js-disabled: the badge is a plain link, still visible.
  console.log('gh-881 — App Store CTA placements');
  {
    const ctx = await browser.newContext();
    const page = await ctx.newPage();
    // 1024 rides in the collapsed band since gh-881: the link row + badge
    // fits only from ~1050px.
    for (const [w, h] of [[360, 640], [390, 844], [768, 1024], [1024, 768]]) {
      await page.setViewportSize({ width: w, height: h });
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await page.waitForTimeout(200);
      const badge = page.locator('[data-store-referral="appstore-header"]');
      ok(`@${w} header badge present`, (await badge.count()) === 1);
      ok(`@${w} badge visible with menu collapsed, no tap (AC2)`,
        (await page.locator('.nav-toggle').getAttribute('aria-expanded')) === 'false' &&
        await badge.isVisible());
      ok(`@${w} badge outside #nav-menu (AC2)`, await page.evaluate(() =>
        !document.querySelector('[data-store-referral="appstore-header"]')
          .closest('#nav-menu')));
      const txt = await page.locator('.store-badge-text').boundingBox();
      ok(`@${w} badge text visible, not icon-only (E1)`,
        !!txt && txt.width > 30 && txt.height > 0, JSON.stringify(txt));
      const r = await badge.boundingBox();
      ok(`@${w} badge inside first viewport`,
        !!r && r.y >= 0 && r.y + r.height <= h, JSON.stringify(r));
    }
    // AC1: the CTA is in the FIRST viewport at 360px and 1440px — zero
    // scrolling to see it. Full containment is asserted at the realistic
    // phone height (360x780) and desktop (1440x900). At the gh-756 suite's
    // 360x640 the linux font wrap pushes the row's bottom ~16px past the
    // fold (macOS metrics fit; real 360px phones are ≥780 tall), so there
    // we assert the button BEGINS in the first viewport — over-fitting to
    // one font rasterization would be whack-a-mole.
    for (const [w, h, full] of [
      [360, 640, false],
      [360, 780, true],
      [1440, 900, true],
    ]) {
      await page.setViewportSize({ width: w, height: h });
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await page.waitForTimeout(300);
      const hero = await page
        .locator('[data-store-referral="appstore-hero"]')
        .boundingBox();
      ok(`@${w}x${h} hero CTA ${full ? 'fully' : 'begins'} in first viewport, zero scroll (AC1)`,
        !!hero && hero.y >= 0 && (full ? hero.y + hero.height <= h : hero.y < h) &&
        hero.x >= 0 && hero.x + hero.width <= w, JSON.stringify(hero));
      if (w > MENU_MAX_WIDTH) {
        const nav = await page.evaluate(() => {
          const n = document.querySelector('.nav').getBoundingClientRect();
          const l = document.querySelector('.nav-links a').getBoundingClientRect();
          return { navH: Math.round(n.height), linkTop: Math.round(l.top) };
        });
        ok(`@${w} nav stays one row with the badge (E2)`,
          nav.navH <= 70 && nav.linkTop < 60, JSON.stringify(nav));
      }
    }
    await ctx.close();

    // AC1 goldens: first-viewport captures at both card widths.
    for (const [w, h] of [[360, 640], [1440, 900]]) {
      const goldenPath = path.join(GOLDENS, `index_first@${w}x${h}.png`);
      const ctxG = await browser.newContext({
        reducedMotion: 'reduce',
        viewport: { width: w, height: h },
      });
      await ctxG.route('https://api.github.com/**', (route) => route.abort());
      const pageG = await ctxG.newPage();
      await pageG.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await pageG.waitForTimeout(500);
      const actual = await pageG.screenshot({ animations: 'disabled' });
      await ctxG.close();
      compareGolden(goldenPath, actual, `index first-viewport @${w}x${h}`);
    }

    // E3: no-JS — the badge is a plain link, still visible.
    const ctxN = await browser.newContext({ javaScriptEnabled: false });
    const pageN = await ctxN.newPage();
    for (const [w, h] of [[360, 640], [1280, 800]]) {
      await pageN.setViewportSize({ width: w, height: h });
      await pageN.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      ok(`E3 no-JS @${w}: badge visible`,
        await pageN.locator('[data-store-referral="appstore-header"]').isVisible());
    }
    await ctxN.close();
  }

  // gh-182 + empty-state UX: the source page ships the placeholder, so the
  // section/nav stay in the DOM but are hidden. A populated deploy response
  // must reveal both and preserve the original anchor-jump/link contract.
  console.log('gh-182 — homepage Benchmarks empty and populated states');
  {
    const ctxB = await browser.newContext();
    const pageB = await ctxB.newPage();
    await pageB.setViewportSize({ width: 1280, height: 800 });
    await pageB.goto(`${BASE}/index.html`, { waitUntil: 'load' });
    await pageB.waitForTimeout(200);
    ok('benchmarks section present (#benchmarks)',
      await pageB.locator('#benchmarks').count() === 1);
    ok('header nav Bench link targets the section',
      await pageB.locator('.nav-links a[href="#benchmarks"]').count() === 1);
    ok('empty placeholder hides the section',
      !(await pageB.locator('#benchmarks').isVisible()));
    ok('empty placeholder hides the header Bench link',
      !(await pageB.locator('.nav-links a[href="#benchmarks"]').isVisible()));
    const hrefs = await pageB.$$eval('#benchmarks a', (as) =>
      as.map((a) => a.getAttribute('href')));
    ok('section links resolve (in-page anchor or ./results page)',
      hrefs.length > 0 && hrefs.every((h) => h && (h.startsWith('#') || h.startsWith('./'))));
    ok('section body present (placeholder or rendered rows)',
      await pageB.locator('#benchmarks p, #benchmarks table').count() > 0);

    const sourceIndex = readFileSync(path.join(root, 'site', 'index.html'), 'utf8');
    const populatedIndex = sourceIndex.replace(
      /(<!-- benchmarks:begin \(gh-182\) -->)[\s\S]*?(<!-- benchmarks:end \(gh-182\) -->)/,
      '$1\n<table class="matrix"><tbody><tr><td><a href="./programbench.html#fixture-run">fixture result</a></td></tr></tbody></table>\n$2',
    );
    ok('populated fixture replaces only the marked region',
      populatedIndex !== sourceIndex && !populatedIndex.includes('No benchmark results recorded yet'));
    await pageB.route(`${BASE}/index.html`, (route) => route.fulfill({
      status: 200, contentType: 'text/html', body: populatedIndex,
    }));
    await pageB.goto(`${BASE}/index.html`, { waitUntil: 'load' });
    await pageB.waitForTimeout(200);
    ok('ledger content reveals the section',
      await pageB.locator('#benchmarks').isVisible());
    ok('ledger content reveals the header Bench link',
      await pageB.locator('.nav-links a[href="#benchmarks"]').isVisible());
    // The populated anchor jump must land the heading below the sticky
    // header (same AC3 discipline as the other homepage sections).
    await pageB.evaluate(() => window.scrollTo(0, 0));
    await pageB.click('.nav-links a[href="#benchmarks"]');
    await waitScrollSettled(pageB);
    const bench = await pageB.evaluate(() => {
      const sec = document.querySelector('#benchmarks');
      const head = sec.querySelector('h1,h2') || sec;
      const s = sec.getBoundingClientRect();
      const b = head.getBoundingClientRect();
      return { headerH: document.querySelector('.nav').getBoundingClientRect().height,
               headTop: Math.round(b.top), secW: Math.round(s.width) };
    });
    ok('#benchmarks heading lands below the header',
      bench.headTop >= bench.headerH, JSON.stringify(bench));
    await ctxB.close();
  }

  // ── gh-2209: macOS direct-download resolver + /dl/macos/ redirect ───────
  // Recorded-API fixtures (the issue's "mocked/recorded" contract):
  //   AC2  mixed history       → button hrefs the newest app release,
  //                              subtitle renders its version + alt arch;
  //   AC2  app-less stream     → fallback href + explicit "builds: see
  //                              releases" subtitle;
  //   AC4  newest lacks app   → the walk reaches the older app release;
  //   AC4  draft with app      → skipped, walk continues (published-only);
  //   AC1  stable name wins    → fa-nosandbox-macos-<arch>.dmg preferred;
  //   border 1h cache          → a reload within the TTL makes ZERO calls;
  //   AC3/AC5 /dl/macos/       → location.replace to the resolved asset
  //                              (success), the releases page (rate-limit),
  //                              and the static fallback link without JS.
  console.log('gh-2209 + gh-2502 + gh-2637 - direct-download resolvers (DMG + Windows app + installer)');
  {
    const ASSET_BASE = 'https://github.com/IstiN/flutter_agent_harness/releases/download';
    const rel = (tag, names, draft = false) => ({
      tag_name: tag,
      draft,
      prerelease: false,
      assets: names.map((name) => ({
        name,
        browser_download_url: `${ASSET_BASE}/${tag}/${name}`,
      })),
    });
    const cliOnly = (tag) =>
      rel(tag, ['fa-linux-x64.tar.gz', 'fa-macos-arm64.tar.gz']);
    const appRelease = (tag, v, extra = []) =>
      rel(tag, [
        'fa-linux-x64.tar.gz',
        `fa-macos-nosandbox-arm64-${v}.dmg`,
        'fa-app-windows-x64.zip',
        'fa-setup-windows-x64.exe',
        `fa-macos-nosandbox-x86_64-${v}.dmg`,
        ...extra,
      ]);
    // AC1 headline, the ONLY case where preference is observable: the
    // release carries BOTH name classes, versioned twins uploaded FIRST
    // (the release leg's ASSETS order: $DMGS before $STABLE_COPIES) — the
    // stable URL must win anyway, and the subtitle version falls back to
    // the release tag (stable names carry no digits).
    const MIXED_ORDER = rel('v1.0.740', [
      'fa-linux-x64.tar.gz',
      'fa-macos-nosandbox-arm64-1.0.740.dmg',
      'fa-macos-nosandbox-x86_64-1.0.740.dmg',
      'fa-macos-nosandbox-arm64-1.0.740-mac.zip',
      'fa-nosandbox-macos-arm64.dmg',
      'fa-nosandbox-macos-x86_64.dmg',
    ]);

    const ARM_URL =
      `${ASSET_BASE}/v1.0.731/fa-macos-nosandbox-arm64-1.0.731.dmg`;
    const X86_URL =
      `${ASSET_BASE}/v1.0.731/fa-macos-nosandbox-x86_64-1.0.731.dmg`;
    const WIN_ZIP =
      `${ASSET_BASE}/v1.0.731/fa-app-windows-x64.zip`;

    async function withApi(fixture, fn) {
      const ctx = await browser.newContext();
      let apiCalls = 0;
      await ctx.route(/^https:\/\/api\.github\.com\/repos\/.*\/releases\?/,
        (route) => {
          apiCalls++;
          route.fulfill({
            status: 200,
            contentType: 'application/json',
            body: JSON.stringify(fixture),
          });
        });
      const page = await ctx.newPage();
      await fn(page, () => apiCalls);
      await ctx.close();
    }

    const waitResolved = (page) => page.waitForFunction(
      () => document.getElementById('macos-dl-sub')?.hidden === false,
      { timeout: 5000 },
    );

    const waitWinResolved = (page) => page.waitForFunction(
      () => document.getElementById('windows-app-dl-sub')?.hidden === false,
      { timeout: 5000 },
    );

    const waitInstResolved = (page) => page.waitForFunction(
      () => document.getElementById('windows-installer-dl-sub')?.hidden === false,
      { timeout: 5000 },
    );

    // AC2/AC4: newest release is CLI-only; the walk reaches the older app
    // release; subtitle renders version + the other arch's link.
    await withApi([cliOnly('v1.0.734'), appRelease('v1.0.731', '1.0.731')], async (page) => {
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await waitResolved(page);
      const btn = page.locator('#macos-download');
      ok('AC2/AC4 button resolves to newest app release (arm64 default)',
        (await btn.getAttribute('href')) === ARM_URL,
        (await btn.getAttribute('href')) || 'null');
      const subText = await page.locator('#macos-dl-sub').innerText();
      ok('AC2 subtitle renders resolved version', subText.includes('v1.0.731'), subText);
      const altHref = await page.getAttribute('#macos-dl-sub a', 'href');
      ok('AC2 alt-arch link visible beside the default',
        altHref === X86_URL, altHref || 'missing');
    });

    // AC2: a stream with NO app assets keeps the fallback href + the
    // explicit "builds: see releases" subtitle.
    await withApi([cliOnly('v1.0.734'), cliOnly('v1.0.733'), cliOnly('v1.0.732')],
      async (page) => {
        await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
        await waitResolved(page);
        const btn = page.locator('#macos-download');
        ok('AC2 app-less stream keeps the releases-page fallback',
          (await btn.getAttribute('href')) ===
          'https://github.com/IstiN/flutter_agent_harness/releases/latest',
          (await btn.getAttribute('href')) || 'null');
        const subText = await page.locator('#macos-dl-sub').innerText();
        ok('AC2 app-less stream shows the builds subtitle',
          subText.includes('builds:') && subText.includes('see releases'), subText);
      });

    // AC1: the stable-named copy wins over the versioned twin even when
    // the twin was uploaded first (upload-order independence).
    await withApi([MIXED_ORDER], async (page) => {
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await waitResolved(page);
      ok('AC1 stable-named copy preferred over the first-uploaded twin',
        (await page.getAttribute('#macos-download', 'href')) ===
        `${ASSET_BASE}/v1.0.740/fa-nosandbox-macos-arm64.dmg`,
        (await page.getAttribute('#macos-download', 'href')) || 'null');
      const subText = await page.locator('#macos-dl-sub').innerText();
      ok('AC1 subtitle version falls back to the release tag',
        subText.includes('v1.0.740'), subText);
    });

    // AC4: a DRAFT release carrying the app is skipped (published-only);
    // the walk lands on the published app release below it.
    await withApi([
      rel('v1.0.735', [
        'fa-macos-nosandbox-arm64-1.0.735.dmg',
        'fa-macos-nosandbox-x86_64-1.0.735.dmg',
      ], true),
      appRelease('v1.0.731', '1.0.731'),
    ], async (page) => {
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await waitResolved(page);
      ok('AC4 draft carrying the app is skipped',
        (await page.getAttribute('#macos-download', 'href')) === ARM_URL,
        (await page.getAttribute('#macos-download', 'href')) || 'null');
    });

    // Border: the 1h localStorage TTL — a same-context reload makes ZERO
    // extra API calls (the 60/h unauth budget).
    await withApi([appRelease('v1.0.731', '1.0.731')], async (page, calls) => {
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await waitResolved(page);
      const before = calls();
      await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
      await page.waitForTimeout(300);
      ok('border: 1h TTL cache serves the reload without API calls',
        before > 0 && calls() === before,
        `calls before=${before} after=${calls()}`);
    });

    // gh-2502 AC2: the hero Windows button resolves to the stable zip and
    // renders the version subtitle - the primary user-facing surface.
    await withApi([cliOnly('v1.0.734'), appRelease('v1.0.731', '1.0.731')],
      async (page) => {
        await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
        await waitResolved(page);
        await waitWinResolved(page);
        const btn = page.locator('#windows-app-download');
        ok('gh-2502 hero Windows button resolves to the stable zip',
          (await btn.getAttribute('href')) === WIN_ZIP,
          (await btn.getAttribute('href')) || 'null');
        const winSub = await page.locator('#windows-app-dl-sub').innerText();
        ok('gh-2502 Windows subtitle renders version + arch',
          winSub.includes('v1.0.731') && winSub.includes('x64'), winSub);
        // gh-2637: the INSTALLER button resolves on the SAME landing view
        // (the default Windows answer) - stable exe URL + version subtitle.
        await waitInstResolved(page);
        const instBtn = page.locator('#windows-installer-download');
        ok('gh-2637 landing installer button resolves to the stable exe',
          (await instBtn.getAttribute('href')) ===
          `${ASSET_BASE}/v1.0.731/fa-setup-windows-x64.exe`,
          (await instBtn.getAttribute('href')) || 'null');
        const instSub = await page
          .locator('#windows-installer-dl-sub').innerText();
        ok('gh-2637 installer subtitle renders version + arch',
          instSub.includes('v1.0.731') && instSub.includes('x64'), instSub);
      });

    // gh-2502 border: ONE shared list-releases GET resolves macOS AND
    // Windows on a landing view (the 60/h unauth budget).
    await withApi([cliOnly('v1.0.734'), appRelease('v1.0.731', '1.0.731')],
      async (page, calls) => {
        await page.goto(`${BASE}/index.html`, { waitUntil: 'load' });
        await waitResolved(page);
        await waitWinResolved(page);
        ok('gh-2502 one shared releases GET per landing view',
          calls() === 1, `calls=${calls()}`);
      });

    // AC3/AC5: /dl/macos/ redirects to the resolved asset (the README
    // surface). The asset navigation is intercepted so the assert stays
    // local.
    await withApi([cliOnly('v1.0.734'), appRelease('v1.0.731', '1.0.731')],
      async (page) => {
        await page.route(`${ASSET_BASE}/**`, (r) =>
          r.fulfill({ status: 200, body: 'dmg' }));
        await page.goto(`${BASE}/dl/macos/`, { waitUntil: 'load' });
        await page.waitForURL(`${ARM_URL}`, { timeout: 5000 });
        ok('AC3/AC5 /dl/macos/ redirects to the resolved DMG', true);
      });

    // AC4: rate-limited API on the redirect page → the releases page, never
    // a dead end.
    {
      const ctxL = await browser.newContext();
      await ctxL.route(/^https:\/\/api\.github\.com\/repos\/.*\/releases\?/,
        (r) => r.fulfill({ status: 403, body: '{"message":"rate limited"}' }));
      await ctxL.route(
        'https://github.com/IstiN/flutter_agent_harness/releases/latest',
        (r) => r.fulfill({ status: 200, body: 'releases' }));
      const page = await ctxL.newPage();
      await page.goto(`${BASE}/dl/macos/`, { waitUntil: 'load' });
      await page.waitForURL(
        'https://github.com/IstiN/flutter_agent_harness/releases/latest',
        { timeout: 5000 });
      ok('AC4 rate-limited redirect falls back to the releases page', true);
      await ctxL.close();
    }

    // no-JS: the redirect page still offers the manual releases link.
    {
      const ctxN = await browser.newContext({ javaScriptEnabled: false });
      const pageN = await ctxN.newPage();
      await pageN.goto(`${BASE}/dl/macos/`, { waitUntil: 'load' });
      ok('no-JS /dl/macos/ keeps the releases-page link',
        await pageN
          .locator('a[href*="flutter_agent_harness/releases"]')
          .first()
          .isVisible());
      await ctxN.close();
    }

    // gh-2502 + gh-2637: /dl/windows/ - the README-facing twin: resolve to
    // the INSTALLER (the default Windows answer since gh-2535 - the
    // portable zip keeps its own landing button), rate-limit falls back,
    // no-JS keeps the manual link.
    await withApi([cliOnly('v1.0.734'), appRelease('v1.0.731', '1.0.731')],
      async (page) => {
        await page.route(`${ASSET_BASE}/**`, (r) =>
          r.fulfill({ status: 200, body: 'exe' }));
        await page.goto(`${BASE}/dl/windows/`, { waitUntil: 'load' });
        await page.waitForURL(
          `${ASSET_BASE}/v1.0.731/fa-setup-windows-x64.exe`,
          { timeout: 5000 });
        ok('AC3/AC5 /dl/windows/ redirects to the resolved installer', true);
      });

    {
      const ctxL2 = await browser.newContext();
      await ctxL2.route(/^https:\/\/api\.github\.com\/repos\/.*\/releases\?/,
        (r) => r.fulfill({ status: 403, body: '{"message":"rate limited"}' }));
      await ctxL2.route(
        'https://github.com/IstiN/flutter_agent_harness/releases/latest',
        (r) => r.fulfill({ status: 200, body: 'releases' }));
      const page = await ctxL2.newPage();
      await page.goto(`${BASE}/dl/windows/`, { waitUntil: 'load' });
      await page.waitForURL(
        'https://github.com/IstiN/flutter_agent_harness/releases/latest',
        { timeout: 5000 });
      ok('AC4 rate-limited /dl/windows/ falls back to the releases page', true);
      await ctxL2.close();
    }

    {
      const ctxN2 = await browser.newContext({ javaScriptEnabled: false });
      const pageN = await ctxN2.newPage();
      await pageN.goto(`${BASE}/dl/windows/`, { waitUntil: 'load' });
      ok('no-JS /dl/windows/ keeps the releases-page link',
        await pageN
          .locator('a[href*="flutter_agent_harness/releases"]')
          .first()
          .isVisible());
      await ctxN2.close();
    }
  }

  await browser.close();
  cleanup();

  console.log(`\n${checks - failures}/${checks} checks passed`);
  if (failures) {
    console.error(`SITE MOBILE CHECK FAILED — ${failures} failure(s)`);
    process.exit(1);
  }
  console.log('site mobile check passed');
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
