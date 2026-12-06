---
type: other
scope: drive
issue: 2635
---

- test(drive): gh-2635 chrome E2E for the Files = Drive web persistence
  layer (AC1/AC7 over real IndexedDB). `test/browser_ext/drive_web_e2e_test.dart`
  drives a headless Chromium page that loads the PRODUCTION IndexedDB
  helpers (`fs_store.js` + `drive_store.js`) and a dart2js-compiled entry
  wiring the real stack — `IdbFsSnapshotStore` + `PersistentWebExecutionEnv`,
  `IdbDriveSyncStore`, SDK `DriveSyncEngine` (lazy) + `HydratingEnv` over the
  whole-sandbox mount (the `DriveSyncWiring._buildStack` composition; the
  remote is a scripted localStorage provider, engine semantics stay with
  IT-DEV-*). Real `Page.reload` navigations exercise the paths the VM
  suites cannot: flush → reload keeps bytes/geometry/CAS revision; device B
  (separate storage namespace) pulls a cloud-only placeholder with zero
  downloads and hydrates on read exactly once (IT-DEV-1 mirror); placeholder
  geometry survives a reload; a hydration interrupted by a reload recovers
  typed with the CAS record untouched and no half-written bytes. The spec
  caught a real prod bug on its first red: `IdbDriveSyncStore.save` mapped
  the `drive_store.js` CAS rejection by string-matching the Dart `toString`
  of the thrown plain JS object (`[object Object]` under dart2js) — the
  typed `DriveStoreConcurrencyException` never fired in the browser. The
  mapping now reads the rejection's `name` through interop (source-scan UT
  in `drive_store_js_test.dart` + the E2E CAS spec pin it). The E2E runs in
  the `browser-ext` CI leg, which now supplies the Flutter SDK so it can
  compile the bundle; `persistent_web_env.dart` annotates with meta's
  `@protected` (the identical foundation re-export) so the file is
  web-compilable by plain dart2js.
