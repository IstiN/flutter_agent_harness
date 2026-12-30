// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

export 'package:fa/services/home_service_stub.dart'
    if (dart.library.io) 'package:fa/services/home_service_io.dart';

/// One readable/writable HomeKit characteristic. [type] is the raw HomeKit
/// characteristic type string (e.g. `powerState`, `brightness`); [value] is
/// the last read value (bool/num/String) when it was read.
typedef HomeCharacteristic = ({
  String type,
  Object? value,
  bool readable,
  bool writable,
});

/// One HomeKit service of an accessory with its characteristics. [index] is
/// the position in the accessory's service payload — the preferred service
/// selector (see [resolveHomeService]); payloads from older native builds
/// without an explicit index get the array position.
typedef HomeServiceInfo = ({
  int index,
  String type,
  String name,
  List<HomeCharacteristic> characteristics,
});

/// One HomeKit accessory. [category] is one of `lightbulb`, `switch`,
/// `outlet`, `thermostat`, or the raw HomeKit category type for anything
/// else. The flat state fields are present only when the accessory exposed
/// exactly one unambiguous matching characteristic (single-service/legacy
/// accessories): [isOn] (power state), [brightness] (0–100),
/// [targetTemperature] (°C). Multi-service accessories (two-gang switches,
/// TV + inputs) expose state per service — see [homeServiceState] and
/// [resolveHomeService]. [services] is the ordered service/characteristic
/// breakdown (values read for reachable accessories).
final class HomeAccessory {
  const HomeAccessory({
    required this.id,
    required this.name,
    required this.room,
    required this.homeName,
    required this.category,
    required this.reachable,
    required this.isOn,
    required this.brightness,
    required this.targetTemperature,
    required this.services,
  });

  final String id;
  final String name;
  final String room;
  final String homeName;
  final String category;
  final bool reachable;
  final bool? isOn;
  final int? brightness;
  final double? targetTemperature;
  final List<HomeServiceInfo> services;
}

// ── HomeKit type constants ────────────────────────────────────────────────
// The Apple HomeKit framework reports the SHORT form (`0008C-000-100-800-…`)
// while the HAP spec uses the LONG form (`0000008C-0000-1000-8000-…`); all
// matching goes through [homeSameUuid], which compares the base chunk, so
// either spelling resolves.

/// `On` / `PowerState` — the switch/outlet/light power characteristic.
const hkOn = '00025-000-100-800-0026BB765291';

/// `Brightness` (0–100) — lights.
const hkBrightness = '0008-000-100-800-0026BB765291';

/// `Hue` (0–360) — lights.
const hkHue = '00013-000-100-800-0026BB765291';

/// `Saturation` (0–100) — lights.
const hkSaturation = '0002F-000-100-800-0026BB765291';

/// `ColorTemperature` — lights.
const hkColorTemperature = '000CE-000-100-800-0026BB765291';

/// `TargetPosition` (0–100) — curtains/shutters/windows.
const hkTargetPosition = '0007C-000-100-800-0026BB765291';

/// `CurrentPosition` (0–100) — curtains/shutters/windows.
const hkCurrentPosition = '0006D-000-100-800-0026BB765291';

/// `PositionState` — curtains/shutters/windows (0 = closing, 1 = opening,
/// 2 = stopped).
const hkPositionState = '00072-000-100-800-0026BB765291';

/// `ObstructionDetected` — curtains/shutters/windows.
const hkObstructionDetected = '00024-000-100-800-0026BB765291';

/// `Active` — televisions (and fans/faucets): the TV power characteristic
/// (a `Television` service has no `On`).
const hkActive = '000B0-000-100-800-0026BB765291';

/// `ActiveIdentifier` — the selected input of a `Television` service; the
/// value matches an `InputSource` service's `Identifier`.
const hkActiveIdentifier = '000E7-000-100-800-0026BB765291';

