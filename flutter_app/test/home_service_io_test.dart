// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/services/home_service.dart';
import 'package:fa/services/home_service_io.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('fah/home');
  final calls = <String, Map<Object?, Object?>>{};
  Object? Function(String method, Object? args)? handler;

  setUp(() {
    // Open the platform gate: the plumbing under test must run on every
    // runner (the real gate is Platform.isIOS).
    MethodChannelHomeApi.platformGateForTest = true;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          calls[call.method] = call.arguments as Map<Object?, Object?>? ?? {};
          if (handler == null) return null;
          return handler!(call.method, call.arguments);
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    MethodChannelHomeApi.platformGateForTest = null;
    calls.clear();
    handler = null;
  });

  group('channel plumbing (UT-2)', () {
    test('writeCharacteristic forwards the service selector fields',
        () async {
      const api = MethodChannelHomeApi();
      await api.writeCharacteristic(
        id: 'a-gang',
        type: hkOn,
        value: true,
        name: 'Выключатель',
        room: 'Hall',
        serviceIndex: 1,
        serviceName: 'Right',
        serviceType: hkSwitchService,
      );
      final args = calls['writeCharacteristic']!;
      expect(args['id'], 'a-gang');
      expect(args['type'], hkOn);
      expect(args['value'], true);
      expect(args['name'], 'Выключатель');
      expect(args['room'], 'Hall');
      expect(args['serviceIndex'], 1);
      expect(args['serviceName'], 'Right');
      expect(args['serviceType'], hkSwitchService);
    });

    test('writeCharacteristic omits absent selector fields', () async {
      const api = MethodChannelHomeApi();
      await api.writeCharacteristic(id: 'a-light', type: hkOn, value: true);
      final args = calls['writeCharacteristic']!;
      expect(args.containsKey('serviceIndex'), isFalse);
      expect(args.containsKey('serviceName'), isFalse);
      expect(args.containsKey('serviceType'), isFalse);
    });

    test('setPower/setBrightness/setTargetTemperature forward selectors',
        () async {
      const api = MethodChannelHomeApi();
      await api.setPower(
        id: 'a-gang',
        on: true,
        name: 'Выключатель',
        room: 'Hall',
        serviceIndex: 0,
        serviceName: 'Left',
      );
      expect(calls['setPower']!['serviceIndex'], 0);
      expect(calls['setPower']!['serviceName'], 'Left');
      expect(calls['setPower']!['on'], true);
      await api.setBrightness(
        id: 'a-strip',
        value: 40,
        serviceIndex: 0,
        serviceType: hkLightbulbService,
      );
      expect(calls['setBrightness']!['serviceIndex'], 0);
      expect(calls['setBrightness']!['serviceType'], hkLightbulbService);
      expect(calls['setBrightness']!['value'], 40);
      await api.setTargetTemperature(
        id: 'a-thermo',
        celsius: 21.5,
        serviceIndex: 2,
      );
      expect(calls['setTargetTemperature']!['serviceIndex'], 2);
      expect(calls['setTargetTemperature']!['celsius'], 21.5);
    });

    test('listAccessories answers the parsed fixture payloads (AC1)', () async {
      const api = MethodChannelHomeApi();
      handler = (method, args) => twoGangSwitchPayload;
      final accessories = await api.listAccessories();
      expect(accessories, hasLength(1));
      final accessory = accessories.single;
      expect(accessory.services, hasLength(2));
      final (left, right) = (accessory.services[0], accessory.services[1]);
      expect(left.index, 0);
      expect(left.name, 'Left');
      expect(right.index, 1);
      expect(right.name, 'Right');
      expect(homeServiceState(left).power, isFalse);
      expect(homeServiceState(right).power, isTrue);
    });
  });

  group('payload fixtures survive parsing (UT-2)', () {
    test('curtain fixture: WindowCovering with current/target position',
        () async {
      const api = MethodChannelHomeApi();
      handler = (method, args) => curtainPayload;
      final curtain = (await api.listAccessories()).single;
      final service = curtain.services.single;
      expect(service.index, 0);
      expect(service.name, 'Шторы');
      expect(homeSameUuid(service.type, hkWindowCoveringService), isTrue);
      final state = homeServiceState(service);
      expect(state.currentPosition, 40.0);
      expect(state.targetPosition, 40.0);
      expect(
        service.characteristics
            .firstWhere((c) => homeSameUuid(c.type, hkTargetPosition))
            .writable,
        isTrue,
      );
    });

    test('TV + inputs fixture: Television/Active/ActiveIdentifier and '
        'InputSource identifiers (AC5)', () async {
      const api = MethodChannelHomeApi();
      handler = (method, args) => tvPayload;
      final tv = (await api.listAccessories()).single;
      expect(tv.services, hasLength(3));
      final television = tv.services[0];
      expect(homeSameUuid(television.type, hkTelevisionService), isTrue);
      final state = homeServiceState(television);
      expect(state.active, isTrue);
      expect(state.activeIdentifier, 2);
      final inputs = tv.services.sublist(1);
      expect(inputs.every((s) => homeSameUuid(s.type, hkInputSourceService)),
          isTrue);
      expect(
        [for (final input in inputs) homeServiceState(input).identifier],
        [2, 3],
      );
    });

    test('color light fixture: power/brightness/hue/saturation/color '
        'temperature survive (AC6)', () async {
      const api = MethodChannelHomeApi();
      handler = (method, args) => colorLightPayload;
      final light = (await api.listAccessories()).single;
      final state = homeServiceState(light.services.single);
      expect(state.power, isTrue);
      expect(state.brightness, 70);
      expect(state.hue, 30.0);
      expect(state.saturation, 50.0);
      expect(state.colorTemperature, 300.0);
    });

    test('legacy single-service payload (no index keys) still parses '
        '(REG-2)', () async {
      const api = MethodChannelHomeApi();
      handler = (method, args) => legacyPayload;
      final legacy = (await api.listAccessories()).single;
      expect(legacy.isOn, isTrue);
      expect(legacy.brightness, 80);
      expect(legacy.services.single.index, 0);
      expect(homeServiceState(legacy.services.single).power, isTrue);
      expect(homeServiceState(legacy.services.single).brightness, 80);
    });
  });
}

