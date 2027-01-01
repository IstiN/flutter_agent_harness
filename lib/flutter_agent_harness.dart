/// Cross-platform AI agent harness for Dart and Flutter.
///
/// Ported architecture of pi-mono (`packages/ai` + `packages/agent`):
/// streaming provider adapters with an errors-as-events contract, an agent
/// loop with native tool calling, JSONL session persistence, and context
/// compaction. See GOAL.md for the full roadmap.
library;

export 'src/agent/agent.dart';
export 'src/agent/agent_loop.dart';
export 'src/agent/agent_tool.dart';
export 'src/agent/empty_completion.dart';
export 'src/agent/misuse_breaker.dart';
export 'src/agent/loop_guard.dart';
export 'src/agent/poll_guard.dart';
export 'src/agent/image_registry.dart';
export 'src/agent/image_drop_ux.dart';
export 'src/agent/image_recovery.dart';
export 'src/agent/message_cap.dart';
export 'src/agent/stuck_tool.dart';
export 'src/agent/foreground_call_budget.dart';
export 'src/agent/tool_pairing.dart';
export 'src/agent/auto_compactor.dart'
    show
        AutoCompactor,
        AutoCompactorFactory,
        AutoCompactorHooks,
        AutoCompactorPass,
        AutoCompactorSources;
export 'src/agent/param_validator.dart';
export 'src/agent/tool_concurrency_gate.dart';
export 'src/agent/tool_registry.dart';
export 'src/agent/finalize_gate.dart';
export 'src/apps/js_app_errors.dart';
export 'src/approval/approval.dart';
export 'src/approval/approval_hook.dart';
export 'src/approval/bash_interceptor.dart';
export 'src/approval/bash_shape_redaction.dart';
export 'src/browser/bridge_protocol.dart';
export 'src/browser/llm_relay.dart';
export 'src/browser/providers_sync.dart';
export 'src/browser/browser_tools.dart';
export 'src/cancel_token.dart';
export 'src/dap/dap_hub_snapshot.dart';
export 'src/cli/agent_cli.dart';
export 'src/cli/browser_bridge_commands.dart';
export 'src/cli/chatgpt_credential_export.dart';
export 'src/cli/custom_providers.dart';
export 'src/cli/key_status.dart';
export 'src/cli/env_provider_preconfig.dart';
export 'src/cli/provider_tuning_seed.dart';
export 'src/cli/model_switch_coherence.dart';
export 'src/model_roles/provider_key_resolver.dart';
export 'src/cli/config_command.dart';
export 'src/config/config_service.dart';
export 'src/config/config_tool.dart';
export 'src/cli/cli_args.dart';
export 'src/cli/cli_config.dart'
    show
        CliConfig,
        TrajectorySection,
        applyProviderTimeoutEnvOverride,
        loadCliConfig,
        loadProjectCompactionEngine,
        loadProjectCompactionTuning,
        compactionTuningEnvOverride,
        loadProjectContextWindowCap,
        resolveContextWindowCap,
        loadProjectLoggingSection,
        loadProjectMemoryConfig,
        loadProjectCubeSettings,
        loadProjectTrajectorySection,
        parseLoggingSection,
        parseProviderTimeouts,
        resolveStartupCubeSource;
export 'src/logging/log_level.dart' show LogCategory, LogLevel;
export 'src/logging/log_pattern.dart'
    show
        LogEvent,
        LogPattern,
        defaultLogTimeFormat,
        formatLogElapsed,
        formatLogTime;
export 'src/logging/log_settings.dart'
    show LoggingConfig, ResolvedLogSettings, logLinePasses, resolveLogSettings;
export 'src/config/app_config_sections.dart';
export 'src/cli/pi_mode.dart';
export 'src/cli/links_config.dart'
    show
        LinksConfig,
        defaultApkGodUrl,
        defaultApkStandardUrl,
        defaultAppStoreUrl,
        defaultSiteUrl,
        defaultTestFlightUrl;
