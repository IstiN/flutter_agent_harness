# gh-2719 — plan (single-refresher contract + host token bridge)

Working copy; mirrored to `.dmtools/plan-snapshot.md`. RCA: `outputs/gh-2719/rca.md`.

- [ ] **T1 (RED)** — Reproducing test: boot-adopted account with an expired access token + a bridge seam → expect ONE bridge call, ZERO `POST /api/auth/refresh`, wallet never gains a refresh token. Predicted failure: compile error naming the missing production symbols (`HostAccessToken`, `freshHostToken`), then — once the types exist — the count assertion fails at `NetworkSessionManager._refreshExpiredAccount` (it POSTs the refresh today).
  - verify: `cd flutter_app && flutter test test/boot/host_session_adoption_test.dart --plain-name "single-refresher"` → fails at the predicted site.
- [ ] **T2 — Bridge protocol (A1)** — `HostAccessToken {access, expiresAt?}` value type in `host_session_bridge.dart`; new member `Future<HostAccessToken?> freshAccessToken(String accessKey)` on `HostSessionBridge`; stub returns null; web impl reads the key (shared_preferences quoting tolerated), decodes the JWT `exp`, returns the token only when unexpired, else null; REMOVE `write` from the interface, the stub, the web impl (bridge read-only in the storage sense — gh-2719 exclusion).
  - verify: new bridge-contract test (stub via conditional export + source-scan of the web file declares the member); `flutter analyze` clean.
- [ ] **T3 — Wallet hygiene** — `WalletAccountSource {oauth, adopted}`; `WalletAccount.source` (default oauth), serialized ONLY when adopted (stock payload byte-identical); tolerant parse (absent → oauth); `bool get isAdopted` = `source == adopted || provider == 'host'` (legacy migration); `withAccess(access, expiresAt)` copy helper keeping refresh empty.
  - verify: UT-wallet-hygiene — byte-scan `wallet.serialize()` for adopted accounts contains no JWT-shaped `refreshToken` value on the memory backend; stock payload unchanged (golden string compare).
- [ ] **T4 — Adoption parser access-only** — `adoptedHostAccount()` validates ONLY the access token (drive-usable `sub`, numeric `exp`, past exp fine per gh-2683); refresh token no longer required, decoded, or stored; produced account: `refreshToken: ''`, `source: adopted`, `refreshExpiresAt: null`. Update the old-contract parser tests (expired/corrupt/absent refresh now ADOPTS).
  - verify: updated `host_session_adoption_test.dart` parser group green.
- [ ] **T5 — Manager rerouting** — `NetworkSessionManager`: constructor seam `freshHostToken` (`Future<HostAccessToken?> Function()?`); `ensureFreshJwt`/`_refreshAccount` branch on `account.isAdopted` FIRST → bridge path: single-flight coalesced (`_jwtRefreshInFlight`), ONE bridge call, zero `refreshTokens` POSTs, wallet persisted `withAccess` only; bridge null → `sessionExpired=true` + `AuthFailureReason.bridgeMissing`; throw → `bridgeDenied`; both transient (never `_refreshRejectedAccount`); expired bridge answer treated as a miss; stock path byte-for-byte unchanged. Add `AuthFailureReason {expired, rejected, bridgeMissing, bridgeDenied}` + `authFailureReason` getter, cleared on success/sign-in/adopt/sign-out.
  - verify: IT-adopt-bridge-once (fake auth server counts refresh=0, bridge=1), IT-adopt-401-bridge (one bridge call + one retry via a `NetworkSession` 401), IT-adopt-bridge-null, E4 throw case.
- [x] **T6 — Boot rewiring** — remove `hostWriter` closure, `reattachAdoptedHostSessionWriter`, `attachAdoptedSessionWriter`, `_adoptedSessionWriter`; wire `freshHostToken: () => bridge.freshAccessToken(adopt.accessKey)` into the manager when `sessionAdopt` is declared; adapt `maybeRepairHostNetworkSession` to the access-only contract.
  - verify: `app_boot_test.dart` + boot-gate tests green; grep proves no `HostSessionBridge.write` callers remain.
- [ ] **T7 — Stock parity REG** — REG-stock-rotation (stock rotation/single-flight untouched), REG-network-signin, REG-drive-identity (drive identity resolves from the adopted account).
  - verify: existing network/boot suite green WITHOUT edits to stock-only tests.
- [ ] **T8 — Edge cases** — E5 stale/empty keys → stock path no error; E6 kill/resume (adopted identity from wallet access+expiry only, first post-resume expiry goes through the bridge); migration: legacy wallet account (refresh token present, no `source`) → zero refresh POSTs; concurrent callers share one bridge call.
  - verify: new edge-case tests green.
- [ ] **T9 — Full suite** — final revision: `cd flutter_app && flutter test --exclude-tags integration` (non-golden, non-cli_visual, mirroring ci_fast_gate.sh) + root `dart test test/boot test/network` scope of the touched code; `flutter analyze` clean.
  - verify: full run green or only pre-existing failures unrelated to this change (reported).

## Decisions

- Bridge shape **A1** (ticket default): `Future<HostAccessToken?> freshAccessToken(String accessKey)` — the key is an explicit argument because the interface is key-addressed (`read(key)`); `HostAccessToken {access, expiresAt?}`.
- Open question 3 → adopted accounts always treat refresh expiry as UNKNOWN: `refreshExpiresAt` stays null, never consulted (they never refresh).
- `HostSessionBridge.write` and the whole gh-2683 write-back are REMOVED (ticket exclusion: host storage stays read-only for the harness); nothing calls it after the reroute.
- Legacy-wallet migration key: `provider == 'host'` (only the adoption path ever minted it) — upgraded clients with an old copied refresh token still never replay it.
- `AuthFailureReason` is exposed as a stable manager getter this leg; chat/network banner rendering is a separate surface (no new UI — non-goal).

## Open questions

- `E2E-host-only-adopt` (real product shell profile) — no host-only product profile lives in this repo; covered instead by IT-level fakes + boot wiring tests. If the pipeline requires a real-profile E2E, that is a `concerns.md` item, not a code gap.
- Bridge-thrown vs bridge-null wording to the UI (both transient; null → `bridgeMissing`, throw → `bridgeDenied`) — product copy decided by the UI card.
