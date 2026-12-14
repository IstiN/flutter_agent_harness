/// Heuristic vision detection for free-form hosted model ids.
///
/// Most OpenAI-compatible endpoints expose no modality metadata, so the
/// agent's `Model` would otherwise stay at the provider default `input:
/// ['text', 'image']` (claiming vision for text-only deployments) — or, in
/// the app, `input: ['text']` (blinding vision models). pi/oh-my-pi
/// populate `input` from provider metadata; where none exists this matcher
/// covers the well-known vision model families. A wrong `true` costs a
/// provider-side rejection of an image message (the model still works for
/// text); a wrong `false` makes the model blind — so the list errs on the
/// inclusive side for mainstream hosted models only.
///
/// Shared by the CLI (model pickers, `/model` switches) and the Flutter app
/// (`packages/fa_ui` re-exports this file) — one marker list for both.
library;

/// Vision-capable model families, matched case-insensitively against the
/// model id (including any `provider/` prefix OpenRouter adds).
const _visionMarkers = <String>[
  // OpenAI omni/reasoning families.
  'gpt-4o',
  'gpt-4.1',
  'gpt-4-turbo',
  'gpt-5',
  'chatgpt-4o',
  // Anthropic — every Claude 3+ is multimodal.
  'claude-3',
  'claude-4',
  'claude-sonnet',
  'claude-opus',
  'claude-haiku',
  // AIIN branded aliases: the live /models catalog declares text+image
  // input for both (Flash routes to glm-5.3-flash, Pro to glm-5.4).
  'aiin_flash',
  'aiin_pro',
  // Google — all Gemini chat models are multimodal.
  'gemini-',
  // Moonshot — the Kimi lines declare `supports_image_in` on /models
  // (kimi-for-coding, k3/k3-256k, moonshot-v1-*-vision). Bare k2/k3 match
  // anything containing them — the list errs on the inclusive side by design.
  'kimi',
  'moonshot',
  'k3',
  'k2-',
  // Qwen vision lines.
  'qwen-vl',
  'qwen2-vl',
  'qwen2.5-vl',
  'qvq',
  // Mistral vision lines.
  'pixtral',
  'mistral-small-3',
  'ministral',
  // Meta multimodal lines.
  'llama-3.2-11b',
  'llama-3.2-90b',
  'llama-4',
  // Community vision families.
  'llava',
  'moondream',
  'minicpm-v',
  'mini-cpm-v',
  'glm-4v',
  'glm-4.5v',
  'glm-4.6v',
  // GLM-5: only the `...v` lines take image input — plain glm-5/5.1/5.2/
  // 5.3 (and -flash) are text-only on z.ai and OpenRouter metadata alike
  // (issue #42: z.ai 400 `messages.content.type is invalid, allowed
  // values: ['text']` after a /model switch onto glm-5.3).
  'glm-5v',
  // The -flash lite line stays multimodal while the flagship is text-only
  // (OpenRouter input_modalities: glm-5.3-flash ['text','image','video'] vs
  // glm-5.3 ['text']).
  'glm-5.3-flash',
  'internvl',
  'cogvlm',
  'phi-3.5-vision',
  'phi-4-multimodal',
  // xAI.
  'grok-2-vision',
  'grok-4',
  // Gemma 3 multimodal sizes (the 1b is text-only).
  'gemma-3-4b',
  'gemma-3-12b',
  'gemma-3-27b',
];

/// Ids that match a marker above but are known text-only deployments.
const _textOnlyMarkers = <String>['embedding', 'gemma-3-1b'];

/// Whether [modelId] looks like a vision-capable hosted model.
bool modelIdSuggestsVision(String modelId) {
  final id = modelId.toLowerCase();
  if (id.isEmpty) return false;
  if (_textOnlyMarkers.any(id.contains)) return false;
  if (id.contains('vision')) return true;
  return _visionMarkers.any(id.contains);
}

/// The short picker marker for [modelId]'s vision support — shown next to
/// model ids in the CLI model pickers.
String visionMarker(String modelId) =>
    modelIdSuggestsVision(modelId) ? '✓ vision' : '✗ text-only';

/// The input modalities for [modelId] per the heuristic — used when
/// switching to a model the endpoint reported no metadata for.
List<String> inputModalitiesFor(String modelId) =>
    modelIdSuggestsVision(modelId) ? const ['text', 'image'] : const ['text'];
