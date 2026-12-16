import 'dart:async';
import 'dart:convert';
import 'dart:js_interop';
import 'dart:js_interop_unsafe';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

import '../web_cpu/cpu_codec.dart';

@JS('__fahDriveLoad')
external JSPromise<JSObject?> _loadJs(String scopeKey);

@JS('__fahDriveSave')
external JSPromise<JSObject> _saveJs(
  String scopeKey,
  int expectedRevision,
  String payloadJson,
);

/// IndexedDB compare-and-swap store shared by browser tabs. Remote providers
/// remain injected; this class only persists account-scoped sync metadata and
/// self-contained pending operations.
final class IdbDriveSyncStore implements DriveSyncStore {
  IdbDriveSyncStore({WebCpuCodec? cpuCodec})
    : _cpuCodec = cpuCodec ?? WebCpuCodec();

  final WebCpuCodec _cpuCodec;

  // JSON offload is asynchronous. Chain saves so concurrent callers still
  // reach the IndexedDB CAS in invocation order instead of allowing a small
  // local encode to overtake a large worker encode. Errors do not poison the
  // queue, and each individual CAS result keeps its original revision/error.
  Future<void> _saveQueue = Future<void>.value();

  @override
  Future<DriveWorkspaceSnapshot> load(String scopeKey) async {
    final raw = (await _loadJs(scopeKey).toDart).dartify();
    if (raw == null) return DriveWorkspaceSnapshot.empty(scopeKey);
    return _decode(raw);
  }

  @override
  Future<DriveWorkspaceSnapshot> save(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) {
    final result = _saveQueue.then(
      (_) => _saveSerialized(
        snapshot,
        expectedStorageRevision: expectedStorageRevision,
      ),
    );
    _saveQueue = result.then<void>(
      (_) {},
      onError: (Object error, StackTrace stackTrace) {},
    );
    return result;
  }

  Future<DriveWorkspaceSnapshot> _saveSerialized(
    DriveWorkspaceSnapshot snapshot, {
    required int expectedStorageRevision,
  }) async {
    try {
      // Leave pending-operation bytes typed until the codec: the worker
      // Base64-encodes them too, while the default payloadJson() contract
      // remains unchanged for MemoryDriveSyncStore and other callers.
      final payloadJson = await _cpuCodec.encodeJson(
        snapshot.payloadJson(base64EncodeBytes: false),
      );
      final raw = (await _saveJs(
        snapshot.scopeKey,
        expectedStorageRevision,
        payloadJson,
      ).toDart).dartify();
      return _decode(raw);
    } catch (error) {
      if (_isConcurrencyRejection(error)) {
        throw DriveStoreConcurrencyException(snapshot.scopeKey);
      }
      rethrow;
    }
  }

  /// Optional owner hook; idle cleanup also terminates a lazy worker when the
  /// store has no lifecycle owner. Pending CAS writes finish before disposal.
  Future<void> dispose() async {
    await _saveQueue;
    await _cpuCodec.dispose();
  }

  /// The `drive_store.js` CAS rejects with
  /// `{name: 'DriveStoreConcurrency', current: <revision>}`. Under dart2js
  /// the rejected plain JS object surfaces as a `JSObject` whose Dart
  /// `toString()` is `[object Object]` (gh-2635 E2E caught the string
  /// contains-check silently never matching, so a cross-tab CAS conflict
  /// leaked as an untyped JS error), so the name is read through interop.
  /// The map and string shapes stay for other runtimes' dartify paths.
  static bool _isConcurrencyRejection(Object? error) {
    if (error is Map) return error['name'] == 'DriveStoreConcurrency';
    final JSAny? any = error as JSAny?;
    if (any.isA<JSObject>()) {
      final name = (any as JSObject).getProperty('name'.toJS) as JSString?;
      return name?.toDart == 'DriveStoreConcurrency';
    }
    return '$error'.contains('DriveStoreConcurrency');
  }

  DriveWorkspaceSnapshot _decode(Object? raw) {
    if (raw is! Map) {
      throw const FormatException('invalid IndexedDB drive record');
    }
    final revision = raw['storageRevision'];
    if (revision is! num || revision < 1) {
      throw const FormatException('invalid drive storage revision');
    }
    final payload = jsonDecode(raw['payloadJson']! as String);
    return DriveWorkspaceSnapshot.fromPayload(
      (payload as Map).cast<String, Object?>(),
      storageRevision: revision.toInt(),
    );
  }
}
