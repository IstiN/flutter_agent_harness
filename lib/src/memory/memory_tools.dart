/// Agent tools for durable cross-session memory: `memory_add`, `memory_search`,
/// `memory_list`, `memory_update`, `memory_delete`. Registered when a
/// [MemoryController] is available.
library;

import 'package:flutter_agent_memory/flutter_agent_memory.dart';

import '../agent/agent_loop.dart';
import '../agent/agent_tool.dart';
import '../approval/approval.dart';
import 'memory_controller.dart';

/// Returns the memory tools backed by [controller].
/// Writes (`add`/`update`/`delete`) are write-tier; search/list are read-tier.
/// [onChanged] fires after every successful memory mutation — hosts use it
/// to refresh the prompt's cached `<memory>` section.
List<AgentTool> memoryTools(
  MemoryController? controller, {
  void Function()? onChanged,
}) {
  if (controller == null) return const [];
  return [
    _memoryAddTool(controller, onChanged),
    _memorySearchTool(controller),
    _memoryListTool(controller),
    _memoryUpdateTool(controller, onChanged),
    _memoryDeleteTool(controller, onChanged),
  ];
}

/// `memory_delete` — remove by stable id OR exact normalized text.
AgentTool _memoryDeleteTool(
  MemoryController controller,
  void Function()? onChanged,
) {
  return AgentTool(
    name: 'memory_delete',
    description:
        'Delete a stale, wrong, or obsolete entry from long-term memory. '
        'Pass the stable id from memory_list/search, or the exact stored '
        'text when the id is unavailable. Prefer deleting over rewriting '
        'when the fact no longer holds at all.',
    parameters: {
      'type': 'object',
      'properties': {
        'id': {
          'type': 'string',
          'description': 'The memory entry id (from memory_list/search).',
        },
        'text': {
          'type': 'string',
          'description':
              'Exact stored memory text; deletes every matching entry. '
              'Use either id or text, never both.',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description': 'Restrict deletion to one scope; default scans both.',
        },
      },
    },
    tier: ApprovalTier.write,
    execute: (args, cancelToken, onUpdate) async {
      final id = (args['id'] as String? ?? '').trim();
      final text = (args['text'] as String? ?? '').trim();
      if (id.isEmpty == text.isEmpty) {
        return ToolExecutionResult.text(
          'error: exactly one of id or text is required',
        );
      }
      final scope = args['scope'] as String?;
      if (id.isNotEmpty) {
        final deletedScope = await controller.delete(id, scope: scope);
        if (deletedScope == null) {
          return ToolExecutionResult.text('error: no memory entry with id $id');
        }
        onChanged?.call();
        return ToolExecutionResult.text('deleted memory ($deletedScope): $id');
      }
      final deleted = await controller.deleteByText(text, scope: scope);
      if (deleted == null || deleted.isEmpty) {
        return ToolExecutionResult.text(
          'error: no memory entry with that exact text',
        );
      }
      onChanged?.call();
      return ToolExecutionResult.text(
        'deleted memory (${deleted.scopes.join(', ')}) by text: '
        '${deleted.ids.join(', ')}',
      );
    },
  );
}

/// `memory_update` — correct an existing entry in place, preserving its id.
AgentTool _memoryUpdateTool(
  MemoryController controller,
  void Function()? onChanged,
) {
  return AgentTool(
    name: 'memory_update',
    description:
        'Update an existing long-term memory entry by id, preserving the id. '
        'Use this to refine or supersede a fact instead of adding another '
        'near-duplicate. Pass text, tags, or both.',
    parameters: {
      'type': 'object',
      'properties': {
        'id': {
          'type': 'string',
          'description': 'The stable memory entry id from memory_list/search.',
        },
        'text': {
          'type': 'string',
          'description': 'Replacement self-contained fact.',
        },
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
          'description':
              'Replacement tags. Use sensitive for addresses/contact facts.',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description':
              'Restrict the lookup to one scope; default scans both.',
        },
      },
      'required': ['id'],
    },
    tier: ApprovalTier.write,
    execute: (args, cancelToken, onUpdate) async {
      final id = (args['id'] as String? ?? '').trim();
      if (id.isEmpty) {
        return ToolExecutionResult.text('error: id is required');
      }
      final rawText = args['text'] as String?;
      final text = rawText?.trim();
      if (text != null && text.isEmpty) {
        return ToolExecutionResult.text('error: text must not be empty');
      }
      final rawTags = args['tags'];
      final tags = rawTags is List ? rawTags.cast<String>() : null;
      if (text == null && tags == null) {
        return ToolExecutionResult.text('error: text or tags is required');
      }
      final scope = args['scope'] as String?;
      final entry = await controller.update(
        id,
        text: text,
        tags: tags,
        scope: scope,
      );
      if (entry == null) {
        return ToolExecutionResult.text('error: no memory entry with id $id');
      }
      onChanged?.call();
      return ToolExecutionResult.text(
        'updated memory (${entry.scope}) id=${entry.id}: ${entry.displayLine}',
      );
    },
  );
}