export 'src/cli/tui_status_line.dart'
    show
        LaidSegment,
        StatusLineConfig,
        StatusLineGaugeLevel,
        StatusLineGit,
        StatusLineRoleKey,
        StatusLineSegmentOptions,
        StatusLineSeparator,
        StatusLineSeparatorStyle,
        StatusLineSnapshot,
        StatusLineSpec,
        StatusSpan,
        TuiSectionConfig,
        TuiStatusLine,
        abbreviateSegmentPath,
        formatStatusLineClock,
        formatStatusLineDuration,
        formatStatusLinePercent,
        getSeparator,
        kStatusLinePresetNames,
        kStatusLinePresets,
        kStatusLineRoles,
        kStatusLineSegmentIds,
        kStatusLineSegments,
        parseGitStatusPorcelain,
        parseSegmentOptions,
        parseStatusLineConfig,
        parseStatusLineSeparator,
        parseTuiSection,
        renderStatusLine,
        renderStatusLineSpans,
        resolveStatusLineSpec,
        statusLineBrandFadeT,
        statusLineGaugeLevel,
        statusLineGaugeMinWidth,
        statusLineStyle;
export 'src/cli/links_surface.dart'
    show
        StoreBannerView,
        appStoreBlockEndMarker,
        appStoreBlockStartMarker,
        appStoreHeaderEndMarker,
        appStoreHeaderStartMarker,
        appStoreHeroEndMarker,
        appStoreHeroStartMarker,
        renderAppStoreBlockHtml,
        renderAppStoreHeaderBadgeHtml,
        renderAppStoreHeroCtaHtml;