/// `Identifier` — the numeric identifier an `InputSource` service carries.
const hkIdentifier = '000E6-000-100-800-0026BB765291';

/// `TargetTemperature` (°C) — thermostats.
const hkTargetTemperature = '00035-000-100-800-0026BB765291';

/// `Switch` service.
const hkSwitchService = '00049-000-100-800-0026BB765291';

/// `Outlet` service.
const hkOutletService = '00047-000-100-800-0026BB765291';

/// `Lightbulb` service.
const hkLightbulbService = '00043-000-100-800-0026BB765291';

/// `Thermostat` service.
const hkThermostatService = '0004A-000-100-800-0026BB765291';

/// `WindowCovering` service — curtains/shutters.
const hkWindowCoveringService = '0008C-000-100-800-0026BB765291';

/// `Window` service — the sibling position service of a curtain.
const hkWindowService = '0008B-000-100-800-0026BB765291';

/// `Television` service.
const hkTelevisionService = '000D8-000-100-800-0026BB765291';

/// `InputSource` service — one TV input (not independently controllable:
/// selection writes the `Television` service's `ActiveIdentifier`).
const hkInputSourceService = '000D9-000-100-800-0026BB765291';

/// `AccessoryInformation` service — metadata, never an endpoint.
const hkAccessoryInformationService = '0003E-000-100-800-0026BB765291';

// ── UUID matching ─────────────────────────────────────────────────────────

/// The lowercase base chunk of a HomeKit type UUID (`0008C-000-100-800-…`
/// → `0008c`) — the part that is identical across the Apple short and HAP
/// long spellings.
String homeUuidBase(String uuid) => uuid.split('-').first.toLowerCase();

/// Whether two HomeKit type strings denote the same UUID. Matches across
/// the Apple short (`0008C-000-100-800-…`) and HAP long
/// (`0000008C-0000-1000-8000-…`) forms; widget/agent callers send either.
bool homeSameUuid(String a, String b) {
  if (a.length == b.length) return a.toLowerCase() == b.toLowerCase();
  return _uuidKey(a) == _uuidKey(b);
}

/// The comparison key of a UUID: the base chunk without leading zeros.
String _uuidKey(String uuid) {
  final base = homeUuidBase(uuid).replaceFirst(RegExp(r'^0+'), '');
  return base.isEmpty ? '0' : base;
}

/// Friendly aliases the JS bridge contract (and legacy callers) use for
/// characteristic types (`jsr.fa.home.write({type: 'powerState'})`).
const _characteristicAliases = <String, String>{
  'powerstate': hkOn,
  'on': hkOn,
  'brightness': hkBrightness,
  'hue': hkHue,
  'saturation': hkSaturation,
  'colortemperature': hkColorTemperature,
  'targetposition': hkTargetPosition,
  'position': hkTargetPosition,
  'currentposition': hkCurrentPosition,
  'positionstate': hkPositionState,
  'obstructiondetected': hkObstructionDetected,
  'active': hkActive,
  'activeidentifier': hkActiveIdentifier,
  'input': hkActiveIdentifier,
  'identifier': hkIdentifier,
  'targettemperature': hkTargetTemperature,
  'temperature': hkTargetTemperature,
};

/// Whether [requested] addresses the characteristic [actual]: exact/short/
/// long UUID equality (see [homeSameUuid]) plus the friendly alias names
/// (`powerState`, `brightness`, …).
bool homeSameType(String requested, String actual) {
  if (homeSameUuid(requested, actual)) return true;
  final left = _characteristicAliases[requested.toLowerCase()] ?? requested;
  final right = _characteristicAliases[actual.toLowerCase()] ?? actual;
  return homeSameUuid(left, right);
}

bool _hasCharacteristic(HomeServiceInfo service, String type) => service
    .characteristics
    .any((characteristic) => homeSameType(type, characteristic.type));

