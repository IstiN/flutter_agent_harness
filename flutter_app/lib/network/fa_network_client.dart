// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:http/http.dart' as http;

import '../services/app_log.dart';
import 'models.dart';

typedef AddressDmPub = ({String address, String dmPub});
typedef NetworkJoinCredentials = ({
  Network network,
  JoinCredentials? joinCredentials,
});
typedef PublicNetworksPage = ({
  List<PublicNetworkInfo> items,
  String? nextCursor,
});
typedef WakeupLogPage = ({List<WakeupDispatch> items, String? nextCursor});
typedef AuthUrlStateExpiresIn = ({Uri authUrl, String state, int expiresIn});

/// Error raised by [FaNetworkClient] for any non-success response.
///
/// [code] is the server error code (`unauthorized`, `invalid_credentials`,
/// `forbidden_by_class`, `channel_read_only`, `throttled`, `not_found`,
/// `conflict`). The client maps a retired hub's unknown `enroll_create` to
/// `enrollment_unsupported`. When the body does not match the Error schema,
/// [code] is `http_5xx` for server errors and `http_<status>` otherwise.
class FaNetworkException implements Exception {
  const FaNetworkException({
    required this.statusCode,
    required this.code,
    required this.message,
    this.retryAfterSeconds,
  });

  final int statusCode;
  final String code;
  final String message;

  /// `Retry-After` header (seconds), present on some 403/429 responses.
  final int? retryAfterSeconds;

  @override
  String toString() =>
      'FaNetworkException($statusCode, $code): $message'
      '${retryAfterSeconds != null ? ' (retry after ${retryAfterSeconds}s)' : ''}';
}

/// Turns the retired hub's explicit `enroll_create` rejection into an
/// actionable compatibility error. Other failures pass through unchanged;
/// most importantly, this never retries through the legacy rotating route.
FaNetworkException _independentEnrollmentError(FaNetworkException error) {
  final message = error.message.toLowerCase();
  final unsupported =
      error.statusCode == 503 &&
      message.contains('enroll_create') &&
      (message.contains('unknown op') ||
          message.contains('unknown enrollment operation'));
  if (!unsupported) return error;
  return FaNetworkException(
    statusCode: error.statusCode,
    code: 'enrollment_unsupported',
    message:
        'This DAP hub does not support independent agent enrollment. '
        'Update the DAP hub and try again; existing agent credentials were '
        'not changed.',
    retryAfterSeconds: error.retryAfterSeconds,
  );
}

/// The device enrollment result of `POST /api/devices/enroll` (issue
/// #2062 §9): the stable device identity pair plus the personal network
/// the server auto-provisioned (null on older backends / re-enroll).
class DeviceEnrollmentResult {
  const DeviceEnrollmentResult({
    required this.deviceId,
    required this.deviceToken,
    this.personalNetworkId,
  });

  /// Stable device id minted at enroll (contract §1).
  final String deviceId;

  /// Opaque bearer bound to (userId, deviceId) — persist securely,
  /// never log.
  final String deviceToken;

  /// The personal network id the server provisioned for the owner, when
  /// the response carries one.
  final String? personalNetworkId;
}

/// One machine returned by the account or network device-list routes.
///
/// The account route supplies [createdAt]/[revokedAt], while the network
/// route additionally supplies [presence]/[userId]. Keeping one tolerant
/// model lets the UI merge either source with live connector presence.
final class DeviceInfo {
  const DeviceInfo({
    required this.deviceId,
    required this.name,
    this.friendlyName,
    this.createdAt,
    this.revokedAt,
    this.presence,
    this.userId,
    this.agentDmPubs = const {},
  });

  /// Stable server-minted device id.
  final String deviceId;

  /// Host name captured during enrollment.
  final String name;

  /// Owner-set display name; null when unset or cleared.
  final String? friendlyName;

  /// Enrollment time, supplied by `GET /api/devices`.
  final DateTime? createdAt;

  /// Revocation time, supplied by `GET /api/devices` when revoked.
  final DateTime? revokedAt;

  /// Last server-side machine state, supplied by the network roster.
  final String? presence;

  /// Owner account id, supplied by the network roster.
  final String? userId;

  /// Agent X25519 DM public keys keyed by full `<agent>@<device>` address.
  /// Parsed from the roster's `agents[].dmPub`; empty on older backends.
  final Map<String, String> agentDmPubs;

  /// Friendly name first, then enrollment name, then the stable id.
  String get displayName {
    final friendly = friendlyName;
    if (friendly != null && friendly.isNotEmpty) return friendly;
    return name.isEmpty ? deviceId : name;
  }

  /// Parses one wire row. Empty friendly names mean "cleared".
  factory DeviceInfo.fromJson(Map<String, Object?> json) {
    final id = json['deviceId'];
    if (id is! String || id.isEmpty) {
      throw const FormatException('device row lacks a string "deviceId"');
    }
    final name = json['name'] ?? json['hostname'] ?? json['host'];
    final friendly = json['friendlyName'] ?? json['displayName'];
    final createdAt = json['createdAt'];
    final revokedAt = json['revokedAt'];
    final presence = json['presence'];
    final userId = json['userId'];
    return DeviceInfo(
      deviceId: id,
      name: name is String ? name : '',
      friendlyName: friendly is String && friendly.isNotEmpty ? friendly : null,
      createdAt: createdAt is String ? DateTime.tryParse(createdAt) : null,
      revokedAt: revokedAt is String ? DateTime.tryParse(revokedAt) : null,
      presence: presence is String && presence.isNotEmpty ? presence : null,
      userId: userId is String && userId.isNotEmpty ? userId : null,
      agentDmPubs: _agentDmPubs(json['agents'], id),
    );
  }
}

