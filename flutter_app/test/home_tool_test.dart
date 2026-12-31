// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/home_service.dart';
import 'package:fa/services/home_tool.dart';
import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_test/flutter_test.dart';

/// Configurable fake [HomeApi] — the host-side tests never touch the real
/// method channel.
final class FakeHomeApi implements HomeApi {
  FakeHomeApi({
    this.available = true,
    this.granted = true,
    List<HomeAccessory>? accessories,
  }) : accessoriesToReturn = accessories ?? _defaultAccessories;

  bool available;
  bool granted;
  List<HomeAccessory> accessoriesToReturn;
  int requestAccessCalls = 0;
  final powerCalls =
      <
        ({
          String id,
          bool on,
          String? name,
          String? room,
          int? serviceIndex,
          String? serviceName,
          String? serviceType,
        })
      >[];
  final brightnessCalls =
      <
        ({
          String id,
          int value,
          String? name,
          String? room,
          int? serviceIndex,
          String? serviceName,
          String? serviceType,
        })
      >[];
  final temperatureCalls =
      <
        ({
          String id,
          double celsius,
          String? name,
          String? room,
          int? serviceIndex,
          String? serviceName,
          String? serviceType,
        })
      >[];
  final writeCalls =
      <
        ({
          String id,
          String type,
          Object value,
          String? name,
          String? room,
          int? serviceIndex,
          String? serviceName,
          String? serviceType,
        })
      >[];

  static const _defaultAccessories = <HomeAccessory>[
    HomeAccessory(
      id: 'a-light',
      name: 'Ceiling Light',
      room: 'Living Room',
      homeName: 'My Home',
      category: 'lightbulb',
      reachable: true,
      isOn: true,
      brightness: 80,
      targetTemperature: null,
      services: [],
    ),
    HomeAccessory(
      id: 'a-thermo',
      name: 'Thermostat',
      room: 'Hallway',
      homeName: 'My Home',
      category: 'thermostat',
      reachable: true,
      isOn: null,
      brightness: null,
      targetTemperature: 21.5,
      services: [],
    ),
    HomeAccessory(
      id: 'a-switch',
      name: 'Porch Switch',
      room: 'Entry',
      homeName: 'My Home',
      category: 'switch',
      reachable: false,
      isOn: false,
      brightness: null,
      targetTemperature: null,
      services: [],
    ),
  ];

  @override
  Future<bool> get isAvailable async => available;

  @override
  Future<bool> requestAccess() async {
    requestAccessCalls++;
    return granted;
  }

  @override
  Future<List<HomeInfo>> listHomes() async => const [];

  @override
  Future<List<HomeRoom>> listRooms({String? homeId}) async => const [];

  @override
  Future<List<HomeAccessory>> listAccessories({
    String? homeId,
    String? roomId,
  }) async => accessoriesToReturn;

  @override
  Future<HomeAccessory> readAccessory({required String id}) async =>
      accessoriesToReturn.firstWhere((accessory) => accessory.id == id);

  @override
  Future<void> writeCharacteristic({
    required String id,
    required String type,
    required Object value,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  }) async {
    writeCalls.add((
      id: id,
      type: type,
      value: value,
      name: name,
      room: room,
      serviceIndex: serviceIndex,
      serviceName: serviceName,
      serviceType: serviceType,
    ));
  }

  @override
  Future<List<HomeScene>> listScenes({String? homeId}) async => const [];

  @override
  Future<void> executeScene({required String id}) async {}

  @override
  Future<void> setPower({
    required String id,
    required bool on,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  }) async {
    powerCalls.add((
      id: id,
      on: on,
      name: name,
      room: room,
      serviceIndex: serviceIndex,
      serviceName: serviceName,
      serviceType: serviceType,
    ));
  }

  @override
  Future<void> setBrightness({
    required String id,
    required int value,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  }) async {
    brightnessCalls.add((
      id: id,
      value: value,
      name: name,
      room: room,
      serviceIndex: serviceIndex,
      serviceName: serviceName,
      serviceType: serviceType,
    ));
  }

  @override
  Future<void> setTargetTemperature({
    required String id,
    required double celsius,
    String? name,
    String? room,
    int? serviceIndex,
    String? serviceName,
    String? serviceType,
  }) async {
    temperatureCalls.add((
      id: id,
      celsius: celsius,
      name: name,
      room: room,
      serviceIndex: serviceIndex,
      serviceName: serviceName,
      serviceType: serviceType,
    ));
  }
}

String _textOf(ToolExecutionResult result) =>
    result.content.whereType<TextContent>().map((b) => b.text).join();

