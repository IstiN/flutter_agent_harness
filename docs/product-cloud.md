# External product and browser-cloud workspace (gh-2364)

This is the host contract for branded Fa workspaces and provider-neutral drive
and JSONL-session synchronization. The harness ships **no live cloud provider,
host account, backend URL, or credential**. A host supplies each capability.

## Stock compatibility

`FaProductConfig.stock` has no endpoints or cloud feature flags. Existing hosts
keep the `Fa` title, stock build, `fah_web_fs` IndexedDB database and
`flutter-app` service-worker cache. `product_config.js` ships with null values;
a branded build replaces it. `faNetwork` is not inherited by a branded profile:
it requires both an explicit feature flag and product-owned endpoints.

## Profile and static web build

A profile is external JSON, not a source-tree edit:

```json
{
  "productId": "host-product",
  "displayName": "Host Workspace",
  "description": "Host-owned workspace",
  "storageSchemaVersion": 1,
  "themePackId": "host-theme",
  "themePack": {
    "name": "Host Theme",
    "version": "1.0.0",
    "colors": {"dark": {"accent": "#2E7D32"}}
  },
  "driveAliases": ["/health"],
  "authEndpoint": "https://auth.host.example/authorize",
  "apiEndpoint": "https://api.host.example/v1",
  "driveEndpoint": "https://drive.host.example/v1",
  "sessionEndpoint": "https://sessions.host.example/v1",
  "oauthCallback": "https://app.host.example/oauth/callback",
  "defaultProviderKey": "openrouter",
  "localeStorageKey": "host_lang",
  "providerCatalog": "host-only",
  "signInUrl": "https://app.host.example/app/?return=%2Fagent%2F",
  "channels": "host-only",
  "themePicker": "profile-locked",
  "legalLinks": {"privacy": "https://legal.host.example/privacy"},
  "headerLinks": [
    {
      "label": "Documentation",
      "url": "https://docs.host.example/",
      "icon": "open_in_new"
    }
  ],
  "brand": {
    "logoClick": {"url": "https://app.host.example/home"}
  },
  "rail": [
    {"type": "brand"},
    {"type": "link", "label": "Pricing", "url": "https://host.example/pricing", "icon": "payments"},
    {"type": "link", "label": "Docs", "url": "https://docs.host.example/", "icon": "menu_book"},
    {"type": "sessionFilters"}
  ],
  "featureFlags": ["cloudSync"],
  "brandAssets": {
    "icon192": "icon-192.png",
    "icon512": "icon-512.png",
    "favicon": "favicon.png",
    "splash": "splash.png"
  }
}
```

`headerLinks` entries require a non-empty `label` and an absolute HTTP(S) `url`.
The optional `icon` supports `open_in_new`; malformed entries are omitted with a
build warning instead of rejecting the profile. `headerLinks` is DEPRECATED
(gh-2567) when `rail` is defined: the rail is the single source of truth for
the WIDE-layout product navigation, and parsing emits a deprecation warning.
The rail is a wide-only surface (narrow/phone windows render the bottom dock,
which has no product slots), so narrow form factors keep today's header
contract — the brand tile and these `headerLinks` — until a narrow product
surface ships.

`brand.logoClick` (gh-2567) overrides what tapping the product logo does —
in the rail tile AND in the header brand, with or without a `rail`:
`"chat"` (default — reveal/open the chat interface, the stock behavior),
`{"url": "https://..."}` (open that URL in an external browser), or `"none"`
(the logo is inert, on every surface). Malformed values warn and fall back to
`"chat"`.

`rail` (gh-2567) is the ordered product navigation in the left rail, below the
profile's own entries. It renders on wide layouts (medium/large windows);
narrow windows collapse to the bottom dock and keep the header brand +
`headerLinks` (ticket E3):

- `{"type": "brand"}` — the product logo tile (moved OUT of the WIDE-layout
  chat header; that header keeps only the session title + its actions). Its
  tap honours `brand.logoClick`.
- `{"type": "link", "label": ..., "url": ..., "icon": ...}` — a custom icon+label
  row opening an external HTTP(S) URL. `icon` must be one of the declarative
  names in `faProductRailIconNames` (snake_case Material icon ids; the stock
  header-link icon `open_in_new` is included); unknown names drop the entry
  with a build warning.
