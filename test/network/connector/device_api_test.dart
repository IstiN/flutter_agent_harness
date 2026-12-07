// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'dart:convert';

import 'package:flutter_agent_harness/src/network/connector/device_api.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:test/test.dart';

void main() {
  group('DeviceEnrollmentClient.deleteDevice (DELETE /api/devices/{id})', () {
    late List<http.Request> requests;
    late DeviceEnrollmentClient client;

    setUp(() {
      requests = [];
    });

    DeviceEnrollmentClient withResponse(
      Future<http.Response> Function(http.Request) respond,
    ) {
      final mock = MockClient((request) async {
        requests.add(request);
        return respond(request);
      });
      return DeviceEnrollmentClient(httpClient: mock);
    }

    test(
      'DELETEs the id with the account JWT and echoes the server row',
      () async {
        client = withResponse(
          (_) async => http.Response(
            jsonEncode({
              'deviceId': '750f324b46ea',
              'name': 'EPBYGROW03B0',
              'friendlyName': 'clone',
              'revokedAt': '2026-12-03T10:00:00Z',
            }),
            200,
          ),
        );
        final row = await client.deleteDevice(
          baseUrl: 'https://relay.test/',
          jwt: 'account-jwt',
          deviceId: '750f324b46ea',
        );
        final request = requests.single;
        expect(request.method, 'DELETE');
        expect(
          request.url.toString(),
          'https://relay.test/api/devices/750f324b46ea',
        );
        expect(request.headers['authorization'], 'Bearer account-jwt');
        expect(row, isNotNull);
        expect(row!.deviceId, '750f324b46ea');
        expect(row.displayName, 'clone');
        expect(row.revokedAt, DateTime.utc(2026, 12, 3, 10));
      },
    );

    test('an empty 204 body is a successful delete (null row)', () async {
      client = withResponse((_) async => http.Response('', 204));
      expect(
        await client.deleteDevice(
          baseUrl: 'https://relay.test',
          jwt: 'account-jwt',
          deviceId: 'abc',
        ),
        isNull,
      );
    });

    test(
      '401 / 403 / 404 are worded for the owner and keep their status',
      () async {
        final cases = {
          401: 'run fa network login',
          403: 'does not own device abc',
          404: 'no device abc on the server (already revoked?)',
        };
        for (final entry in cases.entries) {
          client = withResponse(
            (_) async => http.Response(
              jsonEncode({
                'error': {'code': 'rejected'},
              }),
              entry.key,
            ),
          );
          Object? failure;
          try {
            await client.deleteDevice(
              baseUrl: 'https://relay.test',
              jwt: 'account-jwt',
              deviceId: 'abc',
            );
          } on Object catch (error) {
            failure = error;
          }
          expect(
            failure,
            isA<DeviceEnrollmentException>(),
            reason: '${entry.key}',
          );
          final exception = failure as DeviceEnrollmentException;
          expect(exception.statusCode, entry.key);
          expect(exception.message, contains(entry.value));
          expect(
            exception.message,
            isNot(contains('"error"')),
            reason: 'the raw body snippet gives way to the owner wording',
          );
        }
        expect(
          (cases.keys.contains(401)),
          isTrue,
          reason:
              'the 401 keeps its status: the refresh-and-retry seam reads it',
        );
      },
    );

    test(
      'a 401 rethrown keeps isUnauthorized for the caller\'s refresh retry',
      () async {
        client = withResponse((_) async => http.Response('{}', 401));
        try {
          await client.deleteDevice(
            baseUrl: 'https://relay.test',
            jwt: 'account-jwt',
            deviceId: 'abc',
          );
          fail('expected DeviceEnrollmentException');
        } on DeviceEnrollmentException catch (error) {
          expect(error.isUnauthorized, isTrue);
        }
      },
    );

    test(
      'other statuses pass through untouched (429 stays throttled)',
      () async {
        client = withResponse(
          (_) async => http.Response(
            jsonEncode({
              'error': {'code': 'throttled'},
            }),
            429,
            headers: {'retry-after': '60'},
          ),
        );
        try {
          await client.deleteDevice(
            baseUrl: 'https://relay.test',
            jwt: 'account-jwt',
            deviceId: 'abc',
          );
          fail('expected DeviceEnrollmentThrottledException');
        } on DeviceEnrollmentThrottledException catch (error) {
          expect(error.retryAfter, isNotNull);
        }
      },
    );
  });

  group('devicesWithIdPrefix', () {
    const devices = [
      DeviceSummary(deviceId: '750f324b46ea', name: 'EPBYGROW03B0'),
      DeviceSummary(deviceId: '750fab000000', name: 'iPhone'),
      DeviceSummary(deviceId: 'c5b0b2ce8241', name: 'EPBYGROW03B0'),
    ];

    test('one match resolves, several are candidates, none is empty', () {
      expect(
        devicesWithIdPrefix(devices, '750f3').single.deviceId,
        '750f324b46ea',
      );
      expect(devicesWithIdPrefix(devices, '750f'), hasLength(2));
      expect(devicesWithIdPrefix(devices, 'zzz'), isEmpty);
    });

    test(
      'case-insensitive (ids are hex) and trimmed; blank matches nothing',
      () {
        expect(devicesWithIdPrefix(devices, ' 750F324B '), hasLength(1));
        expect(devicesWithIdPrefix(devices, '   '), isEmpty);
      },
    );
  });

  group('roster session title wire bound', () {
    test(
      'long folder/session titles are clipped to the server 64-rune limit',
      () {
        final longTitle = List.filled(80, '😀').join();
        final row = DeviceRosterSession(
          id: 'sess-long',
          state: 'live',
          title: longTitle,
        );

        final wire = row.toJson()['title']! as String;
        expect(wire.runes.length, 64);
        expect(wire, '${List.filled(63, '😀').join()}…');
      },
    );

    test('a 64-rune title is preserved verbatim', () {
      final title = List.filled(64, 'x').join();
      final row = DeviceRosterSession(
        id: 'sess-64',
        state: 'live',
        title: title,
      );
      expect(row.toJson()['title'], title);
    });
  });
}