Map<String, String> _agentDmPubs(Object? value, String deviceId) {
  if (value is! List) return const {};
  final keys = <String, String>{};
  for (final agent in value) {
    final parsed = _agentDmPub(agent, deviceId);
    if (parsed != null) keys[parsed.address] = parsed.dmPub;
  }
  return Map.unmodifiable(keys);
}

AddressDmPub? _agentDmPub(Object? value, String deviceId) {
  if (value is! Map || value['exposed'] == false) return null;
  final dmPub = value['dmPub'];
  if (dmPub is! String || dmPub.isEmpty) return null;
  final address = _rosterAgentAddress(value, deviceId);
  return address == null ? null : (address: address, dmPub: dmPub);
}

String? _rosterAgentAddress(Map<Object?, Object?> agent, String deviceId) {
  final address = agent['address'];
  if (address is String && address.isNotEmpty) {
    return address.contains('@') ? address : '$address@$deviceId';
  }
  final name = agent['name'];
  if (name is String && name.isNotEmpty) return '$name@$deviceId';
  return null;
}

/// One agent entry in a device-roster merge patch.
///
/// Entries are keyed by [name] on the server. An omitted entry is left
/// untouched; use `state: offline` or `exposed: false` to retract one.
final class DeviceRosterAgent {
  const DeviceRosterAgent({
    required this.name,
    required this.state,
    required this.exposed,
    this.dmPub,
  });

  /// The local agent name (without the `@deviceId` suffix).
  final String name;

  /// Roster presence: `live`, `busy`, or `offline`.
  final String state;

  /// Whether this agent is exposed to other devices.
  final bool exposed;

  /// Base64 X25519 DM public key for this agent's full address (§7).
  final String? dmPub;

  Map<String, Object?> toJson() => {
    'name': name,
    'state': state,
    'exposed': exposed,
    if (dmPub != null) 'dmPub': dmPub,
  };
}

/// One session entry in a device-roster merge patch.
///
/// [networks] is the complete exposure list for this session. An offline
/// entry retracts the session without affecting any other roster entries.
final class DeviceRosterSession {
  const DeviceRosterSession({
    required this.id,
    required this.state,
    this.networks = const [],
    this.title,
    this.snippet,
    this.path,
    this.cwd,
    this.lastActivity,
  });

  /// Stable local session id.
  final String id;

  /// Session presence: `live`, `wake-on-DM`, or `offline`.
  final String state;

  /// Networks on which this session is exposed.
  final List<String> networks;

  /// Optional human-readable title; omitted by legacy peers.
  final String? title;

  /// Optional first-prompt snippet fallback.
  final String? snippet;

  /// Optional project/working-directory path for the session row subtitle.
  final String? path;

  /// Optional compact cwd basename.
  final String? cwd;

  /// Optional RFC3339 last-activity timestamp.
  final String? lastActivity;

  Map<String, Object?> toJson() => {
    'id': id,
    'state': state,
    'networks': networks,
    if (title != null) 'title': title,
    if (snippet != null) 'snippet': snippet,
    if (path != null) 'path': path,
    if (cwd != null) 'cwd': cwd,
    if (lastActivity != null) 'lastActivity': lastActivity,
  };
}

/// The result of `PATCH /api/devices/{deviceId}/name`.
final class DeviceRenameResult {
  const DeviceRenameResult({
    required this.deviceId,
    required this.friendlyName,
  });

  /// The renamed device.
  final String deviceId;

  /// The new friendly name; the empty string means it was cleared.
  final String friendlyName;
}

/// REST client for the fa_network edge (fa_network/docs/openapi.yaml).
///
/// Pure `package:http` — web-safe, no dart:io. Inject [httpClient] for
/// tests. Auth: management routes send the ai-native [jwtToken], member
/// routes the fa_network [sessionToken] from join (each falls back to the
/// other when only one is set).
class FaNetworkClient {
  FaNetworkClient({
    required this.baseUrl,
    required http.Client httpClient,
    Uri? authBaseUrl,
    String? jwtToken,
    String? sessionToken,
  }) : authBaseUrl = authBaseUrl ?? _defaultAuthBaseUrl,
       _http = httpClient,
       _jwt = jwtToken,
       _session = sessionToken;

  /// The ai-native auth service default host (`/api/auth/*` +
  /// `/api/oauth-proxy/*` live there, NOT on the fa_network relay).
  static final Uri _defaultAuthBaseUrl = Uri.parse('https://ai-native.cloud');

  /// REST base, e.g. `https://network.fa1.dev` (trailing slashes tolerated).
  final Uri baseUrl;

  /// The ai-native auth service base (oauth-proxy + /api/auth/*). Separate
  /// from [baseUrl]: the relay does not proxy auth routes — calling them
  /// on the relay 404s.
  final Uri authBaseUrl;
  final http.Client _http;

  String? _jwt;
  String? _session;

  /// Sets (or clears) the ai-native JWT used by management routes.
  set jwt(String? token) => _jwt = token;

  /// Sets (or clears) the fa_network session token used by member routes.
  set session(String? token) => _session = token;

  // ---------------------------------------------------------------- health

  /// `GET /healthz` — true when the service reports `{"status":"ok"}`.
  Future<bool> health() async {
    final res = await _request('GET', '/healthz', expected: {200});
    return _decodeMap(res)['status'] == 'ok';
  }