Object? _characteristicValue(HomeServiceInfo service, String type) {
  for (final characteristic in service.characteristics) {
    if (homeSameType(type, characteristic.type)) return characteristic.value;
  }
  return null;
}

// ── Endpoint model ────────────────────────────────────────────────────────

/// Per-service endpoint state derived from the service's characteristics
/// (see [homeServiceState]). Every field is null when the service does not
/// carry (or has not read) that characteristic.
class HomeServiceState {
  final bool? power;
  final int? brightness;
  final double? hue;
  final double? saturation;
  final double? colorTemperature;
  final double? currentPosition;
  final double? targetPosition;
  final bool? obstructionDetected;
  final bool? active;
  final int? activeIdentifier;
  final int? identifier;

  const HomeServiceState({
    this.power,
    this.brightness,
    this.hue,
    this.saturation,
    this.colorTemperature,
    this.currentPosition,
    this.targetPosition,
    this.obstructionDetected,
    this.active,
    this.activeIdentifier,
    this.identifier,
  });
}

/// Derives the endpoint state of [service] from its characteristics.
HomeServiceState homeServiceState(HomeServiceInfo service) {
  final on = _characteristicValue(service, hkOn);
  final obstruction = _characteristicValue(service, hkObstructionDetected);
  return HomeServiceState(
    power: on is bool ? on : null,
    brightness: (_characteristicValue(service, hkBrightness) as num?)?.toInt(),
    hue: (_characteristicValue(service, hkHue) as num?)?.toDouble(),
    saturation: (_characteristicValue(service, hkSaturation) as num?)
        ?.toDouble(),
    colorTemperature:
        (_characteristicValue(service, hkColorTemperature) as num?)?.toDouble(),
    currentPosition: (_characteristicValue(service, hkCurrentPosition) as num?)
        ?.toDouble(),
    targetPosition: (_characteristicValue(service, hkTargetPosition) as num?)
        ?.toDouble(),
    obstructionDetected: obstruction is bool ? obstruction : null,
    active: _characteristicValue(service, hkActive) is bool
        ? _characteristicValue(service, hkActive) as bool
        : null,
    activeIdentifier:
        (_characteristicValue(service, hkActiveIdentifier) as num?)?.toInt(),
    identifier: (_characteristicValue(service, hkIdentifier) as num?)?.toInt(),
  );
}

/// One service as a bridge-friendly state map (omits null fields).
Map<String, Object?> homeServiceStateMap(HomeServiceInfo service) {
  final state = homeServiceState(service);
  return {
    if (state.power != null) 'power': state.power,
    if (state.brightness != null) 'brightness': state.brightness,
    if (state.hue != null) 'hue': state.hue,
    if (state.saturation != null) 'saturation': state.saturation,
    if (state.colorTemperature != null)
      'colorTemperature': state.colorTemperature,
    if (state.currentPosition != null) 'currentPosition': state.currentPosition,
    if (state.targetPosition != null) 'targetPosition': state.targetPosition,
    if (state.obstructionDetected != null)
      'obstructionDetected': state.obstructionDetected,
    if (state.active != null) 'active': state.active,
    if (state.activeIdentifier != null)
      'activeIdentifier': state.activeIdentifier,
    if (state.identifier != null) 'identifier': state.identifier,
  };
}

/// The stable endpoint kind of [service]: `switch`, `outlet`, `light`,
/// `curtain`, `television`, `input`, `thermostat`, or the UUID base chunk
/// for anything else.
String homeServiceKind(HomeServiceInfo service) {
  if (homeSameUuid(service.type, hkSwitchService)) return 'switch';
  if (homeSameUuid(service.type, hkOutletService)) return 'outlet';
  if (homeSameUuid(service.type, hkLightbulbService)) return 'light';
  if (homeSameUuid(service.type, hkWindowCoveringService) ||
      homeSameUuid(service.type, hkWindowService)) {
    return 'curtain';
  }
  if (homeSameUuid(service.type, hkTelevisionService)) return 'television';
  if (homeSameUuid(service.type, hkInputSourceService)) return 'input';
  if (homeSameUuid(service.type, hkThermostatService)) return 'thermostat';
  return homeUuidBase(service.type);
}

