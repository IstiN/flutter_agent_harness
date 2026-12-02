// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// DeviceConnectorService lifecycle tests (issue #2062 chunk 14): fakes
/// for the transport and the REST client — NO real sockets, NO
/// path_provider (the outbox is injected). Covers start/stop/restart
/// idempotence, enrollment persistence (skip re-enroll), the WS ticket
/// wiring, the roster/presence/wake passthrough streams, the phase
/// mapping and the sign-out auto-stop.
library;

import 'dart:async';
import 'dart:convert';
import 'dart:ui' show AppLifecycleState;

import 'package:fa/network/device_connector_service.dart';
import 'package:fa/network/device_dm_session_host.dart';
import 'package:fa/network/key_wallet.dart';
import 'package:fa/network/network_session_manager.dart';
import 'package:flutter_agent_harness/src/network/connector/device_registry.dart';
import 'package:flutter_agent_harness/src/network/connector/envelope.dart';
import 'package:flutter_agent_harness/src/network/connector/offline_outbox.dart';
import 'package:flutter_agent_harness/src/network/connector/upstream_client.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fakes.dart';

const _enrollBody =
    '{"deviceId":"dev-1","deviceToken":"dt-secret",'
    '"personalNetwork":{"id":"net-personal"}}';

/// The in-memory device token store (test stand-in for the keychain).
final class MemoryDeviceTokenStore implements DeviceTokenStore {
  DeviceCredentials? stored;
  var writes = 0;

  @override
  Future<DeviceCredentials?> read() async => stored;

  @override
  Future<void> write(DeviceCredentials credentials) async {
    stored = credentials;
    writes++;
  }

  @override
  Future<Map<String, String>> readDmPrivateKeys() async =>
      Map.of(stored?.dmPrivateKeys ?? const {});

  @override
  Future<void> writeDmPrivateKeys(Map<String, String> keys) async {
    final current = stored;
    if (current == null) throw StateError('device not enrolled');
    await write(current.withDmPrivateKeys(keys));
  }

  @override
  Future<void> clear() async {
    stored = null;
  }
}

/// A fake upstream socket: auto-answers hello_ok for the handshake,
/// hands the test [serverSends] for passthrough assertions. [closeCode]
/// plays `dart:io`'s `WebSocket.closeCode` — set by the peer's close frame
/// before the frames stream completes, null when none arrived.
final class FakeUpstreamSocket implements ConnectorSocket, ConnectorCloseInfo {
  final _frames = StreamController<NetworkEnvelope>.broadcast();
  final sent = <NetworkEnvelope>[];
  var closed = false;

  @override
  int? closeCode;

  /// `dart:io`'s `WebSocket.closeReason` — the peer's close-frame reason.
  @override
  String? closeReason;

  /// The peer ends the socket: a close frame ([code], [reason]) when
  /// given, a vanished connection otherwise.
  void serverCloses({int? code}) {
    closeCode = code;
    closed = true;
    unawaited(_frames.close());
  }

  /// The transport fails under the client (no close frame, an error).
  void transportFails() {
    closed = true;
    _frames.addError(StateError('SocketException: connection reset'));
    unawaited(_frames.close());
  }

  @override
  Stream<NetworkEnvelope> get frames => _frames.stream;

  @override
  bool get isOpen => !closed;

  @override
  Future<void> send(NetworkEnvelope envelope) async {
    if (closed) throw StateError('socket closed');
    sent.add(envelope);
    if (envelope.kind == NetworkEnvelopeKind.hello) {
      _frames.add(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.helloOk,
          msgId: 'ok-${sent.length}',
          refId: envelope.msgId,
          ts: rfc3339Timestamp(DateTime.now().toUtc()),
        ),
      );
    }
  }

  @override
  Future<void> close() async {
    if (closed) return;
    closed = true;
    await _frames.close();
  }

  void serverSends(NetworkEnvelope envelope) => _frames.add(envelope);
}

/// The fake transport: records dials and hands back fresh sockets.
final class FakeTransport implements ConnectorTransport {
  final dials = <({Uri url, String ticket})>[];
  final sockets = <FakeUpstreamSocket>[];

  @override
  Future<ConnectorSocket> dial(Uri url, String ticket) async {
    final socket = FakeUpstreamSocket();
    dials.add((url: url, ticket: ticket));
    sockets.add(socket);
    return socket;
  }
}

Future<NetworkSessionManager> _manager({
  required FakeHttpClient httpClient,
  String? jwt,
  KeyWallet? wallet,
  DateTime Function()? clock,
}) async => NetworkSessionManager(
  baseUrl: testBase,
  wallet: wallet ?? await KeyWallet.load(MemoryWalletBackend()),
  httpClient: httpClient,
  jwtToken: jwt,
  clock: clock,
);

/// Builds the service with every seam faked (the outbox is always
/// injected — the default would touch path_provider).
Future<
  (
    DeviceConnectorService,
    NetworkSessionManager,
    FakeHttpClient,
    FakeTransport,
    MemoryDeviceTokenStore,
  )
>
buildService({
  String? jwt = 'jwt-1',
  required FakeHttpClient httpClient,
  KeyWallet? wallet,
  DateTime Function()? clock,
  FakeTransport? transport,
  MemoryDeviceTokenStore? tokenStore,
  OutboxStore? outbox,
  DeviceChatSessionSource? chatSessionSource,
  DeviceDmSessionHost? dmSessionHost,
  Future<String> Function()? userIdProvider,
  Future<String> Function()? deviceNameProvider,
  Future<String?> Function(String defaultName)? deviceNamePrompt,
  IdFactory idFactory = defaultIdFactory,
  Duration rosterDebounce = const Duration(milliseconds: 500),
  bool? mobileQueueOnly,
  void Function(String line)? onLog,
  AppLifecycleState? Function()? appLifecycleState,
}) async {
  final manager = await _manager(
    httpClient: httpClient,
    jwt: jwt,
    wallet: wallet,
    clock: clock,
  );
  final usedTransport = transport ?? FakeTransport();
  final usedTokens = tokenStore ?? MemoryDeviceTokenStore();
  final service = DeviceConnectorService(
    sessionManager: manager,
    tokenStore: usedTokens,
    transport: usedTransport,
    outbox: outbox ?? MemoryOutboxStore(),
    chatSessionSource: chatSessionSource,
    dmSessionHost: dmSessionHost,
    userIdProvider: userIdProvider,
    deviceNameProvider: deviceNameProvider,
    deviceNamePrompt: deviceNamePrompt,
    idFactory: idFactory,
    rosterDebounce: rosterDebounce,
    mobileQueueOnly: mobileQueueOnly,
    // Wired BEFORE start: the connector stack captures the sink at dial.
    onLog: onLog,
    appLifecycleState: appLifecycleState,
  );
  return (service, manager, httpClient, usedTransport, usedTokens);
}

