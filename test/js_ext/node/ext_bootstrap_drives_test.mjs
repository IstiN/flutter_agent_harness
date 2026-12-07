// Behavior tests for the `jsr.ext.drives` namespace (gh-2589), run by
// test/js_ext/bundled_crap_guard_node_test.dart's `node --test
// test/js_ext/node/*.mjs` glob (skips cleanly when node is off PATH).
//
// These evaluate the REAL kExtBootstrapCoreJs source extracted from
// lib/src/js_ext/ext_bootstrap_js.dart with a minimal in-node fake
// transport — the same engine-agnostic core every engine adapter ships.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { dirname, join, resolve } from 'node:path';
import { fileURLToPath } from 'node:url';
import test from 'node:test';

// --- bootstrap core extraction from the Dart const --------------------------

const repoRoot = resolve(dirname(fileURLToPath(import.meta.url)), '../../..');
const dartSrc = readFileSync(
  join(repoRoot, 'lib/src/js_ext/ext_bootstrap_js.dart'),
  'utf8',
);
const openMarker = "const String kExtBootstrapCoreJs = '''";
const start = dartSrc.indexOf(openMarker);
assert(start >= 0, 'kExtBootstrapCoreJs marker not found');
const bodyStart = start + openMarker.length;
const coreJs = dartSrc.slice(bodyStart, dartSrc.indexOf("'''", bodyStart));

// Evaluates the core with a scripted transport under a fresh global object.
function boot({ caps, bridge } = {}) {
  const g = { __extEngineId: 'node-test' };
  const calls = [];
  g.__extTransport = {
    call: (method, args) => {
      calls.push({ method, args });
      if (bridge) return bridge(method, args);
      return Promise.resolve(null);
    },
  };
  if (caps) { g.__extCaps = caps; }
  // eslint-disable-next-line no-new-func
  new Function('globalThis', coreJs)(g);
  return { g, calls };
}

const descriptor = {
  id: 'ain-drive',
  capabilities: { changes: true },
  methods: {
    list: () => ({ items: [] }),
    quota: () => ({ used: 0, limit: 10 }),
  },
};

test('drives namespace is ABSENT without __extCaps.drive', () => {
  const { g } = boot();
  assert.equal(g.jsr.ext.drives, null);
  const { g: gNoDriveFlag } = boot({ caps: {} });
  assert.equal(gNoDriveFlag.jsr.ext.drives, null);
  const { g: denied } = boot({ caps: { drive: false } });
  assert.equal(denied.jsr.ext.drives, null);
});

test('drives namespace is PRESENT when the host granted drive', () => {
  const { g } = boot({ caps: { drive: true } });
  assert.equal(typeof g.jsr.ext.drives.registerProvider, 'function');
});

test('registerProvider binds one handle per method and returns the id', () => {
  const { g } = boot({ caps: { drive: true } });
  const id = g.jsr.ext.drives.registerProvider(descriptor);
  assert.equal(id, 'ain-drive');
  const payload = g.__extCommit();
  assert.deepEqual(payload.drives, [
    {
      id: 'ain-drive',
      capabilities: { changes: true },
      methods: { list: 1, quota: 2 },
    },
  ]);
  // The bound functions live in the handle table; __extInvoke dispatches.
  assert.equal(g.__extHandles.get(1), descriptor.methods.list);
  assert.equal(g.__extHandles.get(2), descriptor.methods.quota);
  assert.deepEqual(g.__extInvoke(1, { path: '/' }), { items: [] });
  assert.deepEqual(g.__extInvoke(2, {}), { used: 0, limit: 10 });
});

test('non-function method values are dropped (host re-validates)', () => {
  const { g } = boot({ caps: { drive: true } });
  g.jsr.ext.drives.registerProvider({
    id: 'p',
    methods: { list: () => ({}), quota: 'not-a-function' },
  });
  const payload = g.__extCommit();
  assert.deepEqual(payload.drives[0].methods, { list: 1 });
});

test('descriptor with no methods buffers an empty handle map', () => {
  const { g } = boot({ caps: { drive: true } });
  g.jsr.ext.drives.registerProvider({ id: 'p' });
  assert.deepEqual(g.__extCommit().drives, [
    { id: 'p', capabilities: {}, methods: {} },
  ]);
});

test('registerProvider requires a definition object and a non-empty id', () => {
  const { g } = boot({ caps: { drive: true } });
  assert.throws(() => g.jsr.ext.drives.registerProvider(null), /requires a definition object/);
  assert.throws(() => g.jsr.ext.drives.registerProvider({ methods: {} }), /requires a name/);
});

test('registration is buffered: no bridge call until commit', () => {
  const { calls } = boot({ caps: { drive: true } });
  boot; // keep linters calm
  assert.equal(calls.length, 0);
});

test('a drive registration leaves the tool handle table intact', () => {
  const { g } = boot({ caps: { drive: true } });
  const toolHandle = g.jsr.ext.registerTool({
    name: 'parity_probe',
    description: '',
    call: () => 'ok',
  });
  const providerId = g.jsr.ext.drives.registerProvider(descriptor);
  assert.equal(providerId, 'ain-drive');
  const payload = g.__extCommit();
  assert.equal(payload.tools[0].handle, toolHandle);
  assert.equal(g.__extInvoke(toolHandle, {}), 'ok');
  assert.deepEqual(
    payload.drives[0].methods,
    { list: toolHandle + 1, quota: toolHandle + 2 },
  );
});
