// Shared e2e harness: launches a REAL headless Chrome with the unpacked
// extension (the exact flag set test/browser_ext/chrome_driver.dart uses),
// serves test/browser_ext/fixture/ over loopback, and exposes the SW test
// seams (globalThis.faAgent / faSw).
import {
  chromium,
  expect,
  test as base,
  type BrowserContext,
  type Page,
  type Worker,
} from '@playwright/test';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import { tmpdir } from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

export const e2eDir = path.dirname(fileURLToPath(import.meta.url));
export const repoRoot = path.resolve(e2eDir, '..', '..');
const extDir = path.join(repoRoot, 'browser_ext');

/** The shared persistent-context launch options (start + restartBrowser). */
function launchOptions() {
  return {
    executablePath: chromeBinary()!,
    headless: true, // new headless loads MV3 extensions
    args: [
      '--no-sandbox',
      '--disable-dev-shm-usage',
      '--disable-gpu',
      `--disable-extensions-except=${extDir}`,
      `--load-extension=${extDir}`,
    ],
  };
}
const PATH_NAMES = ['google-chrome', 'chromium', 'chromium-browser'];
const fixtureRoot = path.join(repoRoot, 'test', 'browser_ext', 'fixture');

/** The agent test seam bound by sw/agent.js (dart2js). */
interface FaAgentSeam {
  boot(config: Record<string, unknown>): Promise<{ ok: boolean }>;
  sendUser(text: string): void;
  decide(id: string, allow: boolean): void;
  onEvent(cb: (event: FaEvent) => void): void;
  getState(): { booted: boolean } & Record<string, unknown>;
  selfTest(): Promise<Record<string, unknown>>;
}

export interface FaSwSeam {
  dispatch(op: string, args: Record<string, unknown>): Promise<FaEnvelope>;
  beginTask(id: string): Promise<void>;
  taskEnd(): Promise<number>;
  status(): { taskId?: string; groupId?: number; tracked?: number };
  bridge: { status(): { phase: string } & Record<string, unknown> };
}

/** One agent event relayed through faAgent.onEvent. */
export type FaEvent = {
  type: string;
  id?: string;
  toolName?: string;
  isError?: boolean;
  summary?: string;
  text?: string;
} & Record<string, unknown>;

/** faSw.dispatch envelope: {ok:true,result} | {ok:false,error,code?}. */
export type FaEnvelope = {
  ok: boolean;
  result?: { tabId?: number } & Record<string, unknown>;
  error?: unknown;
};

type SwGlobals = { faAgent: FaAgentSeam; faSw: FaSwSeam; __faEvents?: FaEvent[] };

/** The seams live on the SW's globalThis; types document, runtime provides. */

/**
 * Playwright's Worker.evaluate retyped once for the seam boundary — its
 * Unboxed<A> inference artifact does not fit plain serializable args.
 */
interface SwEvaluate {
  evaluate<R, A>(fn: (arg: A) => R | Promise<R>, arg: A): Promise<R>;
}

/** chrome.* surface available inside the extension's own pages. */
interface ExtPage {
  chrome: {
    runtime: {
      connect(connectInfo: { name: string }): {
        onMessage: { addListener(cb: (m: unknown) => void): void };
        postMessage(m: unknown): void;
      };
      sendMessage(msg: Record<string, unknown>): Promise<unknown>;
    };
    storage: { local: { set(keys: Record<string, unknown>): Promise<void> } };
  };
}

/** $CHROME_PATH wins, then the usual PATH names; null when nothing exists. */
export function chromeBinary(): string | null {
  const env = process.env.CHROME_PATH;
  if (env && fs.existsSync(env)) return env;
  for (const name of PATH_NAMES) {
    for (const dir of (process.env.PATH ?? '').split(':')) {
      if (!dir) continue;
      const candidate = path.join(dir, name);
      if (fs.existsSync(candidate)) return candidate;
    }
  }
  return null;
}

/** One loud skip line per spec when no Chrome binary exists. */
export function skipWithoutChrome(): void {
  test.skip(
    chromeBinary() == null,
    'no Chrome binary (looked at $CHROME_PATH, google-chrome, chromium, '
      + 'chromium-browser) — install Chrome for Testing or export CHROME_PATH',
  );
}

/**
 * The unpacked extension's pinned id — sha256 over the manifest "key"'s
 * DER SPKI, first 16 bytes hex, digits mapped a-p (Chrome's GenerateId;
 * same algorithm as chrome_driver.dart, so key and id cannot drift apart
 * silently).
 */
