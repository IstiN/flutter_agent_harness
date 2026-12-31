// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/home_service.dart';
import 'package:flutter_test/flutter_test.dart';

/// A two-gang switch fixture: ONE accessory, two `Switch` services, each
/// with its own `On` characteristic (bridge sub-devices look exactly like
/// this — gh-2874).
HomeAccessory twoGangSwitch() => HomeAccessory(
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
    _service(
      type: '00049-000-100-800-0026BB765291',
      name: 'Left',
      index: 0,
      characteristics: [
        (type: '00025-000-100-800-0026BB765291', value: false, readable: true, writable: true),
      ],
    ),
    _service(
      type: '00049-000-100-800-0026BB765291',
      name: 'Right',
      index: 1,
      characteristics: [
        (type: '00025-000-100-800-0026BB765291', value: true, readable: true, writable: true),
      ],
    ),
  ],
);

/// A curtain fixture: one `WindowCovering` service with current/target
/// position.
HomeAccessory curtain({String serviceType = '0008C-000-100-800-0026BB765291'}) =>
    HomeAccessory(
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
        _service(
          type: serviceType,
          name: 'Шторы',
          index: 0,
          characteristics: [
            (
              type: '0006D-000-100-800-0026BB765291',
              value: 40,
              readable: true,
              writable: false,
            ),
            (
              type: '0007C-000-100-800-0026BB765291',
              value: 40,
              readable: true,
              writable: true,
            ),
          ],
        ),
      ],
    );

/// An Apple TV fixture: a `Television` service (Active + ActiveIdentifier)
/// and two `InputSource` services with `Identifier` characteristics.
HomeAccessory appleTv() => HomeAccessory(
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
    _service(
      type: '000D8-000-100-800-0026BB765291',
      name: 'Television',
      index: 0,
      characteristics: [
        (type: '000B0-000-100-800-0026BB765291', value: true, readable: true, writable: true),
        (
          type: '000E7-000-100-800-0026BB765291',
          value: 2,
          readable: true,
          writable: true,
        ),
      ],
    ),
    _service(
      type: '000D9-000-100-800-0026BB765291',
      name: 'HDMI 1',
      index: 1,
      characteristics: [
        (
          type: '000E6-000-100-800-0026BB765291',
          value: 2,
          readable: true,
          writable: false,
        ),
      ],
    ),
    _service(
      type: '000D9-000-100-800-0026BB765291',
      name: 'HDMI 2',
      index: 2,
      characteristics: [
        (
          type: '000E6-000-100-800-0026BB765291',
          value: 3,
          readable: true,
          writable: false,
        ),
      ],
    ),
  ],
);

/// A color light fixture: lightbulb service with power/brightness/hue/
/// saturation/color temperature.
HomeAccessory colorLight() => HomeAccessory(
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
    _service(
      type: '00043-000-100-800-0026BB765291',
      name: 'Lightbulb',
      index: 0,
      characteristics: [
        (type: '00025-000-100-800-0026BB765291', value: true, readable: true, writable: true),
        (type: '0008-000-100-800-0026BB765291', value: 70, readable: true, writable: true),
        (type: '00013-000-100-800-0026BB765291', value: 30.0, readable: true, writable: true),
        (
          type: '0002F-000-100-800-0026BB765291',
          value: 50.0,
          readable: true,
          writable: true,
        ),
        (
          type: '000CE-000-100-800-0026BB765291',
          value: 300.0,
          readable: true,
          writable: true,
        ),
      ],
    ),
  ],
);

HomeServiceInfo _service({
  required String type,
  required String name,
  required int index,
  required List<HomeCharacteristic> characteristics,
}) =>
    (
      index: index,
      type: type,
      name: name,
      characteristics: characteristics,
    );

