import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart' as http_testing;
import 'package:test/test.dart';

void main() {
  group('PKCE generation', () {
    test('verifier uses only RFC 7636 characters', () {
      final verifier = generateChatGptPkceVerifier();
      expect(
        RegExp(r'^[A-Za-z0-9\-._~]+$').hasMatch(verifier),
        isTrue,
        reason: 'verifier: $verifier',
      );
    });

    test('challenge is base64url SHA-256 without padding', () {
      final verifier = generateChatGptPkceVerifier();
      final challenge = generateChatGptPkceChallenge(verifier);
      final expected = base64UrlEncode(
        sha256.convert(utf8.encode(verifier)).bytes,
      ).replaceAll('=', '');
      expect(challenge, expected);
    });

    test('state is base64url and unique per call', () {
      final a = generateChatGptState();
      final b = generateChatGptState();
      expect(a, isNot(b));
      expect(a, isNot(contains('=')));
      expect(a, isNot(contains('+')));
      expect(a, isNot(contains('/')));
    });
  });

  group('buildChatGptAuthorizeUrl', () {
    test('carries the Codex CLI client parameters', () {
      final url = buildChatGptAuthorizeUrl(
        redirectUri: 'http://127.0.0.1:1455/auth/callback',
        codeChallenge: 'challenge123',
        state: 'state-abc',
      );
      expect(url.host, 'auth.openai.com');
      expect(url.path, '/oauth/authorize');
      final params = url.queryParameters;
      expect(params['response_type'], 'code');
      expect(params['client_id'], chatGptOAuthClientId);
      expect(params['redirect_uri'], 'http://127.0.0.1:1455/auth/callback');
      expect(params['code_challenge'], 'challenge123');
      expect(params['code_challenge_method'], 'S256');
      expect(params['state'], 'state-abc');
      expect(params['originator'], 'codex_cli_rs');
      expect(params['codex_cli_simplified_flow'], 'true');
      expect(params['scope'], contains('offline_access'));
    });
  });

  group('ChatGptOAuthCredentials', () {
    test('encode/decode roundtrip keeps every field', () {
      const credentials = ChatGptOAuthCredentials(
        accessToken: 'at',
        refreshToken: 'rt',
        idToken: 'it',
        accountId: 'acc',
      );
      final decoded = ChatGptOAuthCredentials.decode(credentials.encode());
      expect(decoded.accessToken, 'at');
      expect(decoded.refreshToken, 'rt');
      expect(decoded.idToken, 'it');
      expect(decoded.accountId, 'acc');
      expect(decoded.expiresAt, isNull);
    });

    test('encode/decode roundtrip keeps expiresAt', () {
      final credentials = ChatGptOAuthCredentials(
        accessToken: 'at',
        refreshToken: 'rt',
        idToken: 'it',
        expiresAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
      );
      final decoded = ChatGptOAuthCredentials.decode(credentials.encode());
      expect(decoded.expiresAt, DateTime.utc(2026, 1, 2, 3, 4, 5));
    });

    test('decode tolerates a legacy blob without expires_at', () {
      final decoded = ChatGptOAuthCredentials.decode(
        jsonEncode({
          'access_token': 'at',
          'refresh_token': 'rt',
          'id_token': 'it',
        }),
      );
      expect(decoded.expiresAt, isNull);
    });

    test('decode parses an int expires_at as UTC', () {
      final decoded = ChatGptOAuthCredentials.decode(
        jsonEncode({
          'access_token': 'at',
          'refresh_token': 'rt',
          'id_token': 'it',
          'expires_at': 1767225600000,
        }),
      );
      expect(
        decoded.expiresAt,
        DateTime.fromMillisecondsSinceEpoch(1767225600000, isUtc: true),
      );
    });

    test('decode parses a string expires_at as UTC', () {
      final decoded = ChatGptOAuthCredentials.decode(
        jsonEncode({
          'access_token': 'at',
          'refresh_token': 'rt',
          'id_token': 'it',
          'expires_at': '1767225600000',
        }),
      );
      expect(
        decoded.expiresAt,
        DateTime.fromMillisecondsSinceEpoch(1767225600000, isUtc: true),
      );
    });

    test('toJson keeps Map<String, String> with a string expiry', () {
      final credentials = ChatGptOAuthCredentials(
        accessToken: 'at',
        refreshToken: 'rt',
        idToken: 'it',
        expiresAt: DateTime.utc(2026, 1, 2, 3, 4, 5),
      );
      final json = credentials.toJson();
      expect(json, isA<Map<String, String>>());
      expect(
        json['expires_at'],
        credentials.expiresAt!.millisecondsSinceEpoch.toString(),
      );
    });

    test('decode derives the account id from the id_token JWT', () {
      final payload = base64Url.encode(
        utf8.encode(
          jsonEncode({
            'https://api.openai.com/auth': {'chatgpt_account_id': 'jwt-acc'},
          }),
        ),
      );
      final jwt = 'header.$payload.signature';
      final decoded = ChatGptOAuthCredentials.decode(
        jsonEncode({
          'access_token': 'at',
          'refresh_token': 'rt',
          'id_token': jwt,
        }),
      );
      expect(decoded.accountId, 'jwt-acc');
    });

    test('decode rejects malformed blobs', () {
      expect(() => ChatGptOAuthCredentials.decode('[]'), throwsFormatException);
      expect(
        () => ChatGptOAuthCredentials.decode('{"access_token":""}'),
        throwsFormatException,
      );
    });
  });

  group('needsRefresh', () {
    final expiry = DateTime.utc(2026, 1, 2, 3, 4, 5);
    ChatGptOAuthCredentials withExpiry(DateTime? expiresAt) =>
        ChatGptOAuthCredentials(
          accessToken: 'at',
          refreshToken: 'rt',
          idToken: 'it',
          expiresAt: expiresAt,
        );

    test('is false when expiresAt is null', () {
      expect(withExpiry(null).needsRefresh(expiry), isFalse);
    });

    test('is true when now is at or past expiry', () {
      expect(withExpiry(expiry).needsRefresh(expiry), isTrue);
    });

    test('is true within the skew window', () {
      expect(
        withExpiry(
          expiry,
        ).needsRefresh(expiry.subtract(const Duration(seconds: 30))),
        isTrue,
      );
    });

    test('is false well before expiry', () {
      expect(
        withExpiry(
          expiry,
        ).needsRefresh(expiry.subtract(const Duration(days: 1))),
        isFalse,
      );
    });
  });

  group('token endpoint', () {
    test('exchange posts a form body and parses all tokens', () async {
      final client = http_testing.MockClient((request) async {
        expect(request.url.host, 'auth.openai.com');
        expect(request.url.path, '/oauth/token');
        expect(
          request.headers['content-type'],
          contains('application/x-www-form-urlencoded'),
        );
        final body = Uri.splitQueryString(request.body);
        expect(body['grant_type'], 'authorization_code');
        expect(body['code'], 'the-code');
        expect(body['code_verifier'], 'the-verifier');
        expect(body['client_id'], chatGptOAuthClientId);
        return http.Response(
          jsonEncode({
            'access_token': 'at-1',
            'refresh_token': 'rt-1',
            'id_token': 'it-1',
          }),
          200,
        );
      });

      final credentials = await exchangeChatGptAuthorizationCode(
        code: 'the-code',
        redirectUri: 'http://127.0.0.1:1455/auth/callback',
        codeVerifier: 'the-verifier',
        client: client,
      );
      expect(credentials.accessToken, 'at-1');
      expect(credentials.refreshToken, 'rt-1');
      expect(credentials.expiresAt, isNull);
    });

    test('exchange parses expires_in into a future expiresAt', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response(
          jsonEncode({
            'access_token': 'at-1',
            'refresh_token': 'rt-1',
            'id_token': 'it-1',
            'expires_in': 3600,
          }),
          200,
        ),
      );
      final credentials = await exchangeChatGptAuthorizationCode(
        code: 'the-code',
        redirectUri: 'http://127.0.0.1:1455/auth/callback',
        codeVerifier: 'the-verifier',
        client: client,
      );
      final now = DateTime.now().toUtc();
      expect(credentials.expiresAt, isNotNull);
      expect(credentials.expiresAt!.isAfter(now), isTrue);
      expect(
        credentials.expiresAt!.isBefore(now.add(const Duration(minutes: 61))),
        isTrue,
      );
    });

    test(
      'refresh posts JSON and keeps the old refresh token when absent',
      () async {
        final client = http_testing.MockClient((request) async {
          expect(request.headers['content-type'], contains('application/json'));
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['grant_type'], 'refresh_token');
          expect(body['refresh_token'], 'rt-old');
          return http.Response(jsonEncode({'access_token': 'at-new'}), 200);
        });

        final oldExpiry = DateTime.utc(2026, 1, 2, 3, 4, 5);
        final old = ChatGptOAuthCredentials(
          accessToken: 'at-old',
          refreshToken: 'rt-old',
          idToken: 'it-old',
          accountId: 'acc-1',
          expiresAt: oldExpiry,
        );
        final refreshed = await refreshChatGptCredentials(old, client: client);
        expect(refreshed.accessToken, 'at-new');
        expect(refreshed.refreshToken, 'rt-old');
        expect(refreshed.idToken, 'it-old');
        expect(refreshed.accountId, 'acc-1');
        expect(refreshed.expiresAt, oldExpiry);
      },
    );

    test('an error response raises ConfigException with the reason', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response(
          jsonEncode({
            'error': 'invalid_grant',
            'error_description': 'code expired',
          }),
          400,
        ),
      );
      expect(
        () => exchangeChatGptAuthorizationCode(
          code: 'x',
          redirectUri: 'y',
          codeVerifier: 'z',
          client: client,
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('code expired'),
          ),
        ),
      );
    });

    test('a network failure wraps into ConfigException', () async {
      final client = http_testing.MockClient(
        (request) async => throw http.ClientException('network down'),
      );
      expect(
        () => exchangeChatGptAuthorizationCode(
          code: 'x',
          redirectUri: 'y',
          codeVerifier: 'z',
          client: client,
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('ChatGPT OAuth token request failed'),
          ),
        ),
      );
    });

    test('a missing access_token raises ConfigException', () async {
      final client = http_testing.MockClient(
        (request) async =>
            http.Response(jsonEncode({'refresh_token': 'rt'}), 200),
      );
      expect(
        () => exchangeChatGptAuthorizationCode(
          code: 'x',
          redirectUri: 'y',
          codeVerifier: 'z',
          client: client,
        ),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            contains('no access_token'),
          ),
        ),
      );
    });

    test(
      'a hanging token endpoint fails fast with a TimeoutException instead '
      'of hanging the refresh (issue #1036)',
      timeout: const Timeout(Duration(seconds: 20)),
      () async {
        providerTimeoutsOverride = const ProviderTimeoutsOverride(
          fetchRead: Duration(milliseconds: 150),
        );
        final client = http_testing.MockClient(
          (_) => Completer<http.Response>().future,
        );
        await expectLater(
          exchangeChatGptAuthorizationCode(
            code: 'x',
            redirectUri: 'y',
            codeVerifier: 'z',
            client: client,
          ),
          throwsA(
            isA<ConfigException>().having(
              (e) => e.message,
              'message',
              allOf(
                contains('TimeoutException'),
                contains('ChatGPT OAuth token'),
              ),
            ),
          ),
        );
      },
    );
  });

  group('chatGptLoopbackCallbackUri (gh-2797 UT-1/UT-2)', () {
    test('builds the canonical 127.0.0.1 origin for both registered ports', () {
      expect(
        chatGptLoopbackCallbackUri(1455).toString(),
        'http://127.0.0.1:1455/auth/callback',
      );
      expect(
        chatGptLoopbackCallbackUri(1457).toString(),
        'http://127.0.0.1:1457/auth/callback',
      );
    });

    test('never uses the localhost alias', () {
      final uri = chatGptLoopbackCallbackUri(1455);
      expect(uri.host, '127.0.0.1');
      expect(uri.host, isNot('localhost'));
    });

    test('authorize carries the builder redirect byte-identically', () {
      final redirect = chatGptLoopbackCallbackUri(1457).toString();
      final url = buildChatGptAuthorizeUrl(
        redirectUri: redirect,
        codeChallenge: 'challenge123',
        state: 'state-abc',
      );
      expect(url.queryParameters['redirect_uri'], redirect);
    });
  });

  group('ChatGptTokenRefreshReason (gh-2797 UT-3)', () {
    test('every reason serializes to its upstream wire value', () {
      expect(
        ChatGptTokenRefreshReason.proactiveExpiry.wireName,
        'proactive_expiry',
      );
      expect(ChatGptTokenRefreshReason.scheduled.wireName, 'scheduled');
      expect(
        ChatGptTokenRefreshReason.unauthorizedRecovery.wireName,
        'unauthorized_recovery',
      );
      expect(ChatGptTokenRefreshReason.forced.wireName, 'forced');
    });

    test('refresh carries the caller reason in the JSON body', () async {
      String? seenReason;
      final client = http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        seenReason = body['refresh_reason'] as String?;
        return http.Response(jsonEncode({'access_token': 'at-new'}), 200);
      });
      final old = ChatGptOAuthCredentials(
        accessToken: 'at-old',
        refreshToken: 'rt-old',
        idToken: 'it-old',
      );
      await refreshChatGptCredentials(
        old,
        client: client,
        reason: ChatGptTokenRefreshReason.unauthorizedRecovery,
      );
      expect(seenReason, 'unauthorized_recovery');
    });

    test('a 401 refresh rejection names the status and the OAuth error '
        '(gh-2797 AC7)', () async {
      final client = http_testing.MockClient(
        (request) async => http.Response(
          jsonEncode({
            'error': 'invalid_grant',
            'error_description': 'refresh token revoked',
          }),
          401,
        ),
      );
      final old = ChatGptOAuthCredentials(
        accessToken: 'at-old',
        refreshToken: 'rt-old',
        idToken: 'it-old',
      );
      await expectLater(
        refreshChatGptCredentials(old, client: client),
        throwsA(
          isA<ConfigException>().having(
            (e) => e.message,
            'message',
            allOf(contains('401'), contains('refresh token revoked')),
          ),
        ),
      );
    });

    test('refresh defaults to proactive_expiry', () async {
      String? seenReason;
      final client = http_testing.MockClient((request) async {
        final body = jsonDecode(request.body) as Map<String, dynamic>;
        seenReason = body['refresh_reason'] as String?;
        return http.Response(jsonEncode({'access_token': 'at-new'}), 200);
      });
      final old = ChatGptOAuthCredentials(
        accessToken: 'at-old',
        refreshToken: 'rt-old',
        idToken: 'it-old',
      );
      await refreshChatGptCredentials(old, client: client);
      expect(seenReason, 'proactive_expiry');
    });

    test('the authorization-code exchange carries no refresh_reason', () async {
      final client = http_testing.MockClient((request) async {
        // The exchange is form-encoded (the refresh is the JSON leg).
        final body = Uri.splitQueryString(request.body);
        expect(body.containsKey('refresh_reason'), isFalse);
        return http.Response(
          jsonEncode({
            'access_token': 'at-1',
            'refresh_token': 'rt-1',
            'id_token': 'it-1',
          }),
          200,
        );
      });
      await exchangeChatGptAuthorizationCode(
        code: 'the-code',
        redirectUri: 'http://127.0.0.1:1455/auth/callback',
        codeVerifier: 'the-verifier',
        client: client,
      );
    });
  });

  group('parseCodexAuthJson (gh-2797 UT-4/AC6)', () {
    String jwtPart(Map<String, Object?> json) =>
        base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');

    String idToken(String accountId) =>
        '${jwtPart({'alg': 'RS256'})}.${jwtPart({
          'https://api.openai.com/auth': {'chatgpt_account_id': accountId},
        })}.sig';

    test('parses the old minimal codex shape', () {
      final credentials = parseCodexAuthJson(
        jsonEncode({
          'tokens': {
            'access_token': 'at-old',
            'refresh_token': 'rt-old',
            'id_token': idToken('acc-old'),
          },
          'last_refresh': 1760000000,
        }),
      );
      expect(credentials, isNotNull);
      expect(credentials!.accessToken, 'at-old');
      expect(credentials.refreshToken, 'rt-old');
      expect(credentials.accountId, 'acc-old');
    });

    test('imports the current shape with optional provenance/owner fields', () {
      final credentials = parseCodexAuthJson(
        jsonEncode({
          'OPENAI_API_KEY': null,
          'tokens': {
            'access_token': 'at-cur',
            'refresh_token': 'rt-cur',
            'id_token': idToken('acc-cur'),
            'account_id': 'acc-cur',
            'plan_type': 'plus',
            'chatgpt_workspace_id': 'ws-1',
            'oauth_provenance': {
              'source': 'chatgpt',
              'authority_id': 'auth-1',
              'done_remote': true,
            },
            'login_owner': 'owner@example.com',
          },
          'last_refresh': '2026-12-17T00:00:00.000Z',
        }),
      );
      expect(credentials, isNotNull);
      expect(credentials!.accessToken, 'at-cur');
      expect(credentials.refreshToken, 'rt-cur');
      expect(credentials.accountId, 'acc-cur');
    });

    test('a second saved login never becomes the active account', () {
      final credentials = parseCodexAuthJson(
        jsonEncode({
          'tokens': {
            'access_token': 'at-primary',
            'refresh_token': 'rt-primary',
            'id_token': idToken('acc-primary'),
            'account_id': 'acc-primary',
          },
          'profiles': {
            'other': {
              'access_token': 'at-second',
              'refresh_token': 'rt-second',
              'id_token': idToken('acc-second'),
              'account_id': 'acc-second',
            },
          },
        }),
      );
      expect(credentials, isNotNull);
      expect(credentials!.accountId, 'acc-primary');
      expect(credentials.accessToken, 'at-primary');
    });

    test('a malformed or partial file fails without a usable credential', () {
      expect(parseCodexAuthJson('not json {'), isNull);
      expect(parseCodexAuthJson('[]'), isNull);
      expect(
        parseCodexAuthJson(
          jsonEncode({
            'tokens': {
              'access_token': 'at',
              'refresh_token': 'rt',
              // id_token missing — partial shape
            },
          }),
        ),
        isNull,
      );
    });

    test('a corrupted access-token JWT expiry does not fabricate validity', () {
      final credentials = parseCodexAuthJson(
        jsonEncode({
          'tokens': {
            'access_token': 'a.%%% b}.c',
            'refresh_token': 'rt',
            'id_token': idToken('acc'),
          },
        }),
      );
      expect(credentials, isNotNull);
      expect(credentials!.expiresAt, isNull);
    });
  });

  group('jwtEmailClaim', () {
    String token(Map<String, Object?> payload) {
      String part(Map<String, Object?> json) =>
          base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
      return '${part({'alg': 'RS256'})}.${part(payload)}.sig';
    }

    test('decodes the email claim', () {
      expect(
        jwtEmailClaim(token({'email': 'dev@acme.com', 'sub': 'u1'})),
        'dev@acme.com',
      );
      expect(jwtEmailClaim(token({'email': 'dev@acme.com'})), 'dev@acme.com');
    });

    test('returns null without a usable email claim', () {
      expect(jwtEmailClaim(token({'sub': 'u1'})), isNull);
      expect(jwtEmailClaim(token({'email': ''})), isNull);
      expect(jwtEmailClaim(token({'email': 42})), isNull);
    });

    test('returns null for malformed tokens', () {
      expect(jwtEmailClaim('not-a-jwt'), isNull);
      expect(jwtEmailClaim('header.only-two'), isNull);
      // A four-segment token is not the three-segment JWS shape the
      // readers accept.
      expect(jwtEmailClaim('a.b.c.d'), isNull);
      // The middle segment must be base64url JSON — a valid base64 of
      // non-JSON text decodes to no claim.
      expect(
        jwtEmailClaim('a.${base64Url.encode(utf8.encode('hi'))}.c'),
        isNull,
      );
      // Invalid base64 (bad padding) decodes to no claim, never throws.
      expect(jwtEmailClaim('a.%%% b}).c'), isNull);
    });
  });
}
