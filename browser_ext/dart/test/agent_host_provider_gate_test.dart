// gh-2796 AC4 (IT-4): the real-provider boundary for user turns in the
// extension SW host. An UNCONFIGURED SW must never answer an ordinary
// user turn with scripted `fake:` text — the auto `fake:not-configured`
// fallback exists so the panel can inspect an empty host, not so a
// missing provider masquerades as an assistant. An EXPLICITLY configured
// `fake:*` provider (declared test/CI configuration) still answers
// (E8/REG-3).
//
// agent_host.dart itself is web-only (dart:js_interop via the DAP
// client), so the decision table is pure in providers.dart and pinned
// here; AgentHost wires it as the first guard of every turn (the same
// pure-table/host-mapping split as bound_session_routing.dart).
import 'package:test/test.dart';

import '../src/providers.dart';

void main() {
  group('providerTurnRefusal (gh-2796 AC4)', () {
    test('no provider → a visible connect-a-provider refusal', () {
      final refusal = providerTurnRefusal(null);
      expect(refusal, isNotNull);
      final lower = refusal!.toLowerCase();
      expect(lower, contains('provider'));
      expect(lower, contains('connect'));
    });

    test('a provider record with an EMPTY model is the unconfigured shape '
        '→ refused', () {
      expect(providerTurnRefusal((baseUrl: '', apiKey: '', model: '')),
          isNotNull);
    });

    test('an explicitly configured fake:test provider → allowed (E8/REG-3: '
        'the CI seam keeps its scripted provider)', () {
      expect(
        providerTurnRefusal((baseUrl: '', apiKey: '', model: 'fake:test')),
        isNull,
      );
    });

    test('a real provider (CodeMie host, cookie-auth empty key) → allowed',
        () {
      expect(
        providerTurnRefusal((
          baseUrl: 'https://codemie.lab.epam.com/code-assistant-api/v1',
          apiKey: '',
          model: 'gemini-3.8-flash',
        )),
        isNull,
      );
    });

    test('a real provider with a key → allowed', () {
      expect(
        providerTurnRefusal((
          baseUrl: 'https://api.aiin.by/v1',
          apiKey: 'sk-aiin-abc',
          model: 'moonshotai/kimi-k2',
        )),
        isNull,
      );
    });

    test('the refusal names the setup surface, never a fake answer: the '
        'scripted provider cannot be reached for an unconfigured host',
        () {
      // The boundary the incident broke: a turn on an unconfigured host
      // produced `fake: привет`. The refusal text must instruct setup —
      // and `_streamFn`'s fake fallback must never run for such a turn
      // (AgentHost checks this gate before any prompt).
      final refusal = providerTurnRefusal(null)!;
      expect(refusal, isNot(contains('fake:')));
    });
  });

  group('fake-model routing seam (REG-3)', () {
    test('only fake:* ids route to the scripted provider', () {
      expect(isFakeModel('fake:test'), isTrue);
      expect(isFakeModel('fake:not-configured'), isTrue);
      expect(isFakeModel('gemini-3.8-flash'), isFalse);
      expect(isFakeModel(''), isFalse);
    });
  });
}