void main() {
  group('UUID matching', () {
    test('homeUuidBase extracts the base chunk', () {
      expect(
        homeUuidBase('0008C-000-100-800-0026BB765291'),
        '0008c',
      );
      expect(
        homeUuidBase('0000008C-0000-1000-8000-0026BB765291'),
        '0000008c',
      );
    });

    test('homeSameUuid matches across the Apple short and HAP long forms',
        () {
      expect(
        homeSameUuid(
          '0008C-000-100-800-0026BB765291',
          '0000008C-0000-1000-8000-0026BB765291',
        ),
        isTrue,
      );
      expect(
        homeSameUuid(
          '0000008C-0000-1000-8000-0026BB765291',
          '0000008C-0000-1000-8000-0026BB765291',
        ),
        isTrue,
      );
      expect(
        homeSameUuid(
          '0000008B-0000-1000-8000-0026BB765291',
          '0000008C-0000-1000-8000-0026BB765291',
        ),
        isFalse,
      );
    });
  });

  group('parseHomeAccessoryMap', () {
    test('two-gang switch fixture: ordered services carry index/name/type '
        'and independent power values (AC1)', () {
      final accessory = parseHomeAccessoryMap(const {
        'id': 'a-gang',
        'name': 'Выключатель',
        'room': 'Hall',
        'homeName': 'My Home',
        'category': 'switch',
        'reachable': true,
        'isOn': false,
        'services': [
          {
            'index': 0,
            'type': '00049-000-100-800-0026BB765291',
            'name': 'Left',
            'characteristics': [
              {
                'type': '00025-000-100-800-0026BB765291',
                'value': false,
                'readable': true,
                'writable': true,
              },
            ],
          },
          {
            'index': 1,
            'type': '00049-000-100-800-0026BB765291',
            'name': 'Right',
            'characteristics': [
              {
                'type': '00025-000-100-800-0026BB765291',
                'value': true,
                'readable': true,
                'writable': true,
              },
            ],
          },
        ],
      });
      expect(accessory.services, hasLength(2));
      final left = accessory.services[0];
      final right = accessory.services[1];
      expect(left.index, 0);
      expect(left.name, 'Left');
      expect(right.index, 1);
      expect(right.name, 'Right');
      expect(homeServiceState(left).power, isFalse);
      expect(homeServiceState(right).power, isTrue);
    });

    test('legacy payload without index/state still parses (REG-2) — index '
        'falls back to the array position', () {
      final accessory = parseHomeAccessoryMap(const {
        'id': 'a-light',
        'name': 'Ceiling Light',
        'room': 'Living Room',
        'homeName': 'My Home',
        'category': 'lightbulb',
        'reachable': true,
        'isOn': true,
        'brightness': 80,
        'services': [
          {
            'type': 'lightbulb',
            'name': 'Lightbulb',
            'characteristics': [
              {
                'type': 'powerState',
                'value': true,
                'readable': true,
                'writable': true,
              },
              {
                'type': 'brightness',
                'value': 80,
                'readable': true,
                'writable': true,
              },
            ],
          },
        ],
      });
      expect(accessory.isOn, isTrue);
      expect(accessory.brightness, 80);
      expect(accessory.services.single.index, 0);
      expect(homeServiceState(accessory.services.single).power, isTrue);
      expect(homeServiceState(accessory.services.single).brightness, 80);
    });
  });

  group('resolveHomeService', () {
    test('serviceIndex targets exactly one key; writing key 0 never means '
        'key 1 (AC2)', () {
      final resolution = resolveHomeService(
        twoGangSwitch(),
        characteristicTypes: [hkOn],
        serviceIndex: 1,
      );
      expect(resolution.error, isNull);
      expect(resolution.service!.name, 'Right');
    });

    test('serviceName targets the exact service', () {
      final resolution = resolveHomeService(
        twoGangSwitch(),
        characteristicTypes: [hkOn],
        serviceName: 'Left',
      );
      expect(resolution.service!.index, 0);
    });

    test('serviceType matches across the short/long UUID forms', () {
      final resolution = resolveHomeService(
        curtain(
          serviceType: '0000008C-0000-1000-8000-0026BB765291',
        ),
        characteristicTypes: [hkTargetPosition],
        serviceType: '0008C-000-100-800-0026BB765291',
      );
      expect(resolution.service!.index, 0);
    });

    test('single-service accessory without a selector resolves (legacy '
        'green)', () {
      final resolution = resolveHomeService(
        curtain(),
        characteristicTypes: [hkTargetPosition],
      );
      expect(resolution.error, isNull);
      expect(resolution.service!.index, 0);
    });

    test('multi-service accessory without a selector is ambiguous and '
        'lists every endpoint — never first-match (AC2)', () {
      final resolution = resolveHomeService(
        twoGangSwitch(),
        characteristicTypes: [hkOn],
      );
      expect(resolution.service, isNull);
      expect(resolution.error, contains('idx 0: Left'));
      expect(resolution.error, contains('idx 1: Right'));
      expect(resolution.error, contains('serviceIndex'));
    });

    test('duplicate service names: index disambiguates, name alone is '
        'ambiguous listing indexes (E1)', () {
      final accessory = HomeAccessory(
        id: 'a-dupe',
        name: 'Board',
        room: 'Hall',
        homeName: 'My Home',
        category: 'switch',
        reachable: true,
        isOn: null,
        brightness: null,
        targetTemperature: null,
        services: [
          _service(
            type: hkSwitchService,
            name: 'Key',
            index: 0,
            characteristics: [
              (type: hkOn, value: false, readable: true, writable: true),
            ],
          ),
          _service(
            type: hkSwitchService,
            name: 'Key',
            index: 1,
            characteristics: [
              (type: hkOn, value: true, readable: true, writable: true),
            ],
          ),
        ],
      );
      final byIndex = resolveHomeService(
        accessory,
        characteristicTypes: [hkOn],
        serviceName: 'Key',
        serviceIndex: 1,
      );
      expect(byIndex.service!.index, 1);
      final byName = resolveHomeService(
        accessory,
        characteristicTypes: [hkOn],
        serviceName: 'Key',
      );
      expect(byName.service, isNull);
      expect(byName.error, contains('idx 0'));
      expect(byName.error, contains('idx 1'));
    });

    test('selector out of range answers not_found (E2)', () {
      final resolution = resolveHomeService(
        twoGangSwitch(),
        characteristicTypes: [hkOn],
        serviceIndex: 5,
      );
      expect(resolution.service, isNull);
      expect(resolution.error, contains('not found'));
    });

    test('selected service without the characteristic answers unsupported '
        'naming the service and type (E3)', () {
      final resolution = resolveHomeService(
        twoGangSwitch(),
        characteristicTypes: [hkBrightness],
        serviceIndex: 0,
      );
      expect(resolution.service, isNull);
      expect(resolution.error, contains('Left'));
      expect(resolution.error, contains('brightness'));
    });

    test('unknown characteristic without selector answers not_found', () {
      final resolution = resolveHomeService(
        curtain(),
        characteristicTypes: [hkActiveIdentifier],
      );
      expect(resolution.service, isNull);
      expect(resolution.error, contains('not found'));
    });
  });

  group('homeServiceState', () {
    test('derives per-service endpoint state from characteristics', () {
      final state = homeServiceState(colorLight().services.single);
      expect(state.power, isTrue);
      expect(state.brightness, 70);
      expect(state.hue, 30.0);
      expect(state.saturation, 50.0);
      expect(state.colorTemperature, 300.0);
    });

    test('curtain state: current + target position', () {
      final state = homeServiceState(curtain().services.single);
      expect(state.currentPosition, 40.0);
      expect(state.targetPosition, 40.0);
    });

    test('television state: active + active identifier; inputs carry their '
        'identifiers (AC5)', () {
      final tv = appleTv();
      final tvState = homeServiceState(tv.services[0]);
      expect(tvState.active, isTrue);
      expect(tvState.activeIdentifier, 2);
      final input = homeServiceState(tv.services[1]);
      expect(input.identifier, 2);
    });
  });

  group('homeServiceKind / homeIsControllable', () {
    test('kinds', () {
      expect(homeServiceKind(twoGangSwitch().services[0]), 'switch');
      expect(homeServiceKind(curtain().services.single), 'curtain');
      expect(homeServiceKind(appleTv().services[0]), 'television');
      expect(homeServiceKind(appleTv().services[1]), 'input');
      expect(homeServiceKind(colorLight().services.single), 'light');
    });

    test('input sources are not independently controllable endpoints; '
        'switches are', () {
      expect(homeIsControllable(appleTv().services[1]), isFalse);
      expect(homeIsControllable(appleTv().services[0]), isTrue);
      expect(homeIsControllable(twoGangSwitch().services[0]), isTrue);
    });
  });

  group('validators', () {
    test('homePosition accepts 0–100 and rejects outside', () {
      expect(homePosition(50), 50.0);
      expect(homePosition(0), 0.0);
      expect(homePosition(100), 100.0);
      expect(() => homePosition(null), throwsStateError);
      expect(() => homePosition(101), throwsStateError);
      expect(() => homePosition(-1), throwsStateError);
    });

    test('homeHue accepts 0–360 and rejects outside', () {
      expect(homeHue(359.5), 359.5);
      expect(() => homeHue(null), throwsStateError);
      expect(() => homeHue(361), throwsStateError);
    });

    test('homeSaturation accepts 0–100 and rejects outside', () {
      expect(homeSaturation(100), 100.0);
      expect(() => homeSaturation(null), throwsStateError);
      expect(() => homeSaturation(100.5), throwsStateError);
    });

    test('homeColorHex converts #rrggbb to hue/saturation (AC6)', () {
      final orange = homeColorHex('#ff8800');
      expect(orange.hue, closeTo(32.0, 0.5));
      expect(orange.saturation, 100.0);
      final green = homeColorHex('#00ff00');
      expect(green.hue, 120.0);
      expect(green.saturation, 100.0);
      final white = homeColorHex('#ffffff');
      expect(white.hue, 0.0);
      expect(white.saturation, 0.0);
    });

    test('homeColorHex rejects malformed colors', () {
      expect(() => homeColorHex('nope'), throwsStateError);
      expect(() => homeColorHex('#12345'), throwsStateError);
      expect(() => homeColorHex(null), throwsStateError);
    });
  });
}
