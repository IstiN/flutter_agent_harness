// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';
import 'dart:typed_data';

import 'package:fa/network/fa_network_client.dart';
import 'package:fa/network/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A recorded outgoing request.
class _RecordedRequest {
  _RecordedRequest(this.method, this.url, this.headers, this.body);

  final String method;
  final Uri url;
  final Map<String, String> headers;
  final String body;
}

/// Hand-written fake [http.Client]: records every request, replays the
/// scripted responses in order, and throws [StateError] on unexpected calls.
class _FakeHttpClient extends http.BaseClient {
  final List<_RecordedRequest> requests = [];
  final List<http.Response> _responses = [];
  int _index = 0;

  void respond(
    int status, {
    String body = '',
    Map<String, String> headers = const {},
  }) {
    _responses.add(http.Response(body, status, headers: headers));
  }

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final bodyBytes = await request.finalize().toBytes();
    requests.add(
      _RecordedRequest(
        request.method,
        request.url,
        Map.of(request.headers),
        utf8.decode(bodyBytes),
      ),
    );
    if (_index >= _responses.length) {
      throw StateError('unexpected request: ${request.method} ${request.url}');
    }
    final res = _responses[_index++];
    return http.StreamedResponse(
      Stream<Uint8List>.value(res.bodyBytes),
      res.statusCode,
      headers: res.headers,
      request: request,
      reasonPhrase: res.reasonPhrase,
    );
  }
}

const _networkJson =
    '{"id":"net1","name":"fa-team","ownerId":"u1","publicChannels":["c1"],'
    '"createdAt":"2026-01-02T03:04:05Z"}';

