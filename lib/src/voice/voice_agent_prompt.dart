/// Public prompt constant for the live voice agent.
library;

import '../prompts/prompts.g.dart'
    as generated show voiceChatSubagentSystemPrompt;

/// System prompt for the live voice agent: the default voice-call behavior
/// plus the VOICE.md persistent-instruction contract.
const String voiceChatSubagentSystemPrompt =
    generated.voiceChatSubagentSystemPrompt;