/// The `[dm-trace]` lines of a captured log (docs/dm-tracing.md), with
/// the timestamp wildcarded so tests match fields, not the clock.
Iterable<RegExpMatch> dmTrace(List<String> log, String hop) => log
    .map(
      RegExp(
        r'^\[dm-trace\] \S+ hop='
        '$hop'
        r'\b ?(.*)$',
      ).firstMatch,
    )
    .nonNulls;

Future<void> pumpUntilOnline(DeviceConnectorService service) => service
    .phaseStream
    .firstWhere((phase) => phase == DeviceConnectorPhase.online)
    .timeout(const Duration(seconds: 5));

MemoryDeviceTokenStore enrolledTokens() => MemoryDeviceTokenStore()
  ..stored = const DeviceCredentials(
    deviceId: 'dev-1',
    deviceToken: 'dt-secret',
    personalNetworkId: 'net-personal',
  );

void putSession(
  NetworkSessionManager manager,
  FakeHttpClient httpClient,
  String id, {
  bool notify = true,
}) {
  manager.sessions[id] = buildSession(
    httpClient: httpClient,
    connector: FakeWsConnector(),
    wallet: manager.wallet,
  );
  if (notify) manager.notifyListeners();
}

final class FakeChatSessionSource extends ChangeNotifier
    implements
        DeviceChatSessionSource,
        DeviceChatSessionMetadataSource,
        DeviceChatSessionRetractionSource {
  FakeChatSessionSource([Iterable<DeviceChatSession> initial = const []])
    : snapshot = List.of(initial);

  List<DeviceChatSession> snapshot;
  List<DeviceChatSessionMetadata> metadata = const [];
  Set<String> retractedSessionIds = const {};
  var loads = 0;

  @override
  Listenable get changes => this;

  @override
  Future<List<DeviceChatSession>> load() async {
    loads++;
    return List.of(snapshot);
  }

  @override
  Future<List<DeviceChatSessionMetadata>> loadMetadata() async =>
      List.of(metadata);

  @override
  Future<Set<String>> loadRetractedSessionIds() async => retractedSessionIds;

  void replaceMetadata(Iterable<DeviceChatSessionMetadata> rows) {
    metadata = List.of(rows);
    notifyListeners();
  }

  void replace(Iterable<DeviceChatSession> sessions) {
    snapshot = List.of(sessions);
    notifyListeners();
  }
}

List<Map<String, Object?>> rosterPatches(FakeHttpClient httpClient) =>
    httpClient.requests
        .where((request) => request.url.path == '/api/devices/dev-1/roster')
        .map(
          (request) =>
              (jsonDecode(request.body) as Map).cast<String, Object?>(),
        )
        .toList();

Map<String, Object?> agentPatch(String state, bool exposed) => {
  'name': 'fa',
  'state': state,
  'exposed': exposed,
  'dmPub': isA<String>(),
};

