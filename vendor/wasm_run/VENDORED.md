# Vendored: wasm_run

- **Source fork**: https://github.com/IstiN/wasm_run `main` @ `345b8db`
  (`packages/wasm_run`) — this snapshot is byte-identical to that commit
  (verified by the gh-2878 fork diff; the fork is the publishing vehicle
  for this exact payload, see its `ISTI_FORK.md`).
- **Base**: upstream `wasm_run 0.1.0+2` (pub.dev, MIT — see LICENSE) with
  the local patches: flutter_rust_bridge 1.x bindings, committed
  `native/Cargo.lock` + `.cargo` config, `bin/setup.dart`, local library
  locator.
- **Why vendored (not hosted)**: the iOS framework download path upstream
  is gone — the jniLibs/native artifacts strategy requires the committed
  payload (see `docs/vendor.md` and `.gitignore`).
- **Upstream latest**: 0.2.0+2 (flutter_rust_bridge 2.x + native assets) —
  porting the patches there is a dated deferral, see `docs/vendor.md`.
- **Consumers**: root `pubspec_overrides.yaml` and `flutter_app`
  `dependency_overrides` both point here via path.
