/// Agent tools for durable cross-session memory: `memory_add`, `memory_preview`,
/// `memory_search`, `memory_list`, `memory_update`, `memory_merge`,
/// `memory_delete`. Registered when a [MemoryController] is available.
library;

import 'fam_api.dart';

import '../agent/agent_loop.dart';
import '../agent/agent_tool.dart';
import '../approval/approval.dart';
import 'memory_controller.dart';

/// Returns the memory tools backed by [controller].
/// Writes (`add`/`update`/`merge`/`delete`) are write-tier; preview, search
/// and list are read-tier.
/// [onChanged] fires after every successful memory mutation — hosts use it
/// to refresh the prompt's cached `<memory>` section.
List<AgentTool> memoryTools(
  MemoryController? controller, {
  void Function()? onChanged,
}) {
  if (controller == null) return const [];
  return [
    _memoryAddTool(controller, onChanged),
    _memoryPreviewTool(controller),
    _memorySearchTool(controller),
    _memoryListTool(controller),
    _memoryUpdateTool(controller, onChanged),
    _memoryMergeTool(controller, onChanged),
    _memoryDeleteTool(controller, onChanged),
  ];
}

/// `memory_merge` — fold duplicate entries into one kept id.
AgentTool _memoryMergeTool(
  MemoryController controller,
  void Function()? onChanged,
) {
  return AgentTool(
    name: 'memory_merge',
    description:
        'Merge duplicate memory entries into keep_id. Tags (and relations) '
        'are unioned, drop_ids are tombstoned recoverably, and the kept id '
        'stays stable. Use memory_list/search to find the duplicates first.',
    parameters: {
      'type': 'object',
      'properties': {
        'keep_id': {'type': 'string', 'description': 'The entry id to keep.'},
        'drop_ids': {
          'type': 'array',
          'items': {'type': 'string'},
          'minItems': 1,
          'description': 'Entry ids to merge into keep_id and tombstone.',
        },
        'merge_tags': {
          'type': 'boolean',
          'description': 'Union tags from dropped entries (default true).',
        },
        'append_text': {
          'type': 'boolean',
          'description':
              'Append dropped texts when not already contained (default false).',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description':
              'Restrict the lookup to one scope; default scans both.',
        },
      },
      'required': ['keep_id', 'drop_ids'],
    },
    tier: ApprovalTier.write,
    execute: (args, cancelToken, onUpdate) async {
      final keepId = (args['keep_id'] as String? ?? '').trim();
      final rawDropIds = args['drop_ids'];
      final dropIds = rawDropIds is List
          ? [for (final id in rawDropIds.cast<String>()) id.trim()]
          : <String>[];
      dropIds.removeWhere((id) => id.isEmpty);
      if (keepId.isEmpty) {
        return ToolExecutionResult.text('error: keep_id is required');
      }
      if (dropIds.isEmpty) {
        return ToolExecutionResult.text('error: drop_ids is required');
      }
      final MemoryMergeOutcome? outcome;
      try {
        outcome = await controller.merge(
          keepId,
          dropIds,
          mergeTags: args['merge_tags'] as bool? ?? true,
          appendText: args['append_text'] as bool? ?? false,
          scope: args['scope'] as String?,
        );
      } on Object catch (error) {
        return ToolExecutionResult.text('error: $error');
      }
      if (outcome == null) {
        return ToolExecutionResult.text(
          'error: no memory entry with id $keepId',
        );
      }
      onChanged?.call();
      final removed = outcome.removedIds.isEmpty
          ? 'none (no matching drop ids)'
          : outcome.removedIds.join(', ');
      return ToolExecutionResult.text(
        'merged memory (${outcome.entry.scope}) id=${outcome.entry.id}: '
        '${outcome.entry.displayLine}; removed: $removed',
      );
    },
  );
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
          'description': 'Replacement tags.',
        },
        'sensitive': {
          'type': 'boolean',
          'description':
              'Set the first-class sensitive flag. Omit to preserve the '
              'current marking.',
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
      final sensitive = args['sensitive'] as bool?;
      if (text == null && tags == null && sensitive == null) {
        return ToolExecutionResult.text(
          'error: text, tags, or sensitive is required',
        );
      }
      final scope = args['scope'] as String?;
      final entry = await controller.update(
        id,
        text: text,
        tags: tags,
        scope: scope,
        sensitive: sensitive,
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
          'description': 'Optional tags for categorization and retrieval.',
        },
        'sensitive': {
          'type': 'boolean',
          'description':
              'Mark addresses, contact details, or other private facts. '
              'Filterable in memory_list/search.',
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
      final sensitive = args['sensitive'] as bool? ?? false;
      final outcome = await controller.remember(
        text: text.trim(),
        tags: tags,
        scope: scope,
        sensitive: sensitive,
      );
      if (!outcome.created) {
        return ToolExecutionResult.text(
          'already stored (${outcome.matchedBy ?? 'duplicate'}) '
          'id=${outcome.entry.id}: ${outcome.entry.displayLine}',
        );
      }
      onChanged?.call();
      return ToolExecutionResult.text(
        'saved memory (${outcome.entry.scope}) id=${outcome.entry.id}: '
        '${outcome.entry.displayLine}',
      );
    },
  );
}