/// `memory_add` — store a durable fact in long-term memory.
AgentTool _memoryAddTool(
  MemoryController controller,
  void Function()? onChanged,
) {
  return AgentTool(
    name: 'memory_add',
    // The policy text lives in the flutter_agent_memory repo
    // (docs/memory/memory_add_policy.md — durable facts only, the
    // supersede rule for solved problems, project scope = PUBLIC via
    // git). One source of truth; a sync test in the package keeps the
    // constant identical to the document.
    description: MemoryPolicy.memoryAddPolicy,
    parameters: {
      'type': 'object',
      'properties': {
        'text': {
          'type': 'string',
          'description': 'The memory content — a concise, self-contained fact.',
        },
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
          'description':
              'Optional tags for categorization and retrieval. Use sensitive '
              'for addresses, contact details, or other private facts.',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description': 'Where to store: project (default) or user (global).',
        },
      },
      'required': ['text'],
    },
    tier: ApprovalTier.write,
    execute: (args, cancelToken, onUpdate) async {
      final text = args['text'] as String? ?? '';
      if (text.trim().isEmpty) {
        return ToolExecutionResult.text('error: text is required');
      }
      final tags = (args['tags'] as List?)?.cast<String>() ?? const [];
      final scope = args['scope'] as String? ?? 'project';
      final entry = await controller.add(
        text: text.trim(),
        tags: tags,
        scope: scope,
      );
      onChanged?.call();
      return ToolExecutionResult.text(
        'saved memory (${entry.scope}) id=${entry.id}: ${entry.displayLine}',
      );
    },
  );
}

/// `memory_search` — search long-term memory for relevant facts.
AgentTool _memorySearchTool(MemoryController controller) {
  return AgentTool(
    name: 'memory_search',
    description:
        'Search long-term memory for relevant facts, preferences, '
        'or past decisions. Use proactively before tasks that might benefit '
        'from prior context. Every result carries its stable id for update '
        'or delete.',
    parameters: {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description': 'What to search for — a question, topic, or keyword.',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description': 'Restrict the search to one scope.',
        },
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
          'description':
              'Any-of tag filter, e.g. [sensitive] for private facts.',
        },
      },
      'required': ['query'],
    },
    tier: ApprovalTier.read,
    execute: (args, cancelToken, onUpdate) async {
      final query = args['query'] as String? ?? '';
      if (query.trim().isEmpty) {
        return ToolExecutionResult.text('error: query is required');
      }
      final entries = await controller.search(
        query.trim(),
        scope: args['scope'] as String?,
        tags: (args['tags'] as List?)?.cast<String>(),
      );
      if (entries.isEmpty) {
        return ToolExecutionResult.text('no memories found for "$query"');
      }
      final lines = [for (final e in entries) '${e.scope}: ${e.toolLine}'];
      return ToolExecutionResult.text(
        '${entries.length} memor${entries.length == 1 ? 'y' : 'ies'} '
        'found:\n${lines.join('\n')}',
      );
    },
  );
}

/// `memory_list` — list recent long-term memory entries.
AgentTool _memoryListTool(MemoryController controller) {
  return AgentTool(
    name: 'memory_list',
    description:
        'List long-term memory entries. Use all=true for "show everything '
        'you remember about me"; filter by tags (including the reserved '
        'sensitive marker) or scope. Every result carries its stable id.',
    parameters: {
      'type': 'object',
      'properties': {
        'limit': {
          'type': 'integer',
          'description': 'Max entries to return (default 20; ignored by all).',
        },
        'all': {
          'type': 'boolean',
          'description': 'Return every matching entry, not just the first 20.',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description': 'Restrict the listing to one scope.',
        },
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Any-of tag filter, e.g. [sensitive].',
        },
      },
    },
    tier: ApprovalTier.read,
    execute: (args, cancelToken, onUpdate) async {
      final all = args['all'] as bool? ?? false;
      final limit = all ? null : (args['limit'] as int? ?? 20);
      final entries = await controller.list(
        limit: limit,
        scope: args['scope'] as String?,
        tags: (args['tags'] as List?)?.cast<String>(),
      );
      if (entries.isEmpty) {
        return ToolExecutionResult.text('no memories stored yet');
      }
      final lines = [for (final e in entries) '${e.scope}: ${e.toolLine}'];
      return ToolExecutionResult.text(
        '${entries.length} memor${entries.length == 1 ? 'y' : 'ies'}:\n'
        '${lines.join('\n')}',
      );
    },
  );
}
