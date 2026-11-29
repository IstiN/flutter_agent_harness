/// `schedule_message` — send a delayed note to an agent mailbox (self by
/// default), so an agent can schedule its own follow-up task. Backed by
/// [ScheduledMessageQueue]; pending records persist across restarts.
library;

import '../agent/agent_loop.dart';
import '../agent/agent_tool.dart';
import '../approval/approval.dart';
import 'scheduled_messages.dart';

/// Parses `90s` / `25m` / `2h` / `1d` (and combinations like `1h30m`).
Duration? parseDelay(String spec) {
  final re = RegExp(r'^(\d+(?:\.\d+)?)(ms|s|m|h|d)');
  var total = Duration.zero;
  var rest = spec.trim();
  while (rest.isNotEmpty) {
    final m = re.firstMatch(rest);
    if (m == null) return null;
    final value = double.parse(m.group(1)!);
    total += switch (m.group(2)!) {
      // All in milliseconds so fractional units work ('0.5m' = 30 s) and
      // 'ms' is not accidentally a thousand-fold (bug: 90ms = 90 seconds).
      'ms' => Duration(milliseconds: value.round()),
      's' => Duration(milliseconds: (value * 1000).round()),
      'm' => Duration(milliseconds: (value * 60000).round()),
      'h' => Duration(milliseconds: (value * 3600000).round()),
      _ => Duration(milliseconds: (value * 86400000).round()),
    };
    rest = rest.substring(m.end);
  }
  return total == Duration.zero ? null : total;
}

AgentTool scheduleMessageTool(
  ScheduledMessageQueue queue, {

  /// The calling agent's own mailbox when it is NOT the host's main agent
  /// (gh-970): a subagent scheduling a self-reminder must default to its
  /// OWN mailbox — the queue's `selfMailbox` always resolves the host's
  /// main mailbox, which silently redirected every subagent reminder into
  /// main's inbox. Resolved per call; null (the main agent) keeps the
  /// legacy defaulting. Hosts wire it to the subagent scope, e.g.
  /// `() => activeSubagentId() == null ? null : manager.mailboxOf(...)`.
  String? Function()? senderMailbox,
}) {
  return AgentTool(
    name: 'schedule_message',
    description:
        'Send a delayed message to an agent mailbox (your own by default) '
        '— schedule a follow-up task to check on something later. The '
        'message wakes the recipient when it fires; it survives restarts. '
        'In headless runs the process may EXIT before the timer fires — '
        'delivery then happens on the NEXT run start, not in the same '
        'run; for an in-run wait use a background shell job instead (bash '
        'background:true — headless drains those). Never use timers as a '
        'polling alternative in factory runs.',
    parameters: {
      'type': 'object',
      'properties': {
        'text': {
          'type': 'string',
          'description': 'The message to deliver when the timer fires.',
        },
        'delay': {
          'type': 'string',
          'description':
              'How long to wait: 90s / 25m / 2h / 1d (combinable, e.g. '
              '1h30m).',
        },
        'to': {
          'type': 'string',
          'description': 'Recipient mailbox id; defaults to your own mailbox.',
        },
      },
      'required': ['text', 'delay'],
    },
    tier: ApprovalTier.write,
    execute: (args, cancelToken, onUpdate) async {
      final text = args['text'] as String? ?? '';
      final delay = parseDelay(args['delay'] as String? ?? '');
      if (text.trim().isEmpty) {
        return ToolExecutionResult.text('error: text is required');
      }
      if (delay == null) {
        return ToolExecutionResult.text(
          'error: delay must look like 90s / 25m / 2h / 1d',
        );
      }
      final sender = senderMailbox?.call();
      final to = (args['to'] as String?) ?? sender;
      final id = await queue.schedule(
        text: text.trim(),
        delay: delay,
        to: to,
        from: sender,
      );
      final due = DateTime.now().add(delay).toIso8601String();
      // CROSS-TOOL CONTRACT: the obligations ledger's pending-wait arming
      // (AgentCliPersist.recordPendingWait) parses the scheduled id out
      // of this line's `scheduled <id> for ` prefix — keep it stable or
      // update both sides together (pinned by
      // test/cli/agent_cli_persist_pending_wait_test.dart).
      // The suffix names the RECIPIENT the record carries (gh-1947): an
      // explicit `to:` used to be shadowed here by the sender's mailbox,
      // which read as "the override was ignored" even when it was
      // honored.
      return ToolExecutionResult.text(
        'scheduled $id for $due — it will arrive as [scheduled] mail'
        '${to == null ? '' : ' in $to'}',
      );
    },
  );
}