void main() {
  late _FakeHttpClient httpClient;
  late FaNetworkClient client;

  FaNetworkClient build({
    String baseUrl = 'https://network.fa1.dev',
    String? jwtToken,
    String? sessionToken,
  }) => FaNetworkClient(
    baseUrl: Uri.parse(baseUrl),
    httpClient: httpClient,
    jwtToken: jwtToken,
    sessionToken: sessionToken,
  );

  setUp(() {
    httpClient = _FakeHttpClient();
    client = build();
  });

  group('url joining and auth headers', () {
    test('trailing slash in baseUrl does not produce double slashes', () async {
      client = build(baseUrl: 'https://network.fa1.dev/');
      httpClient.respond(200, body: '{"status":"ok"}');
      await client.health();
      expect(
        httpClient.requests.single.url.toString(),
        'https://network.fa1.dev/healthz',
      );
    });

    test(
      'management routes prefer the JWT; member routes prefer the session',
      () async {
        client = build(jwtToken: 'jwt-tok', sessionToken: 'sess-tok');
        httpClient.respond(
          201,
          body: '{"id":"n","name":"x","ownerId":"u","publicChannels":[]}',
        );
        await client.createNetwork(name: 'x', password: 'hunter2hunter2');
        expect(
          httpClient.requests.single.headers['authorization'],
          'Bearer jwt-tok',
        );

        httpClient.respond(200, body: '[]');
        await client.listMembers('net1');
        expect(
          httpClient.requests.last.headers['authorization'],
          'Bearer sess-tok',
        );
      },
    );

    test('token setters swap the bearer', () async {
      client = build(sessionToken: 'a');
      client.session = 'b';
      httpClient.respond(200, body: '[]');
      await client.listMembers('net1');
      expect(httpClient.requests.single.headers['authorization'], 'Bearer b');
      client.jwt = 'j';
      httpClient.respond(204);
      await client.deleteNetwork('net1');
      expect(httpClient.requests.last.headers['authorization'], 'Bearer j');
    });
  });

  group('endpoints', () {
    test('health returns true on ok', () async {
      httpClient.respond(200, body: '{"status":"ok"}');
      expect(await client.health(), isTrue);
      expect(httpClient.requests.single.method, 'GET');
    });

    test(
      'patchDeviceRoster merges typed agents and sessions with account JWT',
      () async {
        late http.Request captured;
        final mock = MockClient((request) async {
          captured = request;
          return http.Response('{"patched":"dev/1"}', 200);
        });
        final deviceClient = FaNetworkClient(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          httpClient: mock,
          jwtToken: 'account-jwt',
          sessionToken: 'member-session',
        );

        await deviceClient.patchDeviceRoster(
          'dev/1',
          agents: const [
            DeviceRosterAgent(
              name: 'goal',
              state: 'live',
              exposed: true,
              dmPub: 'pub-1',
            ),
          ],
          sessions: const [
            DeviceRosterSession(
              id: 'session-1',
              state: 'live',
              networks: ['personal-1'],
              title: 'Release plan',
              path: '/work/flutter_agent',
              lastActivity: '2026-11-12T09:00:00.000Z',
            ),
          ],
        );

        expect(captured.method, 'PATCH');
        expect(captured.url.path, '/api/devices/dev%2F1/roster');
        expect(captured.headers['authorization'], 'Bearer account-jwt');
        expect(captured.headers['content-type'], contains('application/json'));
        expect(jsonDecode(captured.body), {
          'agents': [
            {
              'name': 'goal',
              'state': 'live',
              'exposed': true,
              'dmPub': 'pub-1',
            },
          ],
          'sessions': [
            {
              'id': 'session-1',
              'state': 'live',
              'networks': ['personal-1'],
              'title': 'Release plan',
              'path': '/work/flutter_agent',
              'lastActivity': '2026-11-12T09:00:00.000Z',
            },
          ],
        });
      },
    );

    test(
      'renameDevice patches the encoded id with the account JWT only',
      () async {
        late http.Request captured;
        final mock = MockClient((request) async {
          captured = request;
          return http.Response(
            '{"deviceId":"dev/1","friendlyName":"Studio"}',
            200,
          );
        });
        final deviceClient = FaNetworkClient(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          httpClient: mock,
          jwtToken: 'account-jwt',
          sessionToken: 'member-session',
        );

        final result = await deviceClient.renameDevice('dev/1', 'Studio');

        expect(result.deviceId, 'dev/1');
        expect(result.friendlyName, 'Studio');
        expect(captured.method, 'PATCH');
        expect(captured.url.path, '/api/devices/dev%2F1/name');
        expect(captured.headers['authorization'], 'Bearer account-jwt');
        expect(captured.headers['content-type'], contains('application/json'));
        expect(jsonDecode(captured.body), {'name': 'Studio'});
      },
    );

    test('revokeDevice DELETEs the encoded id with the account JWT', () async {
      late http.Request captured;
      final mock = MockClient((request) async {
        captured = request;
        return http.Response('', 204);
      });
      final deviceClient = FaNetworkClient(
        baseUrl: Uri.parse('https://network.fa1.dev'),
        httpClient: mock,
        jwtToken: 'account-jwt',
        sessionToken: '[REDACTED:Sensitive-Value]',
      );

      await deviceClient.revokeDevice('dev/1');

      expect(captured.method, 'DELETE');
      expect(captured.url.path, '/api/devices/dev%2F1');
      expect(captured.headers['authorization'], 'Bearer account-jwt');
    });

    test(
      'listDevices decodes the account envelope and revocation metadata',
      () async {
        late http.Request captured;
        final mock = MockClient((request) async {
          captured = request;
          return http.Response(
            '{"devices":[{"deviceId":"dev-1","name":"MacBook",'
            '"friendlyName":"Studio","createdAt":"2026-01-02T03:04:05Z"},'
            '{"deviceId":"dev-2","name":"Pixel",'
            '"createdAt":"2026-01-03T03:04:05Z",'
            '"revokedAt":"2026-01-04T03:04:05Z"}]}',
            200,
          );
        });
        final deviceClient = FaNetworkClient(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          httpClient: mock,
          jwtToken: 'account-jwt',
          sessionToken: 'member-session',
        );

        final devices = await deviceClient.listDevices();

        expect(captured.method, 'GET');
        expect(captured.url.path, '/api/devices');
        expect(captured.headers['authorization'], 'Bearer account-jwt');
        expect(devices, hasLength(2));
        expect(devices.first.displayName, 'Studio');
        expect(devices.first.createdAt, DateTime.utc(2026, 1, 2, 3, 4, 5));
        expect(devices.last.friendlyName, isNull);
        expect(devices.last.displayName, 'Pixel');
        expect(devices.last.revokedAt, DateTime.utc(2026, 1, 4, 3, 4, 5));
      },
    );

    test(
      'listNetworkDevices decodes friendly name, presence, and agent DM keys',
      () async {
        late http.Request captured;
        final mock = MockClient((request) async {
          captured = request;
          return http.Response(
            '{"devices":[{"deviceId":"dev-remote","name":"thinkpad",'
            '"friendlyName":"Workstation","presence":"offline",'
            '"userId":"user-1","agents":['
            '{"name":"goal","state":"live","exposed":true,'
            '"dmPub":"cHViLWdvYWw="},'
            '{"address":"scout@dev-remote","state":"busy","exposed":true,'
            '"dmPub":"cHViLXNjb3V0"},'
            '{"name":"missing-key","state":"live","exposed":true}'
            ']}]}',
            200,
          );
        });
        final deviceClient = FaNetworkClient(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          httpClient: mock,
          jwtToken: 'account-jwt',
          sessionToken: 'member-session',
        );

        final devices = await deviceClient.listNetworkDevices('net/personal');

        expect(captured.method, 'GET');
        expect(captured.url.path, '/api/networks/net%2Fpersonal/devices');
        expect(captured.headers['authorization'], 'Bearer account-jwt');
        expect(devices.single.deviceId, 'dev-remote');
        expect(devices.single.displayName, 'Workstation');
        expect(devices.single.name, 'thinkpad');
        expect(devices.single.presence, 'offline');
        expect(devices.single.userId, 'user-1');
        expect(devices.single.agentDmPubs, {
          'goal@dev-remote': 'cHViLWdvYWw=',
          'scout@dev-remote': 'cHViLXNjb3V0',
        });
      },
    );

    test(
      'createNetwork posts name+password and parses joinCredentials',
      () async {
        httpClient.respond(
          201,
          // The server's real envelope: {network: {...}, joinCredentials: {...}}
          // (fa_network internal/server/networks.go createNetwork).
          body:
              '{"network":{"id":"net1","name":"fa-team","ownerId":"u1",'
              '"publicChannels":[]},'
              '"joinCredentials":{"networkId":"net1","password":"pw123456"}}',
        );
        final result = await client.createNetwork(
          name: 'fa-team',
          password: 'hunter2hunter2',
        );
        expect(result.network.id, 'net1');
        expect(result.joinCredentials?.networkId, 'net1');
        expect(result.joinCredentials?.password, 'pw123456');
        final req = httpClient.requests.single;
        expect(req.method, 'POST');
        expect(req.url.path, '/api/networks');
        expect(jsonDecode(req.body), {
          'name': 'fa-team',
          'password': 'hunter2hunter2',
        });
      },
    );

    test('management routes never fall back to a session token (a bare '
        'session token earns a confusing invalid token 401 — send no '
        'header instead)', () async {
      final sessionOnly = FaNetworkClient(
        baseUrl: Uri.parse('https://network.fa1.dev'),
        httpClient: httpClient,
        sessionToken: 'st-1',
      );
      httpClient.respond(
        401,
        body:
            '{"error":{"code":"unauthorized","message":"auth token required"}}',
      );
      await expectLater(
        sessionOnly.createNetwork(name: 'fa-team', password: 'supersecret1'),
        throwsA(isA<FaNetworkException>()),
      );
      expect(httpClient.requests.single.headers['authorization'], isNull);
    });

    test(
      'joinNetwork posts password+displayName and parses JoinResult',
      () async {
        httpClient.respond(
          200,
          body:
              '{"sessionToken":"sess","identity":{"id":"m1",'
              '"class":"guest","displayName":"G"},"network":$_networkJson}',
        );
        final result = await client.joinNetwork(
          'net1',
          password: 'hunter2hunter2',
          displayName: 'G',
        );
        expect(result.sessionToken, 'sess');
        expect(result.identity.memberClass, MemberClass.guest);
        expect(result.network?.name, 'fa-team');
        final req = httpClient.requests.single;
        expect(req.url.path, '/api/networks/net1/join');
        expect(jsonDecode(req.body), {
          'password': 'hunter2hunter2',
          'displayName': 'G',
        });
      },
    );

    test('getNetwork parses Network', () async {
      httpClient.respond(200, body: _networkJson);
      final n = await client.getNetwork('net1');
      expect(n.name, 'fa-team');
      expect(httpClient.requests.single.method, 'GET');
    });

    test('updateNetwork patches and parses Network', () async {
      httpClient.respond(200, body: _networkJson);
      final n = await client.updateNetwork('net1', name: 'new-name');
      expect(n.id, 'net1');
      final req = httpClient.requests.single;
      expect(req.method, 'PATCH');
      expect(jsonDecode(req.body), {'name': 'new-name'});
    });

    test('updateNetwork toggles the public-directory listing', () async {
      httpClient.respond(
        200,
        body:
            '{"id":"net1","name":"fa-team","ownerId":"u1",'
            '"publicChannels":[],"public":true}',
      );
      final n = await client.updateNetwork('net1', isPublic: true);
      expect(n.isPublic, isTrue);
      expect(jsonDecode(httpClient.requests.single.body), {'public': true});
    });

    test('listPublicNetworks is anonymous and parses the envelope', () async {
      client = build(jwtToken: 'jwt-tok', sessionToken: 'sess-tok');
      httpClient.respond(
        200,
        body:
            '{"items":[{"id":"pub-1","name":"open-hub",'
            '"publicChannels":3,"memberCount":42}],"nextCursor":"p2"}',
      );
      final page = await client.listPublicNetworks(limit: 10, cursor: 'p1');
      expect(page, isNotNull);
      expect(page!.items.single.id, 'pub-1');
      expect(page.items.single.name, 'open-hub');
      expect(page.items.single.publicChannelCount, 3);
      expect(page.items.single.memberCount, 42);
      expect(page.nextCursor, 'p2');
      final req = httpClient.requests.single;
      expect(req.method, 'GET');
      expect(req.url.path, '/api/networks/public');
      expect(req.url.queryParameters, {'limit': '10', 'cursor': 'p1'});
      // Anonymous route: no bearer even when both tokens are set.
      expect(req.headers.containsKey('authorization'), isFalse);
    });

    test('listPublicNetworks: an empty nextCursor is the last page', () async {
      httpClient.respond(200, body: '{"items":[],"nextCursor":""}');
      final page = await client.listPublicNetworks();
      expect(page, isNotNull);
      expect(page!.items, isEmpty);
      expect(page.nextCursor, isNull);
      expect(httpClient.requests.single.url.query, isEmpty);
    });

    test(
      'listPublicNetworks returns null on 404/429 instead of throwing',
      () async {
        httpClient.respond(
          404,
          body: '{"error":{"code":"not_found","message":"nope"}}',
        );
        expect(await client.listPublicNetworks(), isNull);
        httpClient.respond(
          429,
          body: '{"error":{"code":"throttled","message":"slow down"}}',
          headers: {'retry-after': '30'},
        );
        expect(await client.listPublicNetworks(), isNull);
      },
    );

    test('listAccountNetworks sends the JWT and parses items in server '
        'order', () async {
      client = build(jwtToken: 'jwt-tok', sessionToken: 'sess-tok');
      httpClient.respond(
        200,
        body:
            '{"items":['
            '{"id":"n2","name":"fa-network","public":false,'
            '"memberClass":"owner"},'
            '{"id":"n1","name":"old-hub","public":true,'
            '"memberClass":"guest"}]}',
      );
      final items = await client.listAccountNetworks();
      expect(items, hasLength(2));
      expect(items.first.id, 'n2'); // newest first — server order kept
      expect(items.first.name, 'fa-network');
      expect(items.first.isPublic, isFalse);
      expect(items.first.memberClass, MemberClass.owner);
      expect(items[1].id, 'n1');
      expect(items[1].isPublic, isTrue);
      expect(items[1].memberClass, MemberClass.guest);
      final req = httpClient.requests.single;
      expect(req.method, 'GET');
      expect(req.url.path, '/api/networks/mine');
      expect(req.url.query, isEmpty);
      // Management route: the JWT wins even when a session token is set.
      expect(req.headers['authorization'], 'Bearer jwt-tok');
    });

    test(
      'listAccountNetworks: absent/empty items parse to an empty list',
      () async {
        httpClient.respond(200, body: '{"items":[]}');
        expect(await client.listAccountNetworks(), isEmpty);
        httpClient.respond(200, body: '{}');
        expect(await client.listAccountNetworks(), isEmpty);
      },
    );

    test(
      'listAccountNetworks skips a malformed row, not the whole list',
      () async {
        client = build(jwtToken: 'jwt-tok');
        httpClient.respond(
          200,
          body:
              '{"items":['
              '{"id":"n2","name":"fa-network","memberClass":"owner"},'
              '{"name":"broken-row"},'
              '{"id":"n1","name":"old-hub","memberClass":"guest"}]}',
        );

        final items = await client.listAccountNetworks();

        expect(items.map((n) => n.id), ['n2', 'n1']);
      },
    );

    test('listAccountNetworks surfaces non-200 as FaNetworkException '
        '(the manager owns the 404 tolerance)', () async {
      client = build(jwtToken: 'jwt-tok');
      httpClient.respond(
        404,
        body: '{"error":{"code":"not_found","message":"no route"}}',
      );
      await expectLater(
        client.listAccountNetworks(),
        throwsA(
          isA<FaNetworkException>()
              .having((e) => e.statusCode, 'statusCode', 404)
              .having((e) => e.code, 'code', 'not_found'),
        ),
      );
    });

    test('listInbox uses only limit+cursor, the account JWT, and OpenAPI '
        'createdAt/base64 envelope fields', () async {
      client = build(jwtToken: 'jwt-tok', sessionToken: 'sess-tok');
      httpClient.respond(
        200,
        body:
            '{"items":[{"kind":"channel","networkId":"net1","id":"c1",'
            '"title":"general","lastActivity":"2026-08-01T12:00:00Z",'
            '"unreadCount":3,"lastEnvelope":{"id":"env1",'
            '"channelId":"c1","senderId":"member1","payload":"aGVsbG8=",'
            '"createdAt":"2026-08-01T12:00:00Z"}}],"nextCursor":"next"}',
      );

      final page = await client.listInbox(limit: 25, cursor: 'opaque cursor');

      final item = page.items.single;
      expect(item.lastActivity, DateTime.utc(2026, 8, 1, 12));
      expect(item.unreadCount, 3);
      expect(item.lastEnvelope?.channelId, 'c1');
      expect(item.lastEnvelope?.payload, 'aGVsbG8=');
      expect(item.lastEnvelope?.createdAt, DateTime.utc(2026, 8, 1, 12));
      expect(page.nextCursor, 'next');
      final req = httpClient.requests.single;
      expect(req.method, 'GET');
      expect(req.url.origin, 'https://network.fa1.dev');
      expect(req.url.path, '/api/inbox');
      expect(req.url.queryParameters, {
        'limit': '25',
        'cursor': 'opaque cursor',
      });
      expect(req.url.queryParameters.containsKey('kinds'), isFalse);
      expect(req.headers['authorization'], 'Bearer jwt-tok');
    });

    test(
      'listDmInbox windows a DM view and parses connector-wire rows',
      () async {
        client = build(jwtToken: 'jwt-tok', sessionToken: 'sess-tok');
        httpClient.respond(
          200,
          body:
              '{"items":[{"id":"dm-1","channelId":'
              '"dm:user:u1:goal@dev-1","senderId":"user:u1",'
              '"payload":"ZmFuZXQx",'
              '"createdAt":"2026-11-12T10:00:00.000Z"}],'
              '"nextCursor":"older-dm"}',
        );

        final page = await client.listDmInbox(
          'dm:user:u1:goal@dev-1',
          limit: 20,
          cursor: 'current cursor',
        );

        final row = page.items.single;
        expect(row.id, 'dm-1');
        expect(row.channelId, 'dm:user:u1:goal@dev-1');
        expect(row.senderId, 'user:u1');
        expect(row.payload, 'ZmFuZXQx');
        expect(row.createdAt, DateTime.utc(2026, 11, 12, 10));
        expect(page.nextCursor, 'older-dm');
        final req = httpClient.requests.single;
        expect(req.method, 'GET');
        expect(req.url.path, '/api/channels/dm:user:u1:goal@dev-1/messages');
        expect(req.url.queryParameters, {
          'limit': '20',
          'cursor': 'current cursor',
        });
        expect(req.headers['authorization'], 'Bearer jwt-tok');
      },
    );

    test('deleteNetwork accepts 204', () async {
      httpClient.respond(204);
      await client.deleteNetwork('net1');
      expect(httpClient.requests.single.method, 'DELETE');
    });

    test('addAdmin posts userId and parses Member', () async {
      httpClient.respond(
        201,
        body:
            '{"id":"u2","class":"admin","displayName":"B",'
            '"presence":"offline"}',
      );
      final m = await client.addAdmin('net1', userId: 'u2');
      expect(m.memberClass, MemberClass.admin);
      expect(jsonDecode(httpClient.requests.single.body), {'userId': 'u2'});
    });

    test('removeAdmin deletes', () async {
      httpClient.respond(204);
      await client.removeAdmin('net1', 'u2');
      expect(
        httpClient.requests.single.url.path,
        '/api/networks/net1/admins/u2',
      );
    });

    test('listMembers parses the roster', () async {
      httpClient.respond(
        200,
        body:
            '[{"id":"m1","class":"owner","displayName":"A",'
            '"presence":"live","access":{"scope":"network"}},'
            '{"id":"m2","class":"agent","displayName":"B",'
            '"presence":"offline","access":{"scope":"channels",'
            '"channelIds":["c1","c2"]}}]',
      );
      final members = await client.listMembers('net1');
      expect(members, hasLength(2));
      expect(members[0].access?.scope, MemberAccessScope.network);
      expect(members[1].memberClass, MemberClass.agent);
      expect(members[1].access?.channelIds, ['c1', 'c2']);
    });

    test('listChannels parses channels', () async {
      httpClient.respond(
        200,
        body:
            '[{"id":"c1","networkId":"net1","name":"general",'
            '"public":false}]',
      );
      final channels = await client.listChannels('net1');
      expect(channels.single.name, 'general');
      expect(channels.single.isPublic, isFalse);
    });

    test('createChannel posts the create request', () async {
      httpClient.respond(
        201,
        body:
            '{"id":"c1","networkId":"net1","name":"show","public":true,'
            '"retentionDays":7}',
      );
      final c = await client.createChannel(
        'net1',
        name: 'show',
        isPublic: true,
        retentionDays: 7,
      );
      expect(c.isPublic, isTrue);
      expect(c.retentionDays, 7);
      expect(jsonDecode(httpClient.requests.single.body), {
        'name': 'show',
        'public': true,
        'retentionDays': 7,
      });
    });

    test('getChannel parses channel', () async {
      httpClient.respond(
        200,
        body: '{"id":"c1","networkId":"net1","public":false}',
      );
      final c = await client.getChannel('c1');
      expect(c.networkId, 'net1');
      expect(httpClient.requests.single.url.path, '/api/channels/c1');
    });

    test('updateChannel sends public/acl/clearRetention', () async {
      httpClient.respond(
        200,
        body: '{"id":"c1","networkId":"net1","public":true}',
      );
      await client.updateChannel(
        'c1',
        isPublic: true,
        acl: const ['k1', 'k2'],
        clearRetention: true,
      );
      expect(jsonDecode(httpClient.requests.single.body), {
        'public': true,
        'acl': ['k1', 'k2'],
        'clearRetention': true,
      });
    });

    test('deleteChannel deletes', () async {
      httpClient.respond(204);
      await client.deleteChannel('c1');
      expect(httpClient.requests.single.url.path, '/api/channels/c1');
    });

    test('listMessages passes cursor+limit and parses the page', () async {
      httpClient.respond(
        200,
        body:
            '{"items":[{"id":"e1","channelId":"c1","senderId":"m1",'
            '"payload":"aGk=","createdAt":"2026-01-02T03:04:05Z"}],'
            '"nextCursor":"cur2"}',
      );
      final page = await client.listMessages('c1', cursor: 'cur1', limit: 10);
      expect(page.items.single.payload, 'aGk=');
      expect(page.nextCursor, 'cur2');
      final uri = httpClient.requests.single.url;
      expect(uri.queryParameters['cursor'], 'cur1');
      expect(uri.queryParameters['limit'], '10');
    });

    test('markChannelRead sends exactly one selector and encodes the opaque '
        'channel id path segment', () async {
      client = build(jwtToken: 'jwt-tok', sessionToken: 'sess-tok');
      const channelId = 'channel/ opaque?#%';
      httpClient.respond(204);
      await client.markChannelRead(channelId, seq: 7);
      var req = httpClient.requests.single;
      expect(req.method, 'PATCH');
      expect(
        req.url.toString(),
        'https://network.fa1.dev/api/channels/'
        '${Uri.encodeComponent(channelId)}/read',
      );
      expect(req.headers['authorization'], 'Bearer jwt-tok');
      expect(jsonDecode(req.body), {'seq': 7});

      httpClient.respond(204);
      await client.markChannelRead('c1', envelopeId: 'env1');
      req = httpClient.requests.last;
      expect(jsonDecode(req.body), {'envelopeId': 'env1'});

      httpClient.respond(204);
      await client.markChannelRead('c1', all: true);
      req = httpClient.requests.last;
      expect(jsonDecode(req.body), {'all': true});
    });

    test('markChannelRead rejects zero or multiple selectors before HTTP', () {
      final invalidCalls = <void Function()>[
        () => client.markChannelRead('c1'),
        () => client.markChannelRead('c1', seq: 1, envelopeId: 'env1'),
        () => client.markChannelRead('c1', seq: 1, all: true),
        () => client.markChannelRead('c1', envelopeId: 'env1', all: true),
        () =>
            client.markChannelRead('c1', seq: 1, envelopeId: 'env1', all: true),
      ];

      for (final call in invalidCalls) {
        expect(call, throwsArgumentError);
      }
      expect(httpClient.requests, isEmpty);
    });

    test('sendMessage posts the envelope and parses the 202 echo', () async {
      httpClient.respond(
        202,
        body:
            '{"id":"e1","channelId":"c1","senderId":"m1","payload":"aGk=",'
            '"mentions":["a1"],"createdAt":"2026-01-02T03:04:05Z"}',
      );
      final e = await client.sendMessage(
        'c1',
        id: 'e1',
        payload: 'aGk=',
        mentions: const ['a1'],
      );
      expect(e.mentions, ['a1']);
      expect(jsonDecode(httpClient.requests.single.body), {
        'id': 'e1',
        'payload': 'aGk=',
        'mentions': ['a1'],
      });
    });

    test('listAgents parses the agent roster', () async {
      httpClient.respond(
        200,
        body:
            '[{"agentId":"a1","displayName":"Helper","presence":"offline",'
            '"wakeupRegistered":true}]',
      );
      final agents = await client.listAgents('net1');
      expect(agents.single.agentId, 'a1');
      expect(agents.single.wakeupRegistered, isTrue);
    });

    test('deleteAgent uses the owner/admin management route', () async {
      client = build(jwtToken: 'jwt-1', sessionToken: 'sess-1');
      httpClient.respond(204);

      await client.deleteAgent('net1', 'agent-1');

      final req = httpClient.requests.single;
      expect(req.method, 'DELETE');
      expect(req.url.path, '/api/networks/net1/agents/agent-1');
      expect(req.headers['authorization'], 'Bearer jwt-1');
      expect(req.body, isEmpty);
    });

    group('enrollAgent', () {
      const enrollBody =
          '{"name":"ops-bot","hubUrl":"wss://hub.fa1.dev/ws",'
          '"clientSecret":"sk_enroll_123",'
          '"enrolledAt":"2026-02-03T04:05:06Z",'
          '"note":"store clientSecret now - never returned again"}';

      test('posts the name as a management call and parses the one-time '
          'credential', () async {
        client = build(jwtToken: 'jwt-1', sessionToken: 'sess-1');
        httpClient.respond(201, body: enrollBody);
        final enrollment = await client.enrollAgent('net1', name: 'ops-bot');
        expect(enrollment.name, 'ops-bot');
        expect(enrollment.hubUrl, 'wss://hub.fa1.dev/ws');
        expect(enrollment.clientSecret, 'sk_enroll_123');
        expect(enrollment.enrolledAt, '2026-02-03T04:05:06Z');
        expect(enrollment.note, contains('never returned again'));
        final req = httpClient.requests.single;
        expect(req.method, 'POST');
        expect(req.url.path, '/api/networks/net1/agents/enroll');
        expect(jsonDecode(req.body), {'name': 'ops-bot'});
        // Management class only — the JWT wins over the session token.
        expect(req.headers['authorization'], 'Bearer jwt-1');
      });

      test('tolerates a missing note', () async {
        httpClient.respond(
          201,
          body:
              '{"name":"ops-bot","hubUrl":"wss://hub.fa1.dev/ws",'
              '"clientSecret":"sk_enroll_123",'
              '"enrolledAt":"2026-02-03T04:05:06Z"}',
        );
        final enrollment = await client.enrollAgent('net1', name: 'ops-bot');
        expect(enrollment.note, isNull);
      });

      Future<FaNetworkException> captureEnrollError(
        int status,
        String body,
      ) async {
        httpClient.respond(status, body: body);
        try {
          await client.enrollAgent('net1', name: 'ops-bot');
        } on FaNetworkException catch (e) {
          return e;
        }
        fail('expected FaNetworkException');
      }

      test(
        '403 forbidden_by_class surfaces the server code + message',
        () async {
          final e = await captureEnrollError(
            403,
            '{"error":{"code":"forbidden_by_class",'
            '"message":"owner or admin only"}}',
          );
          expect(e.statusCode, 403);
          expect(e.code, 'forbidden_by_class');
          expect(e.message, 'owner or admin only');
        },
      );

      test('400 invalid_credentials (bad name) maps its code', () async {
        final e = await captureEnrollError(
          400,
          '{"error":{"code":"invalid_credentials",'
          '"message":"invalid agent name"}}',
        );
        expect(e.statusCode, 400);
        expect(e.code, 'invalid_credentials');
      });

      test('503 hub_unavailable maps its code', () async {
        final e = await captureEnrollError(
          503,
          '{"error":{"code":"hub_unavailable","message":"hub offline"}}',
        );
        expect(e.statusCode, 503);
        expect(e.code, 'hub_unavailable');
      });
    });

    test('createAgentCredential posts to enrollments without rotating the '
        'legacy name credential', () async {
      client = build(jwtToken: 'jwt-1', sessionToken: 'sess-1');
      httpClient.respond(
        201,
        body:
            '{"name":"ops-bot","hubUrl":"wss://hub.fa1.dev/ws",'
            '"clientSecret":"sk_independent_123",'
            '"enrolledAt":"2026-02-03T04:05:06Z"}',
      );

      final enrollment = await client.createAgentCredential(
        'net1',
        name: 'ops-bot',
      );

      expect(enrollment.name, 'ops-bot');
      expect(enrollment.clientSecret, 'sk_independent_123');
      final req = httpClient.requests.single;
      expect(req.method, 'POST');
      expect(req.url.path, '/api/networks/net1/agents/enrollments');
      expect(jsonDecode(req.body), {'name': 'ops-bot'});
      expect(req.headers['authorization'], 'Bearer jwt-1');
    });

    test('createAgentCredential surfaces old-server 405 without a legacy '
        'rotation fallback', () async {
      client = build(jwtToken: 'jwt-1');
      httpClient.respond(405);

      await expectLater(
        client.createAgentCredential('net1', name: 'ops-bot'),
        throwsA(
          isA<FaNetworkException>().having(
            (e) => e.statusCode,
            'statusCode',
            405,
          ),
        ),
      );
      expect(httpClient.requests, hasLength(1));
      expect(
        httpClient.requests.single.url.path,
        '/api/networks/net1/agents/enrollments',
      );
    });

    test('createAgentCredential explains an old hub enroll_create rejection '
        'without retrying or rotating', () async {
      client = build(jwtToken: 'jwt-1');
      httpClient.respond(
        503,
        body:
            '{"error":{"code":"hub_unavailable",'
            '"message":"hub rejected enroll_create: bad_frame unknown op '
            'enroll_create: dap: unknown enrollment operation"}}',
        headers: {'retry-after': '7'},
      );

      await expectLater(
        client.createAgentCredential('net1', name: 'ops-bot'),
        throwsA(
          isA<FaNetworkException>()
              .having((e) => e.statusCode, 'statusCode', 503)
              .having((e) => e.code, 'code', 'enrollment_unsupported')
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('Update the DAP hub'),
                  contains('existing agent credentials were not changed'),
                  isNot(contains('bad_frame')),
                ),
              )
              .having((e) => e.retryAfterSeconds, 'retryAfterSeconds', 7),
        ),
      );
      expect(httpClient.requests, hasLength(1));
      expect(
        httpClient.requests.single.url.path,
        '/api/networks/net1/agents/enrollments',
      );
    });

    test('createAgentCredential preserves unrelated hub failures', () async {
      client = build(jwtToken: 'jwt-1');
      httpClient.respond(
        503,
        body:
            '{"error":{"code":"hub_unavailable",'
            '"message":"hub offline"}}',
      );

      await expectLater(
        client.createAgentCredential('net1', name: 'ops-bot'),
        throwsA(
          isA<FaNetworkException>()
              .having((e) => e.code, 'code', 'hub_unavailable')
              .having((e) => e.message, 'message', 'hub offline'),
        ),
      );
      expect(httpClient.requests, hasLength(1));
    });

    test('getWakeup parses the registration', () async {
      httpClient.respond(
        200,
        body: '{"url":"https://hook.example/x","debounceSeconds":300}',
      );
      final r = await client.getWakeup('net1', 'a1');
      expect(r.debounceSeconds, 300);
      expect(
        httpClient.requests.single.url.path,
        '/api/networks/net1/agents/a1/wakeups',
      );
    });

    test('registerWakeup posts url+secret+debounce', () async {
      httpClient.respond(
        201,
        body: '{"url":"https://hook.example/x","debounceSeconds":60}',
      );
      final r = await client.registerWakeup(
        'net1',
        'a1',
        url: 'https://hook.example/x',
        secret: 's3cr3t',
        debounceSeconds: 60,
      );
      expect(r.url, 'https://hook.example/x');
      expect(jsonDecode(httpClient.requests.single.body), {
        'url': 'https://hook.example/x',
        'secret': 's3cr3t',
        'debounceSeconds': 60,
      });
    });

    test('deleteWakeup deletes', () async {
      httpClient.respond(204);
      await client.deleteWakeup('net1', 'a1');
      expect(httpClient.requests.single.method, 'DELETE');
    });

    test('listWakeupLog parses dispatches and passes the cursor', () async {
      httpClient.respond(
        200,
        body:
            '{"items":[{"agentId":"a1","at":"2026-01-02T03:04:05Z",'
            '"outcome":"delivered"}],"nextCursor":"w2"}',
      );
      final page = await client.listWakeupLog('net1', cursor: 'w1');
      expect(page.items.single.outcome, 'delivered');
      expect(page.nextCursor, 'w2');
      expect(
        httpClient.requests.single.url.path,
        '/api/networks/net1/wakeups/log',
      );
      expect(httpClient.requests.single.url.queryParameters['cursor'], 'w1');
    });

    test('devLogin posts credentials and returns the token', () async {
      httpClient.respond(200, body: '{"token":"dev-tok"}');
      final token = await client.devLogin(login: 'dev', password: 'dev');
      expect(token, 'dev-tok');
      final req = httpClient.requests.single;
      expect(req.url.path, '/api/dev/login');
      expect(jsonDecode(req.body), {'login': 'dev', 'password': 'dev'});
      expect(req.headers.containsKey('authorization'), isFalse);
    });
  });

  group('auth endpoints (issue #955 iteration 3)', () {
    test('oauthProviders parses a bare list, anonymously', () async {
      httpClient.respond(200, body: '["google","github"]');
      final providers = await build().oauthProviders();
      expect(providers, ['google', 'github']);
      final req = httpClient.requests.single;
      expect(req.url.path, '/api/oauth-proxy/providers');
      expect(req.headers.containsKey('authorization'), isFalse);
    });

    test('oauthProviders parses {providers:[...]} and '
        '{enabledProviders:[...]}', () async {
      httpClient.respond(200, body: '{"providers":["apple"]}');
      expect(await build().oauthProviders(), ['apple']);

      httpClient.respond(
        200,
        body: '{"authenticationMode":"oauth","enabledProviders":["microsoft"]}',
      );
      expect(await build().oauthProviders(), ['microsoft']);
    });

    test(
      'oauthInitiate posts the proxy contract and parses auth_url',
      () async {
        httpClient.respond(
          200,
          body:
              '{"auth_url":"https://accounts.google.com/o/oauth2?state=st-1",'
              '"state":"st-1","expires_in":600}',
        );
        final result = await build().oauthInitiate(
          provider: 'google',
          redirectUri: Uri.parse('http://127.0.0.1:0/callback'),
        );
        expect(result.authUrl.host, 'accounts.google.com');
        expect(result.state, 'st-1');
        expect(result.expiresIn, 600);
        final req = httpClient.requests.single;
        expect(req.url.path, '/api/oauth-proxy/initiate');
        expect(jsonDecode(req.body), {
          'provider': 'google',
          'client_redirect_uri': 'http://127.0.0.1:0/callback',
          'client_type': 'desktop',
          'environment': 'prod',
        });
        expect(req.headers.containsKey('authorization'), isFalse);
      },
    );

    test('oauthExchange posts code+state and folds expiresIn into an '
        'absolute instant', () async {
      httpClient.respond(
        200,
        body:
            '{"accessToken":"at-1","refreshToken":"rt-1","expiresIn":3600,'
            '"refreshExpiresIn":86400,"tokenType":"Bearer"}',
      );
      final now = DateTime.utc(2026, 2, 1, 12);
      final bundle = await build().oauthExchange(
        code: 'temp-1',
        state: 'st-1',
        now: now,
      );
      expect(bundle.accessToken, 'at-1');
      expect(bundle.refreshToken, 'rt-1');
      expect(bundle.expiresAt, now.add(const Duration(hours: 1)));
      expect(bundle.refreshExpiresAt, now.add(const Duration(days: 1)));
      final req = httpClient.requests.single;
      expect(req.url.path, '/api/oauth-proxy/exchange');
      expect(jsonDecode(req.body), {'code': 'temp-1', 'state': 'st-1'});
    });

    test('oauthExchange surfaces the server error shape', () async {
      httpClient.respond(
        400,
        body:
            '{"error":{"code":"invalid_grant",'
            '"message":"code expired or unknown"}}',
      );
      await expectLater(
        build().oauthExchange(code: 'bad', state: 'st-1'),
        throwsA(
          isA<FaNetworkException>()
              .having((e) => e.statusCode, 'statusCode', 400)
              .having((e) => e.code, 'code', 'invalid_grant')
              .having((e) => e.message, 'message', 'code expired or unknown'),
        ),
      );
    });

    test(
      'oauthExchange retries once on iOS NSURLErrorDomain -1005 connection loss',
      () async {
        var attempts = 0;
        final flakyClient = _FlakyExchangeClient((req) async {
          attempts++;
          if (attempts == 1) {
            throw http.ClientException(
              'The network connection was lost. '
              '[domain=NSURLErrorDomain, code=-1005]',
              req.url,
            );
          }
          return http.StreamedResponse(
            Stream.value(
              utf8.encode(
                '{"accessToken":"at-retry","refreshToken":"rt-retry",'
                '"expiresIn":3600,"refreshExpiresIn":86400,"tokenType":"Bearer"}',
              ),
            ),
            200,
          );
        });
        final client = FaNetworkClient(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          httpClient: flakyClient,
        );
        final bundle = await client.oauthExchange(
          code: 'temp-1',
          state: 'st-1',
        );
        expect(attempts, 2);
        expect(bundle.accessToken, 'at-retry');
        expect(bundle.refreshToken, 'rt-retry');
      },
    );

    test(
      'oauthExchange does not retry non-connection-loss ClientException',
      () async {
        var attempts = 0;
        final flakyClient = _FlakyExchangeClient((req) async {
          attempts++;
          throw http.ClientException('TLS certificate invalid', req.url);
        });
        final client = FaNetworkClient(
          baseUrl: Uri.parse('https://network.fa1.dev'),
          httpClient: flakyClient,
        );
        await expectLater(
          client.oauthExchange(code: 'temp-1', state: 'st-1'),
          throwsA(isA<http.ClientException>()),
        );
        expect(attempts, 1);
      },
    );

    test('refreshTokens posts the refresh token and tolerates a missing '
        'refresh lifetime', () async {
      httpClient.respond(
        200,
        body: '{"accessToken":"at-2","refreshToken":"rt-2","expiresIn":3600}',
      );
      final now = DateTime.utc(2026, 2, 1, 12);
      final bundle = await build().refreshTokens('rt-1', now: now);
      expect(bundle.accessToken, 'at-2');
      expect(bundle.refreshExpiresAt, isNull);
      final req = httpClient.requests.single;
      expect(req.url.path, '/api/auth/refresh');
      expect(jsonDecode(req.body), {'refreshToken': 'rt-1'});
    });

    test('authUser sends the explicit Bearer token and parses the '
        'profile', () async {
      httpClient.respond(
        200,
        body:
            '{"authenticated":true,"id":"u1","email":"a@b.dev",'
            '"name":"Alice","pictureUrl":"https://img/a.png",'
            '"provider":"google"}',
      );
      final profile = await build(jwtToken: 'jwt-other').authUser('at-1');
      expect(profile.id, 'u1');
      expect(profile.email, 'a@b.dev');
      expect(profile.name, 'Alice');
      expect(profile.pictureUrl, 'https://img/a.png');
      expect(profile.provider, 'google');
      final req = httpClient.requests.single;
      expect(req.url.path, '/api/auth/user');
      expect(req.headers['authorization'], 'Bearer at-1');
    });

    test('authUser throws when the profile carries neither name nor '
        'email', () async {
      httpClient.respond(200, body: '{"authenticated":true,"id":"u1"}');
      await expectLater(
        build().authUser('at-1'),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('error mapping', () {
    Future<FaNetworkException> capture(
      int status, {
      String body = '',
      Map<String, String> headers = const {},
    }) async {
      httpClient.respond(status, body: body, headers: headers);
      try {
        await client.getNetwork('net1');
      } on FaNetworkException catch (e) {
        return e;
      }
      fail('expected FaNetworkException');
    }

    test('403 invalid_credentials carries the Retry-After seconds', () async {
      final e = await capture(
        403,
        body:
            '{"error":{"code":"invalid_credentials",'
            '"message":"wrong password"}}',
        headers: {'retry-after': '17'},
      );
      expect(e.statusCode, 403);
      expect(e.code, 'invalid_credentials');
      expect(e.message, 'wrong password');
      expect(e.retryAfterSeconds, 17);
    });

    test('403 channel_read_only maps its code', () async {
      final e = await capture(
        403,
        body: '{"error":{"code":"channel_read_only","message":"read only"}}',
      );
      expect(e.code, 'channel_read_only');
      expect(e.retryAfterSeconds, isNull);
    });

    test('429 throttled maps code and Retry-After', () async {
      final e = await capture(
        429,
        body: '{"error":{"code":"throttled","message":"slow down"}}',
        headers: {'retry-after': '5'},
      );
      expect(e.code, 'throttled');
      expect(e.retryAfterSeconds, 5);
    });

    test('404 not_found maps its code', () async {
      final e = await capture(
        404,
        body: '{"error":{"code":"not_found","message":"nope"}}',
      );
      expect(e.code, 'not_found');
    });

    test('non-Error 5xx body maps to http_5xx', () async {
      final e = await capture(502, body: 'bad gateway');
      expect(e.code, 'http_5xx');
      expect(e.statusCode, 502);
    });

    test('malformed JSON error body still raises FaNetworkException', () async {
      final e = await capture(400, body: '{not json');
      expect(e.code, 'http_400');
      expect(e.statusCode, 400);
    });

    test('malformed JSON success body raises a FormatException', () async {
      httpClient.respond(200, body: '{not json');
      await expectLater(client.getNetwork('net1'), throwsFormatException);
    });
  });
}

final class _FlakyExchangeClient extends http.BaseClient {
  _FlakyExchangeClient(this._onSend);
  final Future<http.StreamedResponse> Function(http.BaseRequest request)
  _onSend;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) =>
      _onSend(request);
}
