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

/// One HomeKit service of an accessory with its characteristics.
typedef HomeServiceInfo = ({
  String type,
  String name,
  List<HomeCharacteristic> characteristics,
});

/// One HomeKit accessory. [category] is one of `lightbulb`, `switch`,
/// `outlet`, `thermostat`, or the raw HomeKit category type for anything
/// else. The state fields are present only when the accessory exposed the
/// matching characteristic: [isOn] (power state), [brightness] (0–100),
/// [targetTemperature] (°C). [services] is the full service/characteristic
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
  /// routing note on [setPower]).
  Future<void> writeCharacteristic({
    required String id,
    required String type,
    required Object value,
    String? name,
    String? room,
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
  Future<void> setPower({
    required String id,
    required bool on,
    String? name,
    String? room,
  });

  /// Sets the brightness (0–100) of the accessory with [id]; [name]/[room]
  /// disambiguate duplicate bridge ids (see [setPower]).
  Future<void> setBrightness({
    required String id,
    required int value,
    String? name,
    String? room,
  });

  /// Sets the target temperature (°C) of the accessory with [id];
  /// [name]/[room] disambiguate duplicate bridge ids (see [setPower]).
  Future<void> setTargetTemperature({
    required String id,
    required double celsius,
    String? name,
    String? room,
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