  // --------------------------------------------------------------- networks

  /// `POST /api/networks` — creates a network; the caller becomes owner.
  /// Returns the network plus the one-time join credentials (when present).
  Future<NetworkJoinCredentials> createNetwork({
    required String name,
    required String password,
  }) async {
    final res = await _request(
      'POST',
      '/api/networks',
      body: {'name': name, 'password': password},
      management: true,
      expected: {201},
    );
    final json = _decodeMap(res);
    final credentials = json['joinCredentials'];
    return (
      network: Network.fromJson(
        (json['network'] as Map? ?? const {}).cast<String, Object?>(),
      ),
      joinCredentials: credentials is Map
          ? JoinCredentials.fromJson(credentials.cast<String, Object?>())
          : null,
    );
  }

  /// `POST /api/networks/{id}/join` — joins a network (auth optional).
  Future<JoinResult> joinNetwork(
    String networkId, {
    required String password,
    String? displayName,
  }) async {
    final res = await _request(
      'POST',
      '/api/networks/$networkId/join',
      body: {'password': password, 'displayName': ?displayName},
      management: true, // authed join locks the display name to the JWT
      expected: {200},
    );
    return JoinResult.fromJson(_decodeMap(res));
  }

  /// `GET /api/networks/{id}` — network metadata (member).
  Future<Network> getNetwork(String networkId) async {
    final res = await _request(
      'GET',
      '/api/networks/$networkId',
      expected: {200},
    );
    return Network.fromJson(_decodeMap(res));
  }

  /// `PATCH /api/networks/{id}` — rename / rotate password / toggle the
  /// public-directory listing (owner/admin).
  Future<Network> updateNetwork(
    String networkId, {
    String? name,
    String? password,
    bool? isPublic,
  }) async {
    final res = await _request(
      'PATCH',
      '/api/networks/$networkId',
      body: {'name': ?name, 'password': ?password, 'public': ?isPublic},
      management: true,
      expected: {200},
    );
    return Network.fromJson(_decodeMap(res));
  }

  /// `DELETE /api/networks/{id}` (owner only).
  Future<void> deleteNetwork(String networkId) => _request(
    'DELETE',
    '/api/networks/$networkId',
    management: true,
    expected: {204},
  ).then((_) {});

  /// `GET /api/networks/public?limit&cursor` — the public-networks
  /// directory (deployed contract, issue #955 iteration 2): ANONYMOUS
  /// (no tokens sent; rate-limited 30/min with 429 + Retry-After),
  /// `limit` defaults to 50 server-side (max 200), `cursor` is opaque
  /// (a malformed cursor silently restarts at the first page). The
  /// response is `{"items": [...], "nextCursor": ""}` — [nextCursor] is
  /// null on the last page. Returns null on any [FaNetworkException]
  /// (404/429/...) so the UI silently hides the section — it never
  /// throws into the widget tree.
  Future<PublicNetworksPage?> listPublicNetworks({
    int? limit,
    String? cursor,
  }) async {
    try {
      final res = await _request(
        'GET',
        '/api/networks/public',
        query: {'limit': ?limit?.toString(), 'cursor': ?cursor},
        auth: false,
        expected: {200},
      );
      final json = _decodeMap(res);
      final items = json['items'] is List
          ? (json['items']! as List)
                .whereType<Map>()
                .map(
                  (e) => PublicNetworkInfo.fromJson(e.cast<String, Object?>()),
                )
                .toList()
          : <PublicNetworkInfo>[];
      final next = json['nextCursor'];
      return (
        items: items,
        nextCursor: next is String && next.isNotEmpty ? next : null,
      );
    } on FaNetworkException {
      return null;
    }
  }

  /// `GET /api/networks/mine` — the signed-in account's memberships
  /// (management route: the ai-native JWT; newest network first, order
  /// preserved). The server returns NO password — a synced membership
  /// has no locally stored password until the user joins once. Unlike
  /// [listPublicNetworks] this is NOT tolerant here: an error (including
  /// the 404 of an older backend without the route) throws
  /// [FaNetworkException] and the caller decides to ignore it.
  Future<List<AccountNetworkInfo>> listAccountNetworks() async {
    final res = await _request(
      'GET',
      '/api/networks/mine',
      management: true,
      expected: {200},
    );
    final json = _decodeMap(res);
    final rawItems = json['items'] is List ? json['items']! as List : null;
    if (rawItems == null) return <AccountNetworkInfo>[];
    final items = <AccountNetworkInfo>[];
    for (final row in rawItems) {
      if (row is! Map) continue;
      try {
        items.add(AccountNetworkInfo.fromJson(row.cast<String, Object?>()));
      } on FormatException catch (e) {
        // One malformed row must not cost the user every other
        // membership — skip it, keep the server order of the rest.
        AppLog.i('fa_network', 'skipping malformed account network: $e');
      }
    }
    return items;
  }

  // ------------------------------------------------------------------ inbox

  /// `GET /api/inbox?limit&cursor` — the signed-in account's aggregate
  /// inbox across every network. This is a management route: only the
  /// ai-native JWT is sent, never a channel session token. Kind filtering
  /// is deliberately client-side and is not part of the deployed API.
  Future<InboxPage> listInbox({int? limit, String? cursor}) async {
    final res = await _request(
      'GET',
      '/api/inbox',
      query: {'limit': ?limit?.toString(), 'cursor': ?cursor},
      management: true,
      expected: {200},
    );
    return InboxPage.fromJson(_decodeMap(res));
  }

