/* Fa landing — terminal demo reel + scroll reveal. No dependencies. */
(function () {
  'use strict';

  /* ── Terminal demo reel ───────────────────────────────────────────── */
  var script = [
    { cls: 'cmd', text: 'fa "summarize the changelog for v0.1.4"', type: true },
    { cls: 'tool', text: '▸ bash    curl -sL …/CHANGELOG.md -o /tmp/cl.md', delay: 550 },
    { cls: 'tool', text: '▸ bash    rg -n "^## \\[0\\.1\\.4\\]" /tmp/cl.md', delay: 750 },
    { cls: 'tool', text: '▸ bash    python3 /tmp/summarize.py', delay: 750 },
    { cls: 'out', text: 'v0.1.4 — prompts extracted to Markdown, 3 fixes, docs.', delay: 950 },
    { cls: 'ok', text: '✓ done — 4 tool calls, 0 servers involved', delay: 650 }
  ];

  var term = document.getElementById('term-lines');
  var reduced = window.matchMedia &&
    window.matchMedia('(prefers-reduced-motion: reduce)').matches;

  /* ── Empty benchmarks ─────────────────────────────────────────────── */
  // The marked region is rendered at deploy time. Keep the section and its
  // header link out of the way only while that region has the empty-state
  // copy; real ledger rows make both visible without touching the renderer.
  var benchmarks = document.getElementById('benchmarks');
  var benchmarksLink = document.querySelector('.nav-links a[href="#benchmarks"]');
  if (benchmarks) {
    var benchmarksEmpty = benchmarks.textContent.indexOf(
      'No benchmark results recorded yet'
    ) !== -1;
    benchmarks.hidden = benchmarksEmpty;
    if (benchmarksLink) { benchmarksLink.hidden = benchmarksEmpty; }
  }

  function lineEl(cls, text) {
    var div = document.createElement('div');
    div.className = cls;
    div.textContent = text;
    return div;
  }

  function renderAll() {
    term.textContent = '';
    script.forEach(function (l) { term.appendChild(lineEl(l.cls, l.text)); });
  }

  function playReel() {
    term.textContent = '';
    var line = script[0];
    var el = lineEl(line.cls, '');
    term.appendChild(el);
    var i = 0;
    (function typeChar() {
      if (i < line.text.length) {
        el.textContent += line.text.charAt(i++);
        setTimeout(typeChar, 34 + Math.random() * 40);
      } else {
        revealNext(1);
      }
    })();
  }

  function revealNext(idx) {
    if (idx >= script.length) {
      setTimeout(playReel, 6000);
      return;
    }
    var line = script[idx];
    setTimeout(function () {
      term.appendChild(lineEl(line.cls, line.text));
      revealNext(idx + 1);
    }, line.delay);
  }

  if (term) {
    if (reduced) { renderAll(); } else { playReel(); }
  }

  /* ── Reveal on scroll ─────────────────────────────────────────────── */
  var revealEls = document.querySelectorAll('.reveal');
  if (!('IntersectionObserver' in window) || reduced) {
    revealEls.forEach(function (el) { el.classList.add('visible'); });
  } else {
    var io = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (entry.isIntersecting) {
          entry.target.classList.add('visible');
          io.unobserve(entry.target);
        }
      });
    }, { threshold: 0.08 });
    revealEls.forEach(function (el) { io.observe(el); });
  }

  /* ── Copy buttons ─────────────────────────────────────────────────── */
  function flash(btn, label) {
    btn.textContent = label;
    btn.classList.add('copied');
    setTimeout(function () {
      btn.textContent = 'Copy';
      btn.classList.remove('copied');
    }, 1500);
  }

  function copyText(text, done) {
    if (navigator.clipboard && navigator.clipboard.writeText) {
      navigator.clipboard.writeText(text).then(
        function () { done(true); },
        function () { done(legacyCopy(text)); }
      );
    } else {
      done(legacyCopy(text));
    }
  }

  function legacyCopy(text) {
    var ta = document.createElement('textarea');
    ta.value = text;
    ta.setAttribute('readonly', '');
    ta.style.position = 'fixed';
    ta.style.opacity = '0';
    document.body.appendChild(ta);
    ta.select();
    var ok = false;
    try { ok = document.execCommand('copy'); } catch (e) { /* no-op */ }
    document.body.removeChild(ta);
    return ok;
  }

  document.querySelectorAll('[data-copy-target]').forEach(function (btn) {
    btn.addEventListener('click', function () {
      var target = document.getElementById(btn.getAttribute('data-copy-target'));
      if (!target) { return; }
      copyText(target.textContent.trim(), function (ok) {
        flash(btn, ok ? 'Copied ✓' : 'Failed');
      });
    });
  });

  // Install method dropdown
  var installCommands = {
    'sh-install': { title: 'macOS / Linux / WSL — install Fa', cmd: 'curl -fsSL "https://fa1.dev/install.sh" | sh' },
    'sh-setup': { title: 'macOS / Linux / WSL — Fa setup wizard', cmd: 'curl -fsSL "https://fa1.dev/setup.sh" | sh' },
    'ps-install': { title: 'Windows PowerShell — install Fa', cmd: 'irm "https://fa1.dev/install.ps1" | iex' },
    'ps-setup': { title: 'Windows PowerShell — Fa setup wizard', cmd: 'irm "https://fa1.dev/setup.ps1" | iex' },
    'cmd-install': { title: 'Windows Command Prompt — install Fa', cmd: 'curl -fsSL "https://fa1.dev/install.bat" -o install.bat && install.bat' },
    'pub': { title: 'pub.dev direct', cmd: 'dart pub global activate flutter_agent_harness' }
  };
  var installSelect = document.getElementById('install-method');
  var installTitle = document.getElementById('install-command-title');
  var installText = document.getElementById('install-command-text');
  if (installSelect && installTitle && installText) {
    installSelect.addEventListener('change', function () {
      var choice = installCommands[installSelect.value];
      if (!choice) { return; }
      installTitle.textContent = choice.title;
      installText.textContent = choice.cmd;
      track('install_method_selected', { method: installSelect.value });
    });
  }

  /* ── Mobile disclosure menu (gh-756) ──────────────────────────────── */
  var nav = document.querySelector('.nav');
  var navToggle = document.querySelector('.nav-toggle');
  var navMenu = document.getElementById('nav-menu');

  // Anchor jumps must land clear of the sticky header: size scroll-padding
  // to the LIVE header height (it differs wrapped vs one-row) and re-check
  // on resize. Inline style overrides the CSS fallback in styles.css.
  function syncScrollPadding() {
    if (!nav) { return; }
    var h = Math.ceil(nav.getBoundingClientRect().height);
    document.documentElement.style.scrollPaddingTop = (h + 8) + 'px';
  }
  syncScrollPadding();
  var paddingTicking = false;
  window.addEventListener('resize', function () {
    if (paddingTicking) { return; }
    paddingTicking = true;
    setTimeout(function () { syncScrollPadding(); paddingTicking = false; }, 120);
  });

  if (nav && navToggle && navMenu) {
    navToggle.hidden = false; // CSS decides visibility (html.js + ≤1080px)
    function setMenu(open) {
      if (open) { nav.setAttribute('data-open', ''); }
      else { nav.removeAttribute('data-open'); }
      navToggle.setAttribute('aria-expanded', open ? 'true' : 'false');
      syncScrollPadding();
    }
    navToggle.addEventListener('click', function () {
      setMenu(navToggle.getAttribute('aria-expanded') !== 'true');
    });
    // Esc closes and returns focus to the toggle.
    document.addEventListener('keydown', function (e) {
      if (e.key === 'Escape' && nav.hasAttribute('data-open')) {
        setMenu(false);
        navToggle.focus();
      }
    });
    // Backdrop (a tap anywhere outside the header) closes too. Pointer
    // dismissal: leave focus where the user put it — only the keyboard
    // path (Esc) returns focus to the toggle.
    document.addEventListener('click', function (e) {
      if (nav.hasAttribute('data-open') && !nav.contains(e.target)) {
        setMenu(false);
      }
    });
    // Choosing a menu entry dismisses the panel.
    navMenu.addEventListener('click', function (e) {
      if (e.target.closest('a')) { setMenu(false); }
    });
    // Rotating past the breakpoint auto-closes - no stale overlay (E3).
    // 1081 = the CSS collapse breakpoint (styles.css @media max-width:
    // 1080px; third hand-synced copy: scripts/site_mobile_check.mjs
    // MENU_MAX_WIDTH) - keep all three in sync.
    var menuMq = window.matchMedia('(min-width: 1081px)');
    function onMenuMq() { if (menuMq.matches) { setMenu(false); } }
    if (menuMq.addEventListener) { menuMq.addEventListener('change', onMenuMq); }
    else if (menuMq.addListener) { menuMq.addListener(onMenuMq); } // old Safari
  }

  /* ── Analytics (GA4 custom events; no-ops when gtag is blocked) ────── */
  function track(name, params) {
    if (typeof window.gtag === 'function') {
      window.gtag('event', name, params || {});
    }
  }

  // Copy-to-clipboard: which command, and whether it succeeded.
  document.querySelectorAll('[data-copy-target]').forEach(function (btn) {
    btn.addEventListener('click', function () {
      track('copy_command', {
        command_id: btn.getAttribute('data-copy-target'),
        method: installSelect ? installSelect.value : ''
      });
    });
  });

  // Hero CTA + every cross-page link: outbound (GitHub/pub.dev/issues) and
  // internal section jumps get separate events for clean funnel reports.
  document.querySelectorAll('a[href]').forEach(function (link) {
    link.addEventListener('click', function () {
      var href = link.getAttribute('href') || '';
      var text = (link.textContent || '').trim().slice(0, 80);
      if (/^https?:\/\//.test(href) && href.indexOf('//fa1.dev') === -1) {
        track('outbound_click', {
          link_url: href,
          link_domain: href.replace(/^https?:\/\/([^/]+).*/, '$1'),
          link_text: text
        });
      } else if (href.charAt(0) === '#') {
        track('section_navigate', { section: href.slice(1), link_text: text });
      } else if (href.indexOf('./app') === 0 || href.indexOf('/app/') !== -1) {
        track('demo_open', { link_text: text });
      }
    });
  });

  // The embedded demo finishing its load is the strongest engagement signal.
  var demoFrame = document.querySelector('.demo iframe');
  if (demoFrame) {
    demoFrame.addEventListener('load', function () {
      track('demo_loaded', { non_interaction: true });
    });
  }

  // Section views: reuse the reveal observer's data so we know how far the
  // story actually gets read (demo/install/features/platforms/byok/faq).
  if ('IntersectionObserver' in window) {
    var sectionObserver = new IntersectionObserver(function (entries) {
      entries.forEach(function (entry) {
        if (entry.isIntersecting) {
          track('section_view', { section: entry.target.id || '(hero)' });
          sectionObserver.unobserve(entry.target);
        }
      });
    }, { threshold: 0.25 });
    document.querySelectorAll('main > section[id]').forEach(function (el) {
      sectionObserver.observe(el);
    });
  }

  // Scroll depth milestones (GA4's own scroll event only fires at 90%).
  var depths = [25, 50, 75, 100];
  var depthHit = {};
  function onScrollDepth() {
    var doc = document.documentElement;
    var max = doc.scrollHeight - window.innerHeight;
    if (max <= 0) { return; }
    var pct = Math.round((window.scrollY / max) * 100);
    depths.forEach(function (d) {
      if (pct >= d && !depthHit[d]) {
        depthHit[d] = true;
        track('scroll_depth', { percent: d });
      }
    });
  }
  var scrollTicking = false;
  window.addEventListener('scroll', function () {
    if (!scrollTicking) {
      scrollTicking = true;
      setTimeout(function () { onScrollDepth(); scrollTicking = false; }, 400);
    }
  }, { passive: true });
})();
