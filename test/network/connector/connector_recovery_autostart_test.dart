// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

/// gh-2605 integration: the on-demand daemon recovery
/// (`ensureConnectorDaemonRunning`) backfills the launchd/systemd autostart
/// for legacy enrollments — the managed install runs BEFORE the unmanaged
/// direct spawn (it starts the managed daemon itself), a healthy daemon is
/// returned with zero lifecycle effects, and every failure degrades through
/// the existing bounded direct-spawn fallback. Real loopback daemon, fake
/// service manager — no `launchctl`/`systemctl` is ever contacted and the
/// developer's real agent is never touched.
library;

import 'dart:io';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:flutter_agent_harness/io.dart';
// Direct src import (NOT only the io.dart barrel): the recovery entry point
// is @internal and hidden from the barrel's public API (gh-2605 rework, the
// #2546 W1-1 rule) — tests import the library directly.
import 'package:flutter_agent_harness/src/network/connector/connector_daemon_recovery_io.dart';
import 'package:flutter_agent_harness/src/network/network_account.dart';
import 'package:test/test.dart';

import 'fake_device_server.dart';

const _device = NetworkDeviceCredentials(
  deviceId: 'dev-recovery-1',
  deviceToken: 'tok-device-1',
  personalNetworkId: 'net-personal',
);

/// Recording counters shared between the test and its injected seams.
final class _Recording {
  int installs = 0;
  final List<String> spawns = [];
}

/// A real [ConnectorAutostartBackfill] over recording seams; the scripted
/// install can simulate what `installAndStart()` effectively does (bring a
/// real loopback daemon up) or answer a typed failure.
ConnectorAutostartBackfill _recordingBackfill(
  Directory home, {
  required _Recording rec,
  AutoStartResult? outcome,
  Future<void> Function()? onInstall,
}) => ConnectorAutostartBackfill(
  homeDirectory: home.path,
  resolveExecutable: () => '/usr/local/bin/fa',
  packageVersion: () => '1.0.0',
  readStamp: () => null,
  writeStamp: (_) {},
  install: () async {
    rec.installs++;
    await onInstall?.call();
    return outcome ??
        const AutoStartInstalled(
          AutoStartServiceManager.launchd,
          definitionChanged: true,
        );
  },
);

void main() {
  late Directory home;

  setUp(() async {
    home = await Directory.systemTemp.createTemp('fa_recovery_test_');
  });

  tearDown(() async {
    if (home.existsSync()) await home.delete(recursive: true);
  });

  /// A real single-upstream daemon on loopback, serving [deviceId].
  Future<(MultiSessionConnectorHost, ConnectorDaemonServer)> realDaemon({
    String? deviceId,
  }) async {
    final server = FakeDeviceServer(rosterPayloadFor: (_) => {'devices': []})
      ..seedDevice(
        deviceId ?? _device.deviceId,
        deviceToken: _device.deviceToken,
        networks: const ['net-personal'],
      );
    final host = MultiSessionConnectorHost(
      device: NetworkDeviceCredentials(
        deviceId: deviceId ?? _device.deviceId,
        deviceToken: _device.deviceToken,
        personalNetworkId: 'net-personal',
      ),
      baseUrl: 'https://network.fa1.dev',
      ticketProvider: () async => 'ticket-1',
      transport: server.transport,
      rosterDebounce: Duration.zero,
      catalogPollInterval: Duration.zero,
    );
    final daemon = ConnectorDaemonServer(
      host: host,
      stateFile: connectorDaemonStateFile(home.path),
    );
    await daemon.start();
    return (host, daemon);
  }

  test('healthy daemon for this device: identity fast path — zero backfill '
      'installs, zero spawns', () async {
    final (host, daemon) = await realDaemon();
    addTearDown(daemon.stop);
    addTearDown(host.stop);
    final rec = _Recording();
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: _recordingBackfill(home, rec: rec),
      spawnDetached: (_) => fail('a live daemon must not spawn'),
      probeBudget: const Duration(milliseconds: 300),
    );
    expect(state, isNotNull);
    expect(state!.deviceId, _device.deviceId);
    expect(rec.installs, 0);
  });

  test('legacy enrollment: the managed install runs first and its daemon '
      'answers — no direct child spawned', () async {
    final rec = _Recording();
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: _recordingBackfill(home, rec: rec),
      spawnDetached: (_) => fail('a managed start must not direct-spawn'),
      probeBudget: const Duration(milliseconds: 300),
    );
    expect(state, isNull, reason: 'the fake install started no daemon');
    expect(rec.installs, 1);
    expect(rec.spawns, isEmpty);
  });

  test('managed install starts a real daemon: recovery returns the '
      'expected device and never spawns', () async {
    final rec = _Recording();
    // What a real managed install does: the service manager starts the
    // daemon — here the fake install brings a real loopback daemon up.
    (MultiSessionConnectorHost, ConnectorDaemonServer)? managed;
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: _recordingBackfill(
        home,
        rec: rec,
        onInstall: () async {
          managed = await realDaemon();
        },
      ),
      spawnDetached: (_) => fail('no direct child next to the managed one'),
      probeBudget: const Duration(milliseconds: 800),
    );
    addTearDown(managed!.$1.stop);
    addTearDown(managed!.$2.stop);
    expect(state, isNotNull);
    expect(state!.deviceId, _device.deviceId);
    expect(rec.installs, 1);
    expect(rec.spawns, isEmpty);
  });

  test('managed install fails: the bounded direct-spawn fallback still '
      'runs', () async {
    final rec = _Recording();
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: _recordingBackfill(
        home,
        rec: rec,
        outcome: const AutoStartFailed('launchctl: bootstrap failed'),
      ),
      spawnDetached: rec.spawns.add,
      resolveExe: () => '/usr/local/bin/fa',
      probeBudget: const Duration(milliseconds: 300),
    );
    expect(rec.installs, 1);
    expect(rec.spawns, ['/usr/local/bin/fa'], reason: 'legacy fallback used');
    expect(state, isNull, reason: 'the fake spawn started nothing real');
  });

  test('no backfill seam (null): recovery behaves exactly as before — one '
      'direct spawn attempt', () async {
    final rec = _Recording();
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: null,
      spawnDetached: rec.spawns.add,
      resolveExe: () => '/usr/local/bin/fa',
      probeBudget: const Duration(milliseconds: 300),
    );
    expect(rec.spawns, ['/usr/local/bin/fa']);
    expect(state, isNull);
  });

  test('an empty resolved executable aborts before spawning anything '
      '(dart run has no spawnable binary of its own)', () async {
    final spawned = <String>[];
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: null,
      spawnDetached: spawned.add,
      resolveExe: () => '',
      probeBudget: const Duration(milliseconds: 300),
    );
    expect(spawned, isEmpty);
    expect(state, isNull);
  });

  test('daemon alive for ANOTHER device: not returned, recovery proceeds '
      '(probe stays per-device)', () async {
    final (host, daemon) = await realDaemon(deviceId: 'dev-other-machine');
    addTearDown(daemon.stop);
    addTearDown(host.stop);
    final rec = _Recording();
    final state = await ensureConnectorDaemonRunning(
      homeDirectory: home.path,
      deviceId: _device.deviceId,
      autostartBackfill: _recordingBackfill(home, rec: rec),
      spawnDetached: rec.spawns.add,
      resolveExe: () => '/usr/local/bin/fa',
      probeBudget: const Duration(milliseconds: 300),
    );
    expect(state, isNull);
    expect(rec.installs, 1);
    expect(rec.spawns, ['/usr/local/bin/fa']);
  });
}
