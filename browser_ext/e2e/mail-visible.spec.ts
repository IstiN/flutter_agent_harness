// Issue #320 e2e: inbound hub/DAP/bridge mail is VISIBLE in the chat — the
// host announces the attributed user message ("[from <peer>] <text>") at
// ARRIVAL (bubble + event, before the assistant reply), queues mid-run mail
// behind a pending status until the step boundary delivers it, and keeps
// AC18 dedupe (one bubble per delivery).
//
// Drives faAgent.pushMail directly — the host intake seam the bug pinned —
// on the deterministic fake provider: no hub, no LLM. The default PR leg
// runs the legacy panel (no app bundle); with --with-app builds the v2 app
// branch renders instead (covered at unit level by flutter_app relay tests).
import {
  appBundlePresent,
  awaitPanelSettled,
  expect,
  skipWithoutChrome,
  test,
  type FaEvent,
} from './helpers';

skipWithoutChrome();

const MAIL = 'hallo from the hub';
const MAIL_ROW = '[from peer-1] hallo from the hub';

/** User rows carry the host's per-turn `[context] …` header when the turn
 * injected tool-tab context — both surfaces strip it for display; the spec
 * mirrors that before matching. */
function clean(t: string | undefined): string {
  const raw = t ?? '';
  const at = raw.indexOf('\n');
  return raw.startsWith('[context] ') && at > 0 ? raw.slice(at + 1) : raw;
}