void main() {
  group('homeDevicesTool', () {
    test('is a read-tier tool; the control tools are write-tier', () {
      final home = FakeHomeApi();
      expect(homeDevicesTool(home).tier, ApprovalTier.read);
      expect(homeDevicesTool(home).name, homeDevicesToolName);
      expect(homePowerTool(home, turnOn: true).name, homeTurnOnToolName);
      expect(homePowerTool(home, turnOn: true).tier, ApprovalTier.write);
      expect(homePowerTool(home, turnOn: false).name, homeTurnOffToolName);
      expect(homeSetTool(home).name, homeSetToolName);
      expect(homeSetTool(home).tier, ApprovalTier.write);
    });

    test('renders homes, rooms, and accessory state', () async {
      final tool = homeDevicesTool(FakeHomeApi());

      final result = await tool.execute(const {}, null, null);

      final text = _textOf(result);
      expect(text, contains('Home "My Home":'));
      expect(text, contains('Living Room:'));
      expect(
        text,
        contains(
          '- Ceiling Light (lightbulb, id: a-light) — on, '
          'brightness 80%',
        ),
      );
      expect(
        text,
        contains('- Thermostat (thermostat, id: a-thermo) — target 21.5°C'),
      );
      expect(
        text,
        contains('- Porch Switch (switch, id: a-switch) — off, unreachable'),
      );
    });

    test('empty home answers with a "no accessories" text', () async {
      final tool = homeDevicesTool(FakeHomeApi(accessories: const []));

      final result = await tool.execute(const {}, null, null);

      expect(_textOf(result), contains('No accessories found'));
    });

    test('long ids render truncated to the first 8 chars', () async {
      final tool = homeDevicesTool(
        FakeHomeApi(
          accessories: const [
            HomeAccessory(
              id: 'E5A6B7C8-1234-5678-9ABC-DEF012345678',
              name: 'Свет',
              room: 'Прихожая',
              homeName: 'My Home',
              category: 'lightbulb',
              reachable: true,
              isOn: true,
              brightness: null,
              targetTemperature: null,
              services: [],
            ),
          ],
        ),
      );

      final result = await tool.execute(const {}, null, null);

      final text = _textOf(result);
      expect(text, contains('Свет (lightbulb, id: E5A6B7C8)'));
      expect(text, isNot(contains('E5A6B7C8-1234')));
    });

    test('denied access requests once, then reports guidance', () async {
      final home = FakeHomeApi(granted: false);
      final tool = homeDevicesTool(home);

      final result = await tool.execute(const {}, null, null);

      expect(home.requestAccessCalls, 1);
      final text = _textOf(result);
      expect(text, contains('denied'));
      expect(text, contains('HomeKit'));
    });

    test('unsupported platform answers with a clean note', () async {
      final home = FakeHomeApi(available: false);
      final tool = homeDevicesTool(home);

      final result = await tool.execute(const {}, null, null);

      expect(_textOf(result), contains('not supported on this platform'));
      expect(home.requestAccessCalls, 0);
    });
  });

  group('home turn_on / turn_off', () {
    test('exact name match switches the accessory', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: false);

      final result = await tool.execute(
        const {'match': 'ceiling light'},
        null,
        null,
      );

      expect(home.powerCalls, [
        (
          id: 'a-light',
          on: false,
          name: 'Ceiling Light',
          room: 'Living Room',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      expect(_textOf(result), contains('Turned off Ceiling Light'));
    });

    test('a single partial match resolves', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(const {'match': 'porch'}, null, null);

      expect(home.powerCalls, [
        (
          id: 'a-switch',
          on: true,
          name: 'Porch Switch',
          room: 'Entry',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      final text = _textOf(result);
      expect(text, contains('Turned on Porch Switch'));
      // The accessory is unreachable — the result says so.
      expect(text, contains('unreachable'));
    });

    test('unknown match answers with a recoverable error', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(const {'match': 'garage'}, null, null);

      expect(home.powerCalls, isEmpty);
      final text = _textOf(result);
      expect(text, contains('No accessory matching "garage"'));
      expect(text, contains('home_devices'));
    });

    test('ambiguous match lists the candidates', () async {
      final home = FakeHomeApi(
        accessories: [
          FakeHomeApi._defaultAccessories[0],
          HomeAccessory(
            id: 'a-lamp',
            name: 'Ceiling Lamp',
            room: 'Bedroom',
            homeName: 'My Home',
            category: 'lightbulb',
            reachable: true,
            isOn: false,
            brightness: null,
            targetTemperature: null,
            services: const [],
          ),
        ],
      );
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(const {'match': 'ceiling'}, null, null);

      expect(home.powerCalls, isEmpty);
      final text = _textOf(result);
      expect(text, contains('Several accessories match "ceiling"'));
      expect(text, contains('pass room (or a UUID)'));
      expect(text, contains('Ceiling Light'));
      expect(text, contains('Ceiling Lamp'));
    });

    test('room narrows a duplicate-name match', () async {
      final home = FakeHomeApi(
        accessories: [
          FakeHomeApi._defaultAccessories[0],
          HomeAccessory(
            id: 'a-light-2',
            name: 'Ceiling Light',
            room: 'Bedroom',
            homeName: 'My Home',
            category: 'lightbulb',
            reachable: true,
            isOn: true,
            brightness: null,
            targetTemperature: null,
            services: const [],
          ),
        ],
      );
      final tool = homePowerTool(home, turnOn: false);

      final result = await tool.execute(
        const {'match': 'Ceiling Light', 'room': 'bedroom'},
        null,
        null,
      );

      expect(home.powerCalls, [
        (
          id: 'a-light-2',
          on: false,
          name: 'Ceiling Light',
          room: 'Bedroom',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      expect(_textOf(result), contains('Turned off Ceiling Light (Bedroom)'));
    });

    test('a full UUID match targets by id', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(const {'match': 'a-light'}, null, null);

      expect(home.powerCalls, [
        (
          id: 'a-light',
          on: true,
          name: 'Ceiling Light',
          room: 'Living Room',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      expect(_textOf(result), contains('Turned on Ceiling Light'));
    });

    test('a duplicate bridge id is narrowed by room', () async {
      HomeAccessory light(String room) => HomeAccessory(
        id: 'bridge-id',
        name: 'Свет',
        room: room,
        homeName: 'My Home',
        category: 'lightbulb',
        reachable: true,
        isOn: true,
        brightness: null,
        targetTemperature: null,
        services: const [],
      );
      final home = FakeHomeApi(
        accessories: [light('Прихожая'), light('Кухня')],
      );
      final tool = homePowerTool(home, turnOn: false);

      final ambiguous = await tool.execute(
        const {'match': 'bridge-id'},
        null,
        null,
      );
      expect(home.powerCalls, isEmpty);
      expect(
        _textOf(ambiguous),
        contains('Several accessories match "bridge-id"'),
      );

      final result = await tool.execute(
        const {'match': 'bridge-id', 'room': 'Кухня'},
        null,
        null,
      );
      expect(home.powerCalls, [
        (
          id: 'bridge-id',
          on: false,
          name: 'Свет',
          room: 'Кухня',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      expect(_textOf(result), contains('Turned off Свет (Кухня)'));
    });

    test('an unknown room lists the candidate rooms', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(
        const {'match': 'Ceiling Light', 'room': 'garage'},
        null,
        null,
      );

      expect(home.powerCalls, isEmpty);
      final text = _textOf(result);
      expect(text, contains('No accessory in room "garage"'));
      expect(text, contains('Living Room'));
    });

    test('an unknown home lists the candidate homes', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(
        const {'match': 'Ceiling Light', 'home': 'Dacha'},
        null,
        null,
      );

      expect(home.powerCalls, isEmpty);
      final text = _textOf(result);
      expect(text, contains('No accessory in home "Dacha"'));
      expect(text, contains('My Home'));
    });

    test('an accessory without power control is reported', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(
        const {'match': 'thermostat'},
        null,
        null,
      );

      expect(home.powerCalls, isEmpty);
      expect(_textOf(result), contains('Thermostat has no on/off control'));
    });

    test('match is required', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(const {}, null, null);

      expect(home.powerCalls, isEmpty);
      expect(_textOf(result), contains('match is required'));
    });
  });

  group('home_set', () {
    test('sets the brightness of a light', () async {
      final home = FakeHomeApi();
      final tool = homeSetTool(home);

      final result = await tool.execute(
        const {'match': 'Ceiling Light', 'brightness': 40},
        null,
        null,
      );

      expect(home.brightnessCalls, [
        (
          id: 'a-light',
          value: 40,
          name: 'Ceiling Light',
          room: 'Living Room',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      expect(
        _textOf(result),
        contains('Set Ceiling Light (Living Room) to 40% brightness'),
      );
    });

    test('sets the target temperature of a thermostat', () async {
      final home = FakeHomeApi();
      final tool = homeSetTool(home);

      final result = await tool.execute(
        const {'match': 'Thermostat', 'temperature': 22.5},
        null,
        null,
      );

      expect(home.temperatureCalls, [
        (
          id: 'a-thermo',
          celsius: 22.5,
          name: 'Thermostat',
          room: 'Hallway',
          serviceIndex: null,
          serviceName: null,
          serviceType: null,
        ),
      ]);
      expect(_textOf(result), contains('Set Thermostat (Hallway) to 22.5°C'));
    });

    test('exactly one of brightness / temperature is required', () async {
      final home = FakeHomeApi();
      final tool = homeSetTool(home);

      final neither = await tool.execute(
        const {'match': 'Ceiling Light'},
        null,
        null,
      );
      expect(_textOf(neither), contains('exactly one'));

      final both = await tool.execute(
        const {'match': 'Ceiling Light', 'brightness': 40, 'temperature': 20},
        null,
        null,
      );
      expect(_textOf(both), contains('exactly one'));
      expect(home.brightnessCalls, isEmpty);
      expect(home.temperatureCalls, isEmpty);
    });

    test('brightness on a thermostat is reported as unsupported', () async {
      final home = FakeHomeApi();
      final tool = homeSetTool(home);

      final result = await tool.execute(
        const {'match': 'Thermostat', 'brightness': 40},
        null,
        null,
      );

      expect(home.brightnessCalls, isEmpty);
      expect(_textOf(result), contains('Thermostat has no brightness control'));
    });

    test('out-of-range values fail cleanly', () async {
      final home = FakeHomeApi();
      final tool = homeSetTool(home);

      await expectLater(
        tool.execute(
          const {'match': 'Ceiling Light', 'brightness': 120},
          null,
          null,
        ),
        throwsA(isA<StateError>()),
      );
      await expectLater(
        tool.execute(
          const {'match': 'Thermostat', 'temperature': 80},
          null,
          null,
        ),
        throwsA(isA<StateError>()),
      );
      expect(home.brightnessCalls, isEmpty);
      expect(home.temperatureCalls, isEmpty);
    });
  });

  // ── Service-level endpoints (gh-2874) ──────────────────────────────────

  HomeServiceInfo svc(
    String type,
    String name,
    int index,
    List<HomeCharacteristic> characteristics,
  ) => (index: index, type: type, name: name, characteristics: characteristics);

  final twoGang = HomeAccessory(
    id: 'a-gang',
    name: 'Выключатель',
    room: 'Hall',
    homeName: 'My Home',
    category: 'switch',
    reachable: true,
    isOn: null,
    brightness: null,
    targetTemperature: null,
    services: [
      svc(hkSwitchService, 'Left', 0, [
        (type: hkOn, value: false, readable: true, writable: true),
      ]),
      svc(hkSwitchService, 'Right', 1, [
        (type: hkOn, value: true, readable: true, writable: true),
      ]),
    ],
  );

  final curtainAccessory = HomeAccessory(
    id: 'a-curtain',
    name: 'Шторы',
    room: 'Living Room',
    homeName: 'My Home',
    category: 'windowcovering',
    reachable: true,
    isOn: null,
    brightness: null,
    targetTemperature: null,
    services: [
      svc(hkWindowCoveringService, 'Шторы', 0, [
        (type: hkCurrentPosition, value: 40, readable: true, writable: false),
        (type: hkTargetPosition, value: 40, readable: true, writable: true),
      ]),
    ],
  );

  final tvAccessory = HomeAccessory(
    id: 'a-tv',
    name: 'Apple TV',
    room: 'Living Room',
    homeName: 'My Home',
    category: 'television',
    reachable: true,
    isOn: null,
    brightness: null,
    targetTemperature: null,
    services: [
      svc(hkTelevisionService, 'Television', 0, [
        (type: hkActive, value: true, readable: true, writable: true),
        (type: hkActiveIdentifier, value: 2, readable: true, writable: true),
      ]),
      svc(hkInputSourceService, 'HDMI 1', 1, [
        (type: hkIdentifier, value: 2, readable: true, writable: false),
      ]),
      svc(hkInputSourceService, 'HDMI 2', 2, [
        (type: hkIdentifier, value: 3, readable: true, writable: false),
      ]),
    ],
  );

  final strip = HomeAccessory(
    id: 'a-strip',
    name: 'Лента',
    room: 'Bedroom',
    homeName: 'My Home',
    category: 'lightbulb',
    reachable: true,
    isOn: true,
    brightness: 70,
    targetTemperature: null,
    services: [
      svc(hkLightbulbService, 'Lightbulb', 0, [
        (type: hkOn, value: true, readable: true, writable: true),
        (type: hkBrightness, value: 70, readable: true, writable: true),
        (type: hkHue, value: 30.0, readable: true, writable: true),
        (type: hkSaturation, value: 50.0, readable: true, writable: true),
        (
          type: hkColorTemperature,
          value: 300.0,
          readable: true,
          writable: true,
        ),
      ]),
    ],
  );

  /// Multi-endpoint accessory carrying every state part the endpoint
  /// listing renders: light key, curtain, TV power + input.
  final studioWall = HomeAccessory(
    id: 'a-studio',
    name: 'Studio Wall',
    room: 'Studio',
    homeName: 'My Home',
    category: 'lightbulb',
    reachable: true,
    isOn: null,
    brightness: null,
    targetTemperature: null,
    services: [
      svc(hkLightbulbService, 'Front', 0, [
        (type: hkOn, value: true, readable: true, writable: true),
        (type: hkBrightness, value: 70, readable: true, writable: true),
        (type: hkHue, value: 30.0, readable: true, writable: true),
        (type: hkSaturation, value: 50.0, readable: true, writable: true),
        (
          type: hkColorTemperature,
          value: 300.0,
          readable: true,
          writable: true,
        ),
      ]),
      svc(hkWindowCoveringService, 'Blind', 1, [
        (type: hkCurrentPosition, value: 40, readable: true, writable: false),
        (type: hkTargetPosition, value: 40, readable: true, writable: true),
      ]),
      svc(hkTelevisionService, 'TV', 2, [
        (type: hkActive, value: false, readable: true, writable: true),
        (type: hkActiveIdentifier, value: 2, readable: true, writable: true),
      ]),
    ],
  );

  /// An `Active`-only TV service (no `On`) switched on: the endpoint
  /// listing derives `on` from `Active` when `On` is absent.
  final activeOnlyTv = HomeAccessory(
    id: 'a-tvon',
    name: 'Living Room TV',
    room: 'Living Room',
    homeName: 'My Home',
    category: 'television',
    reachable: true,
    isOn: null,
    brightness: null,
    targetTemperature: null,
    services: [
      svc(hkTelevisionService, 'TV', 0, [
        (type: hkActive, value: true, readable: true, writable: true),
        (type: hkActiveIdentifier, value: 2, readable: true, writable: true),
      ]),
      svc(hkSwitchService, 'Soundbar relay', 1, [
        (type: hkOn, value: true, readable: true, writable: true),
      ]),
    ],
  );

  /// Multi-service thermostat: exactly one endpoint carries
  /// `TargetTemperature`, so the flat selector-less write still resolves.
  final wallThermostat = HomeAccessory(
    id: 'a-wallthermo',
    name: 'Wall Thermostat',
    room: 'Hall',
    homeName: 'My Home',
    category: 'thermostat',
    reachable: true,
    isOn: null,
    brightness: null,
    targetTemperature: null,
    services: [
      svc(hkThermostatService, 'Thermostat', 0, [
        (
          type: hkTargetTemperature,
          value: 21.0,
          readable: true,
          writable: true,
        ),
      ]),
      svc(hkSwitchService, 'Display relay', 1, [
        (type: hkOn, value: true, readable: true, writable: true),
      ]),
    ],
  );
  group('service endpoints: home_devices', () {
    test('renders every key of a multi-gang switch', () async {
      final tool = homeDevicesTool(FakeHomeApi(accessories: [twoGang]));
      final text = _textOf(await tool.execute(const {}, null, null));
      expect(text, contains('Выключатель (switch, id: a-gang):'));
      expect(text, contains('- Left (idx 0) — off'));
      expect(text, contains('- Right (idx 1) — on'));
    });

    test(
      'renders the curtain position and the TV inputs with identifiers',
      () async {
        final tool = homeDevicesTool(
          FakeHomeApi(accessories: [curtainAccessory, tvAccessory]),
        );
        final text = _textOf(await tool.execute(const {}, null, null));
        expect(
          text,
          contains('Шторы (windowcovering, id: a-curtai) — position 40%'),
        );
        expect(text, contains('Apple TV (television, id: a-tv) — on, input 2'));
        expect(text, contains('inputs: HDMI 1 (2), HDMI 2 (3)'));
      },
    );

    test(
      'single-service accessories render as before (legacy green)',
      () async {
        final tool = homeDevicesTool(FakeHomeApi());
        final text = _textOf(await tool.execute(const {}, null, null));
        expect(
          text,
          contains(
            '- Ceiling Light (lightbulb, id: a-light) — on, '
            'brightness 80%',
          ),
        );
      },
    );
  });

  group('service endpoints: power tools', () {
    test('serviceIndex turns exactly one key (AC2/AC3)', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(
        const {'match': 'Выключатель', 'serviceIndex': 1},
        null,
        null,
      );

      expect(_textOf(result), contains('Turned on Выключатель / Right'));
      expect(home.powerCalls, [
        (
          id: 'a-gang',
          on: true,
          name: 'Выключатель',
          room: 'Hall',
          serviceIndex: 1,
          serviceName: 'Right',
          serviceType: hkSwitchService,
        ),
      ]);
    });

    test('turning one key never touches the other (AC2)', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final on = homePowerTool(home, turnOn: true);
      final off = homePowerTool(home, turnOn: false);
      await on.execute(
        const {'match': 'a-gang', 'serviceIndex': 0},
        null,
        null,
      );
      await off.execute(
        const {'match': 'a-gang', 'serviceIndex': 1},
        null,
        null,
      );
      expect([for (final call in home.powerCalls) call.serviceIndex], [0, 1]);
    });

    test('serviceName targets the exact service', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homePowerTool(home, turnOn: false);
      await tool.execute(
        const {'match': 'Выключатель', 'serviceName': 'Left'},
        null,
        null,
      );
      expect(home.powerCalls.single.serviceIndex, 0);
      expect(home.powerCalls.single.serviceName, 'Left');
    });

    test('no selector on a multi-gang switch is an ambiguity error, never '
        'first-match (AC3)', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homePowerTool(home, turnOn: true);
      final result = await tool.execute(
        const {'match': 'Выключатель'},
        null,
        null,
      );
      expect(home.powerCalls, isEmpty);
      final text = _textOf(result);
      expect(text, contains('idx 0: Left'));
      expect(text, contains('idx 1: Right'));
      expect(text, contains('serviceIndex'));
    });

    test('the `service` alias narrows like serviceName', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homePowerTool(home, turnOn: true);
      await tool.execute(
        const {'match': 'Выключатель', 'service': 'Right'},
        null,
        null,
      );
      expect(home.powerCalls.single.serviceIndex, 1);
    });

    test('the TV powers through Active without a selector (AC5)', () async {
      final home = FakeHomeApi(accessories: [tvAccessory]);
      final tool = homePowerTool(home, turnOn: false);
      final result = await tool.execute(
        const {'match': 'Apple TV'},
        null,
        null,
      );
      expect(_textOf(result), contains('Turned off Apple TV'));
      expect(home.powerCalls.single.serviceName, 'Television');
      expect(home.powerCalls.single.on, isFalse);
    });

    test('duplicate service names: name alone is ambiguous listing '
        'indexes, never first-match (E1)', () async {
      final dupeGang = HomeAccessory(
        id: 'a-dupe',
        name: 'Выключатель',
        room: 'Hall',
        homeName: 'My Home',
        category: 'switch',
        reachable: true,
        isOn: null,
        brightness: null,
        targetTemperature: null,
        services: [
          svc(hkSwitchService, 'Key', 0, [
            (type: hkOn, value: false, readable: true, writable: true),
          ]),
          svc(hkSwitchService, 'Key', 1, [
            (type: hkOn, value: true, readable: true, writable: true),
          ]),
        ],
      );
      final home = FakeHomeApi(accessories: [dupeGang]);
      final tool = homePowerTool(home, turnOn: true);

      final result = await tool.execute(
        const {'match': 'Выключатель', 'serviceName': 'Key'},
        null,
        null,
      );

      expect(home.powerCalls, isEmpty);
      final text = _textOf(result);
      expect(text, contains('idx 0: Key'));
      expect(text, contains('idx 1: Key'));
      expect(text, contains('serviceIndex'));
    });

    test('a fractional serviceIndex is rejected loudly (digest)', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homePowerTool(home, turnOn: true);
      final result = await tool.execute(
        const {'match': 'Выключатель', 'serviceIndex': 1.5},
        null,
        null,
      );
      expect(home.powerCalls, isEmpty);
      expect(_textOf(result), contains('must be an integer'));
    });

    test(
      'conflicting serviceName and service alias are rejected (digest)',
      () async {
        final home = FakeHomeApi(accessories: [twoGang]);
        final tool = homePowerTool(home, turnOn: true);
        final result = await tool.execute(
          const {
            'match': 'Выключатель',
            'serviceName': 'Left',
            'service': 'Right',
          },
          null,
          null,
        );
        expect(home.powerCalls, isEmpty);
        expect(_textOf(result), contains('pass either serviceName or service'));
      },
    );

    test('an out-of-range serviceIndex answers not found (E2)', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homePowerTool(home, turnOn: true);
      final result = await tool.execute(
        const {'match': 'Выключатель', 'serviceIndex': 9},
        null,
        null,
      );
      expect(home.powerCalls, isEmpty);
      expect(_textOf(result), contains('not found'));
    });

    test('single-service accessories still power without selector args '
        '(REG-2)', () async {
      final home = FakeHomeApi();
      final tool = homePowerTool(home, turnOn: true);
      await tool.execute(const {'match': 'Porch Switch'}, null, null);
      expect(home.powerCalls.single.serviceIndex, isNull);
    });
  });

  group('service endpoints: home_set', () {
    test('position writes TargetPosition through the service (AC4)', () async {
      final home = FakeHomeApi(accessories: [curtainAccessory]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Шторы', 'position': 50},
        null,
        null,
      );
      expect(_textOf(result), contains('position 50%'));
      expect(home.writeCalls, [
        (
          id: 'a-curtain',
          type: hkTargetPosition,
          value: 50.0,
          name: 'Шторы',
          room: 'Living Room',
          serviceIndex: 0,
          serviceName: 'Шторы',
          serviceType: hkWindowCoveringService,
        ),
      ]);
    });

    test('out-of-range position is rejected (E6)', () async {
      final home = FakeHomeApi(accessories: [curtainAccessory]);
      final tool = homeSetTool(home);
      await expectLater(
        tool.execute(const {'match': 'Шторы', 'position': 150}, null, null),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            contains('between 0 and 100'),
          ),
        ),
      );
      expect(home.writeCalls, isEmpty);
    });

    test('hue+saturation write both characteristics (AC6)', () async {
      final home = FakeHomeApi(accessories: [strip]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Лента', 'hue': 120, 'saturation': 80},
        null,
        null,
      );
      expect(_textOf(result), contains('color'));
      expect(
        [for (final call in home.writeCalls) call.type],
        [hkHue, hkSaturation],
      );
      expect([for (final call in home.writeCalls) call.value], [120.0, 80.0]);
      expect(home.writeCalls.every((call) => call.serviceIndex == 0), isTrue);
    });

    test('a hex color converts to hue+saturation (AC6)', () async {
      final home = FakeHomeApi(accessories: [strip]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Лента', 'color': '#ff8800'},
        null,
        null,
      );
      expect(_textOf(result), contains('color'));
      expect(
        [for (final call in home.writeCalls) call.type],
        [hkHue, hkSaturation],
      );
      expect(home.writeCalls.first.value, closeTo(32.0, 0.5));
      expect(home.writeCalls.last.value, 100.0);
    });

    test('hue without saturation is a validation error (AC6)', () async {
      final home = FakeHomeApi(accessories: [strip]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Лента', 'hue': 120},
        null,
        null,
      );
      expect(home.writeCalls, isEmpty);
      expect(_textOf(result), contains('together'));
    });

    test('active toggles the TV power (AC5)', () async {
      final home = FakeHomeApi(accessories: [tvAccessory]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Apple TV', 'active': false},
        null,
        null,
      );
      expect(_textOf(result), contains('power off'));
      expect(home.powerCalls.single.on, isFalse);
      expect(home.powerCalls.single.serviceName, 'Television');
    });

    test('input by name writes ActiveIdentifier with the input identifier '
        '(AC5)', () async {
      final home = FakeHomeApi(accessories: [tvAccessory]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Apple TV', 'input': 'HDMI 2'},
        null,
        null,
      );
      expect(_textOf(result), contains('HDMI 2'));
      expect(home.writeCalls, [
        (
          id: 'a-tv',
          type: hkActiveIdentifier,
          value: 3,
          name: 'Apple TV',
          room: 'Living Room',
          serviceIndex: 0,
          serviceName: 'Television',
          serviceType: hkTelevisionService,
        ),
      ]);
    });

    test('input by identifier number writes that identifier (AC5)', () async {
      final home = FakeHomeApi(accessories: [tvAccessory]);
      final tool = homeSetTool(home);
      await tool.execute(const {'match': 'Apple TV', 'input': 3}, null, null);
      expect(home.writeCalls.single.type, hkActiveIdentifier);
      expect(home.writeCalls.single.value, 3);
    });

    test('an unknown input lists the available inputs', () async {
      final home = FakeHomeApi(accessories: [tvAccessory]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Apple TV', 'input': 'AV 1'},
        null,
        null,
      );
      expect(home.writeCalls, isEmpty);
      expect(_textOf(result), contains('HDMI 1 (2)'));
      expect(_textOf(result), contains('HDMI 2 (3)'));
    });

    test('a TV without input sources rejects input cleanly (E4)', () async {
      final tv = HomeAccessory(
        id: 'a-tv2',
        name: 'Apple TV',
        room: 'Living Room',
        homeName: 'My Home',
        category: 'television',
        reachable: true,
        isOn: null,
        brightness: null,
        targetTemperature: null,
        services: [
          svc(hkTelevisionService, 'Television', 0, [
            (type: hkActive, value: true, readable: true, writable: true),
          ]),
        ],
      );
      final home = FakeHomeApi(accessories: [tv]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Apple TV', 'input': 'HDMI 1'},
        null,
        null,
      );
      expect(home.writeCalls, isEmpty);
      expect(_textOf(result), contains('no input'));
    });

    test('exclusive control targets cannot combine', () async {
      final home = FakeHomeApi(accessories: [strip, curtainAccessory]);
      final tool = homeSetTool(home);
      final mixed = await tool.execute(
        const {'match': 'Лента', 'brightness': 40, 'position': 50},
        null,
        null,
      );
      expect(_textOf(mixed), contains('exactly one'));
      final alsoMixed = await tool.execute(
        const {'match': 'Лента', 'active': true, 'input': 2},
        null,
        null,
      );
      expect(_textOf(alsoMixed), contains('exactly one'));
      expect(home.writeCalls, isEmpty);
    });

    test('brightness combines with a color (documented pairing)', () async {
      final home = FakeHomeApi(accessories: [strip]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {
          'match': 'Лента',
          'brightness': 30,
          'hue': 200,
          'saturation': 100,
        },
        null,
        null,
      );
      expect(_textOf(result), contains('brightness'));
      expect(home.brightnessCalls.single.value, 30);
      expect(home.writeCalls, hasLength(2));
    });

    test('a light without hue rejects color control cleanly (E5)', () async {
      final ctOnly = HomeAccessory(
        id: 'a-ct',
        name: 'Cool Light',
        room: 'Office',
        homeName: 'My Home',
        category: 'lightbulb',
        reachable: true,
        isOn: true,
        brightness: 60,
        targetTemperature: null,
        services: [
          svc(hkLightbulbService, 'Lightbulb', 0, [
            (type: hkOn, value: true, readable: true, writable: true),
            (type: hkBrightness, value: 60, readable: true, writable: true),
            (
              type: hkColorTemperature,
              value: 350.0,
              readable: true,
              writable: true,
            ),
          ]),
        ],
      );
      final home = FakeHomeApi(accessories: [ctOnly]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Cool Light', 'hue': 100, 'saturation': 50},
        null,
        null,
      );
      expect(home.writeCalls, isEmpty);
      expect(_textOf(result), contains('hue'));
    });
    test(
      'renders every endpoint state part of a multi-endpoint accessory',
      () async {
        final tool = homeDevicesTool(FakeHomeApi(accessories: [studioWall]));
        final text = _textOf(await tool.execute(const {}, null, null));
        expect(text, contains('Studio Wall (lightbulb, id: a-studio):'));
        expect(
          text,
          contains(
            '- Front (idx 0) — on, brightness 70%, hue 30°, '
            'saturation 50%, colorTemperature 300',
          ),
        );
        expect(text, contains('- Blind (idx 1) — position 40%'));
        expect(text, contains('- TV (idx 2) — off, input 2'));
      },
    );

    test('an Active-only TV service renders `on` without an On '
        'characteristic', () async {
      final tool = homeDevicesTool(FakeHomeApi(accessories: [activeOnlyTv]));
      final text = _textOf(await tool.execute(const {}, null, null));
      expect(text, contains('- TV (idx 0) — on, input 2'));
    });

    test('temperature writes through the single matching endpoint', () async {
      final home = FakeHomeApi(accessories: [wallThermostat]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Wall Thermostat', 'temperature': 22.5},
        null,
        null,
      );
      expect(home.temperatureCalls, [
        (
          id: 'a-wallthermo',
          celsius: 22.5,
          name: 'Wall Thermostat',
          room: 'Hall',
          serviceIndex: 0,
          serviceName: 'Thermostat',
          serviceType: hkThermostatService,
        ),
      ]);
      expect(_textOf(result), contains('Set Wall Thermostat (Hall) to 22.5°C'));
    });

    test('brightness on a selected endpoint without it answers a targeted '
        'error', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Выключатель', 'brightness': 40, 'serviceIndex': 0},
        null,
        null,
      );
      expect(home.brightnessCalls, isEmpty);
      expect(
        _textOf(result),
        contains('service "Left" (idx 0) has no "brightness" control'),
      );
    });

    test('temperature on a selected endpoint without it answers a targeted '
        'error', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Выключатель', 'temperature': 22, 'serviceIndex': 0},
        null,
        null,
      );
      expect(home.temperatureCalls, isEmpty);
      expect(
        _textOf(result),
        contains('service "Left" (idx 0) has no "temperature" control'),
      );
    });

    test('temperature on a legacy accessory without the control is '
        'reported', () async {
      final home = FakeHomeApi();
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Porch Switch', 'temperature': 22},
        null,
        null,
      );
      expect(home.temperatureCalls, isEmpty);
      expect(
        _textOf(result),
        contains('Porch Switch has no target-temperature control'),
      );
    });

    test('position on a selected endpoint without it answers a targeted '
        'error', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Выключатель', 'position': 50, 'serviceIndex': 1},
        null,
        null,
      );
      expect(home.writeCalls, isEmpty);
      expect(
        _textOf(result),
        contains('service "Right" (idx 1) has no "position" control'),
      );
    });

    test('active on a selected endpoint without on/off answers a targeted '
        'error', () async {
      final home = FakeHomeApi(accessories: [twoGang]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {'match': 'Выключатель', 'active': true, 'serviceIndex': 0},
        null,
        null,
      );
      expect(home.powerCalls, isEmpty);
      expect(
        _textOf(result),
        contains('service "Left" (idx 0) has no "on/off" control'),
      );
    });

    test('a non-boolean active is rejected loudly', () async {
      final home = FakeHomeApi(accessories: [tvAccessory]);
      final tool = homeSetTool(home);
      await expectLater(
        tool.execute(const {'match': 'Apple TV', 'active': 'yes'}, null, null),
        throwsA(isA<StateError>()),
      );
      expect(home.powerCalls, isEmpty);
    });

    test('color together with hue is a validation error (AC6)', () async {
      final home = FakeHomeApi(accessories: [strip]);
      final tool = homeSetTool(home);
      final result = await tool.execute(
        const {
          'match': 'Лента',
          'color': '#ff8800',
          'hue': 120,
          'saturation': 50,
        },
        null,
        null,
      );
      expect(home.writeCalls, isEmpty);
      expect(_textOf(result), contains('not both'));
    });
  });
}
