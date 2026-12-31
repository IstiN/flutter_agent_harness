// Web-safe variant of the flutter_agent_memory surface.
//
// The package's main barrel is ffi-hostile since 0.4.0: `src/search.dart`
// exports `memory_embedding_index.dart` (sqlite3 → dart:ffi) and
// `memory_hybrid_search.dart` (imports the index), and dart2js rejects the
// whole graph. `dart:io` imports, in contrast, survive the web compile
// (0.3.1 exported `command_registry.dart` / `input_loader.dart` and the
// product web build stayed green) — so only the ffi taint is routed around.
//
// This file re-exports exactly the main-barrel surface with `search.dart`
// enumerated per-file: everything 0.3.1 exposed, plus the web-safe
// embedding *provider* contract (`memory_embedding_provider.dart`,
// `memory_openai_embedding_provider.dart` — pure Dart + package:http).
// The index/hybrid surface is opt-in on the VM only (`fam_io.dart`); the
// harness references none of it (memory search stays lexical on web).
//
// Kept in lockstep with the package barrel by
// `test/memory/fam_web_safety_guard_test.dart`.
export 'package:flutter_agent_memory/src/agents/agents.dart';
export 'package:flutter_agent_memory/src/core/core.dart';
export 'package:flutter_agent_memory/src/llm/llm.dart';
export 'package:flutter_agent_memory/src/models/models.dart';
export 'package:flutter_agent_memory/src/overview/memory_overview.dart';
export 'package:flutter_agent_memory/src/policy/memory_policy.dart';
export 'package:flutter_agent_memory/src/storage/storage.dart';
export 'package:flutter_agent_memory/src/cli/command_registry.dart';
export 'package:flutter_agent_memory/src/cli/skill_help.dart';
export 'package:flutter_agent_memory/src/utils/date_utils.dart';
export 'package:flutter_agent_memory/src/utils/frontmatter.dart';
export 'package:flutter_agent_memory/src/utils/input_loader.dart';
export 'package:flutter_agent_memory/src/utils/memory_utils.dart';
export 'package:flutter_agent_memory/src/utils/slugify.dart';

// search.dart, minus the ffi-tainted index/hybrid exports.
export 'package:flutter_agent_memory/src/search/kb_search_engine.dart';
export 'package:flutter_agent_memory/src/search/kb_search_result.dart';
export 'package:flutter_agent_memory/src/search/kb_text_search_result.dart';
export 'package:flutter_agent_memory/src/search/memory_search.dart';
export 'package:flutter_agent_memory/src/search/memory_aliases.dart';
export 'package:flutter_agent_memory/src/search/memory_text_normalizer.dart';
export 'package:flutter_agent_memory/src/search/memory_embedding_provider.dart';
export 'package:flutter_agent_memory/src/search/memory_openai_embedding_provider.dart';
