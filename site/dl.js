// gh-2209 — direct download resolution for the no-sandbox macOS DMG.
//
// The app DMGs ride their own daily release leg while the "Latest" badge
// follows the CLI train, so GitHub's releases/latest/download/… 404s most
// days and the versioned asset names can never be a stable URL. This script
// is the one resolver both surfaces share:
//   - site/index.html   → swaps #macos-download's fallback href (the
//     releases page) for the newest release that actually carries a
//     no-sandbox DMG and renders the resolved version + the other arch's
//     link in the button subtitle;
//   - site/dl/macos/    → the README-facing redirect page ([data-fa-dl]):
//     same resolution, then location.replace to the DMG; on any failure the
//     releases page — the failure mode is never a broken direct link.
//
// Bounded lookback over ONE list-releases call (per_page=50; the unauth API
// budget is 60 req/h per IP), skipped drafts, and a 1h localStorage TTL so
// a page view costs at most one request. Every failure path degrades to
// today's fallback behavior — the fallback href / fallback link are always
// in the DOM first (progressive enhancement; the pre-resolution render
// stays pixel-identical, which the REG goldens pin).
(function () {
  'use strict';

  var REPO = 'IstiN/flutter_agent_harness';
  var RELEASES_PAGE = 'https://github.com/' + REPO + '/releases/latest';
  var API =
    'https://api.github.com/repos/' + REPO + '/releases?per_page=50';
  var LOOKBACK = 50;
  var TTL_MS = 60 * 60 * 1000; // 1h — an unauthenticated 60/h IP budget

  // gh-2209 AC1: the stable-named copy wins over the versioned twin
  // regardless of the release's asset upload order — the pick tracks both
  // name classes in one scan and prefers the stable one (the release leg
  // uploads the versioned names first).
  function stableRe(arch) {
    return new RegExp('^fa-nosandbox-macos-' + arch + '\\.dmg$', 'i');
  }

  function versionedRe(arch) {
    return new RegExp('^fa-macos-nosandbox-' + arch + '-.+\\.dmg$', 'i');
  }

  function pickDmg(assets, arch) {
    var stable = null;
    var versioned = null;
    for (var j = 0; j < assets.length; j++) {
      var name = assets[j].name;
      if (!stable && stableRe(arch).test(name)) stable = assets[j];
      if (!versioned && versionedRe(arch).test(name)) versioned = assets[j];
    }
    return stable || versioned;
  }

  // gh-2502: the windows-app twin pick - the daily build-windows leg
  // attaches the STABLE name (build-windows.yml header); the versioned
  // twin matcher keeps the resolver working regardless of upload order,
  // same two-pass pick as the DMGs.
  function pickWindowsApp(assets) {
    var stable = null;
    var versioned = null;
    for (var j = 0; j < assets.length; j++) {
      var name = assets[j].name;
      if (!stable && /^fa-app-windows-x64\.zip$/i.test(name)) stable = assets[j];
      if (!versioned && /^fa-app-windows-x64-.+\.zip$/i.test(name)) versioned = assets[j];
    }
    return stable || versioned;
  }

  // Hint only — both arch links stay visible once resolved (gh-2209 border
  // case). Intel GPUs advertise "Intel …"; Apple Silicon, headless and
  // anything unknown default to arm64 (the majority desktop Mac).
  function archHint() {
    try {
      var gl = document.createElement('canvas').getContext('webgl');
      var ext = gl && gl.getExtension('WEBGL_debug_renderer_info');
      var r = ext ? String(gl.getParameter(ext.UNMASKED_RENDERER_WEBGL)) : '';
      if (/intel/i.test(r)) return 'x86_64';
    } catch (_) { /* no webgl — keep the arm64 default */ }
    return 'arm64';
  }

  function versionOf(name) {
    var m = /(\d+\.\d+\.\d+)/.exec(name);
    return m ? 'v' + m[1] : '';
  }

  // The cache helpers are key-parameterized: macOS uses per-arch keys
  // ('fa-dl-macos-' + arch), Windows uses one key ('fa-dl-windows') —
  // one copy of the guarded TTL logic for every wiring.
  function readCache(key) {
    try {
      var hit = JSON.parse(localStorage.getItem(key) || 'null');
      // typeof guard: a corrupted entry with a non-numeric ts must never
      // stick forever (NaN comparisons are always false).
      if (!hit || !hit.url || typeof hit.ts !== 'number' ||
          Date.now() - hit.ts > TTL_MS) {
        return null;
      }
      return hit;
    } catch (_) {
      return null;
    }
  }

  function writeCache(key, hit) {
    try {
      localStorage.setItem(key, JSON.stringify(hit));
    } catch (_) { /* private mode — every view resolves live */ }
  }

  // Newest release that carries any no-sandbox DMG, with per-arch download
  // URLs. The unauthenticated list never contains drafts and is newest-
  // first, so the walk IS the bounded lookback (gh-2209 AC4).
  // ONE bounded list-releases GET per page view, shared by every wiring
  // (the 60/h unauth budget: a landing view resolves the macOS DMG AND
  // the Windows app from the same response).
  var releasesPromise = null;
  function releasesList() {
    if (!releasesPromise) {
      releasesPromise = fetch(API).then(function (res) {
        if (!res.ok) throw new Error('releases list HTTP ' + res.status);
        return res.json();
      });
    }
    return releasesPromise;
  }

  function fetchResolution() {
      return releasesList().then(function (releases) {
      for (var i = 0; i < releases.length && i < LOOKBACK; i++) {
        if (releases[i].draft) continue;
        var assets = releases[i].assets || [];
        var arm = pickDmg(assets, 'arm64');
        var x86 = pickDmg(assets, 'x86_64');
        if (arm || x86) {
          return {
            url: {
              arm64: arm ? arm.browser_download_url : '',
              x86_64: x86 ? x86.browser_download_url : '',
            },
            // Stable-only names carry no version digits — fall back to the
            // release tag (already v-prefixed) so the subtitle never blank.
            version: versionOf((arm || x86).name) || releases[i].tag_name,
            ts: 0,
          };
        }
      }
      return null; // answered, but no app build in the lookback window
    });
  }

  function wire() {
    var btn = document.getElementById('macos-download');
    var sub = document.getElementById('macos-dl-sub');
    var redirect = document.querySelector('[data-fa-dl="macos"]');
    if (!btn && !redirect) return;

    var arch = archHint();
    var cached = readCache('fa-dl-macos-' + arch);
    var live = cached
      ? Promise.resolve(cached)
      : fetchResolution().then(function (res) {
          if (res) {
            res.ts = Date.now();
            writeCache('fa-dl-macos-' + arch, res);
          }
          return res;
        });

    live.then(function (res) {
      var alt = arch === 'arm64' ? 'x86_64' : 'arm64';
      var mainUrl = res && (res.url[arch] || res.url[alt]);
      if (res && mainUrl) {
        if (btn) btn.href = mainUrl;
        if (redirect) window.location.replace(mainUrl);
        if (sub) {
          // DOM nodes, not innerHTML — the URLs come off the API response.
          sub.textContent = '';
          sub.append(res.version + ' \u00b7 ' + arch);
          if (res.url[alt] && res.url[alt] !== mainUrl) {
            var a = document.createElement('a');
            a.href = res.url[alt];
            a.textContent = alt === 'x86_64' ? 'Intel build' : 'Apple Silicon build';
            sub.append(' \u00b7 ', a);
          }
          sub.hidden = false;
        }
      } else {
        // The API answered and no recent release carries the app.
        if (redirect) window.location.replace(RELEASES_PAGE);
        if (sub) {
          var link = document.createElement('a');
          link.href = RELEASES_PAGE;
          link.textContent = 'see releases';
          sub.textContent = '';
          sub.append('builds: ', link);
          sub.hidden = false;
        }
      }
    }).catch(function () {
      // Rate-limited, offline, proxy-blocked: keep today's fallback exactly —
      // the releases-page href/link is already in the DOM.
      if (redirect) window.location.replace(RELEASES_PAGE);
    });
  }

  // gh-2502: the Windows-app twin of the macOS wiring - resolve the newest
  // daily-leg portable zip (stable name preferred), swap the button href,
  // render the version in the subtitle. Same failure doctrine: the
  // releases PAGE, never a dead end; an API failure keeps the DOM fallback.
  function fetchWindowsResolution() {
    return releasesList().then(function (releases) {
      for (var i = 0; i < releases.length && i < LOOKBACK; i++) {
        if (releases[i].draft) continue;
        var asset = pickWindowsApp(releases[i].assets || []);
        if (asset) {
          return {
            url: asset.browser_download_url,
            version: versionOf(asset.name) || releases[i].tag_name,
            ts: 0,
          };
        }
      }
      return null;
    });
  }

  function wireWindows() {
    var btn = document.getElementById('windows-app-download');
    var sub = document.getElementById('windows-app-dl-sub');
    var redirect = document.querySelector('[data-fa-dl="windows"]');
    if (!btn && !redirect) return;

    var cached = readCache('fa-dl-windows');
    var live = cached
      ? Promise.resolve(cached)
      : fetchWindowsResolution().then(function (res) {
          if (res) {
            res.ts = Date.now();
            writeCache('fa-dl-windows', res);
          }
          return res;
        });

    live.then(function (res) {
      if (res && res.url) {
        if (btn) btn.href = res.url;
        if (redirect) window.location.replace(res.url);
        if (sub) {
          sub.textContent = '';
          sub.append(res.version + ' \u00b7 x64 portable');
          sub.hidden = false;
        }
      } else {
        if (redirect) window.location.replace(RELEASES_PAGE);
        if (sub) {
          var link = document.createElement('a');
          link.href = RELEASES_PAGE;
          link.textContent = 'see releases';
          sub.textContent = '';
          sub.append('builds: ', link);
          sub.hidden = false;
        }
      }
    }).catch(function () {
      if (redirect) window.location.replace(RELEASES_PAGE);
    });
  }

  // gh-2637: the Windows INSTALLER resolution — the default Windows answer
  // is the per-user installer (double-click, %LOCALAPPDATA%, in-place
  // updates), not the portable zip. The asset name is stable by
  // construction (build_setup.ps1 -OutExe), so a stable matcher only;
  // same bounded walk, same shared releasesList() GET, same failure
  // doctrine (the releases PAGE, never a dead end).
  function pickWindowsInstaller(assets) {
    for (var j = 0; j < assets.length; j++) {
      if (/^fa-setup-windows-x64\.exe$/i.test(assets[j].name)) {
        return assets[j];
      }
    }
    return null;
  }

  function fetchWindowsInstallerResolution() {
    return releasesList().then(function (releases) {
      for (var i = 0; i < releases.length && i < LOOKBACK; i++) {
        if (releases[i].draft) continue;
        var asset = pickWindowsInstaller(releases[i].assets || []);
        if (asset) {
          return {
            url: asset.browser_download_url,
            version: versionOf(asset.name) || releases[i].tag_name,
            ts: 0,
          };
        }
      }
      return null;
    });
  }

  function wireWindowsInstaller() {
    var btn = document.getElementById('windows-installer-download');
    var sub = document.getElementById('windows-installer-dl-sub');
    var redirect = document.querySelector('[data-fa-dl="windows-installer"]');
    if (!btn && !redirect) return;

    var cached = readCache('fa-dl-windows-installer');
    var live = cached
      ? Promise.resolve(cached)
      : fetchWindowsInstallerResolution().then(function (res) {
          if (res) {
            res.ts = Date.now();
            writeCache('fa-dl-windows-installer', res);
          }
          return res;
        });

    live.then(function (res) {
      if (res && res.url) {
        if (btn) btn.href = res.url;
        if (redirect) window.location.replace(res.url);
        if (sub) {
          sub.textContent = '';
          sub.append(res.version + ' \u00b7 x64 installer');
          sub.hidden = false;
        }
      } else {
        if (redirect) window.location.replace(RELEASES_PAGE);
        if (sub) {
          var link = document.createElement('a');
          link.href = RELEASES_PAGE;
          link.textContent = 'see releases';
          sub.textContent = '';
          sub.append('builds: ', link);
          sub.hidden = false;
  // gh-2502 + gh-2637: wire every platform (one shared releases GET inside).
  function wireAll() {
    wire();
    wireWindows();
    wireWindowsInstaller();
  }
    });
  }

  // gh-2502: wire both platforms (one shared releases GET inside).
  function wireAll() {
    wire();
    wireWindows();
  }

  if (document.readyState === 'loading') {
    document.addEventListener('DOMContentLoaded', wireAll);
  } else {
    wireAll();
  }
})();