export function extensionId(): string {
  const src = fs.readFileSync(path.join(extDir, 'manifest.json'), 'utf8');
  const json = JSON.parse(src.replace(/^\s*\/\/.*$/gm, '')) as { key: string };
  const hex = createHash('sha256')
    .update(Buffer.from(json.key, 'base64'))
    .digest('hex');
  return hex
    .slice(0, 32)
    .split('')
    .map((c) => String.fromCharCode(0x61 + parseInt(c, 16)))
    .join('');
}

/**
 * Whether build_browser_ext.sh --with-app left a real fa app bundle in
 * panel/app/ (gitignored, so lean checkouts say false). panel.js keys its
 * redirect on exactly this file — tests must too, not on FA_E2E_WITH_APP
 * (a local --with-app build without the env var still redirects).
 */
export const appBundlePresent = fs.existsSync(
  path.join(extDir, 'panel', 'app', 'index.html'),
);

/**
 * Waits out panel.js's app-hosting decision (issue #152): the HEAD probe
 * fires AFTER goto() resolved, and with an app bundle it navigates via
 * location.replace — any evaluate in flight then dies with "Execution
 * context was destroyed, most likely because of a navigation". Waiting for
 * the final URL once here settles the page for every later eval. Without
 * the bundle the probe keeps panel.html; nothing to wait for.
 */
export async function awaitPanelSettled(page: Page): Promise<void> {
  if (!appBundlePresent) return;
  await page.waitForURL('**/panel/app/index.html', { timeout: 30_000 });
}

/** Tiny loopback static server for test/browser_ext/fixture/. */
export class FixtureServer {
  private server: http.Server | null = null;
  private boundPort = 0;

  get url(): string {
    return `http://127.0.0.1:${this.boundPort}/`;
  }

  start(): Promise<void> {
    const { promise, resolve } = Promise.withResolvers<void>();
    this.server = http.createServer((req, res) => {
      const rel = (req.url ?? '/').split('?')[0];
      // Contain to fixtureRoot (CodeQL js/path-injection): resolve kills
      // ".." segments, then the prefix check refuses anything that escaped
      // the root — this loopback server is test-only, but the check is
      // cheap and keeps the security gate green without a dismissal.
      const file = path.resolve(
        fixtureRoot,
        rel === '/' ? 'index.html' : `.${rel}`,
      );
      if (!file.startsWith(fixtureRoot + path.sep)) {
        res.statusCode = 403;
        res.end();
        return;
      }
      fs.readFile(file, (err, data) => {
        if (err) {
          res.statusCode = 404;
          res.end();
          return;
        }
        res.setHeader(
          'content-type',
          file.endsWith('.js')
            ? 'text/javascript; charset=utf-8'
            : 'text/html; charset=utf-8',
        );
        res.end(data);
      });
    });
    this.server.listen(0, '127.0.0.1', () => {
      this.boundPort = (this.server!.address() as { port: number }).port;
      resolve();
    });
    return promise;
  }

  stop(): Promise<void> {
    const { promise, resolve } = Promise.withResolvers<void>();
    this.server?.close(() => resolve());
    this.server = null;
    return promise;
  }
}

/**
 * One launched Chrome + extension context + panel page + fixture server.
 * The panel opens as a regular TAB (the side panel cannot open headless —
 * the documented stand-in); its chrome.runtime traffic wakes the MV3
 * service worker.
 */
export class FaHarness {
  private constructor(
    private _context: BrowserContext,
    readonly extId: string,
    readonly fixture: FixtureServer,
    private _panel: Page,
    private readonly userDataDir: string,
  ) {}

  get context(): BrowserContext {
    return this._context;
  }

  get panel(): Page {
    return this._panel;
  }

  static async start(): Promise<FaHarness> {
    const fixture = new FixtureServer();
    await fixture.start();
    // Extensions only load in a PERSISTENT context — contexts from
    // browser.newContext() get no extensions (ERR_BLOCKED_BY_CLIENT on
    // chrome-extension:// navigations). The one documented Playwright path.
    const userDataDir = await fs.promises.mkdtemp(
      path.join(tmpdir(), 'fa-e2e-'),
    );
    const context = await chromium.launchPersistentContext(
      userDataDir,
      launchOptions(),
    );
    const panel = context.pages()[0] ?? (await context.newPage());
    await panel.goto(`chrome-extension://${extensionId()}/panel/panel.html`);
    await awaitPanelSettled(panel);
    return new FaHarness(context, extensionId(), fixture, panel, userDataDir);
  }

