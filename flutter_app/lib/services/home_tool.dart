// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import 'package:fa/services/home_service.dart';

/// Name of the agent tool that lists the user's smart-home accessories.
const homeDevicesToolName = 'home_devices';

/// Names of the agent tools that control the user's smart-home accessories.
const homeTurnOnToolName = 'home_turn_on';
const homeTurnOffToolName = 'home_turn_off';
const homeSetToolName = 'home_set';

/// The shared availability gate: `null` when the home may be controlled,
/// otherwise the user-facing explanation (unsupported platform, or access
/// denied with where to enable it). Requests OS access on the first call.
Future<String?> _unavailable(HomeApi home) async {
  if (!await home.isAvailable) {
    return 'Home control is not supported on this platform (HomeKit is '
        'available on iOS only).';
  }
  // The OS shows its access prompt at most once; later calls return the
  // stored decision without prompting again.
  if (!await home.requestAccess()) {
    return 'Home access was denied. The user can enable it in Settings → '
        'Privacy & Security → HomeKit (iOS), then ask again.';
  }
  return null;
}

/// Creates the `home_devices` tool bound to [home].
///
/// Read-only: the tool lists homes, rooms, and accessories with their
/// current state and never writes. Multi-service accessories (two-gang
/// switches, TV + inputs) list every controllable endpoint with its
/// `serviceIndex`/`serviceName`, so endpoint writes can be addressed. When
/// the OS has not granted access yet the first call requests it (the
/// platform prompt appears once); a denial is reported with where to enable
/// it. The description/result texts are LLM-facing and stay literal English
/// (not UI copy).
AgentTool homeDevicesTool(HomeApi home) {
  return AgentTool(
    name: homeDevicesToolName,
    label: 'home_devices',
    // Listing accessories mutates nothing.
    tier: ApprovalTier.read,
    description:
        "List the user's smart-home accessories (read-only, iOS HomeKit). "
        'Use for questions like "which lights are on?" and before '
        'home_turn_on/home_turn_off/home_set. Returns rooms with their '
        'accessories and current state (on/off, brightness, target '
        'temperature, curtain position, TV inputs, light color). '
        'Multi-service accessories (e.g. a two-gang switch) list one line '
        'per endpoint with its serviceIndex — pass it as `serviceIndex` '
        '(or `serviceName`/`serviceType`) when controlling one.', // crap:ignore: tool-execute closure guard prologue twinned across the service tools (structural registration shape, not shared logic) — gh-1106.
    parameters: const {'type': 'object', 'properties': {}},
    execute: (arguments, cancelToken, onUpdate) async {
      final unavailable = await _unavailable(home);
      if (unavailable != null) return ToolExecutionResult.text(unavailable);
      final accessories = await home.listAccessories();
      return ToolExecutionResult.text(_render(accessories));
    },
  );
}

/// The `match`/`room`/`home` parameter schema the control tools share.
const _matchProperties = {
  'match': {
    'type': 'string',
    'description':
        'Which accessory: name text (case-insensitive) as listed by '
        'home_devices, or the full accessory UUID (required)',
  },
  'room': {
    'type': 'string',
    'description':
        'Room name text (case-insensitive) narrowing `match` when several '
        'accessories share the name',
  },
  'home': {
    'type': 'string',
    'description':
        'Home name text (case-insensitive) narrowing `match` when several '
        'accessories share the name',
  },
};

/// The service-endpoint selector schema (gh-2874): `serviceIndex` is the
/// canonical spelling (the index home_devices shows); name/type stay stable
/// across reorders.
const _serviceSelectorProperties = {
  'serviceIndex': {
    'type': 'integer',
    'description':
        'Which endpoint of a multi-service accessory (e.g. which key of a '
        'two-gang switch): the service index shown by home_devices '
        '(preferred selector)',
  },
  'serviceName': {
    'type': 'string',
    'description':
        'Which endpoint: the exact service name (e.g. "Left", "Right", '
        '"Television") — stable across reorders',
  },
  'serviceType': {
    'type': 'string',
    'description':
        'Which endpoint: the exact HomeKit service type UUID (e.g. '
        '"00049-000-100-800-0026BB765291" for a switch)',
  },
  'service': {
    'type': 'string',
    'description': 'Alias of serviceName (the exact service name)',
  },
};