  /// `GET /api/inbox?channel=<dm-id>&limit&cursor` — one window of the
  /// signed-in user's virtual DM channel. Rows retain opaque fanet1 payloads;
  /// decryption stays with the user/agent key holders.
  ///
  /// DM history rides the same windowed envelope view as channel
  /// history (`GET /api/channels/{dm:id}/messages`, owner-only server
  /// branch — §7), NOT `/api/inbox` (which lists conversations).
  Future<MessagePage> listDmInbox(
    String channelId, {
    int? limit,
    String? cursor,
  }) async {
    final res = await _request(
      'GET',
      '/api/channels/$channelId/messages',
      query: {'limit': ?limit?.toString(), 'cursor': ?cursor},
      management: true,
      expected: {200},
    );
    return MessagePage.fromJson(_decodeMap(res));
  }

  // ---------------------------------------------------------------- admins

  /// `POST /api/networks/{id}/admins` — appoint an admin (owner only).
  Future<Member> addAdmin(String networkId, {required String userId}) async {
    final res = await _request(
      'POST',
      '/api/networks/$networkId/admins',
      body: {'userId': userId},
      management: true,
      expected: {201},
    );
    return Member.fromJson(_decodeMap(res));
  }

  /// `DELETE /api/networks/{id}/admins/{userId}` (owner only).
  Future<void> removeAdmin(String networkId, String userId) => _request(
    'DELETE',
    '/api/networks/$networkId/admins/$userId',
    management: true,
    expected: {204},
  ).then((_) {});

  // --------------------------------------------------------------- members

  /// `GET /api/networks/{id}/members` — roster with presence (member).
  Future<List<Member>> listMembers(String networkId) async {
    final res = await _request(
      'GET',
      '/api/networks/$networkId/members',
      expected: {200},
    );
    return _decodeList(res, Member.fromJson);
  }

  // -------------------------------------------------------------- channels

  /// `GET /api/networks/{id}/channels` (member).
  Future<List<Channel>> listChannels(String networkId) async {
    final res = await _request(
      'GET',
      '/api/networks/$networkId/channels',
      expected: {200},
    );
    return _decodeList(res, Channel.fromJson);
  }

  /// `POST /api/networks/{id}/channels` (authed only; public channels
  /// require owner/admin).
  Future<Channel> createChannel(
    String networkId, {
    required String name,
    bool isPublic = false,
    int? retentionDays,
  }) async {
    final res = await _request(
      'POST',
      '/api/networks/$networkId/channels',
      body: {'name': name, 'public': isPublic, 'retentionDays': ?retentionDays},
      management: true,
      expected: {201},
    );
    return Channel.fromJson(_decodeMap(res));
  }

  /// `GET /api/channels/{id}` (member).
  Future<Channel> getChannel(String channelId) async {
    final res = await _request(
      'GET',
      '/api/channels/$channelId',
      expected: {200},
    );
    return Channel.fromJson(_decodeMap(res));
  }

  /// `PATCH /api/channels/{id}` (owner/admin).
  ///
  /// Pass [clearRetention] true (with [retentionDays] omitted) to remove the
  /// per-channel retention override.
  Future<Channel> updateChannel(
    String channelId, {
    String? name,
    bool? isPublic,
    List<String>? acl,
    int? retentionDays,
    bool? clearRetention,
  }) async {
    final res = await _request(
      'PATCH',
      '/api/channels/$channelId',
      body: {
        'name': ?name,
        'public': ?isPublic,
        'acl': ?acl,
        'retentionDays': ?retentionDays,
        'clearRetention': ?clearRetention,
      },
      management: true,
      expected: {200},
    );
    return Channel.fromJson(_decodeMap(res));
  }

  /// `DELETE /api/channels/{id}` (owner/admin).
  Future<void> deleteChannel(String channelId) => _request(
    'DELETE',
    '/api/channels/$channelId',
    management: true,
    expected: {204},
  ).then((_) {});

  // -------------------------------------------------------------- messages

  /// `GET /api/channels/{id}/messages?cursor&limit` (member).
  Future<MessagePage> listMessages(
    String channelId, {
    String? cursor,
    int? limit,

    /// Owner-only DM history requires the ai-native account JWT rather than
    /// the personal network's member session token. Ordinary channels keep
    /// the default member-token-first behavior.
    bool useAccountToken = false,

    /// Anonymous showcase read: NO bearer at all (a public channel of a
    /// public network is served tokenless; a present-but-invalid token
    /// would earn a 401 instead of the oracle-free 404).
    bool anonymous = false,
  }) async {
    final res = await _request(
      'GET',
      '/api/channels/$channelId/messages',
      query: {'cursor': ?cursor, 'limit': ?limit?.toString()},
      auth: !anonymous,
      management: useAccountToken,
      expected: {200},
    );
    return MessagePage.fromJson(_decodeMap(res));
  }

  /// `PATCH /api/channels/{id}/read` — advances this account's read cursor.
  /// Exactly one selector is required: [seq], [envelopeId], or [all]. The
  /// channel id is opaque and encoded as one URL path segment.
  Future<void> markChannelRead(
    String channelId, {
    int? seq,
    String? envelopeId,
    bool all = false,
  }) {
    final selectorCount =
        (seq == null ? 0 : 1) + (envelopeId == null ? 0 : 1) + (all ? 1 : 0);
    if (selectorCount != 1) {
      throw ArgumentError(
        'Exactly one read selector is required: seq, envelopeId, or all.',
      );
    }
    final body = <String, Object?>{
      'seq': ?seq,
      'envelopeId': ?envelopeId,
      if (all) 'all': true,
    };
    return _request(
      'PATCH',
      '/api/channels/${Uri.encodeComponent(channelId)}/read',
      body: body,
      management: true,
      expected: {204},
    ).then((_) {});
  }