// ── Payload fixtures (the native list/read map shape) ────────────────────

const twoGangSwitchPayload = [
  {
    'id': 'a-gang',
    'name': 'Выключатель',
    'room': 'Hall',
    'homeName': 'My Home',
    'category': 'switch',
    'reachable': true,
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
  },
];

const curtainPayload = [
  {
    'id': 'a-curtain',
    'name': 'Шторы',
    'room': 'Living Room',
    'homeName': 'My Home',
    'category': 'windowcovering',
    'reachable': true,
    'services': [
      {
        'index': 0,
        'type': '0008C-000-100-800-0026BB765291',
        'name': 'Шторы',
        'characteristics': [
          {
            'type': '0006D-000-100-800-0026BB765291',
            'value': 40,
            'readable': true,
            'writable': false,
          },
          {
            'type': '0007C-000-100-800-0026BB765291',
            'value': 40,
            'readable': true,
            'writable': true,
          },
        ],
      },
    ],
  },
];

const tvPayload = [
  {
    'id': 'a-tv',
    'name': 'Apple TV',
    'room': 'Living Room',
    'homeName': 'My Home',
    'category': 'television',
    'reachable': true,
    'services': [
      {
        'index': 0,
        'type': '000D8-000-100-800-0026BB765291',
        'name': 'Television',
        'characteristics': [
          {
            'type': '000B0-000-100-800-0026BB765291',
            'value': true,
            'readable': true,
            'writable': true,
          },
          {
            'type': '000E7-000-100-800-0026BB765291',
            'value': 2,
            'readable': true,
            'writable': true,
          },
        ],
      },
      {
        'index': 1,
        'type': '000D9-000-100-800-0026BB765291',
        'name': 'HDMI 1',
        'characteristics': [
          {
            'type': '000E6-000-100-800-0026BB765291',
            'value': 2,
            'readable': true,
            'writable': false,
          },
        ],
      },
      {
        'index': 2,
        'type': '000D9-000-100-800-0026BB765291',
        'name': 'HDMI 2',
        'characteristics': [
          {
            'type': '000E6-000-100-800-0026BB765291',
            'value': 3,
            'readable': true,
            'writable': false,
          },
        ],
      },
    ],
  },
];

const colorLightPayload = [
  {
    'id': 'a-strip',
    'name': 'Лента',
    'room': 'Bedroom',
    'homeName': 'My Home',
    'category': 'lightbulb',
    'reachable': true,
    'isOn': true,
    'brightness': 70,
    'services': [
      {
        'index': 0,
        'type': '00043-000-100-800-0026BB765291',
        'name': 'Lightbulb',
        'characteristics': [
          {
            'type': '00025-000-100-800-0026BB765291',
            'value': true,
            'readable': true,
            'writable': true,
          },
          {
            'type': '0008-000-100-800-0026BB765291',
            'value': 70,
            'readable': true,
            'writable': true,
          },
          {
            'type': '00013-000-100-800-0026BB765291',
            'value': 30.0,
            'readable': true,
            'writable': true,
          },
          {
            'type': '0002F-000-100-800-0026BB765291',
            'value': 50.0,
            'readable': true,
            'writable': true,
          },
          {
            'type': '000CE-000-100-800-0026BB765291',
            'value': 300.0,
            'readable': true,
            'writable': true,
          },
        ],
      },
    ],
  },
];

const legacyPayload = [
  {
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
  },
];