- `{"type": "sessionFilters"}` — the stock session-filter group (All/Unread/
  Local/Networks/Channels/Activity/Apps, whatever the shell offers today),
  expanded at the entry's position. Omit it only for a product-only rail.

Absent `rail` keeps stock behavior byte-identically (rail shows only the stock
filters; the header keeps brand + headerLinks). Unknown entry types and
malformed entries (empty label, non-HTTP(S) url, unknown icon) are omitted
with build warnings; the rest of the rail still renders. Profiles without a
`rail` are unaffected; stock Fa (no profile) is byte-identical on every
surface.

Build from any host checkout:

```sh
dart run scripts/build_product_web.dart \
  --profile /path/to/product.json \
  --assets /path/to/assets \
  --base-href /agent/ \
  --output /path/to/output-web
```

`--validate-only` validates without building. Icons must be square PNGs at
192/512 px; `maskable192`/`maskable512` are optional and fall back to the normal
icons. Favicon and splash are required. Absolute/parent/backslash paths,
credential-shaped fields (including nested metadata), non-HTTPS endpoints
(except loopback development), malformed metadata and invalid assets fail
BEFORE Flutter runs. `--base-href` must be an absolute path ending in `/`;
invalid values also fail BEFORE Flutter runs. Output is staged and atomically
renamed only after HTML,
manifest, splash, `product_config.{js,json}`, icons and service-worker
namespaces all succeed.

`defaultProviderKey` optionally selects a built-in onboarding provider for a
branded first run. The user still completes that provider's real connection flow;
an unknown or build-filtered preset leaves the existing connection gate unchanged.
`localeStorageKey` optionally names the host's same-origin localStorage key whose
value is `ru` or `en`. An explicit `?lang=ru|en` handoff wins, then that stored
choice, then the device locale; stock behavior is unchanged.

OAuth accepts only the exact configured callback and expected non-empty state.
Storage keys use `fa-product:<id>:schema:<n>`, with a SHA-256 tenant+subject
`providerCatalog: "host-only"` (gh-2391 addendum 4) restricts a branded
build with `hostConnection` to the host connection alone: the onboarding
provider step renders a single **Sign in to <displayName>** CTA
(`signInUrl`, opened verbatim — the host page encodes its own return
parameter), the third-party provider catalog is never shown, and none of
Fa's own OAuth/connect flows launch. When the visitor returns from the
host cabinet, the published bridge key completes onboarding on app resume
and the workspace boots without any gate. Absent (stock and every
existing profile) the full catalog applies byte-identically; the field
requires `hostConnection`, and `signInUrl` must be HTTPS.

`channels: "host-only"` (gh-2391 addendum 5) hides the Networks surface in
a branded build — the navigation rail keeps Local, Apps (and Devices where
an account exists) and Settings; every Networks entry point (rail row,
narrow profile row, sidebar surface) disappears. Requires `hostConnection`;
absent (stock) all sections render byte-identically.

`themePicker: "profile-locked"` (gh-2391 addendum 5) locks the Theme page
to the profile's own pack: the stock pack list, the default row, the
import entry and per-pack delete are hidden — one visual language. It also
co-derives an undefined `accent2` from the pack's own `accent` (a locked
pack never falls back to the stock vivid indigo). Requires `themePackId`;
the pack's readable pairs must hold WCAG AA (≥4.5:1 — the loader warns,
ship compliant values).

account partition. Upgrading `storageSchemaVersion` creates a new cache; the
service worker deletes only caches under the same product root, never stock or
another product. No profile becomes executable trusted markup.

## Identity and account switching

`CloudIdentity` contains the verified immutable tenant/subject, device id and
monotonically increasing `authGeneration`; email is not accepted as a subject.
`ProductStorageCoordinator` swaps namespaces and `web/fs_store.js` closes FS,
drive and cloud-session handles. Old operations fail their generation fence and
cannot write into the newly active account.

## Drive

