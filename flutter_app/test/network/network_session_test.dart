import 'dart:async';
import 'dart:convert';

import 'package:fa/network/channel_chat_service.dart';
import 'package:fa/network/envelope_codec.dart';
import 'package:fa/network/fa_network_client.dart';
import 'package:fa/network/fa_network_ws.dart';
import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/models.dart';
import 'package:fa/network/network_session.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:fa_ui/fa_ui.dart'
    show FaChatDelta, FaChatDeltaAppend, FaChatDeltaBatch;
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

NetworkSession _buildDecodingSession({
  required FakeHttpClient httpClient,
  required FakeWsConnector connector,
  required KeyWallet wallet,
  required Future<ChannelMessage> Function(Envelope envelope) decoder,
  String? jwtToken,
  Future<String?> Function()? freshAccountToken,
  Future<String?> Function()? refreshAccountToken,
}) {
  final client = FaNetworkClient(
    baseUrl: testBase,
    httpClient: httpClient,
    sessionToken: 'st-1',
    jwtToken: jwtToken,
  );
  final ws = FaNetworkWs(
    baseUrl: testBase,
    connector: connector,
    sessionToken: () => 'st-1',
  );
  return NetworkSession(
    networkId: 'net1',
    identity: const JoinedIdentity(
      id: 'me-1',
      memberClass: MemberClass.guest,
      displayName: 'Me',
    ),
    client: client,
    ws: ws,
    wallet: wallet,
    envelopeDecoder: decoder,
    freshAccountToken: freshAccountToken,
    refreshAccountToken: refreshAccountToken,
  );
}

ChannelMessage _decodedMessage(Envelope envelope) => ChannelMessage(
  envelopeId: envelope.id,
  senderId: envelope.senderId,
  senderPub: '',
  text: 'decoded ${envelope.id}',
  isOwn: false,
  createdAt: envelope.createdAt,
);