  /// `GET /api/networks/{id}/showcase` — anonymous browsing entry of a
  /// public network (its public channels). Returns null on the generic
  /// 404 (unknown or non-public — no existence oracle, by contract).
  Future<Showcase?> getShowcase(String networkId) async {
    try {
      final res = await _request(
        'GET',
        '/api/networks/$networkId/showcase',
        auth: false,
        expected: {200},
      );
      return Showcase.fromJson(_decodeMap(res));
    } on FaNetworkException catch (e) {
      if (e.statusCode == 404) return null;
      rethrow;
    }
  }

  /// `POST /api/channels/{id}/messages` — relay-accept an envelope
  /// (member; public channels owner/admin only). Returns the 202 echo.
  Future<Envelope> sendMessage(
    String channelId, {
    required String id,
    required String payload,
    List<String>? mentions,
    String? senderKey,
  }) async {
    final res = await _request(
      'POST',
      '/api/channels/$channelId/messages',
      body: {
        'id': id,
        'payload': payload,
        'mentions': ?mentions,
        'senderKey': ?senderKey,
      },
      expected: {202},
    );
    return Envelope.fromJson(_decodeMap(res));
  }

  // ---------------------------------------------------------------- devices

  /// `POST /api/devices/enroll` (issue #2062 §9) — enrolls THIS device
  /// into the machine-connector fabric (ai-native JWT management route).
  /// The server auto-provisions the owner's personal network on first
  /// enroll (§2) and returns the stable {deviceId, deviceToken} pair the
  /// host persists (deviceToken never logged). Tolerates 200 and 201.
  Future<DeviceEnrollmentResult> enrollDevice({
    String? name,
    String? platform,
  }) async {
    final res = await _request(
      'POST',
      '/api/devices/enroll',
      body: <String, Object?>{
        if (name != null && name.trim().isNotEmpty) 'name': name.trim(),
        if (platform != null && platform.trim().isNotEmpty)
          'platform': platform.trim(),
      },
      management: true,
      expected: {200, 201},
    );
    final json = _decodeMap(res);
    final deviceId = json['deviceId'];
    final deviceToken = json['deviceToken'];
    if (deviceId is! String || deviceId.isEmpty) {
      throw const FormatException('enrollDevice: no string "deviceId"');
    }
    if (deviceToken is! String || deviceToken.isEmpty) {
      throw const FormatException('enrollDevice: no string "deviceToken"');
    }
    final personal = json['personalNetwork'];
    final personalId = personal is Map ? personal['id'] : null;
    return DeviceEnrollmentResult(
      deviceId: deviceId,
      deviceToken: deviceToken,
      personalNetworkId: personalId is String && personalId.isNotEmpty
          ? personalId
          : null,
    );
  }

  /// `PATCH /api/devices/{deviceId}/roster` — merges this device's agent
  /// and session exposure projection. Entries absent from the patch remain
  /// unchanged on the server. This account-JWT route never sends a member
  /// session token.
  Future<void> patchDeviceRoster(
    String deviceId, {
    List<DeviceRosterAgent> agents = const [],
    List<DeviceRosterSession> sessions = const [],
  }) async {
    await _request(
      'PATCH',
      '/api/devices/${Uri.encodeComponent(deviceId)}/roster',
      body: {
        'agents': [for (final agent in agents) agent.toJson()],
        'sessions': [for (final session in sessions) session.toJson()],
      },
      management: true,
      expected: {200},
    );
  }

  /// `PATCH /api/devices/{deviceId}/name` — sets this account device's
  /// friendly name. An empty [name] clears it. This is a management route:
  /// only the ai-native account JWT is sent, never a member/device token.
  Future<DeviceRenameResult> renameDevice(String deviceId, String name) async {
    final res = await _request(
      'PATCH',
      '/api/devices/${Uri.encodeComponent(deviceId)}/name',
      body: {'name': name},
      management: true,
      expected: {200},
    );
    final json = _decodeMap(res);
    final responseId = json['deviceId'];
    final friendlyName = json['friendlyName'];
    if (responseId is! String || responseId.isEmpty) {
      throw const FormatException('renameDevice: no string "deviceId"');
    }
    if (friendlyName is! String) {
      throw const FormatException('renameDevice: no string "friendlyName"');
    }
    return DeviceRenameResult(deviceId: responseId, friendlyName: friendlyName);
  }

  /// `DELETE /api/devices/{deviceId}` — revokes an account device
  /// (docs/fa_network_connector.md §9). A revoked device can no longer
  /// mint WS tickets or publish roster rows.
  Future<void> revokeDevice(String deviceId) async {
    await _request(
      'DELETE',
      '/api/devices/${Uri.encodeComponent(deviceId)}',
      management: true,
      expected: {200, 204},
    );
  }

  /// `GET /api/devices` — this account's enrolled machines, oldest first.
  Future<List<DeviceInfo>> listDevices() async {
    final res = await _request(
      'GET',
      '/api/devices',
      management: true,
      expected: {200},
    );
    return _decodeDevices(res);
  }