Hosts construct `DriveSyncEngine` with their `RemoteDriveProvider`,
`DriveSyncStore`, `ExecutionEnv`, `DriveMountScope` and `CloudIdentity`.
`IdbDriveSyncStore` is the browser CAS implementation; Memory stores support
deterministic tests. Stock never constructs the engine.

Only `/drive` and explicitly declared aliases are accepted. Unicode NFC and
case-collision keys, POSIX traversal checks and sensitive path exclusions are
in `DrivePath`; `.dap`, logs, saved keys, wallets and OAuth secrets are not
syncable. Provider quotas, cursors and idempotency keys are isolated by
provider/connection/tenant/subject/mount.

Uploads carry bytes, SHA-256, conditional base revision, auth generation and a
stable operation id. The durable outbox survives offline/restart, flushes FIFO,
replays after a post-remote/pre-CAS crash, and rejects key/payload substitution.
Precondition failures become an explicit conflict; only Keep local or Use
remote resolution permits a write. `DriveSyncController` exposes localOnly,
syncing, synced, conflict, planInactive, quotaExceeded,
providerReauthRequired and permanentError to Files/Recent surfaces. Stock Files
has no cloud row or action.

### Remote drive panel (gh-2573)

A first-party drive backend for branded products, independent of the
gh-2364 engine. A profile opts in with BOTH the `drive` feature flag and a
parseable `drive:` block; without either, the app ships zero drive UI and
zero endpoints (stock goldens unchanged). The block carries ONLY the JSR
extension reference — the harness never learns any endpoint, URL or
payload contract; those live inside the host's drive-provider extension.

```json
{
  "featureFlags": ["drive"],
  "drive": {
    "provider": "jsr",
    "extensionId": "example-drive",
    "cacheBudgetBytes": 209715200
  }
}
```

- `provider` is `"jsr"` — providers are JSR extensions registered through
  the harness-owned bridge (`jsr.ext.drives.registerProvider`) after the
  user grants the `drive` capability at trust time. The bridge validates
  every registration and every returned payload shape; a buggy or hostile
  extension surfaces as typed errors, never a crash. Duplicate
  registrations resolve last-wins-with-a-warning; unregistering on
  extension unload removes the provider.
- `extensionId` selects the provider at boot. Unknown, untrusted or
  unavailable extensions DISABLE the drive feature with a logged reason —
  there is no implicit fallback backend.
- `cacheBudgetBytes` caps the local content cache (LRU under the budget);
  the default is ≈200 MiB.
- The provider interface is capability-split: `list(prefix, {recursive,
  limit, offset})` pagination is harness-fixed; `changes(cursor) →
  {entries[{op, header}], nextCursor, hasMore}` delta sync runs when the
  extension declares `changes: true` (a stale cursor → paginated full
  re-list), otherwise the engine always full re-lists. Write ops are
  `openUpload/download/rename/delete` gated by the extension's declared
  flags (`versions`, `rename`, `uploadStyle`).
- Credentials are per-connection (`ConnectionCredentials`): an extension
  sees only the token of the connection it serves — never the session
  store, never other connections' tokens.