export 'src/cli/cli_help.dart';
export 'src/cli/hep.dart';
export 'src/cli/stream_json.dart';
export 'src/cli/folder_model_state.dart';
export 'src/cli/log_file_tee.dart';
export 'src/cli/sigint_action.dart';
export 'src/cli/key_event.dart';
export 'src/cli/console_line_decoder.dart';
export 'src/cli/prompt_templates.dart';
export 'src/cli/tui_mouse_mode.dart';
export 'src/cli/resumed_context_cache.dart';
export 'src/compaction/branch_summarization.dart';
export 'src/compaction/cache_policy.dart';
export 'src/compaction/host_wiring.dart';
export 'src/compaction/compaction.dart';
export 'src/compaction/handoff_digest.dart';
export 'src/compaction/summary_sanitizer.dart';
export 'src/compaction/token_estimation.dart';
export 'src/compaction/bench_trigger.dart';
export 'src/compaction/emergency_relief.dart';
export 'src/compaction/tuning.dart';
export 'src/compaction/tuning_env.dart';
export 'src/compaction/working_set.dart';
export 'src/compaction/working_set_snapshot.dart';
export 'src/compaction/working_set_store.dart';
// gh-1742 review round 1, comment 3: `hasAnyReportedUsage` stays internal
// until a caller exists (gh-1232: the barrel is append-only — a
// speculative export is the wrong order). The E1 discrimination it
// enables ("no observation yet" vs "this provider never reports usage")
// lands with its consumer.
export 'src/compaction/context_pressure.dart' hide hasAnyReportedUsage;
export 'src/compaction/context_window_registry.dart';
// ── Compaction 2.0 hand-over (GOAL #2394; append-only) ──
export 'src/compaction/compaction_mode.dart';
export 'src/compaction/hand_over_trigger.dart';
export 'src/compaction/inbound_mail.dart';
export 'src/compaction/newest_user_turn.dart';
export 'src/compaction/overhead_calibration.dart';
export 'src/compaction/record_tag.dart';
export 'src/compaction/record_tag_echo.dart';
export 'src/compaction/request_snapshot.dart';
export 'src/compaction/soft_window.dart';
export 'src/compaction/structured/engine.dart' show HandOverPassMetrics;
export 'src/compaction/structured/hand_over.dart';
export 'src/compaction/structured/hand_over_dispose.dart';
export 'src/compaction/structured/hand_over_ladder.dart';
export 'src/context.dart';
export 'src/cube/cube.dart';
export 'src/env/delegating_execution_env.dart';
export 'src/env/execution_env.dart';
export 'src/env/job_log_ceiling.dart';
export 'src/env/job_log_redaction.dart';
export 'src/env/session_parse_executor.dart';
export 'src/a2a/a2a_client.dart';
export 'src/a2a/a2a_mail_gateway.dart';
export 'src/a2a/a2a_server.dart';
export 'src/env/memory_execution_env.dart';
export 'src/env/secrets_execution_env.dart';
export 'src/env/secret_presence.dart';
export 'src/env/session_vars_execution_env.dart';
export 'src/env/cwd_override_env.dart';
export 'src/env/boot_env_scrubber.dart';
export 'src/env/boot_env_scrub_execution_env.dart';
export 'src/event_stream.dart';
export 'src/exceptions.dart';
export 'src/hashline/hashline.dart';
export 'src/kaomoji_faces.dart';
export 'src/lsp/lsp.dart';
export 'src/mcp/mcp.dart';
export 'src/memory/harness_llm_provider.dart';
export 'src/memory/git_mirror.dart';
export 'src/memory_config.dart';
export 'src/memory/memory_controller.dart';
export 'src/memory/memory_tools.dart';
export 'src/messaging/agent_message.dart';
export 'src/messaging/fallback_messaging_repository.dart';
export 'src/messaging/inbox_wake_policy.dart';
export 'src/messaging/schedule_message_tool.dart';
export 'src/messaging/scheduled_messages.dart';
export 'src/messaging/scheduled_receipts.dart';
export 'src/messaging/file_messaging_repository.dart';
export 'src/messaging/messaging_repository.dart';
export 'src/messaging/fabric_config.dart';
export 'src/messaging/messaging_config.dart';
export 'src/messaging/chain_loop_guard.dart';
export 'src/messaging/chain_state_store.dart';
export 'src/messaging/hub_identity.dart';
export 'src/messaging/hub_transport.dart';
export 'src/messaging/hub_messaging_repository.dart';
export 'src/image_overflow.dart';
export 'src/model.dart';
export 'src/model_roles/model_roles.dart';
export 'src/model_roles/provider_model_binding.dart';
export 'src/model_roles/vision_models.dart';
export 'src/overflow.dart';
export 'src/power_config.dart';
export 'src/power_runner.dart';
export 'src/probable_overflow.dart';
export 'src/rate_limit_info.dart';
export 'src/providers/anthropic.dart';
export 'src/providers/aiin_auth.dart';
export 'src/providers/chatgpt_codex.dart';
export 'src/providers/chatgpt_codex_models.dart';
export 'src/providers/chatgpt_oauth.dart';
export 'src/providers/codex_transport.dart';
export 'src/providers/codemie_sso.dart';
export 'src/providers/copilot.dart';
export 'src/providers/copilot_device_flow.dart';
export 'src/providers/copilot_oauth.dart';
export 'src/providers/dial.dart';
export 'src/providers/google.dart';
export 'src/providers/models_endpoint.dart';
export 'src/providers/models_for_endpoint.dart';
export 'src/providers/openai_completions.dart';
export 'src/providers/openai_tool_name_codec.dart';
export 'src/providers/openrouter_oauth.dart';
export 'src/providers/provider_common.dart';
export 'src/providers/provider_tuning.dart';
export 'src/providers/quota.dart';
export 'src/providers/quota_codemie.dart';
export 'src/providers/quota_openrouter.dart';
export 'src/providers/quota_service.dart';
export 'src/providers/transient_retry_stream.dart';
export 'src/providers/remote_catalog.dart';
export 'src/providers/thinking.dart';
export 'src/providers/stall_taxonomy.dart';
export 'src/providers/conn_trace.dart';
export 'src/providers/stall_sentinel.dart';
export 'src/providers/stream_trace.dart';
export 'src/providers/silent_stream_policy.dart';
export 'src/redact/redaction_cli.dart';
export 'src/redact/redaction_hooks.dart';
export 'src/redact/redaction_pipeline.dart';
export 'src/redact/redaction_types.dart';
export 'src/spill/spill.dart';
export 'src/secrets/secret_redactor.dart';
export 'src/secrets/secrets_store.dart';
export 'src/secrets/secure_key_store.dart';
export 'src/session/agent_session_manager.dart';
export 'src/session/attach/file_attachment.dart';
export 'src/session/attach/file_presence_store.dart';
export 'src/session/attach/session_attachment.dart';
export 'src/session/attach/session_presence.dart';
export 'src/session/attach/session_lease.dart';
export 'src/session/chat_transcript.dart';
export 'src/session/obligations_ledger.dart';
export 'src/session/record_quarantine.dart';
export 'src/session_deadline.dart';
export 'src/session/session_record.dart';
export 'src/session/session_io_health.dart';
export 'src/session/session_repo.dart';
export 'src/session_retention.dart';
export 'src/session/session_storage.dart';
export 'src/session_io_retry.dart';
export 'src/session_seal.dart';
export 'src/session/session_grouping.dart';
export 'src/session/session_tree.dart';
export 'src/session/session_search.dart';
export 'src/session/session_chunk_reader.dart';
export 'src/session/windowed_session_storage.dart';
export 'src/session/session_catalog.dart';
export 'src/session/jsonl_session_catalog_store.dart';
export 'src/trajectory/formatters.dart';
export 'src/trajectory/timeline_range.dart';
export 'src/trajectory/timeline_projection.dart';
export 'src/trajectory/trajectory_record.dart';
export 'src/trajectory/event_projection.dart';
export 'src/trajectory/trajectory_layout.dart';
export 'src/trajectory/trajectory_preview.dart';
export 'src/trajectory/trajectory_blobs.dart';
export 'src/trajectory/trajectory_request_blobs.dart';
export 'src/trajectory/trajectory_snapshot.dart';
export 'src/trajectory/trajectory_snapshot_builder.dart';
export 'src/trajectory/trajectory_export.dart';
export 'src/trajectory/search_index.dart';
export 'src/trajectory/atif_export.dart';
export 'src/skills/skill_availability.dart';
export 'src/skills/skill_pointer.dart';
export 'src/skills/builtin_skills.dart';
export 'src/skills/operative_pins.dart';
export 'src/skills/skills.dart';
export 'src/skills/skills_freshness.dart';
export 'src/sse_decoder.dart';
export 'src/task/task.dart';
export 'src/task/subagent.dart';
export 'src/task/subagent_manager.dart';
export 'src/task/subagent_heartbeat.dart';
export 'src/task/delivery_slo.dart';
export 'src/task/subagent_tools.dart';
export 'src/task/subagent_scope.dart';
export 'src/task/child_session_io.dart';
export 'src/task/deliverables.dart' show deliverableArtifactRecordType;
export 'src/tools/ask_tool.dart';
export 'src/tools/obligation_tool.dart';
export 'src/tools/working_set_tool.dart';
export 'src/tools/session_search_tool.dart';
export 'src/tools/availability.dart';
export 'src/tools/availability_gate.dart';
export 'src/tools/others_tool.dart';
export 'src/tools/load_modes.dart';
export 'src/tools/archive_reader.dart';
export 'src/tools/bash_auto_background.dart';
export 'src/tools/builtin_tools.dart';
export 'src/tools/checkpoint_tool.dart';
export 'src/tools/dynamic_message_tool.dart';
export 'src/tools/image_pipeline.dart';
export 'src/tools/image_pipeline_executor.dart';
export 'src/tools/inspect_image.dart';
export 'src/tools/inspect_image_stitch.dart';
export 'src/tools/job_id_resolution.dart';
export 'src/tools/media_slot_configs.dart';
export 'src/tools/model_docs.dart';
export 'src/tools/mobile/mobile_tools.dart';
export 'src/tools/misuse_policy.dart';
export 'src/tools/password_prompt.dart';
export 'src/tools/read_selector.dart';
export 'src/tools/request_secret_tool.dart';
export 'src/tools/shell_jobs.dart';
export 'src/tools/sqlite/sqlite_reader.dart';
export 'src/tools/transcribe_audio.dart';
export 'src/tools/transcript_document.dart';
export 'src/prompts/project_context.dart';
export 'src/ttsr/ttsr.dart';
export 'src/plugins/plugin.dart';
export 'src/plugins/inspect_image_plugin.dart';
export 'src/plugins/transcribe_audio_plugin.dart';
export 'src/plugins/packages_config.dart';
export 'src/uploads.dart';
export 'src/prompt_tools/prompt_tools.dart';
export 'src/prompts/prompt_overrides.dart';
export 'src/prompts/shell_facts.dart';
export 'src/parity/settings_registry.dart';
export 'src/hosts/host_capability_profile.dart';
export 'src/hosts/host_wiring_builder.dart';
export 'src/hosts/host_agent_wiring.dart';
export 'src/hosts/host_extension_api.dart';
export 'src/hosts/app_host_profile.dart';
// ── telemetry ──
export 'src/telemetry/agent_telemetry.dart';
export 'src/types.dart';
export 'src/user_text.dart';
export 'src/usage/run_usage_line.dart';
export 'src/usage/usage_chain.dart';
export 'src/usage/usage_fold.dart';
export 'src/usage/usage_hygiene.dart';
export 'src/usage/usage_ledger.dart';
export 'src/usage/usage_ledger_io.dart';
export 'src/usage/usage_log_line.dart';
export 'src/usage_summary.dart';
export 'src/utils/path_text.dart';
export 'src/wire/wire_adapter.dart';
export 'src/wire/wire_protocol.dart';
export 'src/wire/wire_serve.dart';
export 'src/web_search/web_search.dart';
// ── viewport ──
export 'src/viewport/follow_mode.dart';
// ── decisions ──
export 'src/decisions/decisions.dart';
// ── dap ──
export 'src/hub/dap_invite_import.dart';
export 'src/hub/dap_join_bundle.dart';
// ── network connector ──
export 'src/network/connector/connector_mux.dart';
export 'src/network/connector/device_registry.dart';
export 'src/network/connector/envelope.dart';
export 'src/network/connector/exposure_acl.dart';
export 'src/network/connector/machine_connector.dart';
export 'src/network/connector/offline_outbox.dart';
export 'src/network/connector/presence_engine.dart';
export 'src/network/connector/upstream_client.dart';
export 'src/network/connector/device_dm_keys.dart';
export 'src/network/connector/connector_daemon_protocol.dart';
export 'src/network/connector/multi_session_connector_host.dart';
export 'src/network/connector/catalog_poller.dart';
// ── network DM delivery (#2214; append-only) ──
export 'src/network/connector/device_dm.dart';
export 'src/cli/network_presence.dart';
export 'src/cli/wake_executable.dart';

