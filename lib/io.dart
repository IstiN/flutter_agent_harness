/// `dart:io`-backed execution environment for VM, desktop, and mobile.
///
/// Separate entry point so the core library (`flutter_agent_harness.dart`)
/// stays pure Dart and web-compilable. Import this only from platform code
/// that is allowed to touch `dart:io`.
library;

export 'src/cli/cli_config.dart'
        // #2546 W1-1: promoted save-merge helpers (@internal, used by the
        // now-separate config_save_merge.dart library) must not leak into
        // this barrel's public API.
        hide
        atomicConfigWrite,
        mergeWithOnDisk,
        serializedConfigWrite;
export 'src/cli/aiin_connect_server.dart';
export 'src/cli/chatgpt_oauth_server.dart';
export 'src/cli/codemie_sso_server.dart';
export 'src/cli/headless_prompt.dart';
export 'src/cli/headless_provider_key.dart';
export 'src/cli/startup.dart';
// Conditional: shift_hid.dart and the sqlite3 engine pull in dart:ffi,
// which does not compile on the web — web consumers of lib/io.dart (e.g.
// embedded Flutter players importing the OAuth server) get no-op stubs.
export 'src/cli/shift_hid_stub.dart'
    if (dart.library.io) 'src/cli/shift_hid.dart';
export 'src/cli/openrouter_oauth_server.dart';
export 'src/cli/network_oauth_io.dart';
export 'src/cli/network_store_io.dart';
export 'src/cli/prompt_overrides_io.dart';
export 'src/cli/ext_engine_process.dart';
export 'src/env/isolate_session_parse_executor.dart';
export 'src/env/session_parse_executor.dart';
export 'src/tools/isolate_image_pipeline_executor.dart';
export 'src/env/free_space_io.dart';
export 'src/env/fd_limit_stub.dart'
    if (dart.library.ffi) 'src/env/fd_limit_io.dart';
export 'src/env/bash_guard_io.dart';
export 'src/env/shell_identity_io.dart';
export 'src/env/io_execution_env.dart';
export 'src/memory/git_mirror_io.dart';
export 'src/hub/local_hub.dart';
export 'src/messaging/hub_transport.dart';
export 'src/messaging/io_hub_transport.dart';
export 'src/lsp/io_lsp_transport.dart';
export 'src/mcp/io_mcp_transport.dart';
export 'src/power/io_power_runner.dart';
export 'src/providers/conn_trace_io.dart';
export 'src/providers/proxy_connector_io.dart';
export 'src/providers/stall_sentinel_io.dart';
export 'src/providers/stream_trace_io.dart';
export 'src/secrets/secure_key_store_io.dart';
export 'src/session/attach/pid_probe_io.dart';
export 'src/telemetry/file_agent_telemetry_sink.dart';
export 'src/tools/sqlite/sqlite3_engine_stub.dart'
    if (dart.library.io) 'src/tools/sqlite/sqlite3_engine.dart';
// Machine connector IO surface (issue #2062): the dart:io WS transport +
// device enrollment/ticket client. Connector core stays pure Dart — this
// never enters lib/flutter_agent_harness.dart.
export 'src/network/connector/device_transport_io.dart';
export 'src/network/connector/connector_daemon_io.dart';
// gh-2605 rework: `ensureConnectorDaemonRunning` is @internal (bin/-layer
// composition boundary) — the #2546 W1-1 rule hides promoted internal
// helpers from the barrel's public API; `bin/fah_network.dart` and the
// recovery tests import the library directly.
export 'src/network/connector/connector_daemon_recovery_io.dart'
    hide ensureConnectorDaemonRunning;
export 'src/network/connector/connector_autostart_io.dart';
export 'src/network/connector/connector_autostart_backfill_io.dart';
export 'src/voice/voice_audio_io.dart';

export 'src/runtime/file_drive_sync_store.dart';
export 'src/runtime/native_worker_transport.dart';
export 'src/runtime/native_agent_worker_transport.dart';
export 'src/runtime/drive_container_env.dart';