test.describe('inbound mail visibility (#320)', () => {
  skipWithoutChrome();

  test('AC1/E4/AC6: idle mail renders the attributed user bubble at arrival '
      + 'before the reply, exactly once — duplicates stay deduped', async ({
    fa,
  }) => {
    // The bubbles under test are the legacy fallback transcript (.bubble.user,
    // #transcript). With an app bundle the panel redirects to the Flutter app
    // before that DOM can ever render — the selectors never resolve there
    // (gh-1521). Same convention as panel-focus/paste; the app branch's mail
    // rendering (incl. the AC18 dedup-by-message-id invariant) is covered at
    // unit level by flutter_app/test/relay_agent_service_test.dart _mailTests.
    test.skip(
      appBundlePresent,
      'legacy transcript only — the app build redirects the panel to app/',
    );
    await fa.swEval((mode) => {
      const sw = globalThis as unknown as {
        faAgent: { boot(c: unknown): Promise<unknown> };
      };
      // gh-2796 AC4: declared CI fake provider (see helpers bootAgent) —
      // the reply turn under test runs on the scripted provider.
      return sw.faAgent.boot({
        approvalMode: mode,
        provider: { baseUrl: '', apiKey: '', model: 'fake:e2e' },
      });
    }, 'unattended');
    await expect
      .poll(() =>
        fa.swEval(() => {
          const sw = globalThis as unknown as {
            faAgent: { getState(): { booted: boolean } };
          };
          return sw.faAgent.getState().booted;
        }),
      )
      .toBe(true);
    // The panel's push-port binds to the SW instance alive at page load;
    // booting the agent may have revived the SW since, orphaning it.
    // Reload so the panel subscribes on the live instance (real users
    // open the panel after boot all the time).
    await fa.panel.reload();
    await awaitPanelSettled(fa.panel);
    // NOTE: no fa.collectEvents() here — the seam's onEvent is a SINGLE
    // callback (last writer wins); installing the spec collector would
    // overwrite sw/main.js's panel pusher and blind the very DOM under
    // test. Event-level assertions live in the test below.
    await fa.swEval((payload: [string, string]) => {
      const sw = globalThis as unknown as {
        faAgent: { pushMail(from: string, text: string): void };
      };
      sw.faAgent.pushMail(payload[0], payload[1]);
    }, ['peer-1', MAIL]);

    // AC1: the attributed user bubble renders in the legacy transcript,
    // as the FIRST bubble — before the assistant reply.
    const userBubble = fa.panel.locator('.bubble.user', { hasText: MAIL_ROW });
    await expect(userBubble).toHaveCount(1);
    await expect(fa.panel.locator('#transcript > div').first()).toHaveClass(
      /bubble user/,
    );
    await expect(fa.panel.locator('.bubble.assistant')).toHaveCount(1);

    // AC18 dedupe: the same delivery again (at-least-once hub) — no
    // second bubble, no restarted turn.
    await fa.swEval((payload: [string, string]) => {
      const sw = globalThis as unknown as {
        faAgent: { pushMail(from: string, text: string): void };
      };
      sw.faAgent.pushMail(payload[0], payload[1]);
    }, ['peer-1', MAIL]);
    await fa.panel.waitForTimeout(1500);
    await expect(
      fa.panel.locator('.bubble.user', { hasText: MAIL_ROW }),
    ).toHaveCount(1);
    const running = await fa.swEval(() => {
      const sw = globalThis as unknown as {
        faAgent: { getState(): { running: boolean } };
      };
      return sw.faAgent.getState().running;
    });
    expect(running).toBe(false);
  });

  test('AC3: mid-run mail queues behind a pending indicator and renders '
      + 'exactly once at the boundary', async ({ fa }) => {
    await fa.swEval((mode) => {
      const sw = globalThis as unknown as {
        faAgent: { boot(c: unknown): Promise<unknown> };
      };
      // gh-2796 AC4: declared CI fake provider (see helpers bootAgent).
      return sw.faAgent.boot({
        approvalMode: mode,
        provider: { baseUrl: '', apiKey: '', model: 'fake:e2e' },
      });
    }, 'always-ask');
    await expect
      .poll(() =>
        fa.swEval(() => {
          const sw = globalThis as unknown as {
            faAgent: { getState(): { booted: boolean } };
          };
          return sw.faAgent.getState().booted;
        }),
      )
      .toBe(true);
    await fa.collectEvents();

    // Open a deterministic mid-run window: a navigate prompt parks the turn
    // on the always-ask approval gate (fake provider scripts the tool call).
    await fa.sendUser(`navigate ${fa.fixture.url}`);
    const approval = await fa.waitEvent((e) => e.type === 'approval_request');

    // Mail lands mid-run: queued, announced with sender + count.
    const before = await fa.eventCount();
    await fa.swEval((payload: [string, string]) => {
      const sw = globalThis as unknown as {
        faAgent: { pushMail(from: string, text: string): void };
      };
      sw.faAgent.pushMail(payload[0], payload[1]);
    }, ['peer-2', 'queued mid-run hello']);
    await fa.waitEvent(
      (e) =>
        e.type === 'status' &&
        (e.mail as { pending?: number } | undefined)?.pending === 1,
      45_000,
      before - 1,
    );

    // The boundary: approval resolves, the turn drains the mail as steering
    // and the delivered bubble renders exactly once.
    await fa.decide(approval.id!, true);
    await expect.poll(async () => {
      const events = await fa.events();
      return events.filter(
        (e) =>
          e.type === 'message_done' &&
          e.role === 'user' &&
          clean(e.text) === '[from peer-2] queued mid-run hello',
      ).length;
    }).toBe(1);

    // Delivered → the pending indicator is gone from the host state.
    await expect.poll(() =>
      fa.swEval(() => {
        const sw = globalThis as unknown as {
          faAgent: { getState(): { running: boolean; mail?: unknown } };
        };
        const state = sw.faAgent.getState();
        return state.running || state.mail != null;
      }),
    ).toBe(false);
  });

  // gh-1521 review: the skips above leave the --with-app leg (the leg that
  // went red on main) with zero e2e coverage of inbound mail on the app
  // surface. The Flutter app renders into a <canvas> — nothing a DOM probe
  // can read — but it consumes the SW's UI port server over a
  // chrome.runtime port named 'fa-ui-v2', where every host event fans out
  // verbatim (issue #34 AC16). The test adopts that exact wire through a
  // probe port on the panel page and asserts the AC18 dedup-by-message-id
  // invariant there: one attributed user row + one assistant reply for a
  // delivery pushed twice (at-least-once hub).
  test('AC1/AC18 app-surface: the --with-app leg sees inbound mail exactly '
      + 'once over the ui-v2 wire the Flutter app renders from', async ({
    fa,
  }) => {
    test.skip(
      !appBundlePresent,
      'needs the --with-app build (browser_ext/panel/app/ missing)',
    );
    await fa.bootAgent('unattended');

    // The probe stands in for the app client: same port name, same
    // envelopes. Connecting AFTER the boot means no SW-revival gap can
    // orphan it, and an open MV3 port keeps the worker alive for the
    // whole test.
    await fa.panel.evaluate(() => {
      const w = window as unknown as {
        __faProbe: { msgs: Record<string, unknown>[] };
        chrome: {
          runtime: {
            connect(connectInfo: { name: string }): {
              onMessage: {
                addListener(cb: (m: Record<string, unknown>) => void): void;
              };
            };
          };
        };
      };
      const probe = { msgs: [] as Record<string, unknown>[] };
      const port = w.chrome.runtime.connect({ name: 'fa-ui-v2' });
      port.onMessage.addListener((m) => probe.msgs.push(m));
      w.__faProbe = probe;
    });
    const probeMsgs = () =>
      fa.panel.evaluate(
        () =>
          (window as unknown as { __faProbe: { msgs: Record<string, unknown>[] } })
            .__faProbe.msgs,
      );
    const userMailRows = (msgs: Record<string, unknown>[]) =>
      msgs.filter(
        (m) =>
          m.kind === 'message_done' &&
          (m.message as { role?: string }).role === 'user' &&
          (m.message as { text?: string }).text === MAIL_ROW,
      );
    const assistantRows = (msgs: Record<string, unknown>[]) =>
      msgs.filter(
        (m) =>
          m.kind === 'message_done' &&
          (m.message as { role?: string }).role === 'assistant',
      );

    // The same delivery twice — AC18's at-least-once hub case.
    for (let i = 0; i < 2; i++) {
      await fa.swEval((payload: [string, string]) => {
        const sw = globalThis as unknown as {
          faAgent: { pushMail(from: string, text: string): void };
        };
        sw.faAgent.pushMail(payload[0], payload[1]);
      }, ['peer-1', MAIL]);
    }

    // The first delivery starts exactly one turn: its attributed user row
    // and the assistant reply each land exactly once on the app wire.
    await expect.poll(async () => userMailRows(await probeMsgs()).length)
      .toBe(1);
    await expect.poll(async () => assistantRows(await probeMsgs()).length)
      .toBe(1);
    // Settle past any would-be duplicate turn, then re-assert: still one.
    await fa.panel.waitForTimeout(1500);
    expect(userMailRows(await probeMsgs())).toHaveLength(1);
  });
});