void main() {
  late ({String pub, String priv}) channelKeys;
  late ({String pub, String priv}) otherIdentity;

  setUp(() async {
    channelKeys = await EnvelopeCodec.newX25519KeyPair();
    otherIdentity = await EnvelopeCodec.newX25519KeyPair();
  });

  group('NetworkSession', () {
    test('start loads channels + roster and connects the socket', () async {
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        ),
      );
      addTearDown(session.close);

      await session.start();
      await pumpEventQueue();

      expect(session.channels.single.id, 'c1');
      expect(session.roster['other-1']?.displayName, 'Olya');
      expect(connector.channels, isNotEmpty);
    });

    test('reconnect restarts the socket and reloads the snapshot', () async {
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        ),
      );
      addTearDown(session.close);

      await session.start();
      await pumpEventQueue();
      expect(connector.channels, hasLength(1));

      await session.reconnect();
      await pumpEventQueue();

      expect(connector.channels, hasLength(2));
      expect(session.channels.single.id, 'c1');
      expect(session.roster['other-1']?.displayName, 'Olya');
      expect(session.error, isNull);
      expect(httpClient.requests, hasLength(4));
    });

    test(
      'renameChannel PATCHes with JWT auth and updates local metadata',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody);
        final session = buildSession(
          httpClient: httpClient,
          connector: FakeWsConnector(),
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
          jwtToken: 'jwt-1',
        );
        addTearDown(session.close);
        await session.start();
        httpClient.respond(
          200,
          body:
              '{"id":"c1","networkId":"net1","name":"ops",'
              '"public":false}',
        );

        final updated = await session.renameChannel('c1', '  ops  ');

        expect(updated.name, 'ops');
        expect(session.channels.single.name, 'ops');
        final patch = httpClient.requests.last;
        expect(patch.method, 'PATCH');
        expect(patch.url.path, '/api/channels/c1');
        expect(patch.headers['authorization'], 'Bearer jwt-1');
        expect(jsonDecode(patch.body), {'name': 'ops'});
      },
    );

    test(
      'deleteChannel waits for 204 then drops local channel state',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody)
          ..respond(200, body: '{"items":[],"nextCursor":""}')
          ..respond(204);
        final session = buildSession(
          httpClient: httpClient,
          connector: FakeWsConnector(),
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
          jwtToken: 'jwt-1',
        );
        addTearDown(session.close);
        await session.start();
        await session.openChannel('c1');
        expect(session.channelStates['c1'], isNotNull);

        await session.deleteChannel('c1');

        expect(session.channels, isEmpty);
        expect(session.channelStates.containsKey('c1'), isFalse);
        final delete = httpClient.requests.last;
        expect(delete.method, 'DELETE');
        expect(delete.url.path, '/api/channels/c1');
        expect(delete.headers['authorization'], 'Bearer jwt-1');
      },
    );

    test(
      'deleteAgent waits for 204, removes the roster entry and notifies',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody)
          ..respond(204);
        final session = buildSession(
          httpClient: httpClient,
          connector: FakeWsConnector(),
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
          jwtToken: 'jwt-1',
        );
        addTearDown(session.close);
        await session.start();
        session.roster['agent-1'] = const Member(
          id: 'agent-1',
          memberClass: MemberClass.agent,
          displayName: 'Helper',
          presence: Presence.live,
        );
        var notifications = 0;
        session.addListener(() => notifications++);

        await session.deleteAgent('agent-1');

        expect(session.roster.containsKey('agent-1'), isFalse);
        expect(notifications, 1);
        final delete = httpClient.requests.last;
        expect(delete.method, 'DELETE');
        expect(delete.url.path, '/api/networks/net1/agents/agent-1');
        expect(delete.headers['authorization'], 'Bearer jwt-1');
      },
    );

    test('openChannel decrypts history oldest-first and dedupes', () async {
      final wallet = await walletWithChannel(
        channelPub: channelKeys.pub,
        channelPriv: channelKeys.priv,
      );
      final payloadOld = await encryptAs(
        sender: otherIdentity,
        channelPub: channelKeys.pub,
        envelopeId: 'e-old',
        plaintext: 'привет из прошлого',
      );
      final payloadNew = await encryptAs(
        sender: otherIdentity,
        channelPub: channelKeys.pub,
        envelopeId: 'e-new',
        plaintext: 'свежее',
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(
          200,
          body: jsonEncode({
            // Chat-order contract: pages ascending oldest-first;
            // e-new listed twice (at-least-once).
            'items': [
              {
                'id': 'e-old',
                'channelId': 'c1',
                'senderId': 'other-1',
                'payload': payloadOld,
              },
              {
                'id': 'e-new',
                'channelId': 'c1',
                'senderId': 'other-1',
                'payload': payloadNew,
              },
              {
                'id': 'e-new',
                'channelId': 'c1',
                'senderId': 'other-1',
                'payload': payloadNew,
              },
            ],
            'nextCursor': '',
          }),
        );
      final session = buildSession(
        httpClient: httpClient,
        connector: FakeWsConnector(),
        wallet: wallet,
      );
      addTearDown(session.close);

      await session.start();
      await session.openChannel('c1');

      final messages = session.channelStates['c1']!.messages;
      expect(messages, hasLength(2));
      expect(messages[0].envelopeId, 'e-old');
      expect(messages[0].text, 'привет из прошлого');
      expect(messages[1].envelopeId, 'e-new');
      expect(messages[1].text, 'свежее');
      expect(messages[1].senderPub, isNotEmpty);
      expect(session.channelStates['c1']!.historyAboveCount, 0);
    });

    test(
      'history pagination collapses queued receipts within pages and against '
      'the existing store',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody)
          ..respond(
            200,
            body: jsonEncode({
              'items': [
                {
                  'id': 'original-1',
                  'channelId': 'c1',
                  'senderId': 'me-1',
                  'payload': 'opaque',
                },
                {
                  'id': 'queued-new-1',
                  'channelId': 'c1',
                  'senderId': 'peer-1',
                  'payload': 'opaque',
                },
                {
                  'id': 'queued-new-2',
                  'channelId': 'c1',
                  'senderId': 'peer-1',
                  'payload': 'opaque',
                },
              ],
              'nextCursor': 'older',
            }),
          )
          ..respond(
            200,
            body: jsonEncode({
              'items': [
                {
                  'id': 'queued-old-1',
                  'channelId': 'c1',
                  'senderId': 'peer-1',
                  'payload': 'opaque',
                },
                {
                  'id': 'queued-old-2',
                  'channelId': 'c1',
                  'senderId': 'peer-1',
                  'payload': 'opaque',
                },
              ],
              'nextCursor': '',
            }),
          );
        final session = _buildDecodingSession(
          httpClient: httpClient,
          connector: FakeWsConnector(),
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
          decoder: (envelope) {
            final isOwn = envelope.senderId == 'me-1';
            return Future.value(
              ChannelMessage(
                envelopeId: envelope.id,
                senderId: envelope.senderId,
                senderPub: '',
                text: isOwn ? 'сделал' : 'queued / not listening',
                isOwn: isOwn,
                sessionId: 'session-1',
                // New-page receipts exercise the legacy fallback; old-page
                // receipts carry the explicit stable correlation.
                replyTo: envelope.id.startsWith('queued-old-')
                    ? 'original-1'
                    : null,
              ),
            );
          },
        );
        addTearDown(session.close);
        await session.start();
        await session.openChannel('c1');

        // This second page goes through _loadHistoryPage, not ChannelState.add.
        await session.loadOlder('c1');

        final state = session.channelStates['c1']!;
        expect(state.messages.map((message) => message.envelopeId), [
          'original-1',
          'queued-new-1',
        ]);
        expect(state.messages.last.replyTo, 'original-1');
        expect(state.nextCursor, isNull);
      },
    );

    test('DM history 401 forces a token refresh and retries once', () async {
      const channelId = 'dm:user:user-1:fa@dev-1';
      final httpClient = FakeHttpClient()
        ..respond(
          401,
          body:
              '{"error":{"code":"unauthorized",'
              '"message":"invalid token"}}',
        )
        ..respond(200, body: '{"items":[],"nextCursor":""}');
      final tokenCalls = <String>[];
      final session = _buildDecodingSession(
        httpClient: httpClient,
        connector: FakeWsConnector(),
        wallet: await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        ),
        decoder: (envelope) async => _decodedMessage(envelope),
        jwtToken: 'stale-jwt',
        freshAccountToken: () async {
          tokenCalls.add('fresh');
          return 'stale-jwt';
        },
        refreshAccountToken: () async {
          tokenCalls.add('refresh');
          return 'new-jwt';
        },
      );
      addTearDown(session.close);

      await session.openChannel(channelId);

      expect(tokenCalls, ['fresh', 'refresh']);
      expect(httpClient.requests, hasLength(2));
      expect(
        httpClient.requests.map((request) => request.headers['authorization']),
        ['Bearer stale-jwt', 'Bearer new-jwt'],
      );
      expect(session.channelStates[channelId]?.historyResolved, isTrue);
      expect(session.channelStates[channelId]?.loadError, isNull);
    });

    test(
      'DM history unknown cursor resets pagination and refetches newest',
      () async {
        const channelId = 'dm:user:user-1:fa@dev-1';
        final httpClient = FakeHttpClient()
          ..respond(
            404,
            body:
                '{"error":{"code":"not_found",'
                '"message":"unknown cursor"}}',
          )
          ..respond(
            200,
            body: jsonEncode({
              'items': [
                {
                  'id': 'newest',
                  'channelId': channelId,
                  'senderId': 'peer-1',
                  'payload': 'opaque',
                },
              ],
              'nextCursor': '',
            }),
          );
        final session = _buildDecodingSession(
          httpClient: httpClient,
          connector: FakeWsConnector(),
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
          decoder: (envelope) async => _decodedMessage(envelope),
        );
        addTearDown(session.close);
        final state = session.channelStates.putIfAbsent(
          channelId,
          ChannelState.new,
        );
        state.historyResolved = true;
        state.nextCursor = 'retired-cursor';
        state.add(
          const ChannelMessage(
            envelopeId: 'old',
            senderId: 'peer-1',
            senderPub: '',
            text: 'old',
            isOwn: false,
          ),
        );

        await session.loadOlder(channelId);

        expect(httpClient.requests, hasLength(2));
        expect(
          httpClient.requests[0].url.queryParameters['cursor'],
          'retired-cursor',
        );
        expect(
          httpClient.requests[1].url.queryParameters.containsKey('cursor'),
          isFalse,
        );
        expect(state.nextCursor, isNull);
        expect(state.messages.map((message) => message.envelopeId), ['newest']);
        expect(state.loadError, isNull);
      },
    );

    test('undecryptable history yields a null-text placeholder', () async {
      final wallet = await walletWithChannel(
        channelPub: channelKeys.pub,
        channelPriv: channelKeys.priv,
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(
          200,
          body: jsonEncode({
            'items': [
              {
                'id': 'e-garbage',
                'channelId': 'c1',
                'senderId': 'other-1',
                'payload': base64Encode(utf8.encode('not a fanet1 frame')),
              },
            ],
            'nextCursor': '',
          }),
        );
      final session = buildSession(
        httpClient: httpClient,
        connector: FakeWsConnector(),
        wallet: wallet,
      );
      addTearDown(session.close);

      await session.start();
      await session.openChannel('c1');

      final message = session.channelStates['c1']!.messages.single;
      expect(message.text, isNull);
      expect(message.senderId, 'other-1');
    });

    test('realtime decodes append in arrival order and dedupe', () async {
      final firstDecode = Completer<ChannelMessage>();
      Future<ChannelMessage> decoder(Envelope envelope) {
        if (envelope.id == 'e-first') return firstDecode.future;
        return Future.value(_decodedMessage(envelope));
      }

      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(200, body: '{"items":[],"nextCursor":""}');
      final connector = FakeWsConnector();
      final session = _buildDecodingSession(
        httpClient: httpClient,
        connector: connector,
        wallet: await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        ),
        decoder: decoder,
      );
      addTearDown(session.close);
      await session.start();
      await session.openChannel('c1');
      await pumpEventQueue();
      final state = session.channelStates['c1']!;
      final channel = connector.channels.single;

      for (final id in ['e-first', 'e-second', 'e-second']) {
        channel.serverEvent('envelope', {
          'id': id,
          'channelId': 'c1',
          'senderId': 'other-1',
          'payload': 'opaque',
        });
      }
      await pumpEventQueue();
      firstDecode.complete(
        const ChannelMessage(
          envelopeId: 'e-first',
          senderId: 'other-1',
          senderPub: '',
          text: 'decoded e-first',
          isOwn: false,
        ),
      );
      await pumpEventQueue();

      expect(state.messages.map((message) => message.envelopeId), [
        'e-first',
        'e-second',
      ]);
    });

    test('a failed realtime decode never escapes unhandled and later '
        'arrivals still append (gh-1895 review)', () async {
      Future<ChannelMessage> decoder(Envelope envelope) {
        if (envelope.id == 'e-corrupt') {
          return Future<ChannelMessage>.error(
            StateError('undecryptable frame'),
          );
        }
        return Future.value(_decodedMessage(envelope));
      }

      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(200, body: '{"items":[],"nextCursor":""}');
      final connector = FakeWsConnector();
      final session = _buildDecodingSession(
        httpClient: httpClient,
        connector: connector,
        wallet: await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        ),
        decoder: decoder,
      );
      addTearDown(session.close);
      await session.start();
      await session.openChannel('c1');
      await pumpEventQueue();

      // Exercise the exact future returned to `unawaited(_onEnvelope(...))`.
      // Awaiting only channel state would miss the pre-fix async rejection.
      await Future.wait<void>([
        for (final id in ['e-corrupt', 'e-good'])
          session.debugHandleEnvelope(
            Envelope(
              id: id,
              channelId: 'c1',
              senderId: 'other-1',
              payload: 'opaque',
            ),
          ),
      ]);

      expect(session.channelStates['c1']!.messages.map((m) => m.envelopeId), [
        'e-good',
      ]);
    });

    test(
      'refresh rebuild invalidates in-flight realtime and history decodes',
      () async {
        final historyDecode = Completer<ChannelMessage>();
        final realtimeDecode = Completer<ChannelMessage>();
        var sharedDecodeCount = 0;
        Future<ChannelMessage> decoder(Envelope envelope) {
          if (envelope.id != 'e-shared') {
            return Future.value(_decodedMessage(envelope));
          }
          sharedDecodeCount++;
          return sharedDecodeCount == 1
              ? historyDecode.future
              : realtimeDecode.future;
        }

        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody)
          ..respond(
            200,
            body: jsonEncode({
              'items': [
                {
                  'id': 'e-shared',
                  'channelId': 'c1',
                  'senderId': 'other-1',
                  'payload': 'opaque',
                },
              ],
              'nextCursor': '',
            }),
          )
          ..respond(200, body: channelsBody)
          ..respond(200, body: '{"items":[],"nextCursor":""}');
        final connector = FakeWsConnector();
        final session = _buildDecodingSession(
          httpClient: httpClient,
          connector: connector,
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
          decoder: decoder,
        );
        addTearDown(session.close);
        await session.start();
        await pumpEventQueue();

        final opening = session.openChannel('c1');
        await pumpEventQueue();
        expect(sharedDecodeCount, 1);
        final channel = connector.channels.single;
        channel.serverEvent('envelope', {
          'id': 'e-shared',
          'channelId': 'c1',
          'senderId': 'other-1',
          'payload': 'opaque',
        });
        await pumpEventQueue();
        expect(sharedDecodeCount, 2);

        channel.serverEvent('network.drain', {'count': 1});
        await pumpEventQueue();
        realtimeDecode.complete(
          const ChannelMessage(
            envelopeId: 'e-shared',
            senderId: 'other-1',
            senderPub: '',
            text: 'stale realtime',
            isOwn: false,
          ),
        );
        await pumpEventQueue();
        historyDecode.complete(
          const ChannelMessage(
            envelopeId: 'e-shared',
            senderId: 'other-1',
            senderPub: '',
            text: 'stale history',
            isOwn: false,
          ),
        );
        await opening;
        await pumpEventQueue();

        final state = session.channelStates['c1']!;
        expect(state.messages, isEmpty);
        expect(state.seen, isEmpty);
      },
    );

    test('sendText encrypts, appends optimistically, echoes dedupe', () async {
      final wallet = await walletWithChannel(
        channelPub: channelKeys.pub,
        channelPriv: channelKeys.priv,
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(200, body: '{"items":[],"nextCursor":""}');
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: wallet,
      );
      addTearDown(session.close);

      await session.start();
      await session.openChannel('c1');
      await pumpEventQueue();

      await session.sendText('c1', 'hello channel');
      final state = session.channelStates['c1']!;
      expect(state.messages.single.isOwn, isTrue);
      expect(state.messages.single.text, 'hello channel');

      // The outbound frame: envelope.send with the same id, ciphertext payload.
      final frame = connector.channels.single.sentFrames.lastWhere(
        (f) => f['type'] == 'envelope.send',
      );
      expect(frame['channelId'], 'c1');
      expect(frame['id'], state.messages.single.envelopeId);
      expect(frame['senderKey'], wallet.identityPub); // contract senderKey
      final payload = frame['payload']! as String;
      expect(payload, isNot(contains('hello channel'))); // ciphertext only

      // The relayed echo carries the same id → no duplicate bubble, and
      // the ciphertext round-trips through the AAD binding (frame id =
      // envelope id).
      final channel = connector.channels.single;
      channel.serverEvent('envelope', {
        'id': frame['id'],
        'channelId': 'c1',
        'senderId': 'me-1',
        'payload': payload,
      });
      await pumpEventQueue();
      expect(state.messages, hasLength(1));

      // A fresh envelope from another member decrypts into a new bubble.
      final otherPayload = await encryptAs(
        sender: otherIdentity,
        channelPub: channelKeys.pub,
        envelopeId: 'e-other',
        plaintext: 'hi me',
      );
      channel.serverEvent('envelope', {
        'id': 'e-other',
        'channelId': 'c1',
        'senderId': 'other-1',
        'payload': otherPayload,
      });
      await pumpEventQueue();
      expect(state.messages, hasLength(2));
      expect(state.messages.last.text, 'hi me');
    });

    test(
      '#1002: pure-DAP frame (AAD = channel id, no name) decrypts',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody)
          ..respond(200, body: jsonEncode({'items': <dynamic>[]}));
        final connector = FakeWsConnector();
        final wallet = await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        );
        final session = buildSession(
          httpClient: httpClient,
          connector: connector,
          wallet: wallet,
        );
        addTearDown(session.close);
        await session.start();
        await session.openChannel('c1');
        await pumpEventQueue();
        final state = session.channelStates['c1']!;

        // A pure-DAP agent (fah_hub_client sendChannelEnvelope) seals with
        // the hub-side channel id — it cannot know the display name.
        final payload = await encryptAs(
          sender: otherIdentity,
          channelPub: channelKeys.pub,
          envelopeId: 'e-dap',
          plaintext: 'hello from a pure-DAP agent',
          aadTarget: 'c1',
        );
        connector.channels.single.serverEvent('envelope', {
          'id': 'e-dap',
          'channelId': 'c1',
          'senderId': 'relay-1',
          'payload': payload,
        });
        await pumpEventQueue();
        expect(state.messages.single.text, 'hello from a pure-DAP agent');
      },
    );

    test(
      'sender identity: private send wraps the plaintext, decode unwraps',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody)
          ..respond(200, body: '{"items":[],"nextCursor":""}');
        final connector = FakeWsConnector();
        final wallet = await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        );
        final session = buildSession(
          httpClient: httpClient,
          connector: connector,
          wallet: wallet,
        );
        addTearDown(session.close);
        await session.start();
        await session.openChannel('c1');
        await pumpEventQueue();

        // Own send: the fanet1 plaintext names the member, so DAP agents
        // in the channel can attribute the human behind the relay.
        await session.sendText('c1', 'hello from the app');
        final frame = connector.channels.single.sentFrames.lastWhere(
          (f) => f['type'] == 'envelope.send',
        );
        final channelKeyPair = await testCodec.keyPairFromPriv(
          channelKeys.priv,
        );
        final decrypted = await testCodec.decrypt(
          channelKeyPair: channelKeyPair,
          frameId: frame['id']! as String,
          aadTarget: 'c1',
          payloadB64: frame['payload']! as String,
        );
        final asJson = jsonDecode(decrypted.plaintext) as Map<String, dynamic>;
        expect(asJson['text'], 'hello from the app');
        expect((asJson['sender'] as Map)['name'], 'Me');
        expect((asJson['sender'] as Map)['id'], 'me-1');
        // The optimistic own bubble keeps the raw text (no JSON leak).
        expect(
          session.channelStates['c1']!.messages.single.text,
          'hello from the app',
        );

        // Inbound from another app member (envelope without senderName —
        // e.g. a relay that could not resolve the roster): the payload
        // sender names the bubble.
        final otherPayload = await encryptAs(
          sender: otherIdentity,
          channelPub: channelKeys.pub,
          envelopeId: 'e-named',
          plaintext: jsonEncode({
            'text': 'hi there',
            'sender': {'name': 'Olya', 'id': 'other-1'},
          }),
        );
        connector.channels.single.serverEvent('envelope', {
          'id': 'e-named',
          'channelId': 'c1',
          'senderId': 'other-1',
          'payload': otherPayload,
        });
        await pumpEventQueue();
        final named = session.channelStates['c1']!.messages.lastWhere(
          (m) => m.envelopeId == 'e-named',
        );
        expect(named.text, 'hi there');
        expect(named.senderName, 'Olya');
      },
    );

    test('presence.changed updates the roster', () async {
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: await walletWithChannel(
          channelPub: channelKeys.pub,
          channelPriv: channelKeys.priv,
        ),
      );
      addTearDown(session.close);

      await session.start();
      await pumpEventQueue();
      expect(session.roster['other-1']?.presence, Presence.offline);

      connector.channels.single.serverEvent('presence.changed', {
        'memberId': 'other-1',
        'presence': 'live',
        'access': {
          'scope': 'channels',
          'channelIds': ['c1'],
        },
      });
      await pumpEventQueue();
      expect(session.roster['other-1']?.presence, Presence.live);
      expect(session.roster['other-1']?.access?.channelIds, ['c1']);

      // An older server's later frame must not erase known access metadata.
      connector.channels.single.serverEvent('presence.changed', {
        'memberId': 'other-1',
        'presence': 'busy',
      });
      await pumpEventQueue();
      expect(session.roster['other-1']?.presence, Presence.busy);
      expect(session.roster['other-1']?.access?.channelIds, ['c1']);
    });

    test(
      'presence.changed inserts a hub agent missing from the snapshot',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody);
        final connector = FakeWsConnector();
        final session = buildSession(
          httpClient: httpClient,
          connector: connector,
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
        );
        addTearDown(session.close);

        await session.start();
        await pumpEventQueue();
        expect(session.roster.containsKey('dap-1'), isFalse);

        connector.channels.single.serverEvent('presence.changed', {
          'memberId': 'dap-1',
          'presence': 'live',
          'displayName': 'public-agent',
          'class': 'agent',
          'access': {'scope': 'network'},
        });
        await pumpEventQueue();
        final agent = session.roster['dap-1'];
        expect(agent?.displayName, 'public-agent');
        expect(agent?.memberClass, MemberClass.agent);
        expect(agent?.presence, Presence.live);
        expect(agent?.access?.scope, MemberAccessScope.network);
        expect(
          session.roster.values.where((m) => m.presence == Presence.live),
          isNotEmpty,
        );

        // Legacy frames without the additive fields must not create
        // blank phantom members.
        connector.channels.single.serverEvent('presence.changed', {
          'memberId': 'ghost',
          'presence': 'live',
        });
        await pumpEventQueue();
        expect(session.roster.containsKey('ghost'), isFalse);
      },
    );

    test('public showcase channels bypass E2E both ways', () async {
      final wallet = await walletWithChannel(
        channelPub: channelKeys.pub,
        channelPriv: channelKeys.priv,
      );
      const publicChannels =
          '[{"id":"pc1","networkId":"net1","name":"lobby","public":true}]';
      final httpClient = FakeHttpClient()
        ..respond(200, body: publicChannels)
        ..respond(200, body: membersBody)
        ..respond(
          200,
          body:
              '{"items":[{"id":"e-9","channelId":"pc1","senderId":"other-1",'
              '"payload":"aGVsbG8tdmlzaXRvcg=="}],"nextCursor":""}',
        );
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: wallet,
      );
      addTearDown(session.close);

      await session.start();
      await session.openChannel('pc1');
      await pumpEventQueue();

      // base64("hello-visitor") renders as-is — no chankey involved.
      final state = session.channelStates['pc1']!;
      expect(state.messages.single.text, 'hello-visitor');

      // Sending into a public channel writes the raw payload convention.
      await session.sendText('pc1', 'hi all');
      final frame = connector.channels.single.sentFrames.lastWhere(
        (f) => f['type'] == 'envelope.send',
      );
      expect(
        utf8.decode(base64Decode(frame['payload']! as String)),
        contains('"text":"hi all"'),
      );
    });

    test(
      'socket dispatch handles both roster shapes, wakeup and errors',
      () async {
        final httpClient = FakeHttpClient()
          ..respond(200, body: channelsBody)
          ..respond(200, body: membersBody);
        final connector = FakeWsConnector();
        final session = buildSession(
          httpClient: httpClient,
          connector: connector,
          wallet: await walletWithChannel(
            channelPub: channelKeys.pub,
            channelPriv: channelKeys.priv,
          ),
        );
        addTearDown(session.close);
        await session.start();
        await pumpEventQueue();
        final channel = connector.channels.single;

        channel.serverEvent('roster.snapshot', {
          'members': [
            {
              'id': 'agent-1',
              'class': 'agent',
              'displayName': 'Helper',
              'presence': 'live',
            },
          ],
        });
        await pumpEventQueue();
        expect(session.roster.keys, ['agent-1']);
        expect(session.roster['agent-1']?.presence, Presence.live);

        channel.serverEvent('roster.snapshot', [
          {
            'id': 'member-2',
            'class': 'member',
            'displayName': 'Legacy member',
            'presence': 'offline',
          },
        ]);
        await pumpEventQueue();
        expect(session.roster.keys, ['member-2']);
        expect(session.roster['member-2']?.displayName, 'Legacy member');

        var notifications = 0;
        session.addListener(() => notifications++);
        channel.serverEvent('wakeup.dispatched', {'agentId': 'agent-1'});
        await pumpEventQueue();
        expect(notifications, 0);
        expect(session.error, isNull);

        channel.serverEvent('error', {'message': 'relay failed'});
        await pumpEventQueue();
        expect(session.error, 'relay failed');
        expect(notifications, 1);
      },
    );

    test('network.drain rebuilds channels + open-channel history', () async {
      final wallet = await walletWithChannel(
        channelPub: channelKeys.pub,
        channelPriv: channelKeys.priv,
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody) // start
        ..respond(200, body: membersBody) // start
        ..respond(200, body: '{"items":[],"nextCursor":""}') // openChannel
        ..respond(200, body: channelsBody) // drain refresh
        ..respond(200, body: '{"items":[],"nextCursor":""}'); // drain page
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: wallet,
      );
      addTearDown(session.close);

      await session.start();
      await session.openChannel('c1');
      await pumpEventQueue();

      connector.channels.single.serverEvent('network.offline', {
        'reason': 'hub unreachable',
      });
      await pumpEventQueue();
      expect(session.networkOffline, isTrue);

      connector.channels.single.serverEvent('network.drain', {'count': 0});
      await pumpEventQueue();
      expect(session.networkOffline, isFalse);
      // channels refetched + history page re-pulled
      expect(
        httpClient.requests
            .where((r) => r.url.path.contains('/messages'))
            .length,
        2,
      );
    });
  });

  group('NetworkSessionManager', () {
    test('join records membership + password and starts the session', () async {
      final httpClient = FakeHttpClient()
        ..respond(200, body: joinBodyOk)
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: httpClient,
        wsConnector: FakeWsConnector(),
      );

      final session = await manager.join(
        networkId: 'net1',
        password: 'secret-pw',
        displayName: 'Me',
      );
      await pumpEventQueue();

      expect(manager.sessions['net1'], same(session));
      final entry = wallet.networks['net1']!;
      expect(entry.name, 'fa-team');
      expect(entry.password, 'secret-pw');
      expect(entry.memberClass, 'guest');
      // Guest join: displayName went in the body, no auth header.
      final joinRequest = httpClient.requests.first;
      expect(joinRequest.url.path, '/api/networks/net1/join');
      expect(joinRequest.body, contains('secret-pw'));

      await manager.leave('net1');
      expect(manager.sessions, isEmpty);
      expect(wallet.networks, isEmpty);
    });

    test('resume re-joins silently with the wallet password', () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.createIfMissing(displayName: 'Me');
      await wallet.addNetwork(
        networkId: 'net1',
        name: 'fa-team',
        password: 'secret-pw',
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: joinBodyOk)
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody);
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: wallet,
        httpClient: httpClient,
        wsConnector: FakeWsConnector(),
      );

      final session = await manager.resume('net1');
      expect(manager.sessions['net1'], same(session));
      await manager.disconnectAll();
    });

    test('resume without stored credentials throws', () async {
      final manager = NetworkSessionManager(
        baseUrl: testBase,
        wallet: await KeyWallet.load(MemoryWalletBackend()),
        httpClient: FakeHttpClient(),
        wsConnector: FakeWsConnector(),
      );
      expect(() => manager.resume('net1'), throwsStateError);
    });
  });

  group('ChannelChatService', () {
    Future<
      ({
        NetworkSession session,
        ChannelChatService chat,
        FakeWsConnector connector,
      })
    >
    buildChat() async {
      final wallet = await walletWithChannel(
        channelPub: channelKeys.pub,
        channelPriv: channelKeys.priv,
      );
      final payload = await encryptAs(
        sender: otherIdentity,
        channelPub: channelKeys.pub,
        envelopeId: 'e-1',
        plaintext: 'from olya',
      );
      final httpClient = FakeHttpClient()
        ..respond(200, body: channelsBody)
        ..respond(200, body: membersBody)
        ..respond(
          200,
          body: jsonEncode({
            'items': [
              {
                'id': 'e-garbage',
                'channelId': 'c1',
                'senderId': 'other-1',
                'payload': base64Encode(utf8.encode('garbage')),
              },
              {
                'id': 'e-1',
                'channelId': 'c1',
                'senderId': 'other-1',
                'payload': payload,
              },
            ],
            'nextCursor': '',
          }),
        );
      final connector = FakeWsConnector();
      final session = buildSession(
        httpClient: httpClient,
        connector: connector,
        wallet: wallet,
      );
      await session.start();
      await session.openChannel('c1');
      final chat = ChannelChatService(session: session, channelId: 'c1');
      return (session: session, chat: chat, connector: connector);
    }

    test(
      'maps members to bubbles: other named, undecryptable placeholder',
      () async {
        final rig = await buildChat();
        addTearDown(rig.session.close);
        expect(rig.chat.messages, hasLength(2));
        // Oldest first: the garbage envelope predates Olya's message.
        expect(rig.chat.messages[0].content, contains('unable to decrypt'));
        expect(rig.chat.messages[1].role, 'assistant');
        expect(rig.chat.messages[1].content, contains('**Olya**'));
        expect(rig.chat.messages[1].content, contains('from olya'));
      },
    );

    test('an undecryptable own message never becomes a blank bubble', () async {
      final rig = await buildChat();
      addTearDown(rig.session.close);
      rig.session.channelStates['c1']!.add(
        const ChannelMessage(
          envelopeId: 'e-own-undecryptable',
          senderId: 'me-1',
          senderPub: '',
          text: null,
          isOwn: true,
        ),
      );

      final last = rig.chat.messages.last;
      expect(last.role, 'user');
      expect(last.content, contains('unable to decrypt this message'));
      expect(last.content.trim(), isNotEmpty);
      expect(
        rig.chat.transcriptMarkdown(),
        contains('**You**: (unable to decrypt this message)'),
      );
    });

    test(
      'sendText goes through the session; own message is a user bubble',
      () async {
        final rig = await buildChat();
        addTearDown(rig.session.close);
        await rig.chat.sendText('my own words');
        final last = rig.chat.messages.last;
        expect(last.role, 'user');
        expect(last.content, 'my own words');
      },
    );

    test(
      'sendText resolves exact roster mentions and preserves literal text',
      () async {
        final rig = await buildChat();
        addTearDown(rig.session.close);
        rig.session.roster['agent-kb'] = const Member(
          id: 'agent-kb',
          memberClass: MemberClass.agent,
          displayName: 'kb-agent',
          presence: Presence.live,
        );

        await rig.chat.sendText(
          '@kb-agent ping @Olya, ignore x@kb-agent and @nobody @kb-agent',
        );

        expect(
          rig.session.channelStates['c1']!.messages.last.text,
          '@kb-agent ping @Olya, ignore x@kb-agent and @nobody @kb-agent',
        );
        final frame = rig.connector.channels.single.sentFrames.lastWhere(
          (f) => f['type'] == 'envelope.send',
        );
        expect(frame['mentions'], unorderedEquals(['agent-kb', 'other-1']));
      },
    );

    test(
      'apostrophes do not terminate mentions but punctuation does',
      () async {
        final rig = await buildChat();
        addTearDown(rig.session.close);
        rig.session.roster['agent-al'] = const Member(
          id: 'agent-al',
          memberClass: MemberClass.agent,
          displayName: 'al',
          presence: Presence.live,
        );

        await rig.chat.sendText("@al's");
        var frame = rig.connector.channels.single.sentFrames.lastWhere(
          (f) => f['type'] == 'envelope.send',
        );
        expect(frame['mentions'], isNull);

        await rig.chat.sendText('(@al) @al!');
        frame = rig.connector.channels.single.sentFrames.lastWhere(
          (f) => f['type'] == 'envelope.send',
        );
        expect(frame['mentions'], ['agent-al']);
      },
    );

    test('publishes stable append deltas to two chat surfaces', () async {
      final rig = await buildChat();
      addTearDown(rig.session.close);
      addTearDown(rig.chat.dispose);
      final one = <FaChatDelta>[];
      final two = <FaChatDelta>[];
      final subOne = rig.chat.deltas.listen(one.add);
      final subTwo = rig.chat.deltas.listen(two.add);
      addTearDown(subOne.cancel);
      addTearDown(subTwo.cancel);
      final initialIds = rig.chat.messages
          .map((message) => message.id)
          .toList();
      expect(initialIds, everyElement(isNotNull));
      expect(initialIds.toSet(), hasLength(initialIds.length));

      await rig.chat.sendText('incremental channel row');

      FaChatDeltaAppend appended(List<FaChatDelta> events) =>
          events.whereType<FaChatDeltaAppend>().singleWhere(
            (event) => event.message.content == 'incremental channel row',
          );
      final fromOne = appended(one);
      final fromTwo = appended(two);
      expect(fromOne.revision, fromTwo.revision);
      expect(fromOne.message.id, fromTwo.message.id);
      expect(fromOne.message.id, startsWith('channel-message-'));
      expect(rig.chat.revision, one.last.revision);
    });

    test(
      'history prepends use a full batch with durable envelope ids',
      () async {
        final rig = await buildChat();
        addTearDown(rig.session.close);
        addTearDown(rig.chat.dispose);
        final events = <FaChatDelta>[];
        final subscription = rig.chat.deltas.listen(events.add);
        addTearDown(subscription.cancel);
        rig.session.channelStates['c1']!.messages.insert(
          0,
          const ChannelMessage(
            envelopeId: 'e-paged-older',
            senderId: 'other-1',
            senderPub: '',
            text: 'paged older',
            isOwn: false,
          ),
        );

        // A NetworkSession history completion notifies after prepending its
        // page; call the same protected boundary with this synchronous fixture.
        // ignore: invalid_use_of_protected_member
        rig.session.notifyListeners();

        final batch = events.whereType<FaChatDeltaBatch>().single;
        expect(batch.messages.first.id, 'channel-message-e-paged-older');
        expect(batch.messages.first.content, contains('paged older'));
        expect(
          batch.messages.map((message) => message.id),
          everyElement(isNotNull),
        );
      },
    );

    test('history plumbing proxies the channel state', () async {
      final rig = await buildChat();
      addTearDown(rig.session.close);
      expect(rig.chat.historyAboveCount, 0);
      expect(rig.chat.historyLoading, isFalse);
      expect(rig.chat.historyLoadError, isNull);
      expect(rig.chat.isStreaming, isFalse);
      expect(rig.chat.sandboxEnv, isNull);
      expect(rig.chat.pendingSteerTexts, isEmpty);
      await rig.chat.loadOlderHistory(); // no nextCursor → no-op, no crash
    });

    test('notifies listeners when the session changes', () async {
      final rig = await buildChat();
      addTearDown(rig.session.close);
      var notified = 0;
      rig.chat.addListener(() => notified++);
      await rig.chat.sendText('ping');
      expect(notified, greaterThan(0));
    });
  });
}