  /**
   * Kills the browser and relaunches it on the SAME profile — the real
   * cold start: storage survives, the SW boots from scratch. Needed
   * because chrome.runtime.reload() permanently unloads a
   * --load-extension extension under automation (see residency.spec.ts)
   * and a debugged SW never idle-stops.
   */
  async restartBrowser(): Promise<void> {
    await this._context.close();
    this._context = await chromium.launchPersistentContext(
      this.userDataDir,
      launchOptions(),
    );
    this._panel =
      this._context.pages()[0] ?? (await this._context.newPage());
    await this._panel.goto(
      `chrome-extension://${this.extId}/panel/panel.html`,
    );
    await awaitPanelSettled(this._panel);
  }

  /**
   * The extension SW target, waking it first (it only exists while it runs).
   * Subscription-order matters (#152): the worker can register while the
   * wake call is still in flight — its `serviceworker` event then predates
   * the waitForEvent subscription and the wait would hang to timeout. So:
   * subscribe FIRST, wake, then re-check serviceWorkers() — whichever path
   * the registration took, the winner is returned.
   */
  async sw(timeout = 45_000): Promise<Worker> {
    const byUrl = (w: Worker) => w.url().endsWith('/sw/main.js');
    const alive = this.context.serviceWorkers().find(byUrl);
    if (alive) return alive;
    const spawned = this.context
      .waitForEvent('serviceworker', { predicate: byUrl, timeout })
      .then(
        (w) => w,
        () => null, // timeout/context-close: fall through to the re-check
      );
    try {
      // Fire-and-forget on purpose (mirrors wakeServiceWorker): awaiting the
      // sendMessage promise can hang while the worker boots.
      await this.panel.evaluate(() => {
        // chrome.* surface of the extension's own page (runtime-provided).
        const ext = window as unknown as ExtPage;
        const pending = ext.chrome.runtime.sendMessage({ type: 'status' });
        pending?.catch(() => {});
      });
    } catch {
      // Panel may be closed (residency spec); waitForEvent still sees revival.
    }
    const again = this.context.serviceWorkers().find(byUrl);
    if (again) return again;
    const worker = await spawned;
    if (!worker) {
      throw new Error(
        `extension service worker /sw/main.js did not start within ${timeout}ms`,
      );
    }
    return worker;
  }

  /**
   * Evaluates in the SW; one re-wake + retry when MV3 idled it out mid-call.
   * The boundary cast retypes playwright's evaluate once — its Unboxed<A>
   * inference artifact does not fit the seam's plain serializable args.
   */
  async swEval<R, A = void>(
    fn: (arg: A) => R | Promise<R>,
    arg?: A,
  ): Promise<R> {
    const run = (worker: Worker): Promise<R> =>
      (worker as unknown as SwEvaluate).evaluate(fn, arg as A);
    const worker = await this.sw();
    try {
      return await run(worker);
    } catch {
      return await run(await this.sw());
    }
  }
  /**
   * mode: 'ask' makes every tool call prompt (approval specs decide()).
   *
   * gh-2796 AC4/E8/REG-3: the SW host refuses ordinary turns on an
   * UNCONFIGURED provider (the auto `fake:not-configured` fallback must
   * never masquerade as an assistant), so the harness boots with the
   * DECLARED CI fake provider — the seam the turn gate lets through
   * (providerTurnRefusal is null for an explicit `fake:*` model) and the
   * deterministic scripted answers these specs assert on keep flowing.
   */
  async bootAgent(mode = 'unattended'): Promise<void> {
    await this.swEval((config) => {
      const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
      return sw.faAgent.boot(config);
    }, {
      approvalMode: mode,
      provider: { baseUrl: '', apiKey: '', model: 'fake:e2e' },
    });
    await expect
      .poll(() =>
        this.swEval(() => {
          const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
          return sw.faAgent.getState().booted;
        }),
      )
      .toBe(true);
  }

  /** Installs the event collector the specs poll (faAgent.onEvent is one cb). */
  async collectEvents(): Promise<void> {
    await this.swEval(() => {
      const w = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
      w.__faEvents = [];
      w.faAgent.onEvent((event) => w.__faEvents?.push(event));
    });
  }