/// The characteristic types that make a service a controllable endpoint.
const _controllableCharacteristicTypes = [
  hkOn,
  hkActive,
  hkBrightness,
  hkHue,
  hkSaturation,
  hkColorTemperature,
  hkTargetPosition,
  hkTargetTemperature,
];

/// Whether [service] carries a controllable characteristic (endpoint lists
/// include only such services; `AccessoryInformation` and `InputSource`
/// metadata services are never endpoints).
bool homeIsControllable(HomeServiceInfo service) {
  if (homeSameUuid(service.type, hkInputSourceService) ||
      homeSameUuid(service.type, hkAccessoryInformationService)) {
    return false;
  }
  return service.characteristics.any(
    (characteristic) => _controllableCharacteristicTypes.any(
      (type) => homeSameUuid(characteristic.type, type),
    ),
  );
}

/// A short human label for a characteristic type (`on`, `brightness`, …).
String homeCharacteristicLabel(String type) {
  final labels = {
    hkOn: 'on/off',
    hkActive: 'on/off',
    hkBrightness: 'brightness',
    hkHue: 'hue',
    hkSaturation: 'saturation',
    hkColorTemperature: 'colorTemperature',
    hkTargetPosition: 'position',
    hkTargetTemperature: 'temperature',
    hkActiveIdentifier: 'input',
    hkCurrentPosition: 'position',
    hkIdentifier: 'identifier',
  };
  for (final entry in labels.entries) {
    if (homeSameUuid(entry.key, type)) return entry.value;
  }
  return homeUuidBase(type);
}

// ── Service resolution ────────────────────────────────────────────────────

/// The result of endpoint resolution: [service] when exactly one endpoint
/// matched, or [error] (user-facing English text listing the endpoints)
/// when the selector matched none (`not found`) or several (`ambiguous`),
/// or the selected service lacks the characteristic (`unsupported`).
typedef HomeServiceResolution = ({HomeServiceInfo? service, String? error});

/// Resolves which service of [accessory] an endpoint call targets: the
/// service must carry at least one of [characteristicTypes] (the first
/// listed type wins when a service carries several — the preference order).
///
/// Selector (all parts optional, combined with AND): [serviceIndex] is the
/// preferred exact position, [serviceName]/[serviceType] the stable
/// spellings. Without a selector exactly one service must carry the
/// characteristic (legacy single-service calls) — several matchers answer
/// an `ambiguous` error listing every endpoint; **never** a first-match.
HomeServiceResolution resolveHomeService(
  HomeAccessory accessory, {
  required List<String> characteristicTypes,
  int? serviceIndex,
  String? serviceName,
  String? serviceType,
}) {
  final label = homeCharacteristicLabel(characteristicTypes.first);
  final withCharacteristic = accessory.services
      .where(
        (service) => characteristicTypes.any(
          (type) => _hasCharacteristic(service, type),
        ),
      )
      .toList();
  final hasSelector =
      serviceIndex != null ||
      (serviceName != null && serviceName.isNotEmpty) ||
      (serviceType != null && serviceType.isNotEmpty);
  if (!hasSelector) {
    if (withCharacteristic.isEmpty) {
      return (
        service: null,
        error: 'characteristic "$label" not found on ${accessory.name}',
      );
    }
    if (withCharacteristic.length == 1) {
      return (service: withCharacteristic.single, error: null);
    }
    return (
      service: null,
      error: homeAmbiguousEndpointsError(accessory, withCharacteristic, label),
    );
  }
  final selected = accessory.services
      .where(
        (service) => _matchesSelector(
          service,
          serviceIndex: serviceIndex,
          serviceName: serviceName,
          serviceType: serviceType,
        ),
      )
      .toList();
  if (selected.isEmpty) {
    return (
      service: null,
      error:
          'service not found on ${accessory.name} '
          '(serviceIndex: $serviceIndex, serviceName: $serviceName, '
          'serviceType: $serviceType)',
    );
  }
  final usable = selected
      .where(
        (service) => characteristicTypes.any(
          (type) => _hasCharacteristic(service, type),
        ),
      )
      .toList();
  if (usable.isEmpty) {
    final service = selected.first;
    return (
      service: null,
      error:
          'service "${service.name}" (idx ${service.index}) has no '
          '"$label" characteristic',
    );
  }
  if (usable.length == 1) {
    return (service: usable.single, error: null);
  }
  return (
    service: null,
    error: homeAmbiguousEndpointsError(accessory, usable, label),
  );
}