// ── product workspace ──
export 'src/product/fa_product_config.dart';
export 'src/product/fa_product_svg_icon.dart';
export 'src/product/product_storage_coordinator.dart';

// ── cloud drive ──
export 'src/cloud/jsr_drive_sync_provider.dart';
export 'src/cloud/drive_contract.dart';
export 'src/cloud/drive_sync_store.dart';
export 'src/cloud/drive_sync_engine.dart';
export 'src/runtime/runtime_protocol.dart';
export 'src/runtime/runtime_transport.dart';
export 'src/runtime/drive_worker_runtime.dart';
export 'src/runtime/drive_engine_client.dart';
export 'src/runtime/inline_transport.dart';
export 'src/runtime/drive_container_env.dart';
export 'src/runtime/prepared_markdown.dart';
export 'src/runtime/agent_view_model.dart';
export 'src/runtime/agent_runtime_protocol.dart';
export 'src/runtime/agent_worker_runtime.dart';
export 'src/runtime/agent_runtime_client.dart';

export 'src/cloud/hydrating_env.dart';
export 'src/cloud/session_sync_contract.dart';
export 'src/cloud/cloud_session_synchronizer.dart';
export 'src/cloud/cloud_session_repo.dart';
export 'src/cloud/provider_readiness.dart';
export 'src/cloud/drive_provider_contract_checks.dart';

// ── remote drive (gh-2573, v4 JSR-extension seam) ──
export 'src/drive/drive_config.dart';
export 'src/drive/drive_provider.dart';
export 'src/drive/env_local_drive_store.dart';
export 'src/drive/jsr_drive_bridge.dart';
export 'src/drive/local_drive_store.dart';

// ── voice live (#2813; append-only) ──
export 'src/voice/voice_live.dart';