  /// `GET /api/networks/{networkId}/devices` — the network's authoritative
  /// machine roster. The app calls this through its account client, so the
  /// request deliberately uses the account JWT rather than a session token.
  Future<List<DeviceInfo>> listNetworkDevices(String networkId) async {
    final res = await _request(
      'GET',
      '/api/networks/${Uri.encodeComponent(networkId)}/devices',
      management: true,
      expected: {200},
    );
    return _decodeDevices(res);
  }

  List<DeviceInfo> _decodeDevices(http.Response response) {
    final devices = _decodeMap(response)['devices'];
    if (devices is! List) {
      throw const FormatException('device list: no "devices" array');
    }
    return List.unmodifiable([
      for (final device in devices)
        if (device is Map) DeviceInfo.fromJson(device.cast<String, Object?>()),
    ]);
  }

  /// `POST /api/ws-ticket` (issue #2062 §4/§9) — mints the single-use
  /// device WS ticket (TTL 60 s) with the [deviceToken] bearer. The
  /// deviceToken rides as an explicit header (auth: false — the client's
  /// JWT/session tokens must never leak onto a device-scoped call, the
  /// same pattern as [authUser]). Returns the ticket string.
  Future<String> wsTicket({required String deviceToken}) async {
    final res = await _request(
      'POST',
      '/api/ws-ticket',
      body: const <String, Object?>{},
      auth: false,
      headers: {'authorization': 'Bearer $deviceToken'},
      expected: {200},
    );
    final json = _decodeMap(res);
    final ticket = json['ticket'];
    if (ticket is! String || ticket.isEmpty) {
      throw const FormatException('wsTicket: no string "ticket"');
    }
    return ticket;
  }

  // ---------------------------------------------------------------- agents

  /// `GET /api/networks/{id}/agents` — agent roster with presence (member).
  Future<List<NetworkAgent>> listAgents(String networkId) async {
    final res = await _request(
      'GET',
      '/api/networks/$networkId/agents',
      expected: {200},
    );
    return _decodeList(res, NetworkAgent.fromJson);
  }

  /// `POST /api/networks/{id}/agents/enroll` — mints a one-time,
  /// name-bound DAP credential for a pure-DAP agent (management class
  /// ONLY: owner/admin; a plain member earns 403 `forbidden_by_class`,
  /// an invalid name 400 `invalid_credentials`, an offline hub 503
  /// `hub_unavailable`). The returned [AgentEnrollment.clientSecret] is
  /// shown exactly once — never stored server-side; re-enrolling the
  /// same name silently ROTATES it.
  Future<AgentEnrollment> enrollAgent(
    String networkId, {
    required String name,
  }) async {
    final res = await _request(
      'POST',
      '/api/networks/$networkId/agents/enroll',
      body: {'name': name},
      management: true,
      expected: {201},
    );
    return AgentEnrollment.fromJson(_decodeMap(res));
  }

  /// `POST /api/networks/{id}/agents/enrollments` — creates an ADDITIONAL
  /// independent, name-bound DAP credential (owner/admin). Repeating this
  /// call for the same name does not rotate earlier credentials, so those
  /// agents can connect simultaneously. The secret is returned exactly once.
  Future<AgentEnrollment> createAgentCredential(
    String networkId, {
    required String name,
  }) async {
    try {
      final res = await _request(
        'POST',
        '/api/networks/$networkId/agents/enrollments',
        body: {'name': name},
        management: true,
        expected: {201},
      );
      return AgentEnrollment.fromJson(_decodeMap(res));
    } on FaNetworkException catch (error) {
      throw _independentEnrollmentError(error);
    }
  }

  /// `DELETE /api/networks/{id}/agents/{agentId}` (owner/admin).
  ///
  /// The server treats 204 as idempotent success, including an unknown id.
  Future<void> deleteAgent(String networkId, String agentId) => _request(
    'DELETE',
    '/api/networks/$networkId/agents/$agentId',
    management: true,
    expected: {204},
  ).then((_) {});

  /// `DELETE /api/networks/{id}/members/{memberId}` (owner/admin).
  ///
  /// Removes a STORE member (guest/member/agent-class), revokes its
  /// sessions and pushes a fresh roster.snapshot. 204 is idempotent.
  Future<void> deleteMember(String networkId, String memberId) => _request(
    'DELETE',
    '/api/networks/$networkId/members/$memberId',
    management: true,
    expected: {204},
  ).then((_) {});

  // --------------------------------------------------------------- wakeups

  /// `GET /api/networks/{id}/agents/{agentId}/wakeups` (owner/admin).
  Future<WakeupRegistration> getWakeup(String networkId, String agentId) async {
    final res = await _request(
      'GET',
      '/api/networks/$networkId/agents/$agentId/wakeups',
      management: true,
      expected: {200},
    );
    return WakeupRegistration.fromJson(_decodeMap(res));
  }

  /// `POST /api/networks/{id}/agents/{agentId}/wakeups` (owner/admin).
  Future<WakeupRegistration> registerWakeup(
    String networkId,
    String agentId, {
    required String url,
    String? secret,
    int? debounceSeconds,
  }) async {
    final res = await _request(
      'POST',
      '/api/networks/$networkId/agents/$agentId/wakeups',
      body: {
        'url': url,
        'secret': ?secret,
        'debounceSeconds': ?debounceSeconds,
      },
      management: true,
      expected: {201},
    );
    return WakeupRegistration.fromJson(_decodeMap(res));
  }

  /// `DELETE /api/networks/{id}/agents/{agentId}/wakeups` (owner/admin).
  Future<void> deleteWakeup(String networkId, String agentId) => _request(
    'DELETE',
    '/api/networks/$networkId/agents/$agentId/wakeups',
    management: true,
    expected: {204},
  ).then((_) {});