bool _matchesSelector(
  HomeServiceInfo service, {
  int? serviceIndex,
  String? serviceName,
  String? serviceType,
}) => homeMatchesServiceSelector(
  service,
  serviceIndex: serviceIndex,
  serviceName: serviceName,
  serviceType: serviceType,
);

/// Whether [service] satisfies the endpoint selector (all parts optional,
/// combined with AND): exact index, exact name (case-insensitive), type
/// UUID in either spelling (see [homeSameUuid]).
bool homeMatchesServiceSelector(
  HomeServiceInfo service, {
  int? serviceIndex,
  String? serviceName,
  String? serviceType,
}) {
  if (serviceIndex != null && service.index != serviceIndex) return false;
  if (serviceName != null &&
      serviceName.isNotEmpty &&
      service.name.toLowerCase() != serviceName.toLowerCase()) {
    return false;
  }
  if (serviceType != null &&
      serviceType.isNotEmpty &&
      !homeSameUuid(service.type, serviceType)) {
    return false;
  }
  return true;
}

/// The ambiguity error text: lists every candidate endpoint with its
/// selector identity (serviceIndex + serviceName + serviceType kind), so
/// the caller can retry with an exact selector. Shared by
/// [resolveHomeService] and the agent tools — never a first-match write.
String homeAmbiguousEndpointsError(
  HomeAccessory accessory,
  List<HomeServiceInfo> endpoints,
  String label,
) {
  final lines = [
    '${accessory.name} has ${endpoints.length} endpoints with "$label" — '
        'pass serviceIndex (or serviceName/serviceType):',
    for (final service in endpoints)
      '- idx ${service.index}: ${service.name.isEmpty ? '(unnamed)' : service.name} '
          '(${homeServiceKind(service)})',
  ];
  return lines.join('\n');
}

// ── Payload parsing ───────────────────────────────────────────────────────

/// Parses one accessory map from the `fah/home` payload (also the bridge
/// `list`/`read` shape). Services without an explicit `index` (legacy
/// payloads) get the array position.
HomeAccessory parseHomeAccessoryMap(Map<dynamic, dynamic> map) {
  final services = <HomeServiceInfo>[];
  var position = 0;
  for (final service in map['services'] as List? ?? const []) {
    if (service is Map) services.add(_parseService(service, position++));
  }
  return HomeAccessory(
    id: map['id']?.toString() ?? '',
    name: map['name']?.toString() ?? '(unnamed)',
    room: map['room']?.toString() ?? '',
    homeName: map['homeName']?.toString() ?? '',
    category: map['category']?.toString() ?? '',
    reachable: map['reachable'] == true,
    isOn: map['isOn'] as bool?,
    brightness: (map['brightness'] as num?)?.round(),
    targetTemperature: (map['targetTemperature'] as num?)?.toDouble(),
    services: services,
  );
}