/// Creates the `home_turn_on`/`home_turn_off` tools bound to [home].
///
/// Tier write: switching a device is a user-visible action, so the approval
/// gate applies — the tool confirms the resolved accessory in its result.
/// Multi-service accessories need an endpoint selector (`serviceIndex`,
/// canonical, or `serviceName`/`serviceType`/`service`); calling without
/// one answers an explicit ambiguity error listing every endpoint — never a
/// first-match write.
AgentTool homePowerTool(HomeApi home, {required bool turnOn}) {
  final name = turnOn ? homeTurnOnToolName : homeTurnOffToolName;
  return AgentTool(
    name: name,
    label: name,
    tier: ApprovalTier.write,
    description:
        'Turn ${turnOn ? 'on' : 'off'} a smart-home accessory (light, '
        'switch, outlet, TV — iOS HomeKit). First list with home_devices, '
        'then call this with `match` set to the accessory name or UUID; '
        'add `room`/`home` when several accessories share the name. '
        'Multi-service accessories (two-gang switches) need an endpoint '
        'selector: `serviceIndex` (preferred), `serviceName`, `serviceType` '
        'or `service`.',
    parameters: const {
      'type': 'object',
      'properties': {..._matchProperties, ..._serviceSelectorProperties},
      'required': ['match'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final unavailable = await _unavailable(home);
      if (unavailable != null) return ToolExecutionResult.text(unavailable);
      final selectorError = _selectorError(arguments);
      if (selectorError != null) {
        return ToolExecutionResult.text(selectorError);
      }
      final found = await _find(home, arguments);
      if (found.error != null) return ToolExecutionResult.text(found.error!);
      final accessory = found.accessory!;
      final target = _resolvePowerTarget(accessory, arguments);
      if (target.error != null) return ToolExecutionResult.text(target.error!);
      final endpoint = target.endpoint!;
      await home.setPower(
        id: accessory.id,
        on: turnOn,
        name: accessory.name,
        room: accessory.room,
        serviceIndex: endpoint.serviceIndex,
        serviceName: endpoint.serviceName,
        serviceType: endpoint.serviceType,
      );
      return ToolExecutionResult.text(
        'Turned ${turnOn ? 'on' : 'off'} ${_endpointName(accessory, endpoint)}.'
        '${_unreachableNote(accessory)}',
      );
    },
  );
}

/// Creates the `home_set` tool bound to [home]: brightness (lights), target
/// temperature (thermostats), curtain position, light color (hue +
/// saturation, or one `color` hex), TV power (`active`) and TV input.
///
/// Tier write for the same reason as the power tools. Validation: exactly
/// one control target per call — brightness and a color (hue+saturation or
/// `color`) are the one documented pairing; temperature / position /
/// active / input exclude every other target. Multi-service accessories
/// need an endpoint selector (see home_turn_on).
AgentTool homeSetTool(HomeApi home) {
  return AgentTool(
    name: homeSetToolName,
    label: homeSetToolName,
    tier: ApprovalTier.write,
    description:
        'Set a smart-home value (iOS HomeKit): `brightness` 0-100 of a '
        'light, `temperature` (°C) of a thermostat, `position` 0-100 of a '
        'curtain, light `color` "#rrggbb" or `hue` 0-360 + `saturation` '
        '0-100, TV `active` on/off, or TV `input` (an input name from '
        'home_devices or its identifier). First list with home_devices, '
        'then call with `match` (add `room`/`home` when names collide). '
        'Exactly one control target per call — the one allowed pairing is '
        'brightness together with a color. Multi-service accessories need '
        'an endpoint selector: `serviceIndex` (preferred), `serviceName`, '
        '`serviceType` or `service`.',
    parameters: const {
      'type': 'object',
      'properties': {
        ..._matchProperties,
        ..._serviceSelectorProperties,
        'brightness': {
          'type': 'integer',
          'description': 'Brightness 0-100 (lights only)',
        },
        'temperature': {
          'type': 'number',
          'description': 'Target temperature in °C (thermostats only)',
        },
        'position': {
          'type': 'integer',
          'description':
              'Curtain/shutter position 0-100 (0 closed, 100 open) — '
              'WindowCovering/Window services only',
        },
        'hue': {
          'type': 'number',
          'description':
              'Light hue 0-360 — must be paired with `saturation` (lights '
              'with a color characteristic only)',
        },
        'saturation': {
          'type': 'number',
          'description':
              'Light saturation 0-100 — must be paired with `hue` (lights '
              'with a color characteristic only)',
        },
        'color': {
          'type': 'string',
          'description':
              'Light color as "#rrggbb" hex — converted to hue+saturation '
              '(alternative to hue/saturation)',
        },
        'active': {
          'type': 'boolean',
          'description': 'TV power on/off (Television services)',
        },
        'input': {
          'type': ['string', 'integer'],
          'description':
              'TV input: the input name from home_devices (e.g. "HDMI 2") '
              'or its identifier number',
        },
      },
      'required': ['match'],
    },
    execute: (arguments, cancelToken, onUpdate) async {
      final unavailable = await _unavailable(home);
      if (unavailable != null) return ToolExecutionResult.text(unavailable);
      final validation = _validateTargets(arguments);
      if (validation != null) return ToolExecutionResult.text(validation);
      final selectorError = _selectorError(arguments);
      if (selectorError != null) {
        return ToolExecutionResult.text(selectorError);
      }
      final found = await _find(home, arguments);
      if (found.error != null) return ToolExecutionResult.text(found.error!);
      final accessory = found.accessory!;
      return ToolExecutionResult.text(
        await _applyTargets(home, accessory, arguments),
      );
    },
  );
}

// ── Endpoint selector parsing ─────────────────────────────────────────────

/// The parsed endpoint selector from tool arguments (`serviceIndex` is
/// canonical; `service` aliases `serviceName` — passing both with
/// different values is rejected upstream by [_selectorError], otherwise
/// `serviceName` wins).
typedef _Selector = ({
  int? serviceIndex,
  String? serviceName,
  String? serviceType,
});

_Selector _selector(Map<String, dynamic> arguments) {
  final rawIndex = arguments['serviceIndex'];
  int? serviceIndex;
  if (rawIndex is num) {
    serviceIndex = rawIndex.toInt();
  } else if (rawIndex is String && rawIndex.trim().isNotEmpty) {
    serviceIndex = int.tryParse(rawIndex.trim());
  }
  String? text(Object? value) {
    final rendered = value?.toString().trim() ?? '';
    return rendered.isEmpty ? null : rendered;
  }

  return (
    serviceIndex: serviceIndex,
    serviceName: text(arguments['serviceName']) ?? text(arguments['service']),
    serviceType: text(arguments['serviceType']),
  );
}

/// `null` when the selector arguments are well-formed, else the error text
/// (a non-integer `serviceIndex` is a caller bug — fail loudly, never
/// silently ignore).
String? _selectorError(Map<String, dynamic> arguments) {
  final rawIndex = arguments['serviceIndex'];
  if (rawIndex != null) {
    final integral =
        (rawIndex is num && rawIndex % 1 == 0) ||
        (rawIndex is String && int.tryParse(rawIndex.trim()) != null);
    if (!integral) {
      return 'Error: serviceIndex must be an integer (got "$rawIndex").';
    }
  }
  // `service` aliases `serviceName`; passing both with different values is
  // a caller bug — reject instead of silently preferring one of them.
  final serviceName = arguments['serviceName']?.toString().trim() ?? '';
  final alias = arguments['service']?.toString().trim() ?? '';
  if (serviceName.isNotEmpty && alias.isNotEmpty && serviceName != alias) {
    return 'Error: pass either serviceName or service, not both — '
        'they differ ("$serviceName" vs "$alias").';
  }
  return null;
}

bool _hasSelector(_Selector selector) =>
    selector.serviceIndex != null ||
    (selector.serviceName?.isNotEmpty ?? false) ||
    (selector.serviceType?.isNotEmpty ?? false);

// ── Endpoint resolution ───────────────────────────────────────────────────

/// One resolved write target inside an accessory: the service plus the
/// concrete characteristic that carries the control.
typedef _Endpoint = ({HomeServiceInfo service, String characteristicType});

/// The channel-bound selector fields derived from an endpoint.
typedef _EndpointTarget = ({
  int? serviceIndex,
  String? serviceName,
  String? serviceType,
});

/// The resolution answer: an [endpoint] target or an [error] text.
typedef _TargetResolution = ({_EndpointTarget? endpoint, String? error});

String _selectorArgs(_Selector selector) =>
    'serviceIndex: ${selector.serviceIndex}, '
    'serviceName: ${selector.serviceName}, '
    'serviceType: ${selector.serviceType}';

_EndpointTarget _targetOf(_Endpoint endpoint) => (
  serviceIndex: endpoint.service.index,
  serviceName: endpoint.service.name.isEmpty ? null : endpoint.service.name,
  serviceType: endpoint.service.type,
);

/// Resolves the one endpoint of [accessory] that carries one of [types]
/// (preference-ordered: the first type a service carries wins). Without a
/// selector exactly one service may carry any of the types — several
/// matchers answer the ambiguity error listing every endpoint; never a
/// first-match. [filter] restricts the candidate services (e.g. TV input
/// writes only target `Television` services).
_TargetResolution _resolveEndpoint(
  HomeAccessory accessory, {
  required List<String> types,
  required String label,
  required _Selector selector,
  bool Function(HomeServiceInfo service)? filter,
}) {
  final candidates = accessory.services
      .where((service) => filter == null || filter(service))
      .toList();
  return _hasSelector(selector)
      ? _resolveSelectedEndpoint(
          accessory,
          candidates: candidates,
          types: types,
          label: label,
          selector: selector,
        )
      : _resolveUnselectedEndpoint(
          accessory,
          candidates: candidates,
          types: types,
          label: label,
        );
}

/// The selector-guided path: the selector must match at least one
/// candidate service; the first selected service carrying one of [types]
/// wins, and a selection without the control answers a targeted error.
_TargetResolution _resolveSelectedEndpoint(
  HomeAccessory accessory, {
  required List<HomeServiceInfo> candidates,
  required List<String> types,
  required String label,
  required _Selector selector,
}) {
  final selected = candidates
      .where(
        (service) => homeMatchesServiceSelector(
          service,
          serviceIndex: selector.serviceIndex,
          serviceName: selector.serviceName,
          serviceType: selector.serviceType,
        ),
      )
      .toList();
  if (selected.isEmpty) {
    return (
      endpoint: null,
      error:
          'service not found on ${accessory.name} '
          '(${_selectorArgs(selector)})',
    );
  }
  final matches = <_Endpoint>[];
  for (final service in selected) {
    final endpoint = _firstEndpointOf([service], types);
    if (endpoint != null) matches.add(endpoint);
  }
  if (matches.isEmpty) {
    final service = selected.first;
    return (
      endpoint: null,
      error:
          'service "${service.name}" (idx ${service.index}) has no '
          '"$label" control',
    );
  }
  if (matches.length == 1) {
    return (endpoint: _targetOf(matches.single), error: null);
  }
  return (
    endpoint: null,
    error: homeAmbiguousEndpointsError(accessory, [
      for (final match in matches) match.service,
    ], label),
  );
}

/// The selector-less path: exactly one candidate service may carry one of
/// [types] — several matchers answer the ambiguity error listing every
/// endpoint (never a first-match), none answers "no control".
_TargetResolution _resolveUnselectedEndpoint(
  HomeAccessory accessory, {
  required List<HomeServiceInfo> candidates,
  required List<String> types,
  required String label,
}) {
  final matches = <_Endpoint>[];
  for (final service in candidates) {
    final endpoint = _firstEndpointOf([service], types);
    if (endpoint != null) matches.add(endpoint);
  }
  if (matches.isEmpty) {
    return (endpoint: null, error: '${accessory.name} has no $label control.');
  }
  if (matches.length == 1) {
    return (endpoint: _targetOf(matches.single), error: null);
  }
  return (
    endpoint: null,
    error: homeAmbiguousEndpointsError(accessory, [
      for (final match in matches) match.service,
    ], label),
  );
}

/// The first endpoint of [services] carrying one of [types]
/// (preference-ordered: the first type a service carries wins), `null`
/// when none does.
_Endpoint? _firstEndpointOf(
  Iterable<HomeServiceInfo> services,
  List<String> types,
) {
  for (final service in services) {
    for (final type in types) {
      if (service.characteristics.any(
        (characteristic) => homeSameType(type, characteristic.type),
      )) {
        return (service: service, characteristicType: type);
      }
    }
  }
  return null;
}

String _endpointName(HomeAccessory accessory, _EndpointTarget endpoint) {
  final service = endpoint.serviceName;
  return service == null
      ? '${accessory.name} (${accessory.room})'
      : '${accessory.name} / $service';
}

// ── Power tools ───────────────────────────────────────────────────────────

/// Resolves the power endpoint: `On`, falling back to `Active` (a
/// `Television` service has no `On`). Accessories without a service
/// breakdown (legacy payloads) keep the flat isOn path.
_TargetResolution _resolvePowerTarget(
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
) {
  final selector = _selector(arguments);
  if (accessory.services.isEmpty) {
    // Legacy payload without services: the flat state is the truth.
    if (accessory.isOn == null) {
      return (
        endpoint: null,
        error: '${accessory.name} has no on/off control.',
      );
    }
    return (
      endpoint: (serviceIndex: null, serviceName: null, serviceType: null),
      error: null,
    );
  }
  final resolution = _resolveEndpoint(
    accessory,
    types: const [hkOn, hkActive],
    label: 'on/off',
    selector: selector,
  );
  return (endpoint: resolution.endpoint, error: resolution.error);
}

// ── home_set validation + application ────────────────────────────────────

/// The validation contract: exactly one control target per call, the one
/// documented pairing being brightness together with a color (hue +
/// saturation, or `color`). `null` when the arguments are valid.
String? _validateTargets(Map<String, dynamic> arguments) {
  final flags = _targetFlags(arguments);
  return _missingTargetError(flags) ??
      _exclusiveTargetError(flags) ??
      _colorPairingError(flags);
}

/// The raw presence flags of the `home_set` control targets.
class _TargetFlags {
  final bool brightness;
  final bool temperature;
  final bool position;
  final bool active;
  final bool input;
  final bool hue;
  final bool saturation;
  final bool color;
  final bool colorGroup;

  const _TargetFlags({
    required this.brightness,
    required this.temperature,
    required this.position,
    required this.active,
    required this.input,
    required this.hue,
    required this.saturation,
    required this.color,
    required this.colorGroup,
  });
}

_TargetFlags _targetFlags(Map<String, dynamic> arguments) => _TargetFlags(
  brightness: arguments['brightness'] != null,
  temperature: arguments['temperature'] != null,
  position: arguments['position'] != null,
  active: arguments['active'] != null,
  input: arguments['input'] != null,
  hue: arguments['hue'] != null,
  saturation: arguments['saturation'] != null,
  color: arguments['color'] != null,
  colorGroup:
      arguments['hue'] != null ||
      arguments['saturation'] != null ||
      arguments['color'] != null,
);

/// Rule 1: at least one control target must be present.
String? _missingTargetError(_TargetFlags flags) =>
    [
      flags.brightness,
      flags.temperature,
      flags.position,
      flags.active,
      flags.input,
      flags.colorGroup,
    ].every((has) => !has)
    ? 'Error: exactly one control target is required — brightness, '
          'temperature, position, hue+saturation (or color), active, input.'
    : null;

/// Rule 2: the exclusive targets (temperature / position / active / input)
/// reject any second target — brightness may only pair with a color.
String? _exclusiveTargetError(_TargetFlags flags) {
  final exclusive = [
    flags.temperature,
    flags.position,
    flags.active,
    flags.input,
  ].where((has) => has).length;
  if (exclusive > 1 ||
      (exclusive == 1 && (flags.brightness || flags.colorGroup))) {
    return 'Error: exactly one control target per call — brightness may '
        'only pair with a color (hue+saturation or color).';
  }
  return null;
}

/// Rule 3: `color` excludes `hue`+`saturation`, and hue needs saturation.
String? _colorPairingError(_TargetFlags flags) {
  if (flags.color && (flags.hue || flags.saturation)) {
    return 'Error: pass `color` OR `hue`+`saturation`, not both.';
  }
  if (flags.hue != flags.saturation) {
    return 'Error: hue and saturation must be passed together (or a single '
        '`color` hex instead).';
  }
  return null;
}

/// Applies the validated targets to the accessory and returns the
/// confirmation text. Throws [StateError] on value/range problems (the
/// tool answers them as recoverable errors).
Future<String> _applyTargets(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
) async {
  final selector = _selector(arguments);
  final notes = <String>[];
  final error =
      await _applyBrightnessTarget(
        home,
        accessory,
        arguments,
        selector,
        notes,
      ) ??
      await _applyColorTarget(home, accessory, arguments, selector, notes) ??
      await _applyTemperatureTarget(
        home,
        accessory,
        arguments,
        selector,
        notes,
      ) ??
      await _applyPositionTarget(home, accessory, arguments, selector, notes) ??
      await _applyActiveTarget(home, accessory, arguments, selector, notes) ??
      await _applyInputTarget(home, accessory, arguments, notes);
  if (error != null) return error;
  return 'Set ${accessory.name} (${accessory.room}) to ${notes.join(', ')}.'
      '${_unreachableNote(accessory)}';
}

/// Applies the `brightness` target when present: the legacy flat write
/// (payload without services) or the resolved service-endpoint write.
/// Returns the error text, `null` on success (a note is appended).
Future<String?> _applyBrightnessTarget(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
  _Selector selector,
  List<String> notes,
) async {
  if (arguments['brightness'] == null) return null;
  final value = homeBrightness(arguments['brightness'] as num?);
  if (accessory.services.isEmpty) {
    // Legacy payload without services: write by accessory id/type, the
    // flat state is the capability check.
    if (accessory.brightness == null) {
      return 'Error: ${accessory.name} has no brightness control.';
    }
    await home.setBrightness(
      id: accessory.id,
      value: value,
      name: accessory.name,
      room: accessory.room,
    );
  } else {
    final resolution = _resolveEndpoint(
      accessory,
      types: const [hkBrightness],
      label: 'brightness',
      selector: selector,
    );
    if (resolution.error != null) {
      return 'Error: ${resolution.error}';
    }
    final endpoint = resolution.endpoint!;
    await home.setBrightness(
      id: accessory.id,
      value: value,
      name: accessory.name,
      room: accessory.room,
      serviceIndex: endpoint.serviceIndex,
      serviceName: endpoint.serviceName,
      serviceType: endpoint.serviceType,
    );
  }
  notes.add('$value% brightness');
  return null;
}

/// Applies the color target when present (`color` hex, or `hue` +
/// `saturation`): writes both characteristics through the resolved
/// service endpoint. Returns the error text, `null` on success.
Future<String?> _applyColorTarget(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
  _Selector selector,
  List<String> notes,
) async {
  final hasHue = arguments['hue'] != null;
  final hasSaturation = arguments['saturation'] != null;
  final hasColor = arguments['color'] != null;
  if (!hasHue && !hasSaturation && !hasColor) return null;
  final HomeColor color = hasColor
      ? homeColorHex(arguments['color'])
      : (
          hue: homeHue(arguments['hue'] as num?),
          saturation: homeSaturation(arguments['saturation'] as num?),
        );
  final hue = color.hue;
  final saturation = color.saturation;
  final resolution = _resolveEndpoint(
    accessory,
    types: const [hkHue, hkSaturation],
    label: 'hue',
    selector: selector,
  );
  if (resolution.error != null) {
    return 'Error: ${resolution.error}';
  }
  final endpoint = resolution.endpoint!;
  await home.writeCharacteristic(
    id: accessory.id,
    type: hkHue,
    value: hue,
    name: accessory.name,
    room: accessory.room,
    serviceIndex: endpoint.serviceIndex,
    serviceName: endpoint.serviceName,
    serviceType: endpoint.serviceType,
  );
  await home.writeCharacteristic(
    id: accessory.id,
    type: hkSaturation,
    value: saturation,
    name: accessory.name,
    room: accessory.room,
    serviceIndex: endpoint.serviceIndex,
    serviceName: endpoint.serviceName,
    serviceType: endpoint.serviceType,
  );
  notes.add('color hue ${_num(hue)}°, saturation ${_num(saturation)}%');
  return null;
}

/// Applies the `temperature` target when present: the legacy flat write
/// (payload without services) or the resolved service-endpoint write.
/// Returns the error text, `null` on success (a note is appended).
Future<String?> _applyTemperatureTarget(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
  _Selector selector,
  List<String> notes,
) async {
  if (arguments['temperature'] == null) return null;
  final celsius = homeTemperature(arguments['temperature'] as num?);
  if (accessory.services.isEmpty) {
    // Legacy payload without services: write by accessory id/type.
    if (accessory.targetTemperature == null) {
      return 'Error: ${accessory.name} has no target-temperature control.';
    }
    await home.setTargetTemperature(
      id: accessory.id,
      celsius: celsius,
      name: accessory.name,
      room: accessory.room,
    );
  } else {
    final resolution = _resolveEndpoint(
      accessory,
      types: const [hkTargetTemperature],
      label: 'temperature',
      selector: selector,
    );
    if (resolution.error != null) {
      return 'Error: ${resolution.error}';
    }
    final endpoint = resolution.endpoint!;
    await home.setTargetTemperature(
      id: accessory.id,
      celsius: celsius,
      name: accessory.name,
      room: accessory.room,
      serviceIndex: endpoint.serviceIndex,
      serviceName: endpoint.serviceName,
      serviceType: endpoint.serviceType,
    );
  }
  notes.add('${celsius.toStringAsFixed(1)}°C');
  return null;
}

/// Applies the `position` target when present: writes `TargetPosition`
/// through the resolved service endpoint. Returns the error text, `null`
/// on success (a note is appended).
Future<String?> _applyPositionTarget(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
  _Selector selector,
  List<String> notes,
) async {
  if (arguments['position'] == null) return null;
  final position = homePosition(arguments['position'] as num?);
  final resolution = _resolveEndpoint(
    accessory,
    types: const [hkTargetPosition],
    label: 'position',
    selector: selector,
  );
  if (resolution.error != null) {
    return 'Error: ${resolution.error}';
  }
  final endpoint = resolution.endpoint!;
  await home.writeCharacteristic(
    id: accessory.id,
    type: hkTargetPosition,
    value: position,
    name: accessory.name,
    room: accessory.room,
    serviceIndex: endpoint.serviceIndex,
    serviceName: endpoint.serviceName,
    serviceType: endpoint.serviceType,
  );
  notes.add('position ${_num(position)}%');
  return null;
}

/// Applies the `active` target when present: `setPower` through the
/// resolved service endpoint. Returns the error text, `null` on success
/// (a note is appended). Throws [StateError] on a non-boolean value.
Future<String?> _applyActiveTarget(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
  _Selector selector,
  List<String> notes,
) async {
  final active = arguments['active'];
  if (active == null) return null;
  if (active is! bool) {
    throw StateError('active must be true or false');
  }
  final resolution = _resolveEndpoint(
    accessory,
    types: const [hkActive],
    label: 'on/off',
    selector: selector,
  );
  if (resolution.error != null) {
    return 'Error: ${resolution.error}';
  }
  final endpoint = resolution.endpoint!;
  await home.setPower(
    id: accessory.id,
    on: active,
    name: accessory.name,
    room: accessory.room,
    serviceIndex: endpoint.serviceIndex,
    serviceName: endpoint.serviceName,
    serviceType: endpoint.serviceType,
  );
  notes.add('power ${active ? 'on' : 'off'}');
  return null;
}

/// Applies the `input` target when present: writes the resolved
/// identifier as `ActiveIdentifier` through the `Television` service.
/// Returns the error text, `null` on success (a note is appended).
Future<String?> _applyInputTarget(
  HomeApi home,
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
  List<String> notes,
) async {
  if (arguments['input'] == null) return null;
  final input = _resolveInputTarget(accessory, arguments);
  if (input.error != null) return 'Error: ${input.error}';
  await home.writeCharacteristic(
    id: accessory.id,
    type: hkActiveIdentifier,
    value: input.identifier!,
    name: accessory.name,
    room: accessory.room,
    serviceIndex: input.endpoint!.serviceIndex,
    serviceName: input.endpoint!.serviceName,
    serviceType: input.endpoint!.serviceType,
  );
  notes.add(input.name == null ? 'input ${input.identifier}' : input.name!);
  return null;
}

String _num(double value) => value == value.roundToDouble()
    ? value.round().toString()
    : value.toStringAsFixed(1);

/// The resolved TV input: the [identifier] to write as `ActiveIdentifier`
/// via the [endpoint] (the `Television` service), plus the input [name].
typedef _InputTarget = ({
  int? identifier,
  _EndpointTarget? endpoint,
  String? name,
  String? error,
});

/// Resolves the TV input target: the input identifier plus the
/// `Television` service that receives the `ActiveIdentifier` write.
_InputTarget _resolveInputTarget(
  HomeAccessory accessory,
  Map<String, dynamic> arguments,
) {
  final inputs = accessory.services
      .where((service) => homeServiceKind(service) == 'input')
      .toList();
  if (inputs.isEmpty) {
    return (
      identifier: null,
      endpoint: null,
      name: null,
      error: '${accessory.name} has no input sources.',
    );
  }
  final requested = arguments['input'];
  int? identifier;
  String? inputName;
  if (requested is num) {
    identifier = requested.toInt();
  } else {
    final name = requested?.toString().trim() ?? '';
    final matches = inputs
        .where((service) => service.name.toLowerCase() == name.toLowerCase())
        .toList();
    if (matches.isEmpty) {
      final available = inputs
          .map(
            (service) =>
                '${service.name.isEmpty ? 'input ${service.index}' : service.name} '
                '(${_inputIdentifier(service) ?? '?'})',
          )
          .join(', ');
      return (
        identifier: null,
        endpoint: null,
        name: null,
        error:
            'No input "$name" on ${accessory.name} — available inputs: '
            '$available.',
      );
    }
    if (matches.length > 1) {
      final listed = matches
          .map((service) => 'idx ${service.index}: ${service.name}')
          .join(', ');
      return (
        identifier: null,
        endpoint: null,
        name: null,
        error:
            'Several inputs match "$name" on ${accessory.name} — pass '
            'the input identifier instead ($listed).',
      );
    }
    identifier = _inputIdentifier(matches.single);
    inputName = matches.single.name.isEmpty ? null : matches.single.name;
    if (identifier == null) {
      return (
        identifier: null,
        endpoint: null,
        name: inputName,
        error:
            'Input "$inputName" on ${accessory.name} has no identifier — '
            'cannot select it.',
      );
    }
  }
  final tv = _resolveEndpoint(
    accessory,
    types: const [hkActiveIdentifier],
    label: 'input',
    selector: _selector(arguments),
    filter: (service) => homeServiceKind(service) == 'television',
  );
  if (tv.error != null) {
    return (
      identifier: identifier,
      endpoint: null,
      name: inputName,
      error: tv.error,
    );
  }
  return (
    identifier: identifier,
    endpoint: tv.endpoint,
    name: inputName,
    error: null,
  );
}

/// The `Identifier` characteristic value of an `InputSource` service.
int? _inputIdentifier(HomeServiceInfo service) {
  for (final characteristic in service.characteristics) {
    if (homeSameType(hkIdentifier, characteristic.type) &&
        characteristic.value is num) {
      return (characteristic.value as num).toInt();
    }
  }
  return null;
}

// ── Accessory match (unchanged routing) ───────────────────────────────────

/// Result of [_find]: either the matched [accessory] or an [error] text.
typedef _FindResult = ({HomeAccessory? accessory, String? error});

/// Resolves the `match` argument to a single accessory: a full UUID
/// matches by id, otherwise an exact (case-insensitive) name match wins
/// over partial matches. The optional `room`/`home` arguments narrow the
/// candidates (case-insensitive, exact wins over partial); an ambiguous or
/// unknown match answers with a recoverable error that teaches the escape
/// hatches.
Future<_FindResult> _find(HomeApi home, Map<String, dynamic> arguments) async {
  final matchText = (arguments['match'] ?? '').toString().trim();
  if (matchText.isEmpty) {
    return (accessory: null, error: 'Error: match is required.');
  }
  final accessories = await home.listAccessories();
  final needle = matchText.toLowerCase();
  // A full UUID targets by id (bridge sub-devices may share it — the
  // room/home filters below still narrow then).
  var candidates = accessories
      .where((accessory) => accessory.id.toLowerCase() == needle)
      .toList();
  if (candidates.isEmpty) {
    final exact = accessories
        .where((accessory) => accessory.name.toLowerCase() == needle)
        .toList();
    candidates = exact.isNotEmpty
        ? exact
        : accessories
              .where(
                (accessory) => accessory.name.toLowerCase().contains(needle),
              )
              .toList();
  }
  if (candidates.isEmpty) {
    return (
      accessory: null,
      error:
          'No accessory matching "$matchText" — list them with '
          'home_devices first.',
    );
  }
  final roomText = (arguments['room'] ?? '').toString().trim();
  if (roomText.isNotEmpty) {
    final narrowed = _narrow(candidates, roomText, (a) => a.room);
    if (narrowed.isEmpty) {
      final rooms = {for (final accessory in candidates) accessory.room};
      return (
        accessory: null,
        error: 'No accessory in room "$roomText" — rooms: ${rooms.join(', ')}.',
      );
    }
    candidates = narrowed;
  }
  final homeText = (arguments['home'] ?? '').toString().trim();
  if (homeText.isNotEmpty) {
    final narrowed = _narrow(candidates, homeText, (a) => a.homeName);
    if (narrowed.isEmpty) {
      final homes = {for (final accessory in candidates) accessory.homeName};
      return (
        accessory: null,
        error: 'No accessory in home "$homeText" — homes: ${homes.join(', ')}.',
      );
    }
    candidates = narrowed;
  }
  if (candidates.length == 1) {
    return (accessory: candidates.single, error: null);
  }
  final lines = [
    'Several accessories match "$matchText" — pass room (or a UUID):',
    for (final accessory in candidates) '- ${_renderName(accessory)}',
  ];
  return (accessory: null, error: lines.join('\n'));
}

/// Narrows [candidates] by a case-insensitive [text] against [field]; an
/// exact match wins over partial (contains) matches.
List<HomeAccessory> _narrow(
  List<HomeAccessory> candidates,
  String text,
  String Function(HomeAccessory) field,
) {
  final needle = text.toLowerCase();
  final exact = candidates
      .where((accessory) => field(accessory).toLowerCase() == needle)
      .toList();
  if (exact.isNotEmpty) return exact;
  return candidates
      .where((accessory) => field(accessory).toLowerCase().contains(needle))
      .toList();
}

// ── Rendering ─────────────────────────────────────────────────────────────

String _render(List<HomeAccessory> accessories) {
  if (accessories.isEmpty) {
    return 'No accessories found — the home is empty or access was not '
        'granted.';
  }
  final lines = <String>[];
  String? lastHome;
  String? lastRoom;
  for (final accessory in accessories) {
    if (accessory.homeName != lastHome) {
      lastHome = accessory.homeName;
      lastRoom = null;
      lines.add('Home "${accessory.homeName}":');
    }
    if (accessory.room != lastRoom) {
      lastRoom = accessory.room;
      lines.add('  ${accessory.room}:');
    }
    lines.addAll(_renderAccessory(accessory));
  }
  return lines.join('\n');
}

/// The accessory lines: one line for single-endpoint accessories (legacy
/// shape), a header plus one line per controllable endpoint for
/// multi-service accessories (each with the `serviceIndex` selector).
List<String> _renderAccessory(HomeAccessory accessory) {
  final shortId = accessory.id.length <= 8
      ? accessory.id
      : accessory.id.substring(0, 8);
  final endpoints = accessory.services.where(homeIsControllable).toList();
  if (endpoints.length <= 1) {
    // Legacy single line — the flat fields first, the service-derived
    // state as fallback/extras (position, color, TV input).
    final state = endpoints.isEmpty ? null : homeServiceState(endpoints.single);
    final parts = <String>[
      if (accessory.isOn case final isOn?)
        isOn ? 'on' : 'off'
      else if (state?.power case final power?)
        power ? 'on' : 'off'
      else if (state?.active case final active?)
        active ? 'on' : 'off',
      if (accessory.brightness case final brightness?)
        'brightness $brightness%'
      else if (state?.brightness case final brightness?)
        'brightness $brightness%',
      if (accessory.targetTemperature case final celsius?)
        'target ${celsius.toStringAsFixed(1)}°C',
      if (state?.currentPosition ?? state?.targetPosition case final position?)
        'position ${_num(position)}%',
      if (state?.hue != null)
        'hue ${_num(state!.hue!)}°'
            '${state.saturation == null ? '' : ', saturation ${_num(state.saturation!)}%'}',
      if (state?.colorTemperature case final temperature?)
        'colorTemperature ${_num(temperature)}',
      if (state?.activeIdentifier case final identifier?) 'input $identifier',
      if (!accessory.reachable) 'unreachable',
    ];
    final state_ = parts.isEmpty ? '' : ' — ${parts.join(', ')}';
    final inputs = accessory.services.any(
      (service) => homeServiceKind(service) == 'input',
    );
    return [
      '  - ${accessory.name} (${accessory.category}, id: $shortId)$state_'
          '${inputs ? ' — inputs: ${_inputSummary(accessory)}' : ''}',
    ];
  }
  return [
    '  - ${accessory.name} (${accessory.category}, id: $shortId):',
    for (final service in endpoints)
      '    - ${service.name.isEmpty ? '(unnamed)' : service.name} '
          '(idx ${service.index})'
          '${_serviceStateSuffix(service)}',
    if (accessory.services.any(
      (service) => homeServiceKind(service) == 'television',
    ))
      '    - inputs: ${_inputSummary(accessory)}',
  ];
}

/// The per-service endpoint state as short parts (`on`, `brightness 70%`,
/// `position 40%`, `hue 30°, saturation 50%`, `input 2`).
List<String> _serviceStateParts(HomeServiceInfo service) {
  final state = homeServiceState(service);
  return [
    if (state.power case final power?) power ? 'on' : 'off',
    if (state.power == null && state.active != null)
      state.active! ? 'on' : 'off',
    if (state.brightness case final brightness?) 'brightness $brightness%',
    if (state.currentPosition ?? state.targetPosition case final position?)
      'position ${_num(position)}%',
    if (state.hue != null)
      'hue ${_num(state.hue!)}°'
          '${state.saturation == null ? '' : ', saturation ${_num(state.saturation!)}%'}',
    if (state.colorTemperature case final temperature?)
      'colorTemperature ${_num(temperature)}',
    if (state.activeIdentifier case final identifier?) 'input $identifier',
  ];
}

String _serviceStateSuffix(HomeServiceInfo service) {
  final parts = _serviceStateParts(service);
  return parts.isEmpty ? '' : ' — ${parts.join(', ')}';
}

/// `HDMI 1 (2), HDMI 2 (3)` — the input name with its identifier, so the
/// agent can pass `input` by name or number.
String _inputSummary(HomeAccessory accessory) => accessory.services
    .where((service) => homeServiceKind(service) == 'input')
    .map((service) {
      final identifier = _inputIdentifier(service);
      final name = service.name.isEmpty
          ? 'input ${service.index}'
          : service.name;
      return identifier == null ? name : '$name ($identifier)';
    })
    .join(', ');

String _renderName(HomeAccessory accessory) =>
    '${accessory.name} (${accessory.room})';

String _unreachableNote(HomeAccessory accessory) => accessory.reachable
    ? ''
    : ' Note: the accessory is currently unreachable — the command may not '
          'take effect.';