- The app panel (`DrivePanel`, mounted from the wide shell's rail) is
  local-first: the tree is served from the persistent `LocalDriveStore`
  (instant, offline), staged bytes and the FIFO outbox survive restarts,
  replay keeps stable operation ids (dedupe), and every row carries a
  truthful sync chip (unsynced/syncing/synced) — never "saved to cloud"
  before the commit lands. A 409 keeps BOTH versions until Keep local or
  Use remote resolves the row. Downloads go through the native save
  dialog (browser download on web). Drive calls carry the app's network
  session token — the same first-party session the platform/member calls
  authenticate with; without a session the provider's 401 surfaces as a
  re-auth banner — no silent data loss.

## Cloud JSONL sessions

`CloudSessionRepo` decorates the existing `SessionRepo`; local create/open/fork/
append/delete complete first. `CloudSessionStorage` queues the latest JSONL
after local writes. `CloudSessionSynchronizer` uploads complete record-id
batches with conditional revisions and idempotency keys. Revision races merge
record ids instead of comparing mtimes. Pull materializes parents before forks,
rewrites parent paths to local paths, and moves the active pointer with an
explicit sync marker. A bounded remote read failure retains local bytes and the
pending outbox. `IdbCloudSessionSyncStore` supplies browser persistence/CAS.

Local `delete()` is deliberately local-only. `closeRemoteBranch()` is the
separate explicit remote tombstone operation. `CloudSessionShareLink` accepts
only allowlisted HTTPS hosts, a stable session id, expiry, positive maxReads and
read-only capabilities; account/cache credentials and write grants are invalid.

## External-provider readiness

`CloudProviderReadiness` classifies `stub`, `mvp` (including full-scan fallback
when delta cursors are absent) and `complete`. `CloudProviderErrorMapper` maps
401/402/403/409/412/413/429/5xx and validates revision/hash/delta payloads.
`StubRemoteDriveProvider` performs no network and returns `featureDenied`.

External authors run `runRemoteDriveProviderContract` against an isolated test
account/root. It checks conditional create, same-operation replay,
key/payload-substitution rejection, stale-base conflict, download hashes and
conditional delete. The function requires `allowMutations: true` to prevent
accidental production traffic.

## Host session lifecycle (issue #2391)

The `hostConnection` bridge resolves at boot; the runtime contract:

- **Model choice** — the product's `defaultModel` applies directly on
  session bootstrap and the visitor lands in the workspace (v4 decision:
  no onboarding model step; `GET {baseUrl}/models` is not consumed by the
  shell in this card). Model choice remains available later through the
  Providers screen.
- **Quota** — a response matching the profile's `quota` shape (status +
  error code) ends the run with one terminal notice; when `quota.url` is
  declared (HTTPS), the notice carries the link. No retry, no fallback,
  and no URL is ever taken from a response body.
- **Session loss** — a 401/403 from the host entry triggers exactly one
  silent bridge re-resolution (the host page may have rotated the scoped
  key); a fresh key retries the request transparently. A persistent
  failure renders the sign-in card (`[[auth-expired:host]]`) whose action
  re-reads the bridge once and otherwise opens the Providers screen —
  never a manual key dialog, and local session data is never touched.

## Host product analytics bridge

A branded web shell can receive Fa's product events through one
window-global hook (gh-2391 addendum). The bridge is host-agnostic: Fa
never talks to GA4, consent or any vendor — it forwards a fixed event
vocabulary to `window.ainTrack(name, params)` when that function exists.

Host contract:

- The host page (its site-wide wrapper script) defines
  `window.ainTrack(name: string, params: object)` before or during the
  shell's lifetime. The hook self-gates on the host's consent flow: before
  consent it is a no-op. Fa never gates, buffers, queues or retries — a
  call is fire-and-forget, once, at the documented moment.
- A missing or non-function hook disables the bridge entirely: every call
  is a no-op. Stock Fa (no host wrapper) and native hosts have no hook, so
  their behavior is byte-identical to before. The hook name is declared
  once in `flutter_app/lib/analytics/product_analytics_sink_web.dart`
  (`productAnalyticsHookName`).
- Fa never reads anything back from the hook, and a throwing hook is
  swallowed — the host's analytics can never break the app.
- Events carry no PII: only the fields listed below, all non-personal.

| Event | Params | Fired when |
|---|---|---|
| `agent_session_started` | `source`: `"host"` (the hostConnection bridge resolved at boot) or `"stock"` (the stock first-launch onboarding is about to render) | once per process boot |
| `agent_chat_message_sent` | `model`: the model id of the connection | the FIRST turn of a session that actually starts (steering into a streaming turn never counts) |
| `agent_theme_changed` | `packId`: the theme pack id, `""` for the stock look | a visitor (or an in-app js-app theme switch) applies a different pack; the boot-time profile-default apply is NOT tracked |

Extension of the event vocabulary follows the same rules: flat string
params, no PII, documented here first.

## Focused verification

```sh
dart test test/product test/cloud test/scripts/build_product_web_test.dart
cd flutter_app
flutter test test/boot/app_boot_test.dart test/product_config_app_test.dart \
  test/file_browser_drive_sync_test.dart test/sandbox
TZ=UTC flutter test test/goldens/files_golden_test.dart --name drive
python3 ../scripts/check_goldens.py --quick
```