HomeServiceInfo _parseService(Map<dynamic, dynamic> map, int fallbackIndex) {
  return (
    index: (map['index'] as num?)?.toInt() ?? fallbackIndex,
    type: map['type']?.toString() ?? '',
    name: map['name']?.toString() ?? '',
    characteristics: [
      for (final characteristic in map['characteristics'] as List? ?? const [])
        if (characteristic is Map)
          (
            type: characteristic['type']?.toString() ?? '',
            value: characteristic['value'] as Object?,
            readable: characteristic['readable'] == true,
            writable: characteristic['writable'] == true,
          ),
    ],
  );
}

// ── Shared contracts (homes, rooms, scenes) ──────────────────────────────

/// One HomeKit home.
typedef HomeInfo = ({
  String id,
  String name,
  bool primary,
  int roomCount,
  int accessoryCount,
});

/// One room in a HomeKit home.
typedef HomeRoom = ({
  String id,
  String name,
  String homeName,
  int accessoryCount,
});

/// One HomeKit action set (scene).
typedef HomeScene = ({
  String id,
  String name,
  String homeName,
  int actionCount,
  bool executing,
});

/// Access to the user's smart home (HomeKit on iOS — there is no HomeKit
/// framework on macOS, and no equivalent on the other platforms).
///
/// Use [createHomeService] (conditionally imported above) to obtain the
/// platform implementation: the `fah/home` method channel on IO platforms,
/// a never-available stub on web. Tests inject fakes.
abstract interface class HomeApi {
  /// Whether this platform can control the home at all.
  Future<bool> get isAvailable;

  /// Asks the OS for home-data access (prompts once, then returns the
  /// stored decision). True when accessories may be listed and controlled.
  Future<bool> requestAccess();

  /// Every home the user has; empty when access is denied.
  Future<List<HomeInfo>> listHomes();

  /// Every room (optionally limited to the home with [homeId]); empty when
  /// access is denied.
  Future<List<HomeRoom>> listRooms({String? homeId});

  /// Every accessory across all homes and rooms (optionally limited to
  /// [homeId] / [roomId]); empty when access is denied.
  Future<List<HomeAccessory>> listAccessories({String? homeId, String? roomId});

  /// Re-reads every readable characteristic of the accessory with [id] and
  /// returns it with fresh values.
  Future<HomeAccessory> readAccessory({required String id});

  /// Writes [value] (bool/num/String) to ANY writable characteristic of the
  /// accessory with [id], addressed by its HomeKit [type] string.
  ///
  /// Bridge sub-devices can share one [id] (duplicate `uniqueIdentifier`s);
  /// [name]/[room] disambiguate the write target then (see the native
  /// routing note on [setPower]). Multi-service accessories are addressed
  /// per endpoint with [serviceIndex]/[serviceName]/[serviceType] — without
  /// a selector exactly one service may carry [type], otherwise the native
  /// side answers an explicit ambiguous error (never a first-match write).
  Future<void> writeCharacteristic({
    required String id,
    required String type,
    required Object value,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  });

  /// Every action set (scene), optionally limited to [homeId].
  Future<List<HomeScene>> listScenes({String? homeId});

  /// Executes the action set (scene) with [id].
  Future<void> executeScene({required String id});

  /// Switches the accessory with [id] on or off.
  ///
  /// Bridge sub-devices (Aqara/Mi) can report the SAME [id] for many
  /// accessories; when [name]/[room] are given the native side narrows the
  /// id matches by them (and falls back to a name+room match when the id
  /// matches nothing), so the write lands on the accessory the caller
  /// actually resolved. Callers that listed the accessory first should
  /// always pass them.
  ///
  /// Multi-service accessories (two-gang switches) are addressed per
  /// endpoint with [serviceIndex]/[serviceName]/[serviceType]; a `Television`
  /// service (no `On`) is powered via its `Active` characteristic. Without
  /// a selector exactly one service may carry a power characteristic —
  /// otherwise the write fails with an explicit ambiguous error listing the
  /// endpoints.
  Future<void> setPower({
    required String id,
    required bool on,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  });

