import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

/// A JWT-shaped string whose payload encodes [exp] (seconds epoch).
String _jwtFor(int exp) {
  final header = base64Url.encode(utf8.encode(jsonEncode({'alg': 'HS256'})));
  final payload = base64Url.encode(utf8.encode(jsonEncode({'exp': exp})));
  return '$header.$payload.signature';
}

/// Base64-encodes [payload] (a JSON-shape map or any JSON literal) the way
/// the CodeMie login page packages the callback parameter.
String _b64(Object payload) => base64.encode(utf8.encode(jsonEncode(payload)));

/// A client that fails the test when the code under test makes ANY request —
/// the single-form short-circuits must stay request-free.
http.Client _prohibitingClient() => http_testing.MockClient((request) async {
  fail('unexpected request: ${request.url}');
});

/// Answers the headers immediately but never completes the body — the
/// gateway-stall shape the bounded-probe contract must survive.
final class _StallingBodyClient extends http.BaseClient {
  final _stalled = StreamController<List<int>>();
  bool closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async =>
      http.StreamedResponse(_stalled.stream, 200);

  @override
  void close() {
    closed = true;
    super.close();
  }
}

void main() {
  group('codeMieApiBase', () {
    test('appends the API path to a bare org URL', () {
      expect(
        codeMieApiBase('https://codemie.lab.epam.com'),
        'https://codemie.lab.epam.com/code-assistant-api',
      );
      expect(
        codeMieApiBase('https://codemie.lab.epam.com/'),
        'https://codemie.lab.epam.com/code-assistant-api',
      );
    });

    test('is idempotent', () {
      const api = 'https://host.example/code-assistant-api';
      expect(codeMieApiBase(api), api);
      expect(codeMieApiBase('$api/'), api);
    });
  });

  group('buildCodeMieSsoUrl', () {
    test('embeds the callback port in the login path', () {
      expect(
        buildCodeMieSsoUrl('https://org.example', 4567),
        'https://org.example/code-assistant-api/v1/auth/login/4567',
      );
    });
  });

  group('isCodeMieBaseUrl', () {
    test('matches the API path with and without /v1', () {
      expect(isCodeMieBaseUrl('https://h.example/code-assistant-api'), isTrue);
      expect(
        isCodeMieBaseUrl('https://h.example/code-assistant-api/v1'),
        isTrue,
      );
      expect(isCodeMieBaseUrl('https://h.example/v1'), isFalse);
      expect(
        isCodeMieBaseUrl('https://code-assistant-api.example/v1'),
        isFalse,
      );
    });
  });

  group('codeMieOrgUrl', () {
    test('strips the API suffix from a stored provider base URL', () {
      expect(
        codeMieOrgUrl('https://h.example/code-assistant-api/v1'),
        'https://h.example',
      );
      expect(
        codeMieOrgUrl('https://h.example/code-assistant-api'),
        'https://h.example',
      );
      expect(codeMieOrgUrl('https://h.example/'), 'https://h.example/');
    });
  });

  group('decodeCodeMieSsoToken', () {
    test('decodes the base64 JSON cookies object', () {
      final token = base64.encode(
        utf8.encode(
          jsonEncode({
            'cookies': {'codemie_access_token': 'jwt-1', 'session': 's-1'},
          }),
        ),
      );
      expect(decodeCodeMieSsoToken(token), {
        'codemie_access_token': 'jwt-1',
        'session': 's-1',
      });
    });

    test('rejects malformed tokens', () {
      expect(() => decodeCodeMieSsoToken('not-base64!'), throwsFormatException);
      expect(
        () => decodeCodeMieSsoToken(base64.encode(utf8.encode('{"x":1}'))),
        throwsFormatException,
      );
    });
  });

  group('deriveCodeMieExpiresAt', () {
    test('reads the exp claim of codemie_access_token', () {
      final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      final payload = base64Url.encode(utf8.encode(jsonEncode({'exp': exp})));
      final jwt = 'h.$payload.s';
      final result = deriveCodeMieExpiresAt({'codemie_access_token': jwt});
      expect(result, exp * 1000);
    });

    test('returns null without a usable JWT — no 24h invention (gh-2795)', () {
      // Upstream bcdf67a1: an opaque cookie-only jar (_oauth2_proxy et al.)
      // has NO locally knowable expiry — the synthetic 24h fallback is the
      // bug. Unknown is null, not a fabricated lifetime.
      expect(deriveCodeMieExpiresAt(const {}), isNull);
      expect(deriveCodeMieExpiresAt({'_oauth2_proxy': 'opaque'}), isNull);
      expect(deriveCodeMieExpiresAt({'session': 'a.b.c-not-a-jwt'}), isNull);
    });
  });

  group('codeMieCookieExpired (gh-2795 UT-2 truthful expiry)', () {
    test('an opaque cookie jar is NOT locally expired', () {
      final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      final opaque = '_oauth2_proxy=proxy-val;JSESSIONID=node1';
      expect(codeMieCookieExpired(opaque), isFalse);
      // A jar WITH a decodable future exp stays unexpired.
      expect(
        codeMieCookieExpired('codemie_access_token=${_jwtFor(exp)}'),
        isFalse,
      );
    });

    test('a decodable past exp IS expired', () {
      final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60;
      expect(
        codeMieCookieExpired('codemie_access_token=${_jwtFor(exp)}'),
        isTrue,
      );
    });

    test('an empty cookie header is expired (nothing to attempt)', () {
      expect(codeMieCookieExpired(''), isTrue);
    });
  });

  group('decodeCodeMieBrowserCallback (gh-2795 UT-1)', () {
    test('parses a cookies-only callback', () {
      final callback = decodeCodeMieBrowserCallback(
        _b64({
          'cookies': {'codemie_access_token': 'jwt-1', 'session': 's-1'},
        }),
      );
      expect(callback.cookies, {
        'codemie_access_token': 'jwt-1',
        'session': 's-1',
      });
      expect(callback.authorization, isNull);
      expect(callback.hasCookies, isTrue);
      expect(callback.hasAuthorization, isFalse);
    });

    test('parses a JWT-only callback with a raw authorization value', () {
      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjF9.sig';
      final callback = decodeCodeMieBrowserCallback(
        _b64({'authorization': jwt}),
      );
      expect(callback.cookies, isEmpty);
      expect(callback.authorization, jwt);
      expect(callback.hasAuthorization, isTrue);
    });

    test('strips a case-insensitive Bearer prefix (upstream 68c97aa6)', () {
      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjF9.sig';
      for (final prefixed in [
        'Bearer $jwt',
        'bearer $jwt',
        'BEARER $jwt',
        'bEaReR $jwt',
      ]) {
        final callback = decodeCodeMieBrowserCallback(
          _b64({'authorization': prefixed}),
        );
        expect(callback.authorization, jwt, reason: prefixed);
      }
    });

    test('parses cookies and authorization together', () {
      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjF9.sig';
      final callback = decodeCodeMieBrowserCallback(
        _b64({
          'cookies': {'_oauth2_proxy': 'p'},
          'authorization': 'Bearer $jwt',
        }),
      );
      expect(callback.cookies, {'_oauth2_proxy': 'p'});
      expect(callback.authorization, jwt);
    });

    test('rejects a callback carrying neither form', () {
      expect(
        () => decodeCodeMieBrowserCallback(_b64({'user': 'someone'})),
        throwsFormatException,
      );
      expect(
        () => decodeCodeMieBrowserCallback(
          _b64({'cookies': {}, 'authorization': ''}),
        ),
        throwsFormatException,
      );
    });

    test('rejects malformed base64 and JSON', () {
      expect(
        () => decodeCodeMieBrowserCallback('not-base64!'),
        throwsFormatException,
      );
      expect(
        () => decodeCodeMieBrowserCallback(_b64('a string')),
        throwsFormatException,
      );
    });

    test('skips empty, control-character cookie names and unsafe values', () {
      final callback = decodeCodeMieBrowserCallback(
        _b64({
          'cookies': {
            '': 'dropped',
            'ok': 'kept',
            'bad\u0000name': 'dropped',
            'bad\nname': 'dropped',
            'badvalue': 'a\nb',
          },
        }),
      );
      expect(callback.cookies, {'ok': 'kept'});
    });

    test('decodeCodeMieSsoToken still rejects a cookie-less callback', () {
      const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjF9.sig';
      expect(
        () => decodeCodeMieSsoToken(_b64({'authorization': jwt})),
        throwsFormatException,
      );
    });
  });

  group('typed browser credentials (gh-2795)', () {
    test('cookie variant: jar, authType, storedAt, unknown expiry', () {
      final storedBefore = DateTime.now().millisecondsSinceEpoch;
      final credentials = CodeMieCookieCredentials(
        cookies: const {'_oauth2_proxy': 'proxy-val'},
        apiUrl: 'https://org.example/code-assistant-api',
      );
      expect(credentials.authType, CodeMieAuthType.cookie);
      expect(credentials.cookies, {'_oauth2_proxy': 'proxy-val'});
      expect(credentials.authToken, '_oauth2_proxy=proxy-val');
      expect(credentials.apiUrl, 'https://org.example/code-assistant-api');
      expect(credentials.expiresAt, isNull);
      expect(credentials.isExpired, isFalse);
      expect(credentials.storedAtMs, greaterThanOrEqualTo(storedBefore));
    });

    test('cookie variant: a real exp is enforced (past + boundary)', () {
      final futureExp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      final pastExp = DateTime.now().millisecondsSinceEpoch ~/ 1000 - 60;
      expect(
        CodeMieCookieCredentials(
          cookies: {'codemie_access_token': _jwtFor(futureExp)},
          apiUrl: 'https://org.example/code-assistant-api',
        ).isExpired,
        isFalse,
      );
      expect(
        CodeMieCookieCredentials(
          cookies: {'codemie_access_token': _jwtFor(pastExp)},
          apiUrl: 'https://org.example/code-assistant-api',
        ).isExpired,
        isTrue,
      );
    });

    test('jwt variant: raw token, authType, token-derived expiry', () {
      final exp = DateTime.now().millisecondsSinceEpoch ~/ 1000 + 3600;
      final jwt = _jwtFor(exp);
      final credentials = CodeMieJwtCredentials(
        jwtToken: jwt,
        apiUrl: 'https://org.example/code-assistant-api',
      );
      expect(credentials.authType, CodeMieAuthType.jwt);
      expect(credentials.jwtToken, jwt);
      expect(credentials.expiresAt, exp * 1000);
      expect(credentials.isExpired, isFalse);
    });

    test('jwt variant without exp: expiry unknown, never expired', () {
      final header = base64Url.encode(
        utf8.encode(jsonEncode({'alg': 'HS256'})),
      );
      final payload = base64Url.encode(utf8.encode(jsonEncode({'sub': 'u1'})));
      final jwt = '$header.$payload.sig';
      final credentials = CodeMieJwtCredentials(
        jwtToken: jwt,
        apiUrl: 'https://org.example/code-assistant-api',
      );
      expect(credentials.expiresAt, isNull);
      expect(credentials.isExpired, isFalse);
    });

    test('CodeMieSsoCredentials stays constructible (cookie alias)', () {
      const credentials = CodeMieSsoCredentials(
        cookies: {'_oauth2_proxy': 'p'},
        apiUrl: 'https://org/code-assistant-api',
        expiresAt: 0,
      );
      expect(credentials.authType, CodeMieAuthType.cookie);
      expect(credentials.isExpired, isTrue);
    });
  });

  group('resolveCodeMieBrowserCredentials (gh-2795 IT-2)', () {
    final apiBase = 'https://org.example/code-assistant-api';
    final cookies = {'_oauth2_proxy': 'p', 'session': 's'};
    const jwt = 'eyJhbGciOiJIUzI1NiJ9.eyJleHAiOjF9.sig';

    test('cookie-only short-circuits without any request', () async {
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: null,
        apiUrl: apiBase,
        client: _prohibitingClient(),
      );
      expect(result, isA<CodeMieCookieCredentials>());
    });

    test('jwt-only short-circuits without any request', () async {
      final result = await resolveCodeMieBrowserCredentials(
        cookies: const {},
        authorization: jwt,
        apiUrl: apiBase,
        client: _prohibitingClient(),
      );
      expect(result, isA<CodeMieJwtCredentials>());
      (result as CodeMieJwtCredentials).jwtToken == jwt;
    });

    test('both forms: 200 JSON /v1/user keeps the cookies', () async {
      String? cookieHeader;
      String? authHeader;
      bool? followRedirects;
      final client = http_testing.MockClient((request) async {
        cookieHeader = request.headers['cookie'];
        authHeader = request.headers['authorization'];
        followRedirects = request.followRedirects;
        expect(request.url.toString(), '$apiBase/v1/user');
        return http.Response(jsonEncode({'applications': []}), 200);
      });
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: jwt,
        apiUrl: apiBase,
        client: client,
      );
      expect(result, isA<CodeMieCookieCredentials>());
      expect(cookieHeader, '_oauth2_proxy=p;session=s');
      // Never both forms on the probe (the cookie IS the probe subject).
      expect(authHeader, isNull);
      // Redirects stay disabled — a 302 must surface as a status, not a hop.
      expect(followRedirects, isFalse);
    });

    test('both forms: 302 to the SSO portal selects the JWT', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response(
          '',
          302,
          headers: {
            'location': 'https://sso.example.com/oauth2/start?rd=%2Fv1%2Fuser',
          },
        ),
      );
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: jwt,
        apiUrl: apiBase,
        client: client,
      );
      expect(result, isA<CodeMieJwtCredentials>());
    });

    test('both forms: 401 selects the JWT', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response('', 401),
      );
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: jwt,
        apiUrl: apiBase,
        client: client,
      );
      expect(result, isA<CodeMieJwtCredentials>());
    });

    test('both forms: a 200 HTML login page selects the JWT', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response(
          '<!DOCTYPE html><html><body>Sign in</body></html>',
          200,
        ),
      );
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: jwt,
        apiUrl: apiBase,
        client: client,
      );
      expect(result, isA<CodeMieJwtCredentials>());
    });

    test('both forms: a 200 non-JSON body selects the JWT', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response('gateway timeout, try later', 200),
      );
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: jwt,
        apiUrl: apiBase,
        client: client,
      );
      expect(result, isA<CodeMieJwtCredentials>());
    });

    test('both forms: a network failure does NOT reject the cookies', () async {
      final client = http_testing.MockClient(
        (request) async => throw http.ClientException('socket closed'),
      );
      final result = await resolveCodeMieBrowserCredentials(
        cookies: cookies,
        authorization: jwt,
        apiUrl: apiBase,
        client: client,
      );
      // Transport error ≠ authoritative rejection: keep the cookie offer.
      expect(result, isA<CodeMieCookieCredentials>());
    });

    test('both forms: empty cookie jar falls straight to the JWT', () async {
      final result = await resolveCodeMieBrowserCredentials(
        cookies: const {},
        authorization: jwt,
        apiUrl: apiBase,
        client: _prohibitingClient(),
      );
      expect(result, isA<CodeMieJwtCredentials>());
    });
  });

  group('parseCodeMieAuthExpired (gh-2795 UT-3/AC7)', () {
    test('a CodeMie auth-expired message yields typed metadata', () {
      const message =
          '302: CodeMie session expired — redirected to the SSO '
          'login portal. [[auth-expired:codemie]]';
      final outcome = parseCodeMieAuthExpired(
        message,
        requestBaseUrl: 'https://codemie.lab.epam.com/code-assistant-api/v1',
      );
      expect(outcome, isNotNull);
      expect(outcome!.provider, 'codemie');
      // Origin only — no API path segments, no query, no fragment.
      expect(outcome.orgUrl, 'https://codemie.lab.epam.com');
      expect(outcome.reauthAction, isNotEmpty);
    });

    test('non-CodeMie auth-expired markers yield null', () {
      expect(parseCodeMieAuthExpired('x [[auth-expired:openai]]'), isNull);
      expect(parseCodeMieAuthExpired('plain failure'), isNull);
    });
  });

  group('IT-5 — the yoclip 302 through the REAL formatter (gh-2795 AC7)', () {
    test('harness 302 error → formatProviderError → parseCodeMieAuthExpired '
        'carries the full consumer contract', () {
      // The yoclip incident shape (2026-12-17): a persisted cookie session
      // on /v1/chat/completions 302s to the authorization endpoint with the
      // original path as state.
      final error = ProviderHttpError(
        302,
        '<html>redirecting…</html>',
        requestUrl: Uri.parse(
          'https://codemie.lab.epam.com/code-assistant-api/v1/'
          'chat/completions',
        ),
        redirectLocation:
            'https://codemie.lab.epam.com/oauth2/auth?'
            'client_id=fa-cli&response_type=code&'
            'state=%2Fcode-assistant-api%2Fv1%2Fchat%2Fcompletions',
      );
      final formatted = formatProviderError(error);
      final outcome = parseCodeMieAuthExpired(
        formatted,
        requestBaseUrl: 'https://codemie.lab.epam.com/code-assistant-api/v1',
      );
      // Byte-drift guard: the REAL produced message must stay parseable by
      // the embedded-host contract — a wording change cannot silently
      // strand the only consumer shim.
      expect(
        outcome,
        isNotNull,
        reason:
            'the real formatter output must satisfy parseCodeMieAuthExpired',
      );
      expect(outcome!.provider, 'codemie');
      // Origin only — no API path, no query/state, no fragment.
      expect(outcome.orgUrl, 'https://codemie.lab.epam.com');
      expect(outcome.orgUrl, isNot(contains('/v1')));
      expect(outcome.orgUrl, isNot(contains('?')));
      // No secret-bearing query survives anywhere in the typed metadata.
      expect(outcome.orgUrl, isNot(contains('client_id')));
      expect(outcome.orgUrl, isNot(contains('state')));
      expect(outcome.reauthAction, 'codemie-browser-signin');
    });
  });

  group('the /v1/user probe body read is bounded (gh-2795 review)', () {
    test('a gateway that stalls the body after the headers still resolves '
        '— keep the cookies (transport ≠ rejection)', () async {
      final client = _StallingBodyClient();
      final result =
          await resolveCodeMieBrowserCredentials(
            cookies: const {'_oauth2_proxy': 'proxy'},
            authorization: _jwtFor(9999999999),
            apiUrl: 'https://org/code-assistant-api',
            probeTimeout: const Duration(milliseconds: 20),
            client: client,
          ).timeout(
            const Duration(seconds: 5),
            onTimeout: () => fail(
              'the probe hung past the injected deadline — the body read is '
              'unbounded',
            ),
          );
      // A read timeout is NOT an authoritative rejection: the resolver
      // keeps the cookie offer (its transport-error contract).
      expect(result, isA<CodeMieCookieCredentials>());
      // An INJECTED client is caller-owned — the resolver must not close
      // it (its finally only disposes a self-created client).
      expect(client.closed, isFalse);
    });
  });

  group('CodeMieSsoCredentials', () {
    test('authToken joins all cookies into key=value;key=value', () {
      const credentials = CodeMieSsoCredentials(
        cookies: {'_oauth2_proxy': 'proxy-val', 'session': 's-1'},
        apiUrl: 'https://org/code-assistant-api',
        expiresAt: 0,
      );
      expect(credentials.authToken, '_oauth2_proxy=proxy-val;session=s-1');
      expect(credentials.isExpired, isTrue);
    });

    test('authToken works with codemie_access_token cookie too', () {
      const credentials = CodeMieSsoCredentials(
        cookies: {'codemie_access_token': 'jwt-1'},
        apiUrl: 'https://org/code-assistant-api',
        expiresAt: 0,
      );
      expect(credentials.authToken, 'codemie_access_token=jwt-1');
    });
  });

  group('fetchCodeMieModels', () {
    test('sends the cookie header and parses all id field variants', () async {
      String? cookieHeader;
      String? authHeader;
      final client = http_testing.MockClient((request) async {
        cookieHeader = request.headers['cookie'];
        authHeader = request.headers['authorization'];
        expect(request.url.path, endsWith('/v1/llm_models'));
        expect(request.url.queryParameters['include_all'], 'true');
        return http.Response(
          jsonEncode([
            {'id': 'gpt-4o'},
            {'base_name': 'claude-sonnet-4'},
            {'deployment_name': 'gemini-2.5-pro'},
            {'id': ''},
            'garbage',
          ]),
          200,
        );
      });
      final models = await fetchCodeMieModels(
        'https://org/code-assistant-api/v1',
        '_oauth2_proxy=val;session=s',
        client: client,
      );
      expect(cookieHeader, '_oauth2_proxy=val;session=s');
      expect(authHeader, isNull);
      expect(models, ['gpt-4o', 'claude-sonnet-4', 'gemini-2.5-pro']);
    });

    test('401 raises a re-login hint', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response('', 401),
      );
      expect(
        () => fetchCodeMieModels('https://x/v1', 'jwt', client: client),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('codemie sso'),
          ),
        ),
      );
    });
  });

  group('fetchCodeMieProjects', () {
    test('merges and deduplicates application fields', () async {
      final client = http_testing.MockClient((request) async {
        expect(request.url.path, endsWith('/v1/user'));
        expect(request.headers['cookie'], 'k=v');
        return http.Response(
          jsonEncode({
            'applications': ['app-a', 'app-b', ' app-a '],
            'applications_admin': ['app-c'],
            'applicationsAdmin': ['app-d'],
            'other': 42,
          }),
          200,
        );
      });
      final projects = await fetchCodeMieProjects(
        'https://org/code-assistant-api',
        'k=v',
        client: client,
      );
      // Deduplicated, trimmed, sorted.
      expect(projects, ['app-a', 'app-b', 'app-c', 'app-d']);
    });

    test('non-2xx throws ConfigException', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response('', 500),
      );
      expect(
        () => fetchCodeMieProjects('https://x', 'k=v', client: client),
        throwsA(isA<ConfigException>()),
      );
    });

    test('non-object response returns empty list', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response('[]', 200),
      );
      final projects = await fetchCodeMieProjects(
        'https://x',
        'k=v',
        client: client,
      );
      expect(projects, isEmpty);
    });
  });

  group('codeMieRequestHeaders (issue #2426)', () {
    test('carries exactly one non-empty ASCII client entry', () {
      const expected = {'x-codemie-client': codeMieClient};
      expect(codeMieRequestHeaders, expected);
      expect(codeMieClient, isNotEmpty);
      // `package:http` rejects non-Latin-1 header values — the identity
      // must stay ASCII.
      expect(codeMieClient.runes.every((r) => r >= 0x20 && r <= 0x7e), isTrue);
      // Lowercase canonical name (issue #2426 E5): the merge is
      // case-sensitive by map key, so mixed-case entries would ride as a
      // SECOND header instead of overriding.
      expect(codeMieRequestHeaders.keys.single, codeMieClientHeader);
    });

    test('rides the models fetch (cookie auth)', () async {
      final headers = <String, String>{};
      final client = http_testing.MockClient((request) async {
        headers.addAll(request.headers);
        return http.Response(
          jsonEncode([
            {'id': 'm'},
          ]),
          200,
        );
      });
      await fetchCodeMieModels(
        'https://org/code-assistant-api/v1',
        'k=v',
        client: client,
      );
      expect(headers[codeMieClientHeader], codeMieClient);
    });

    test('rides the models fetch (JWT auth)', () async {
      final headers = <String, String>{};
      final client = http_testing.MockClient((request) async {
        headers.addAll(request.headers);
        return http.Response(
          jsonEncode([
            {'id': 'm'},
          ]),
          200,
        );
      });
      await fetchCodeMieModelsWithJwt(
        'https://org/code-assistant-api/v1',
        'jwt',
        client: client,
      );
      expect(headers[codeMieClientHeader], codeMieClient);
      expect(headers['authorization'], 'Bearer jwt');
    });

    test('rides the projects fetch (cookie auth)', () async {
      final headers = <String, String>{};
      final client = http_testing.MockClient((request) async {
        headers.addAll(request.headers);
        return http.Response(
          jsonEncode({
            'applications': ['a'],
          }),
          200,
        );
      });
      await fetchCodeMieProjects(
        'https://org/code-assistant-api',
        'k=v',
        client: client,
      );
      expect(headers[codeMieClientHeader], codeMieClient);
    });

    test('rides the projects fetch (JWT auth)', () async {
      final headers = <String, String>{};
      final client = http_testing.MockClient((request) async {
        headers.addAll(request.headers);
        return http.Response(
          jsonEncode({
            'applications': ['a'],
          }),
          200,
        );
      });
      await fetchCodeMieProjectsWithJwt(
        'https://org/code-assistant-api',
        'jwt',
        client: client,
      );
      expect(headers[codeMieClientHeader], codeMieClient);
    });
  });

  group('CODEMIE_CLIENT_ID deployment override (issue #2426 review)', () {
    test('resolveCodeMieClientOverride folds the trimmed env value', () {
      expect(
        resolveCodeMieClientOverride({
          codeMieClientOverrideEnvVar: ' my-org-client ',
        }),
        'my-org-client',
      );
      expect(
        resolveCodeMieClientOverride({
          codeMieClientOverrideEnvVar: 'my-org-client',
        }),
        'my-org-client',
      );
      // Absent stays null (the constant keeps serving); a BLANK value must
      // never blank the header — the gateway would lose the budget
      // attribution entirely.
      expect(resolveCodeMieClientOverride({}), isNull);
      expect(
        resolveCodeMieClientOverride({codeMieClientOverrideEnvVar: '   '}),
        isNull,
      );
      // Unrelated env keys are ignored.
      expect(
        resolveCodeMieClientOverride({'OTHER_VAR': 'my-org-client'}),
        isNull,
      );
    });

    test('codeMieRequestHeaders resolves the override, null keeps the '
        'constant', () {
      addTearDown(() => codeMieClientOverride = null);
      expect(codeMieRequestHeaders, {codeMieClientHeader: codeMieClient});
      codeMieClientOverride = 'my-org-client';
      expect(codeMieRequestHeaders, {codeMieClientHeader: 'my-org-client'});
      // Still exactly one entry under the canonical lowercase name (E5).
      expect(codeMieRequestHeaders.keys.single, codeMieClientHeader);
      codeMieClientOverride = null;
      expect(codeMieRequestHeaders, {codeMieClientHeader: codeMieClient});
    });

    test('rides the models fetch when the override is set', () async {
      codeMieClientOverride = 'my-org-client';
      addTearDown(() => codeMieClientOverride = null);
      final headers = <String, String>{};
      final client = http_testing.MockClient((request) async {
        headers.addAll(request.headers);
        return http.Response(
          jsonEncode([
            {'id': 'm'},
          ]),
          200,
        );
      });
      await fetchCodeMieModels(
        'https://org/code-assistant-api/v1',
        'k=v',
        client: client,
      );
      expect(headers[codeMieClientHeader], 'my-org-client');
    });
  });
}