  /**
   * Collected events, re-arming the collector when an MV3 idle-revive
   * dropped it (the buffer lives on the dead SW's globalThis — the same
   * guard waitEvent applies; gh-2796 CI red: the dap specs' raw events()
   * polls starved after the SW revived during the CLI's `dart run`
   * enrollment wait). Every events() consumer installs the collector via
   * collectEvents() first, so re-binding here never steals onEvent from
   * a pusher-only SW (mail-visible's DOM-polling leg holds the note).
   */
  events(): Promise<FaEvent[]> {
    return this.swEval(() => {
      const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
      if (!sw.__faEvents) {
        sw.__faEvents = [];
        sw.faAgent.onEvent((event) => sw.__faEvents?.push(event));
      }
      return sw.__faEvents;
    });
  }

  /** Collected event count — snapshot before a turn to scope waitEvent. */
  eventCount(): Promise<number> {
    return this.swEval(() => {
      const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
      return sw.__faEvents?.length ?? 0;
    });
  }

  /**
   * First matching agent event at index > `after`, polling until it lands.
   * `after` (an eventCount snapshot minus one) keeps sequential turns in
   * one test from re-matching the previous turn's events.
   *
   * MV3 wrinkle: the SW can idle out MID-WAIT (~30s with no events), and
   * the revived worker comes back WITHOUT the `__faEvents` collector (it
   * lives on the old SW's globalThis) — the poll would then watch a dead
   * buffer until timeout. Two guards: (1) keep the SW awake while the
   * poll runs (a periodic swEval both wakes and resets the idle timer);
   * (2) re-arm the collector when a revival dropped it. Events that fired
   * BEFORE a revive are unrecoverable — the turn this wait targets is
   * always sent after the wait starts, so re-arming covers the real case.
   */
  async waitEvent(
    pred: (event: FaEvent) => boolean,
    timeout = 45_000,
    after = -1,
  ): Promise<FaEvent> {
    const keepalive = setInterval(() => {
      void this.swEval(() => 1).catch(() => {});
    }, 10_000);
    try {
      let found: FaEvent | undefined;
      await expect
        .poll(async () => {
          await this.swEval(() => {
            const w = globalThis as unknown as SwGlobals;
            if (!w.__faEvents) {
              w.__faEvents = [];
              w.faAgent.onEvent((event) => w.__faEvents?.push(event));
            }
            return true;
          });
          const events = await this.events();
          const idx = events.findIndex((e, i) => i > after && pred(e));
          found = idx >= 0 ? events[idx] : undefined;
          return found ?? null;
        }, { timeout })
        .not.toBeNull();
      return found!;
    } finally {
      clearInterval(keepalive);
    }
  }

  sendUser(text: string): Promise<void> {
    return this.swEval((t) => {
      const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
      return sw.faAgent.sendUser(t);
    }, text);
  }

  decide(id: string, allow = true): Promise<void> {
    return this.swEval(
      (payload: [string, boolean]) => {
        const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
        return sw.faAgent.decide(payload[0], payload[1]);
      },
      [id, allow],
    );
  }

  /** One browser op through faSw.dispatch → {ok, result} | {ok:false, error}. */
  dispatch(
    op: string,
    args: Record<string, unknown> = {},
  ): Promise<FaEnvelope> {
    return this.swEval(
      (payload: [string, Record<string, unknown>]) => {
        const sw = globalThis as unknown as SwGlobals; // seams bound by sw/agent.js
        return sw.faSw.dispatch(payload[0], payload[1]);
      },
      [op, args],
    );
  }

  /** The (single) fixture page the agent opened, once it exists. */
  async fixturePage(): Promise<Page> {
    const { promise, resolve } = Promise.withResolvers<Page>();
    const deadline = Date.now() + 20_000;
    while (Date.now() < deadline) {
      const page = this.context
        .pages()
        .find((p) => p.url().startsWith(this.fixture.url));
      if (page) {
        resolve(page);
        break;
      }
      await new Promise((r) => setTimeout(r, 250));
    }
    return promise;
  }
}

export const test = base.extend<{ fa: FaHarness }>({
  fa: [
    async ({}, use) => {
      const fa = await FaHarness.start();
      await use(fa);
      await fa.context.close();
      await fa.fixture.stop();
    },
    { timeout: 300_000 },
  ],
});

export { expect };