void main() {
  late FakeHttpClient httpClient;
  setUp(() {
    httpClient = FakeHttpClient()
      ..respond(200, body: _enrollBody)
      ..respond(200, body: '{"ticket":"tk-1"}')
      ..respond(200, body: '{"ticket":"tk-2"}');
  });

  test('signed-out start is a silent no-op', () async {
    final (service, _, http, transport, _) = await buildService(
      jwt: null,
      httpClient: httpClient,
    );
    addTearDown(service.dispose);

    await service.start();

    expect(service.phase, DeviceConnectorPhase.signedOut);
    expect(service.isRunning, isFalse);
    expect(service.connector, isNull);
    expect(transport.dials, isEmpty);
    expect(
      http.requests.where((r) => r.url.path == '/api/devices/enroll'),
      isEmpty,
    );
  });

  test('traceDmStatus emits the status hop through onLog with ageMs since '
      'the send', () async {
    final log = <String>[];
    final (service, _, _, _, _) = await buildService(
      jwt: null,
      httpClient: httpClient,
      onLog: log.add,
    );
    addTearDown(service.dispose);

    service.traceDmStatus(
      msgId: 'dm-1',
      status: 'accepted',
      sentAt: DateTime.now().toUtc().subtract(const Duration(seconds: 3)),
      receipt: 'accepted',
    );
    service.traceDmStatus(msgId: 'dm-2', status: 'queued', sentAt: null);

    expect(log.map((line) => line.substring(line.indexOf('msgId='))), [
      matches(
        RegExp(
          r'^msgId=dm-1 side=app status=accepted ageMs=\d+ receipt=accepted$',
        ),
      ),
      'msgId=dm-2 side=app status=queued',
    ]);
    final ageMs = int.parse(
      RegExp(r'ageMs=(\d+)').firstMatch(log.first)!.group(1)!,
    );
    expect(ageMs, greaterThanOrEqualTo(2900));
  });

  group('dm-trace upstream_close: one line per socket end, side=app', () {
    Future<(DeviceConnectorService, FakeTransport, List<String>)> online({
      AppLifecycleState? Function()? appLifecycleState,
    }) async {
      final log = <String>[];
      final (service, _, _, transport, _) = await buildService(
        httpClient: httpClient,
        tokenStore: enrolledTokens(),
        onLog: log.add,
        appLifecycleState: appLifecycleState,
      );
      addTearDown(service.dispose);
      await service.start();
      await pumpUntilOnline(service);
      return (service, transport, log);
    }

    /// The app's own (`src=lifecycle`) `upstream_close` line, as fields —
    /// the stack's own close line (no src) is filtered out.
    Iterable<String> lifecycleCloseLines(List<String> log) =>
        dmTrace(log, 'upstream_close')
            .map((match) => match.group(1)!)
            .where((line) => line.startsWith('side=app src=lifecycle '));

    Future<Map<String, String>> closeFields(List<String> log) async {
      final deadline = DateTime.now().add(const Duration(seconds: 2));
      while (lifecycleCloseLines(log).isEmpty) {
        if (DateTime.now().isAfter(deadline)) fail('no upstream_close line');
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      final line = lifecycleCloseLines(log).first;
      return {
        for (final pair in line.split(' ').skip(2))
          pair.substring(0, pair.indexOf('=')): pair.substring(
            pair.indexOf('=') + 1,
          ),
      };
    }

    test(
      "the peer's close frame → who=server with its code and reason",
      () async {
        final (_, transport, log) = await online();
        transport.sockets.single
          ..closeReason = 'duplicate device connection'
          ..serverCloses(code: 4001);
        final fields = await closeFields(log);
        expect(fields['durationMs'], matches(RegExp(r'^\d+$')));
        expect(fields['attempt'], matches(RegExp(r'^\d+$')));
        expect(fields, {
          'who': 'server',
          'code': '4001',
          'reason': 'duplicate_device_connection',
          'durationMs': fields['durationMs'],
          'attempt': fields['attempt'],
        });
        // The decoration is transparent to the stack: its duplicate-dial
        // floor still reads the code through the wrapped socket.
        expect(log, anyElement(contains('duplicate device connection (4001)')));
      },
    );

    test('a connection that vanished with no close frame in a foreground '
        'app → who=upstream reason=no_close_frame, no code', () async {
      final (_, transport, log) = await online(
        appLifecycleState: () => AppLifecycleState.resumed,
      );
      transport.sockets.single.serverCloses();
      final fields = await closeFields(log);
      expect(fields['durationMs'], matches(RegExp(r'^\d+$')));
      expect(fields['attempt'], matches(RegExp(r'^\d+$')));
      expect(fields, {
        'who': 'upstream',
        'reason': 'no_close_frame',
        'durationMs': fields['durationMs'],
        'attempt': fields['attempt'],
        'lifecycle': 'resumed',
      });
    });

    test('a transport error names the error and keeps who=upstream', () async {
      final (_, transport, log) = await online();
      transport.sockets.single.transportFails();
      final fields = await closeFields(log);
      expect(fields['who'], 'upstream');
      expect(fields, isNot(contains('code')));
      expect(fields['reason'], 'Bad_state:_SocketException:_connection_reset');
    });

    test('the OS suspended the app → who=client reason=backgrounded', () async {
      final (_, transport, log) = await online(
        appLifecycleState: () => AppLifecycleState.paused,
      );
      transport.sockets.single.serverCloses();
      final fields = await closeFields(log);
      expect(fields['who'], 'client');
      expect(fields['reason'], 'backgrounded');
      expect(fields['lifecycle'], 'paused');
      expect(fields, isNot(contains('code')));
    });

    test(
      "the stack's own upstream_open reaches the app log tagged side=app",
      () async {
        final (_, _, log) = await online();
        final open = dmTrace(log, 'upstream_open').first.group(1)!;
        expect(open, startsWith('side=app '));
        expect(open, contains('attempt='));
        expect(open, contains('afterMs='));
      },
    );

    test('an explicit stop → who=client reason=stop', () async {
      final (service, _, log) = await online();
      await service.stop();
      final fields = await closeFields(log);
      expect(fields['who'], 'client');
      expect(fields['reason'], 'stop');
    });
  });

  test('start enrolls, persists credentials, dials with the ticket and '
      'reaches online', () async {
    final (service, manager, http, transport, tokens) = await buildService(
      httpClient: httpClient,
    );
    addTearDown(service.dispose);

    await service.start();
    await pumpUntilOnline(service);

    // Enrollment: management route with the JWT bearer.
    final enroll = http.requests.singleWhere(
      (r) => r.url.path == '/api/devices/enroll',
    );
    expect(enroll.method, 'POST');
    expect(enroll.headers['authorization'], 'Bearer jwt-1');
    final enrollmentBody = jsonDecode(enroll.body) as Map<String, Object?>;
    expect(enrollmentBody['name'], isNotEmpty);
    expect(enrollmentBody['platform'], isNotEmpty);

    // Credentials persisted from the response.
    expect(tokens.stored?.deviceId, 'dev-1');
    expect(tokens.stored?.deviceToken, 'dt-secret');
    expect(tokens.stored?.personalNetworkId, 'net-personal');

    // One dial: /ws with the minted single-use ticket.
    expect(transport.dials, hasLength(1));
    expect(
      transport.dials.first.url.scheme,
      testBase.scheme == 'http' ? 'ws' : 'wss',
    );
    expect(transport.dials.first.url.path, '/ws');
    expect(transport.dials.first.url.queryParameters['ticket'], 'tk-1');
    expect(transport.dials.first.ticket, 'tk-1');

    // The hello carried the enrolled deviceId.
    final hello = transport.sockets.first.sent.firstWhere(
      (e) => e.kind == NetworkEnvelopeKind.hello,
    );
    expect(hello.payload['deviceId'], 'dev-1');

    expect(service.phase, DeviceConnectorPhase.online);
    expect(service.isRunning, isTrue);
    expect(service.connector, isNotNull);
    expect(service.deviceId, 'dev-1');
    // The personal network is registered personal (exposure opt-out).
    expect(
      service.connector!.registry.kindOf('net-personal'),
      NetworkKind.personal,
    );
    // The manager is untouched as the integration point.
    expect(manager.hasJwt, isTrue);
  });

  test(
    'first enrollment prompts for a friendly name with hostname default',
    () async {
      final prompted = <String>[];
      final (service, _, http, _, _) = await buildService(
        httpClient: httpClient,
        deviceNameProvider: () async => 'workstation',
        deviceNamePrompt: (defaultName) async {
          prompted.add(defaultName);
          return 'Studio Mac';
        },
      );
      addTearDown(service.dispose);

      await service.start();
      await pumpUntilOnline(service);

      expect(prompted, ['workstation']);
      final enroll = http.requests.singleWhere(
        (request) => request.url.path == '/api/devices/enroll',
      );
      expect((jsonDecode(enroll.body) as Map)['name'], 'Studio Mac');
    },
  );

  test('blank enrollment name keeps the hostname default', () async {
    final (service, _, http, _, _) = await buildService(
      httpClient: httpClient,
      deviceNameProvider: () async => 'workstation',
      deviceNamePrompt: (_) async => '',
    );
    addTearDown(service.dispose);

    await service.start();
    await pumpUntilOnline(service);

    final enroll = http.requests.singleWhere(
      (request) => request.url.path == '/api/devices/enroll',
    );
    expect((jsonDecode(enroll.body) as Map)['name'], 'workstation');
  });

  test('restored device identity skips the enrollment prompt', () async {
    final tokens = enrolledTokens();
    var prompts = 0;
    final (service, _, http, _, _) = await buildService(
      httpClient: httpClient,
      tokenStore: tokens,
      deviceNameProvider: () async => 'workstation',
      deviceNamePrompt: (_) async {
        prompts++;
        return '';
      },
    );
    addTearDown(service.dispose);

    await service.start();
    await pumpUntilOnline(service);

    expect(prompts, 0);
    expect(tokens.stored?.deviceId, 'dev-1');
    expect(
      http.requests.where(
        (request) => request.url.path == '/api/devices/enroll',
      ),
      isEmpty,
    );
  });

  test('roster/presence/wake_hint frames pass through to the service '
      'streams', () async {
    final (service, _, _, transport, _) = await buildService(
      httpClient: httpClient,
    );
    addTearDown(service.dispose);

    final rosters = <NetworkEnvelope>[];
    final presences = <NetworkEnvelope>[];
    final wakes = <NetworkEnvelope>[];
    service.rosterFrames.listen(rosters.add);
    service.presenceFrames.listen(presences.add);
    service.wakeHints.listen(wakes.add);

    await service.start();
    await pumpUntilOnline(service);

    transport.sockets.first
      ..serverSends(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.roster,
          msgId: 'r-1',
          ts: rfc3339Timestamp(DateTime.now().toUtc()),
          payload: {'networks': const <Object?>[]},
        ),
      )
      ..serverSends(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.presence,
          msgId: 'p-1',
          ts: rfc3339Timestamp(DateTime.now().toUtc()),
          payload: {'machine': 'online'},
        ),
      )
      ..serverSends(
        NetworkEnvelope(
          kind: NetworkEnvelopeKind.wakeHint,
          msgId: 'w-1',
          ts: rfc3339Timestamp(DateTime.now().toUtc()),
          payload: {'type': 'extension'},
        ),
      );
    await Future<void>.delayed(Duration.zero);

    expect(rosters.map((e) => e.msgId), ['r-1']);
    expect(presences.map((e) => e.msgId), ['p-1']);
    expect(wakes.map((e) => e.msgId), ['w-1']);
  });

  test(
    'start is idempotent: two calls share one enrollment and one dial',
    () async {
      final (service, _, http, transport, _) = await buildService(
        httpClient: httpClient,
      );
      addTearDown(service.dispose);

      await Future.wait([service.start(), service.start()]);
      await pumpUntilOnline(service);

      expect(
        http.requests.where((r) => r.url.path == '/api/devices/enroll'),
        hasLength(1),
      );
      expect(transport.dials, hasLength(1));
    },
  );

  test('stop then restart skips re-enroll (valid token exists) and dials '
      'fresh', () async {
    final (service, _, http, transport, tokens) = await buildService(
      httpClient: httpClient,
    );
    addTearDown(service.dispose);

    await service.start();
    await pumpUntilOnline(service);
    await service.stop();

    expect(service.isRunning, isFalse);
    expect(service.connector, isNull);
    expect(service.phase, DeviceConnectorPhase.signedOut);

    await service.start();
    await pumpUntilOnline(service);

    expect(
      http.requests.where((r) => r.url.path == '/api/devices/enroll'),
      hasLength(1),
      reason: 'the persisted credentials skip a second enrollment',
    );
    expect(tokens.writes, 2); // enrollment + first DM key provisioning
    expect(transport.dials, hasLength(2));
    expect(transport.dials.last.url.queryParameters['ticket'], 'tk-2');
    expect(service.phase, DeviceConnectorPhase.online);
  });

  test('sign-out stops the service', () async {
    final (service, manager, _, transport, _) = await buildService(
      httpClient: httpClient,
    );
    addTearDown(service.dispose);

    await service.start();
    await pumpUntilOnline(service);
    expect(service.isRunning, isTrue);

    await manager.signOut();
    await Future<void>.delayed(Duration.zero);

    expect(service.isRunning, isFalse);
    expect(service.phase, DeviceConnectorPhase.signedOut);
    expect(transport.sockets.first.closed, isTrue);
  });

  test('renameOwnDevice updates the label, empty clears it, and refresh '
      'restores the account roster name', () async {
    final http = FakeHttpClient()
      ..respond(200, body: _enrollBody)
      ..respond(200, body: '{"ticket":"tk-rename"}');
    final (service, _, _, _, _) = await buildService(httpClient: http);
    addTearDown(service.dispose);
    await service.start();
    await pumpUntilOnline(service);
    final labels = <String?>[];
    final subscription = service.ownDeviceStream.listen(
      (device) => labels.add(device?.friendlyName),
    );
    addTearDown(subscription.cancel);

    http.respond(200, body: '{"deviceId":"dev-1","friendlyName":"Studio"}');
    expect(await service.renameOwnDevice('Studio'), 'Studio');
    expect(service.ownFriendlyName, 'Studio');
    expect(service.ownDevice?.deviceId, 'dev-1');
    final rename = http.requests.last;
    expect(rename.method, 'PATCH');
    expect(rename.url.path, '/api/devices/dev-1/name');
    expect(rename.headers['authorization'], 'Bearer jwt-1');
    expect(jsonDecode(rename.body), {'name': 'Studio'});

    http.respond(200, body: '{"deviceId":"dev-1","friendlyName":""}');
    expect(await service.renameOwnDevice(''), isNull);
    expect(service.ownFriendlyName, isNull);
    expect(jsonDecode(http.requests.last.body), {'name': ''});

    http.respond(
      200,
      body:
          '{"devices":[{"deviceId":"dev-1","name":"MacBook",'
          '"friendlyName":"Restored",'
          '"createdAt":"2026-01-02T03:04:05Z"}]}',
    );
    final refreshed = await service.refreshOwnDevice();
    expect(refreshed?.name, 'MacBook');
    expect(service.ownFriendlyName, 'Restored');
    expect(http.requests.last.method, 'GET');
    expect(http.requests.last.url.path, '/api/devices');
    await Future<void>.delayed(Duration.zero);
    expect(labels, ['Studio', null, 'Restored']);
  });

  test('listNetworkDevices fetches the enrolled personal network with the '
      'account JWT', () async {
    final http = FakeHttpClient()
      ..respond(200, body: _enrollBody)
      ..respond(200, body: '{"ticket":"tk-roster"}');
    final (service, _, _, _, _) = await buildService(httpClient: http);
    addTearDown(service.dispose);
    await service.start();
    await pumpUntilOnline(service);
    http.respond(
      200,
      body:
          '{"devices":[{"deviceId":"dev-remote","name":"thinkpad",'
          '"friendlyName":"Desk","presence":"offline"}]}',
    );

    final devices = await service.listNetworkDevices();

    expect(devices.single.displayName, 'Desk');
    expect(devices.single.presence, 'offline');
    final request = http.requests.last;
    expect(request.method, 'GET');
    expect(request.url.path, '/api/networks/net-personal/devices');
    expect(request.headers['authorization'], 'Bearer jwt-1');
  });

  test(
    'keychain token store persists DM keys beside device credentials',
    () async {
      final values = <String, String>{};
      final store = KeychainDeviceTokenStore(
        readAll: () async => values,
        setValue: (name, value) async {
          values[name] = value;
          return true;
        },
      );
      await store.write(
        const DeviceCredentials(
          deviceId: 'dev-1',
          deviceToken: 'dt-secret',
          personalNetworkId: 'net-personal',
        ),
      );

      await store.writeDmPrivateKeys(const {'fa@dev-1': 'private-seed'});

      final restored = await store.read();
      expect(restored?.deviceToken, 'dt-secret');
      expect(restored?.personalNetworkId, 'net-personal');
      expect(restored?.dmPrivateKeys, {'fa@dev-1': 'private-seed'});
      expect(await store.readDmPrivateKeys(), {'fa@dev-1': 'private-seed'});
      expect(values, hasLength(1));
    },
  );

  test(
    'DM public key is stable across service instances and stored once',
    () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-dm-1"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"ticket":"tk-dm-2"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final tokens = enrolledTokens();
      const sourceRows = <DeviceChatSession>[(id: 'chat-1', live: true)];
      final (first, _, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: tokens,
        chatSessionSource: FakeChatSessionSource(sourceRows),
        rosterDebounce: Duration.zero,
      );
      addTearDown(first.dispose);

      await first.start();
      await pumpUntilOnline(first);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final firstLive = rosterPatches(http).firstWhere(
        (patch) => (patch['agents'] as List).single['state'] == 'live',
      );
      final firstPub = (firstLive['agents'] as List).single['dmPub'] as String;
      final privateKeys = tokens.stored?.dmPrivateKeys;
      expect(base64Decode(firstPub), hasLength(32));
      expect(privateKeys?.keys, {'fa@dev-1'});
      expect(tokens.writes, 1);
      await first.stop();

      final (second, _, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: tokens,
        chatSessionSource: FakeChatSessionSource(sourceRows),
        rosterDebounce: Duration.zero,
      );
      addTearDown(second.dispose);
      await second.start();
      await pumpUntilOnline(second);
      await Future<void>.delayed(const Duration(milliseconds: 20));

      final secondLive = rosterPatches(http).lastWhere(
        (patch) => (patch['agents'] as List).single['state'] == 'live',
      );
      expect((secondLive['agents'] as List).single['dmPub'], firstPub);
      expect(tokens.stored?.dmPrivateKeys, privateKeys);
      expect(tokens.writes, 1, reason: 'a restored key must not be rotated');
      expect(
        http.requests.where(
          (request) => request.url.path == '/api/devices/enroll',
        ),
        isEmpty,
      );
    },
  );

  group('REST roster projection', () {
    const debounce = Duration(milliseconds: 40);
    const settle = Duration(milliseconds: 100);

    test('connect publishes unique live agents and every session with the '
        'personal network exposure', () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-roster"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final (service, manager, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: enrolledTokens(),
        rosterDebounce: debounce,
      );
      addTearDown(service.dispose);
      putSession(manager, http, 'session-1', notify: false);
      putSession(manager, http, 'session-2', notify: false);

      await service.start();
      await pumpUntilOnline(service);
      await Future<void>.delayed(settle);

      final patches = rosterPatches(http);
      expect(patches, hasLength(1));
      expect(patches.single, {
        'agents': [agentPatch('live', true)],
        'sessions': [
          {
            'id': 'session-1',
            'state': 'live',
            'networks': ['net-personal'],
          },
          {
            'id': 'session-2',
            'state': 'live',
            'networks': ['net-personal'],
          },
        ],
      });
    });

    test('every merged roster PATCH emits one dm-trace roster_publish line '
        'with seq and the session count', () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-trace"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final log = <String>[];
      final (service, manager, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: enrolledTokens(),
        rosterDebounce: debounce,
        onLog: log.add,
      );
      addTearDown(service.dispose);
      putSession(manager, http, 'session-1', notify: false);
      await service.start();
      await pumpUntilOnline(service);
      await Future<void>.delayed(settle);
      putSession(manager, http, 'session-2');
      await Future<void>.delayed(settle);

      final lines = dmTrace(
        log,
        'roster_publish',
      ).map((match) => match.group(1)).toList();
      // Link-level hop: no msgId. `seq` counts this process's publishes,
      // `sessions` is the projection the PATCH carried (the second one is
      // a one-session merge patch), `patched` its batch size.
      expect(lines, [
        'side=app seq=1 sessions=1 batches=1 patched=1 agents=1',
        'side=app seq=2 sessions=1 batches=1 patched=1 agents=1',
      ]);
      expect(log.where((line) => line.startsWith('device roster published:')), [
        'device roster published: 1 sessions',
        'device roster published: 1 sessions',
      ]);
      // Sign-out retracts the WHOLE projection — flagged, so a reader does
      // not mistake it for a republish.
      await service.stop();
      expect(
        dmTrace(log, 'roster_publish').last.group(1),
        startsWith(
          'side=app seq=3 sessions=2 batches=1 patched=2 agents=1 retract=1',
        ),
      );
    });

    test(
      'session open publishes only the new session as a live merge',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-open"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}');
        final (service, manager, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);
        putSession(manager, http, 'session-1', notify: false);
        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        putSession(manager, http, 'session-2');
        await Future<void>.delayed(settle);

        final patches = rosterPatches(http);
        expect(patches, hasLength(2));
        expect(patches.last['sessions'], [
          {
            'id': 'session-2',
            'state': 'live',
            'networks': ['net-personal'],
          },
        ]);
        expect(patches.last['agents'], [agentPatch('live', true)]);
        expect(
          service.connector!.registry.sessions.map((session) => session.id),
          containsAll(['session-1', 'session-2']),
        );
      },
    );

    test(
      'session close retracts only that session with explicit offline',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-close"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}');
        final (service, manager, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);
        putSession(manager, http, 'session-1', notify: false);
        putSession(manager, http, 'session-2', notify: false);
        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        manager.sessions.remove('session-2');
        manager.notifyListeners();
        await Future<void>.delayed(settle);

        final patches = rosterPatches(http);
        expect(patches, hasLength(2));
        expect(patches.last, {
          'agents': <Object?>[],
          'sessions': [
            {'id': 'session-2', 'state': 'offline', 'networks': <Object?>[]},
          ],
        });
        expect(
          service.connector!.registry.sessions.map((session) => session.id),
          ['session-1'],
        );

        manager.sessions.remove('session-1');
        manager.notifyListeners();
        await Future<void>.delayed(settle);

        final lastClosePatches = rosterPatches(http);
        expect(lastClosePatches, hasLength(3));
        expect(lastClosePatches.last, {
          'agents': <Object?>[],
          'sessions': [
            {'id': 'session-1', 'state': 'offline', 'networks': <Object?>[]},
          ],
        });
        expect(service.connector!.registry.sessions, isEmpty);
      },
    );

    test('injected chat source publishes persisted live/offline sessions, '
        'not network memberships', () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-chat-projection"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final source = FakeChatSessionSource(const [
        (id: 'chat-live', live: true),
        (id: 'chat-offline', live: false),
      ]);
      final (service, manager, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: enrolledTokens(),
        chatSessionSource: source,
        rosterDebounce: debounce,
      );
      addTearDown(service.dispose);
      putSession(manager, http, 'network-membership', notify: false);

      await service.start();
      await pumpUntilOnline(service);
      await Future<void>.delayed(settle);

      expect(rosterPatches(http), [
        {
          'agents': [agentPatch('live', true)],
          'sessions': [
            {
              'id': 'chat-live',
              'state': 'live',
              'networks': ['net-personal'],
            },
            {
              'id': 'chat-offline',
              'state': 'wake_on_dm',
              'networks': ['net-personal'],
            },
          ],
        },
      ]);
      expect(
        service.connector!.registry.sessions.map((session) => session.id),
        ['chat-live'],
        reason: 'only loaded chat sessions are live in the connector registry',
      );
    });

    test(
      'full roster retracts legacy subagent rows and publishes one parent',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-subagent-retraction"}')
          ..respond(200, body: '{"patched":"dev-1"}');
        final source = FakeChatSessionSource(const [(id: 'parent', live: true)])
          ..retractedSessionIds = {'child', 'orphan'};
        final (service, _, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          chatSessionSource: source,
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);

        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        expect(rosterPatches(http).single['sessions'], [
          {'id': 'child', 'state': 'offline', 'networks': <Object?>[]},
          {'id': 'orphan', 'state': 'offline', 'networks': <Object?>[]},
          {
            'id': 'parent',
            'state': 'live',
            'networks': ['net-personal'],
          },
        ]);
      },
    );

    test(
      'metadata rides persisted rows and rename-only changes publish',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-chat-metadata"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}');
        final source =
            FakeChatSessionSource(const [(id: 'chat-rich', live: false)])
              ..metadata = [
                (
                  id: 'chat-rich',
                  title: 'Release plan',
                  snippet: 'First prompt',
                  path: '/work/flutter_agent',
                  lastActivity: DateTime.utc(2026, 11, 12, 9),
                ),
              ];
        final (service, _, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          chatSessionSource: source,
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);
        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        expect(rosterPatches(http).single['sessions'], [
          {
            'id': 'chat-rich',
            'state': 'wake_on_dm',
            'networks': ['net-personal'],
            'title': 'Release plan',
            'snippet': 'First prompt',
            'path': '/work/flutter_agent',
            'cwd': 'flutter_agent',
            'lastActivity': '2026-11-12T09:00:00.000Z',
          },
        ]);

        source.replaceMetadata([
          (
            id: 'chat-rich',
            title: 'Renamed release plan',
            snippet: 'First prompt',
            path: '/work/flutter_agent',
            lastActivity: DateTime.utc(2026, 11, 12, 9),
          ),
        ]);
        await Future<void>.delayed(settle);
        expect(rosterPatches(http), hasLength(2));
        expect(rosterPatches(http).last['sessions'], [
          {
            'id': 'chat-rich',
            'state': 'wake_on_dm',
            'networks': ['net-personal'],
            'title': 'Renamed release plan',
            'snippet': 'First prompt',
            'path': '/work/flutter_agent',
            'cwd': 'flutter_agent',
            'lastActivity': '2026-11-12T09:00:00.000Z',
          },
        ]);
      },
    );

    test(
      'complete large persisted projections publish in bounded patches',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-chat-large"}');
        for (var i = 0; i < 6; i++) {
          http.respond(200, body: '{"patched":"dev-1"}');
        }
        final source = FakeChatSessionSource([
          for (var i = 0; i < 85; i++) (id: 'chat-$i', live: false),
        ]);
        final (service, _, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          chatSessionSource: source,
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);
        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        final patches = rosterPatches(http);
        expect(patches, hasLength(3));
        expect(patches.map((patch) => (patch['sessions'] as List).length), [
          40,
          40,
          5,
        ]);
        expect(
          patches
              .expand((patch) => patch['sessions'] as List)
              .map((row) => row['id']),
          containsAll([for (var i = 0; i < 85; i++) 'chat-$i']),
        );
      },
    );

    test('chat-session create publishes only the new live merge', () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-chat-create"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final source = FakeChatSessionSource(const [
        (id: 'chat-persisted', live: false),
      ]);
      final (service, _, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: enrolledTokens(),
        chatSessionSource: source,
        rosterDebounce: debounce,
      );
      addTearDown(service.dispose);
      await service.start();
      await pumpUntilOnline(service);
      await Future<void>.delayed(settle);

      source.replace(const [
        (id: 'chat-persisted', live: false),
        (id: 'chat-created', live: true),
      ]);
      await Future<void>.delayed(settle);

      final patches = rosterPatches(http);
      expect(patches, hasLength(2));
      expect(patches.last['sessions'], [
        {
          'id': 'chat-created',
          'state': 'live',
          'networks': ['net-personal'],
        },
      ]);
      expect(patches.last['agents'], [agentPatch('live', true)]);
      expect(
        service.connector!.registry.sessions.map((session) => session.id),
        ['chat-created'],
      );
    });

    test(
      'chat close keeps its persisted row wake-on-DM and delete retracts it',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-chat-close-delete"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}');
        final source = FakeChatSessionSource(const [
          (id: 'chat-retained', live: true),
          (id: 'chat-victim', live: true),
        ]);
        final (service, _, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          chatSessionSource: source,
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);
        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        // Close: the persisted id remains, only its live state changes.
        source.replace(const [
          (id: 'chat-retained', live: true),
          (id: 'chat-victim', live: false),
        ]);
        await Future<void>.delayed(settle);

        var patches = rosterPatches(http);
        expect(patches, hasLength(2));
        expect(patches.last, {
          'agents': <Object?>[],
          'sessions': [
            {
              'id': 'chat-victim',
              'state': 'wake_on_dm',
              'networks': ['net-personal'],
            },
          ],
        });
        expect(
          service.connector!.registry.sessions.map((session) => session.id),
          ['chat-retained'],
        );

        // Delete: the id disappears, so the previous snapshot drives retraction.
        source.replace(const [(id: 'chat-retained', live: true)]);
        await Future<void>.delayed(settle);

        patches = rosterPatches(http);
        expect(patches, hasLength(3));
        expect(patches.last, {
          'agents': <Object?>[],
          'sessions': [
            {'id': 'chat-victim', 'state': 'offline', 'networks': <Object?>[]},
          ],
        });
      },
    );

    test('online reconnect republishes the full chat projection', () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-chat-reconnect-1"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"ticket":"tk-chat-reconnect-2"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final source = FakeChatSessionSource(const [
        (id: 'chat-live', live: true),
        (id: 'chat-offline', live: false),
      ]);
      final (service, _, _, transport, _) = await buildService(
        httpClient: http,
        tokenStore: enrolledTokens(),
        chatSessionSource: source,
        rosterDebounce: debounce,
      );
      addTearDown(service.dispose);
      await service.start();
      await pumpUntilOnline(service);
      await Future<void>.delayed(settle);
      expect(rosterPatches(http), hasLength(1));

      final reconnected = service.phaseStream.firstWhere(
        (phase) => phase == DeviceConnectorPhase.online,
      );
      await transport.sockets.first.close();
      await reconnected.timeout(const Duration(seconds: 5));
      await Future<void>.delayed(settle);

      final patches = rosterPatches(http);
      expect(transport.dials, hasLength(2));
      expect(patches, hasLength(2));
      expect(patches.last, patches.first);
      expect(patches.last['sessions'], [
        {
          'id': 'chat-live',
          'state': 'live',
          'networks': ['net-personal'],
        },
        {
          'id': 'chat-offline',
          'state': 'wake_on_dm',
          'networks': ['net-personal'],
        },
      ]);
    });

    test(
      'stop retracts every current session and known agent offline',
      () async {
        final http = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-stop"}')
          ..respond(200, body: '{"patched":"dev-1"}')
          ..respond(200, body: '{"patched":"dev-1"}');
        final (service, manager, _, _, _) = await buildService(
          httpClient: http,
          tokenStore: enrolledTokens(),
          rosterDebounce: debounce,
        );
        addTearDown(service.dispose);
        putSession(manager, http, 'session-1', notify: false);
        putSession(manager, http, 'session-2', notify: false);
        await service.start();
        await pumpUntilOnline(service);
        await Future<void>.delayed(settle);

        await service.stop();

        final patches = rosterPatches(http);
        expect(patches, hasLength(2));
        expect(patches.last, {
          'agents': [agentPatch('offline', false)],
          'sessions': [
            {
              'id': 'session-1',
              'state': 'offline',
              'networks': ['net-personal'],
            },
            {
              'id': 'session-2',
              'state': 'offline',
              'networks': ['net-personal'],
            },
          ],
        });
      },
    );

    test('rapid opens and closes coalesce into one debounced merge', () async {
      final http = FakeHttpClient()
        ..respond(200, body: '{"ticket":"tk-debounce"}')
        ..respond(200, body: '{"patched":"dev-1"}')
        ..respond(200, body: '{"patched":"dev-1"}');
      final (service, manager, _, _, _) = await buildService(
        httpClient: http,
        tokenStore: enrolledTokens(),
        rosterDebounce: debounce,
      );
      addTearDown(service.dispose);
      putSession(manager, http, 'session-1', notify: false);
      await service.start();
      await pumpUntilOnline(service);
      await Future<void>.delayed(settle);

      putSession(manager, http, 'session-2');
      manager.sessions.remove('session-1');
      manager.notifyListeners();
      putSession(manager, http, 'session-3');

      expect(rosterPatches(http), hasLength(1));
      await Future<void>.delayed(settle);
      final patches = rosterPatches(http);
      expect(patches, hasLength(2));
      expect(patches.last['agents'], hasLength(1));
      expect(patches.last['sessions'], [
        {'id': 'session-1', 'state': 'offline', 'networks': <Object?>[]},
        {
          'id': 'session-2',
          'state': 'live',
          'networks': ['net-personal'],
        },
        {
          'id': 'session-3',
          'state': 'live',
          'networks': ['net-personal'],
        },
      ]);
    });
  });

  test(
    'an invalid account refresh does not loop on repeated Devices starts',
    () async {
      final wallet = await KeyWallet.load(MemoryWalletBackend());
      await wallet.saveAccount(
        WalletAccount(
          provider: 'google',
          login: 'a@b.dev',
          displayName: 'Alice',
          accessToken: '[REDACTED:Sensitive-Value]',
          refreshToken: '[REDACTED:Sensitive-Value]',
          accessExpiresAt: DateTime.utc(2026, 2, 1, 11),
        ),
      );
      final http = FakeHttpClient()
        ..respond(
          401,
          body: '{"error":{"code":"unauthorized","message":"bad refresh"}}',
        );
      final (service, manager, _, transport, _) = await buildService(
        jwt: null,
        wallet: wallet,
        httpClient: http,
        clock: () => DateTime.utc(2026, 2, 1, 12),
      );
      addTearDown(service.dispose);

      await service.start();
      await service.start();
      await service.start();

      expect(service.phase, DeviceConnectorPhase.signedOut);
      expect(manager.hasAccount, isTrue);
      expect(manager.sessionExpired, isTrue);
      expect(
        http.requests.where(
          (request) => request.url.path == '/api/auth/refresh',
        ),
        hasLength(1),
      );
      expect(transport.dials, isEmpty);
    },
  );

  test('an enrollment failure leaves the service stopped with a logged '
      'reason', () async {
    final failing = FakeHttpClient()..respond(401, body: 'unauthorized');
    final logs = <String>[];
    final (service, _, _, transport, tokens) = await buildService(
      httpClient: failing,
    );
    addTearDown(service.dispose);
    service.onLog = logs.add;

    await service.start();

    expect(service.isRunning, isFalse);
    expect(service.phase, DeviceConnectorPhase.signedOut);
    expect(tokens.stored, isNull);
    expect(transport.dials, isEmpty);
    expect(logs, isNotEmpty);
  });

  // One upstream per app process (contract §10: the server allows ONE device
  // socket per deviceId — a second dial evicts the first). Device surfaces
  // claim the per-process connector instead of constructing their own.
  group('claimShared/release: one upstream per app process', () {
    test('a second device surface reuses the claimed connector and its '
        'dial — never a second upstream', () async {
      final (shell, manager, _, transport, _) = await buildService(
        httpClient: httpClient,
      );
      expect(
        DeviceConnectorService.claimShared(manager, () => shell),
        same(shell),
      );
      // A pushed standalone NetworkHomePage: must NOT construct one.
      final page = DeviceConnectorService.claimShared(
        manager,
        () => fail('a second owner must reuse the claimed connector'),
      );
      expect(page, same(shell));
      expect(DeviceConnectorService.sharedFor(manager), same(shell));

      await shell.start();
      await page.start();
      await pumpUntilOnline(shell);
      expect(transport.dials, hasLength(1));
      expect(page.isRunning, isTrue);

      // The page going away leaves the shell's connector live ...
      await page.release();
      expect(DeviceConnectorService.sharedFor(manager), same(shell));
      expect(shell.isRunning, isTrue);
      // ... the last owner's release disposes it.
      await shell.release();
      expect(DeviceConnectorService.sharedFor(manager), isNull);
      expect(shell.isRunning, isFalse);
      expect(shell.connector, isNull);
    });

    test('distinct session managers own distinct connectors', () async {
      final (shellA, managerA, _, _, _) = await buildService(
        httpClient: httpClient,
      );
      final (shellB, managerB, _, _, _) = await buildService(
        httpClient: httpClient,
      );
      addTearDown(shellA.dispose);
      addTearDown(shellB.dispose);
      expect(
        DeviceConnectorService.claimShared(managerA, () => shellA),
        same(shellA),
      );
      expect(
        DeviceConnectorService.claimShared(managerB, () => shellB),
        same(shellB),
      );
      expect(DeviceConnectorService.sharedFor(managerA), same(shellA));
      expect(DeviceConnectorService.sharedFor(managerB), same(shellB));
      await shellA.release();
      expect(DeviceConnectorService.sharedFor(managerA), isNull);
      expect(DeviceConnectorService.sharedFor(managerB), same(shellB));
    });

    test(
      'the app upstream rides the shared hardening: an evicted link '
      'reconnects WITHOUT resetting the attempt ladder (stable window), '
      'so an eviction ping-pong decays instead of dialing once a second',
      () async {
        // Already enrolled: only ws-ticket mints hit REST here.
        final ticketHttp = FakeHttpClient()
          ..respond(200, body: '{"ticket":"tk-1"}')
          ..respond(200, body: '{"ticket":"tk-2"}');
        final (service, _, http, transport, _) = await buildService(
          httpClient: ticketHttp,
          tokenStore: enrolledTokens(),
        );
        addTearDown(service.dispose);
        await service.start();
        await pumpUntilOnline(service);
        final upstream = service.connector!.upstream;
        // No per-app overrides: the connector's defaults (jittered ladder,
        // >= upstreamStableWindow before a reset, Retry-After/429 handling
        // in the shared client and IoConnectorTransport) apply to mobile.
        expect(upstream.stableWindow, upstreamStableWindow);
        expect(upstream.attempts, 0);
        expect(transport.dials, hasLength(1));

        // The server evicts this socket (one dial elsewhere, contract §10):
        // the link drops and reconnects within the first ladder step.
        await transport.sockets.single.close();
        await upstream.stateChanges
            .firstWhere((state) => state == ConnectorLinkState.connected)
            .timeout(const Duration(seconds: 5));
        expect(transport.dials, hasLength(2));
        // The fresh (short-lived) link is NOT a reset — the counter only
        // clears after the stable window.
        expect(upstream.attempts, 1);
      },
    );

    test('disposing a claimed connector unregisters it', () async {
      final (service, manager, _, _, _) = await buildService(
        httpClient: httpClient,
      );
      DeviceConnectorService.claimShared(manager, () => service);
      await service.dispose();
      expect(DeviceConnectorService.sharedFor(manager), isNull);
    });
  });
}
