# Vendored: wasm_run_flutter

- **Source fork**: https://github.com/IstiN/wasm_run `main` @ `345b8db`
  (`packages/wasm_run_flutter`) — this snapshot is byte-identical to that
  commit (verified by the gh-2878 fork diff).
- **Base**: upstream `wasm_run_flutter 0.1.0` (pub.dev, MIT — see LICENSE)
  with the local patches: iOS/macOS prebuilt framework wiring, committed
  Android jniLibs, stub/web implementations
  (`lib/wasm_run_flutter_stub.dart`).
- **Upstream latest**: 0.2.0+1 — porting the patches there is a dated
  deferral, see `docs/vendor.md`.
- **Consumers**: root `pubspec_overrides.yaml` and `flutter_app`
  `dependency_overrides` both point here via path.