  /// `GET /api/networks/{id}/wakeups/log?cursor` (owner/admin).
  Future<WakeupLogPage> listWakeupLog(
    String networkId, {
    String? cursor,
  }) async {
    final res = await _request(
      'GET',
      '/api/networks/$networkId/wakeups/log',
      query: {'cursor': ?cursor},
      management: true,
      expected: {200},
    );
    final json = _decodeMap(res);
    final items = json['items'] is List
        ? (json['items']! as List)
              .whereType<Map>()
              .map((e) => WakeupDispatch.fromJson(e.cast<String, Object?>()))
              .toList()
        : <WakeupDispatch>[];
    final nextCursor = json['nextCursor'];
    return (items: items, nextCursor: nextCursor is String ? nextCursor : null);
  }

  // ------------------------------------------------------------------- dev

  /// `POST /api/dev/login` — dev-only mock auth; returns the JWT token.
  Future<String> devLogin({
    required String login,
    required String password,
  }) async {
    final res = await _request(
      'POST',
      '/api/dev/login',
      body: {'login': login, 'password': password},
      auth: false,
      expected: {200},
    );
    final token = _decodeMap(res)['token'];
    if (token is! String) {
      throw const FormatException('devLogin: response has no string "token"');
    }
    return token;
  }

  // ------------------------------------------------------------------ auth

  /// `GET /api/oauth-proxy/providers` — the OAuth providers this deploy
  /// has configured (issue #955 iteration 3). Anonymous. Tolerant parse:
  /// accepts a bare JSON list, `{providers: [...]}`, or
  /// `{enabledProviders: [...]}` (the `/api/auth/config` shape).
  Future<List<String>> oauthProviders() async {
    final res = await _request(
      'GET',
      '/api/oauth-proxy/providers',
      auth: false,
      authService: true,
      expected: {200},
    );
    final decoded = jsonDecode(res.body);
    List<String> names(Object? value) =>
        value is List ? value.whereType<String>().toList() : const [];
    if (decoded is List) return names(decoded);
    if (decoded is Map) {
      return names(decoded['providers'] ?? decoded['enabledProviders']);
    }
    throw FormatException(
      'oauthProviders: unexpected JSON (${decoded.runtimeType})',
      res.body,
    );
  }

  /// `POST /api/oauth-proxy/initiate` — starts the OAuth flow for
  /// [provider]; the returned [authUrl] is opened in the system browser,
  /// which redirects back to [redirectUri] with `?code&state`
  /// (desktop loopback per RFC 8252: `http://127.0.0.1:<port>/callback`
  /// is always allowlisted). Anonymous.
  Future<AuthUrlStateExpiresIn> oauthInitiate({
    required String provider,
    required Uri redirectUri,
    String clientType = 'desktop',
    String environment = 'prod',
  }) async {
    final res = await _request(
      'POST',
      '/api/oauth-proxy/initiate',
      body: {
        'provider': provider,
        'client_redirect_uri': redirectUri.toString(),
        'client_type': clientType,
        'environment': environment,
      },
      auth: false,
      authService: true,
      expected: {200},
    );
    final json = _decodeMap(res);
    final authUrl = json['auth_url'];
    final state = json['state'];
    if (authUrl is! String || state is! String) {
      throw FormatException(
        'oauthInitiate: "auth_url"/"state" are required strings',
        res.body,
      );
    }
    final expiresIn = json['expires_in'];
    return (
      authUrl: Uri.parse(authUrl),
      state: state,
      expiresIn: expiresIn is num ? expiresIn.toInt() : 0,
    );
  }

  /// `POST /api/oauth-proxy/exchange` — swaps the temporary callback
  /// [code] (+ the initiate [state]) for the real token set. Anonymous.
  ///
  /// Retries once on a transient socket-drop error (e.g. iOS NSURLSession
  /// `-1005` `NSURLErrorNetworkConnectionLost` when a pooled TLS connection
  /// went stale during the browser OAuth hop — the exchange body never
  /// reached the server, so one retry on a fresh connection is safe).
  Future<TokenBundle> oauthExchange({
    required String code,
    required String state,
    DateTime? now,
  }) async {
    final res = await _postOAuthExchangeWithRetry(code: code, state: state);
    return TokenBundle.fromJson(_decodeMap(res), now: now);
  }

  Future<http.Response> _postOAuthExchangeWithRetry({
    required String code,
    required String state,
  }) async {
    Future<http.Response> sendOnce() => _request(
      'POST',
      '/api/oauth-proxy/exchange',
      body: {'code': code, 'state': state},
      auth: false,
      authService: true,
      expected: {200},
    );
    try {
      return await sendOnce();
    } on http.ClientException catch (e) {
      if (!_isRetryableConnectionLoss(e)) rethrow;
      AppLog.i(
        'fa_network',
        'POST /api/oauth-proxy/exchange connection lost ($e) — retrying once',
      );
      return await sendOnce();
    }
  }

  static bool _isRetryableConnectionLoss(http.ClientException error) {
    final msg = error.message.toLowerCase();
    return msg.contains('code=-1005') ||
        msg.contains('network connection was lost') ||
        msg.contains('connection closed before full header');
  }

  /// `POST /api/auth/refresh` — trades [refreshToken] for a fresh token
  /// set. Anonymous (the refresh token IS the credential).
  Future<TokenBundle> refreshTokens(
    String refreshToken, {
    DateTime? now,
  }) async {
    final res = await _request(
      'POST',
      '/api/auth/refresh',
      body: {'refreshToken': refreshToken},
      auth: false,
      authService: true,
      expected: {200},
    );
    return TokenBundle.fromJson(_decodeMap(res), now: now);
  }