/// `memory_preview` — dry-run a note write, including enrichment.
AgentTool _memoryPreviewTool(MemoryController controller) {
  return AgentTool(
    name: 'memory_preview',
    description:
        'Preview exactly what memory_add would store, without writing. Call '
        'this first when a fact is non-trivial or the user should confirm it; '
        'the result also says whether an existing entry already matches.',
    parameters: {
      'type': 'object',
      'properties': {
        'text': {
          'type': 'string',
          'description': 'The fact that would be stored.',
        },
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Optional tags that would be stored.',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description': 'Where memory_add would store it.',
        },
        'sensitive': {
          'type': 'boolean',
          'description': 'Whether the previewed write is marked sensitive.',
        },
      },
      'required': ['text'],
    },
    tier: ApprovalTier.read,
    execute: (args, cancelToken, onUpdate) async {
      final text = args['text'] as String? ?? '';
      if (text.trim().isEmpty) {
        return ToolExecutionResult.text('error: text is required');
      }
      final outcome = await controller.preview(
        text: text.trim(),
        tags: (args['tags'] as List?)?.cast<String>() ?? const [],
        scope: args['scope'] as String? ?? 'project',
        sensitive: args['sensitive'] as bool? ?? false,
      );
      if (!outcome.created) {
        return ToolExecutionResult.text(
          'would match existing (${outcome.matchedBy ?? 'duplicate'}) '
          'id=${outcome.entry.id}: ${outcome.entry.displayLine}',
        );
      }
      return ToolExecutionResult.text(
        'would save memory (${outcome.entry.scope}) id=${outcome.entry.id}: '
        '${outcome.entry.displayLine}',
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
        'from prior context. Pass tags without a query to retrieve every '
        'entry carrying any of those tags in one call. Every result carries '
        'its stable id for update or delete.',
    parameters: {
      'type': 'object',
      'properties': {
        'query': {
          'type': 'string',
          'description':
              'What to search for — a question, topic, or '
              'keyword. Optional when tags is non-empty (returns entries '
              'matching any of tags).',
        },
        'scope': {
          'type': 'string',
          'enum': ['project', 'user'],
          'description': 'Restrict the search to one scope.',
        },
        'tags': {
          'type': 'array',
          'items': {'type': 'string'},
          'description': 'Any-of tag filter.',
        },
        'sensitive': {
          'type': 'boolean',
          'description': 'true = only sensitive; false = exclude sensitive.',
        },
        'limit': {
          'type': 'integer',
          'description':
              'Max entries to return (default 10, or 20 for tag-only '
              'search; bounded 1..100).',
        },
      },
    },
    tier: ApprovalTier.read,
    execute: (args, cancelToken, onUpdate) async {
      final rawQuery = args['query'] as String? ?? '';
      final query = rawQuery.trim();
      final tags = [
        for (final t
            in (args['tags'] as List?)?.cast<String>() ?? const <String>[])
          if (t.trim().isNotEmpty) t.trim(),
      ];
      if (query.isEmpty && tags.isEmpty) {
        return ToolExecutionResult.text('error: query or tags is required');
      }
      final limit = _clampedLimit(
        args['limit'],
        fallback: query.isEmpty ? 20 : 10,
      );
      if (query.isNotEmpty) {
        final entries = await controller.search(
          query,
          limit: limit,
          scope: args['scope'] as String?,
          tags: tags.isEmpty ? null : tags,
          sensitive: args['sensitive'] as bool?,
        );
        if (entries.isEmpty) {
          return ToolExecutionResult.text('no memories found for "$rawQuery"');
        }
        return _searchResultText(entries);
      }
      final entries = await controller.searchByTags(
        tags,
        limit: limit,
        scope: args['scope'] as String?,
        sensitive: args['sensitive'] as bool?,
      );
      if (entries.isEmpty) {
        return ToolExecutionResult.text(
          'no memories found for tags [${tags.join(', ')}]',
        );
      }
      return _searchResultText(entries);
    },
  );
}

int _clampedLimit(Object? value, {required int fallback}) {
  final raw = value is int ? value : fallback;
  if (raw < 1) return 1;
  if (raw > 100) return 100;
  return raw;
}

ToolExecutionResult _searchResultText(List<MemoryEntry> entries) {
  final lines = [for (final e in entries) '${e.scope}: ${e.searchLine}'];
  return ToolExecutionResult.text(
    '${entries.length} memor${entries.length == 1 ? 'y' : 'ies'} '
    'found:\n${lines.join('\n')}',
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
          'description': 'Any-of tag filter.',
        },
        'sensitive': {
          'type': 'boolean',
          'description': 'true = only sensitive; false = exclude sensitive.',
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
        sensitive: args['sensitive'] as bool?,
      );
      if (entries.isEmpty) {
        return ToolExecutionResult.text('no memories stored yet');
      }
      final lines = [for (final e in entries) '${e.scope}: ${e.searchLine}'];
      return ToolExecutionResult.text(
        '${entries.length} memor${entries.length == 1 ? 'y' : 'ies'}:\n'
        '${lines.join('\n')}',
      );
    },
  );
}