  /// Sets the brightness (0–100) of the accessory with [id]; [name]/[room]
  /// disambiguate duplicate bridge ids (see [setPower]); the service
  /// selector addresses one endpoint of a multi-service accessory.
  Future<void> setBrightness({
    required String id,
    required int value,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  });

  /// Sets the target temperature (°C) of the accessory with [id];
  /// [name]/[room] disambiguate duplicate bridge ids (see [setPower]); the
  /// service selector addresses one endpoint of a multi-service accessory.
  Future<void> setTargetTemperature({
    required String id,
    required double celsius,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  });
}

/// Validates a `brightness` argument (0–100, required) shared by the agent
/// tool and the JS bridge.
int homeBrightness(num? value) {
  if (value == null) throw StateError('brightness is required');
  final brightness = value.toInt();
  if (brightness < 0 || brightness > 100) {
    throw StateError('brightness must be between 0 and 100 (got $value)');
  }
  return brightness;
}

/// Validates a `temperature` argument (°C, 0–40, required) shared by the
/// agent tool and the JS bridge.
double homeTemperature(num? value) {
  if (value == null) throw StateError('temperature is required');
  final celsius = value.toDouble();
  if (celsius < 0 || celsius > 40) {
    throw StateError('temperature must be between 0 and 40 °C (got $value)');
  }
  return celsius;
}

/// Validates a curtain/shutter `position` argument (0–100, required).
double homePosition(num? value) {
  if (value == null) throw StateError('position is required');
  final position = value.toDouble();
  if (position < 0 || position > 100) {
    throw StateError('position must be between 0 and 100 (got $value)');
  }
  return position;
}

/// Validates a `hue` argument (0–360, required).
double homeHue(num? value) {
  if (value == null) throw StateError('hue is required');
  final hue = value.toDouble();
  if (hue < 0 || hue > 360) {
    throw StateError('hue must be between 0 and 360 (got $value)');
  }
  return hue;
}

/// Validates a `saturation` argument (0–100, required).
double homeSaturation(num? value) {
  if (value == null) throw StateError('saturation is required');
  final saturation = value.toDouble();
  if (saturation < 0 || saturation > 100) {
    throw StateError('saturation must be between 0 and 100 (got $value)');
  }
  return saturation;
}

/// The HomeKit color pair [homeColorHex] derives from a hex `#rrggbb`
/// value: [hue] in degrees 0–360, [saturation] in percent 0–100.
typedef HomeColor = ({double hue, double saturation});

/// Converts a `#rgb`/`#rrggbb` color to the HomeKit (hue, saturation) pair.
/// Throws a [StateError] on anything else.
HomeColor homeColorHex(Object? value) {
  final text = value?.toString().trim() ?? '';
  final match = RegExp(r'^#?([0-9a-fA-F]{3}|[0-9a-fA-F]{6})$').firstMatch(text);
  if (match == null) {
    throw StateError('color must be a #rrggbb hex value (got "$text")');
  }
  var hex = match.group(1)!;
  if (hex.length == 3) {
    hex = hex.split('').map((char) => '$char$char').join();
  }
  final red = int.parse(hex.substring(0, 2), radix: 16) / 255;
  final green = int.parse(hex.substring(2, 4), radix: 16) / 255;
  final blue = int.parse(hex.substring(4, 6), radix: 16) / 255;
  final max = [red, green, blue].reduce((a, b) => a > b ? a : b);
  final min = [red, green, blue].reduce((a, b) => a < b ? a : b);
  final delta = max - min;
  var hue = 0.0;
  if (delta > 0) {
    if (max == red) {
      hue = 60 * (((green - blue) / delta) % 6);
    } else if (max == green) {
      hue = 60 * (((blue - red) / delta) + 2);
    } else {
      hue = 60 * (((red - green) / delta) + 4);
    }
    if (hue < 0) hue += 360;
  }
  final saturation = max == 0 ? 0.0 : (delta / max) * 100;
  return (hue: hue, saturation: saturation);
}