  /// `GET /api/auth/user` with an explicit Bearer [accessToken] (the
  /// freshly exchanged token — the client's stored tokens are NOT sent).
  Future<AuthProfile> authUser(String accessToken) async {
    final res = await _request(
      'GET',
      '/api/auth/user',
      auth: false,
      authService: true,
      headers: {'authorization': 'Bearer $accessToken'},
      expected: {200},
    );
    return AuthProfile.fromJson(_decodeMap(res));
  }

  // -------------------------------------------------------------- internal

  Uri _uri(String path, Map<String, String>? query, {Uri? base}) {
    final baseStr = (base ?? baseUrl).toString().replaceAll(RegExp(r'/+$'), '');
    final rel = path.startsWith('/') ? path : '/$path';
    final uri = Uri.parse('$baseStr$rel');
    return query == null || query.isEmpty
        ? uri
        : uri.replace(queryParameters: query);
  }

  /// Management routes accept ONLY an ai-native JWT (a session token can
  /// never manage — sending one just produces a confusing `invalid
  /// token`); member routes accept a session token first, then a JWT.
  String? _token({required bool management}) =>
      management ? _jwt : (_session ?? _jwt);

  Future<http.Response> _request(
    String method,
    String path, {
    Map<String, Object?>? body,
    Map<String, String>? query,
    bool management = false,
    bool auth = true,
    Map<String, String>? headers,

    /// Route to the ai-native auth service ([authBaseUrl]) instead of the
    /// fa_network relay — `/api/auth/*` and `/api/oauth-proxy/*` live there.
    bool authService = false,
    required Set<int> expected,
  }) async {
    final uri = _uri(path, query, base: authService ? authBaseUrl : null);
    final request = _buildFaRequest(
      method: method,
      uri: uri,
      requestHeaders: _faHeaders(auth, management, headers),
      encodedBody: body == null ? null : jsonEncode(body),
    );
    final streamed = await _http.send(request);
    final response = await http.Response.fromStream(streamed);
    if (!expected.contains(response.statusCode)) {
      final error = _errorFor(response);
      AppLog.i(
        'fa_network',
        '$method $path → ${response.statusCode} ${error.code} '
            '(bearer=${_sentTokenClass(auth: auth, management: management)}): '
            '${error.message}',
      );
      throw error;
    }
    return response;
  }

  /// JSON content/accept headers plus the bearer when [auth] is on and
  /// a matching token exists.
  Map<String, String> _faHeaders(
    bool auth,
    bool management,
    Map<String, String>? headers,
  ) {
    final requestHeaders = <String, String>{
      'content-type': 'application/json',
      'accept': 'application/json',
      ...?headers,
    };
    if (auth) {
      final token = _token(management: management);
      if (token != null) requestHeaders['authorization'] = 'Bearer $token';
    }
    return requestHeaders;
  }

  /// The outgoing request with its optional JSON body.
  http.Request _buildFaRequest({
    required String method,
    required Uri uri,
    required Map<String, String> requestHeaders,
    required String? encodedBody,
  }) {
    final request = http.Request(method, uri)..headers.addAll(requestHeaders);
    if (encodedBody != null) request.body = encodedBody;
    return request;
  }

  /// Diagnostics without secrets: which token CLASS rode the request
  /// (jwt/session/none — or `off`, when auth is disabled), never its
  /// value.
  String _sentTokenClass({required bool auth, required bool management}) {
    if (!auth) return 'off';
    if (_token(management: management) == null) return 'none';
    return _sentTokenClassName(management: management);
  }

  /// The token CLASS a management/member route just sent (see
  /// [_sentTokenClass]) — which of the two stores won the pick.
  String _sentTokenClassName({required bool management}) => management
      ? (_jwt != null ? 'jwt' : 'session')
      : (_session != null ? 'session' : 'jwt');

  FaNetworkException _errorFor(http.Response response) {
    final retryAfter = int.tryParse(response.headers['retry-after'] ?? '');
    var code = response.statusCode >= 500
        ? 'http_5xx'
        : 'http_${response.statusCode}';
    var message = response.body;
    try {
      final decoded = jsonDecode(response.body);
      if (decoded is Map && decoded['error'] is Map) {
        final error = (decoded['error'] as Map).cast<String, Object?>();
        final c = error['code'];
        final m = error['message'];
        if (c is String) code = c;
        if (m is String) message = m;
      }
    } on FormatException {
      // Body is not JSON — keep the http_* fallback code.
    }
    return FaNetworkException(
      statusCode: response.statusCode,
      code: code,
      message: message,
      retryAfterSeconds: retryAfter,
    );
  }

  Map<String, Object?> _decodeMap(http.Response response) {
    final decoded = jsonDecode(response.body);
    if (decoded is! Map) {
      throw FormatException(
        'expected a JSON object, got ${decoded.runtimeType}',
        response.body,
      );
    }
    return decoded.cast<String, Object?>();
  }

  List<T> _decodeList<T>(
    http.Response response,
    T Function(Map<String, Object?>) parse,
  ) {
    final decoded = jsonDecode(response.body);
    if (decoded is! List) {
      throw FormatException(
        'expected a JSON array, got ${decoded.runtimeType}',
        response.body,
      );
    }
    return decoded
        .whereType<Map>()
        .map((e) => parse(e.cast<String, Object?>()))
        .toList();
  }
}
