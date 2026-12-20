// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// Reusable UI for apps embedding the Fa agent: the Fa brand theme and the
/// ready-made provider/model settings widgets, with host-side theme
/// ([FaUiTheme]) and string ([FaUiStrings]) customization.
library;

export 'src/chat/agents_section.dart';
export 'src/chat/approval_ui.dart';
export 'src/chat/asr_transcript.dart';
export 'src/chat/speech_playback.dart';
export 'src/chat/speech_text.dart';
export 'src/chat/ask_ui.dart';
export 'src/chat/chat_composer.dart';
export 'src/chat/chat_composer_draft.dart';
export 'src/chat/chat_surface_handlers.dart';
export 'src/chat/chat_message_tile.dart';
export 'src/chat/chat_strings.dart';
export 'src/chat/compaction_card.dart';
export 'src/chat/fa_chat_delta.dart';
export 'src/chat/fa_chat_delta_publisher.dart';
export 'src/chat/fa_chat_delta_source.dart';
export 'src/chat/fa_chat_transcript_synchronizer.dart';
export 'src/chat/fa_glyphs.dart';
export 'src/chat/fa_chat_features.dart';
export 'src/chat/fa_chat_host.dart';
export 'src/chat/fa_adaptive_header.dart';
export 'src/chat/fa_chat_screen.dart';
export 'src/chat/fa_chat_service.dart';
export 'src/chat/fa_kaomoji.dart';
export 'src/chat/fa_run_status_row.dart';
export 'src/chat/run_phase.dart';
export 'src/chat/markdown_style.dart';
export 'src/chat/media_player.dart';
export 'src/chat/media_tool_names.dart';
export 'src/chat/secret_request_sheet.dart';
export 'src/chat/upload_utils.dart';
export 'src/chat/fa_duo_control_rail.dart';
export 'src/chat/fa_duo_layout.dart';
export 'src/host_config.dart';
export 'src/providers/add_provider_picker.dart';
export 'src/providers/provider_marks.dart';
export 'src/providers/connection.dart';
export 'src/providers/copilot_connect_sheet.dart';
export 'src/providers/default_chat_model.dart';
export 'src/providers/llm_config_mapping.dart';
export 'src/providers/media_models_section.dart';
export 'src/providers/media_slot_picker_page.dart';
export 'src/providers/openrouter_oauth_button.dart';
export 'src/providers/provider_editor_page.dart';
export 'src/providers/provider_preset.dart';
export 'src/providers/providers_section.dart';
export 'src/providers/quota_gauge.dart';
export 'src/providers/sso_flows.dart';
export 'src/providers/task_models_section.dart';
export 'src/providers/unified_model_picker.dart';
export 'src/providers/voice_presets.dart';
export 'src/stores/keychain_store.dart';
export 'src/stores/media_models_store.dart';
export 'src/stores/provider_registry.dart';
export 'src/stores/session_keys_store.dart';
export 'src/stores/task_models_store.dart';
export 'src/stores/versioned_store_file.dart';
export 'src/strings/fa_ui_strings.dart';
export 'src/trajectory/trajectory_cell.dart';
export 'src/trajectory/trajectory_cell_assistant.dart';
export 'src/trajectory/trajectory_cell_compacted.dart';
export 'src/trajectory/trajectory_cell_context.dart';
export 'src/trajectory/trajectory_cell_system.dart';
export 'src/trajectory/trajectory_cell_tool.dart';
export 'src/trajectory/trajectory_cell_user.dart';
export 'src/trajectory/trajectory_controller.dart';
export 'src/trajectory/trajectory_details.dart';
export 'src/trajectory/trajectory_feed.dart';
export 'src/trajectory/trajectory_group_header.dart';
export 'src/trajectory/trajectory_panel.dart';
export 'src/trajectory/trajectory_details_tabs.dart';
export 'src/trajectory/trajectory_strings.dart';
export 'src/trajectory/trajectory_table.dart';
export 'src/trajectory/trajectory_toolbar.dart';
export 'src/trajectory/trajectory_view.dart';
export 'src/trajectory/trajectory_timeline.dart';
export 'src/trajectory/trajectory_turn.dart';
export 'src/trajectory/trajectory_turn_header.dart';
export 'src/theme/app_theme.dart';
export 'src/theme/fa_ui_theme.dart';
export 'src/theme/fa2_theme.dart';
export 'src/theme/fa2_tokens.dart';
export 'src/theme/fa2_typography.dart';
export 'src/utils/page_presentation.dart';
export 'src/utils/vision_models.dart';
export 'src/widgets/model_id_field.dart';
export 'src/widgets/model_list_picker.dart';
export 'src/widgets/pane_resize_handle.dart';
export 'src/widgets/settings_scaffold.dart';
export 'src/widgets/snackbars.dart';
export 'src/widgets/fa2_adaptive.dart';
export 'src/widgets/fa2_controls.dart';
export 'src/widgets/fa_icon_action_button.dart';
export 'src/widgets/fa_icon_action_band.dart';
export 'src/widgets/fa_logo.dart';
export 'src/widgets/fa2_section_eyebrow.dart';
export 'src/widgets/fa_icons.dart';
export 'src/widgets/fa_route_header.dart';

// ── voice live (#2813) ──
export 'src/voice/fa_voice_live_overlay.dart';
