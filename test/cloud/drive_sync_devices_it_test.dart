import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

import 'drive_sync_lazy_test.dart' show LazyFakeProvider;

/// utf8 view over the shared fake's record bytes (LazyFakeProvider keeps
/// the record type private; the bytes field is plain data).
String textAt(LazyFakeProvider provider, String path) =>
    utf8.decode(provider.records[path]!.bytes);

/// gh-2631 T7 — the integration picture over the substrate: two engines
/// (device A/B) over ONE shared provider namespace, the whole-sandbox
/// mount (memory/, apps/, uploads), cross-device placeholders +
/// hydrate-on-read, tombstones, concurrent-edit conflicts, quota failure,
/// the identity-switch fence, and append-storm coalescing.
void main() {
  const tenant = CloudIdentity(
    tenantId: 'tenant-a',
    subject: 'subject-a',
    deviceId: 'device-a',
    authGeneration: 1,
  );
  const tenantB = CloudIdentity(
    tenantId: 'tenant-a',
    subject: 'subject-a',
    deviceId: 'device-b',
    authGeneration: 1,
  );

  DriveMountScope scopeFor(CloudIdentity identity) =>
      DriveMountScope.forIdentity(
        providerId: 'fake-drive',
        // One CONNECTION namespace — cross-device sync is the same account
        // store; the deviceId lives on the identity fence, not the scope.
        connectionId: 'connection-1',
        identity: identity,
      );

  Future<
    (DriveSyncEngine, MemoryDriveSyncStore, MemoryExecutionEnv, HydratingEnv)
  >
  device({
    required LazyFakeProvider provider,
    required CloudIdentity identity,
  }) async {
    final store = MemoryDriveSyncStore();
    final inner = MemoryExecutionEnv();
    final engine = DriveSyncEngine(
      provider: provider,
      store: store,
      env: inner,
      mode: DriveSyncMode.lazy,
      operationId: () =>
          'op-${identity.deviceId}-${DateTime.now().microsecondsSinceEpoch}',
    );
    final env = HydratingEnv(
      inner: inner,
      engine: engine,
      scope: scopeFor(identity),
      identity: identity,
      sandboxRoot: '/',
    );
    return (engine, store, inner, env);
  }

  Uint8List bytesOf(String text) => Uint8List.fromList(utf8.encode(text));

  test('IT-DEV-1: a memory/ write on A appears on B as a cloud-only '
      'placeholder and hydrates on read exactly once', () async {
    final provider = LazyFakeProvider();
    final (engineA, _, _, envA) = await device(
      provider: provider,
      identity: tenant,
    );
    final (engineB, storeB, _, envB) = await device(
      provider: provider,
      identity: tenantB,
    );

    // Device A: the agent writes a memory file.
    await envA.writeFile('/memory/long-term.md', 'user prefers dark UI');
    await engineA.flush(scopeFor(tenant), tenant);

    // Device B: pull brings the placeholder with zero downloads.
    final pulled = await engineB.pull(scopeFor(tenantB), tenantB);
    final placeholder = pulled.files['/drive/memory/long-term.md'];
    expect(placeholder, isNotNull);
    expect(placeholder!.status, DriveSyncStatus.cloudOnly);
    expect(placeholder.contentLocal, isFalse);
    expect(placeholder.size, 'user prefers dark UI'.length);
    expect(provider.downloadCalls, 0);

    // The Files listing on B presents it with cloud metadata.
    final listing = await envB.listDir('/memory');
    final info = listing.getOrThrow().firstWhere(
      (file) => file.name == 'long-term.md',
    );
    expect(info.size, 'user prefers dark UI'.length);

    // First read hydrates once; second read is local (AC1).
    final content = await envB.readTextFile('/memory/long-term.md');
    expect(content.getOrThrow(), 'user prefers dark UI');
    expect(provider.downloadCalls, 1);
    final again = await envB.readTextFile('/memory/long-term.md');
    expect(again.getOrThrow(), 'user prefers dark UI');
    expect(provider.downloadCalls, 1);
    final hydrated = await storeB.load(scopeFor(tenantB).mountKey);
    expect(hydrated.files['/drive/memory/long-term.md']!.contentLocal, isTrue);
  });

  test(
    'IT-DEV-2: apps/ writes sync the same way (whole-sandbox scope)',
    () async {
      final provider = LazyFakeProvider();
      final (engineA, _, _, envA) = await device(
        provider: provider,
        identity: tenant,
      );
      final (engineB, _, _, envB) = await device(
        provider: provider,
        identity: tenantB,
      );

      await envA.writeFile('/apps/board/state.json', '{"items":[]}');
      await engineA.flush(scopeFor(tenant), tenant);
      await engineB.pull(scopeFor(tenantB), tenantB);
      final content = await envB.readTextFile('/apps/board/state.json');
      expect(content.getOrThrow(), '{"items":[]}');
    },
  );

  test('IT-DEV-3: a delete on B tombstones the row on A', () async {
    final provider = LazyFakeProvider();
    final (engineA, storeA, _, envA) = await device(
      provider: provider,
      identity: tenant,
    );
    final (engineB, _, _, envB) = await device(
      provider: provider,
      identity: tenantB,
    );

    await envA.writeFile('/memory/scratch.md', 'gone soon');
    await engineA.flush(scopeFor(tenant), tenant);
    await engineB.pull(scopeFor(tenantB), tenantB);
    await envB.readTextFile('/memory/scratch.md'); // hydrated on B

    // B deletes through the env — the capture enqueues the tombstone.
    await envB.remove('/memory/scratch.md');
    await engineB.flush(scopeFor(tenantB), tenantB);

    // A's next pull applies the deletion: A's hydrated row keeps the
    // synced record (the eager deleted-fence shape) but the sandbox bytes
    // are removed through the deferred mutation.
    await engineA.pull(scopeFor(tenant), tenant);
    final snapshotA = await storeA.load(scopeFor(tenant).mountKey);
    expect(
      snapshotA.files['/drive/memory/scratch.md']!.status,
      DriveSyncStatus.synced,
    );
    final stillThere = await envA.exists('/memory/scratch.md');
    expect(stillThere.getOrThrow(), isFalse);
  });

  test('IT-DEV-4: concurrent edits conflict explicitly; both resolutions '
      'work (AC2)', () async {
    final provider = LazyFakeProvider();
    final (engineA, _, _, envA) = await device(
      provider: provider,
      identity: tenant,
    );
    final (engineB, _, _, envB) = await device(
      provider: provider,
      identity: tenantB,
    );

    // Both devices start from the same remote revision.
    provider.seed(DrivePath.parse('/drive/memory/doc.md'), bytesOf('base'));
    await engineA.pull(scopeFor(tenant), tenant);
    await engineB.pull(scopeFor(tenantB), tenantB);

    // Concurrent local edits (both dirty against r1).
    await envA.writeFile('/memory/doc.md', 'A version');
    await envB.writeFile('/memory/doc.md', 'B version');
    final wonA = await engineA.flush(scopeFor(tenant), tenant);
    expect(wonA.files['/drive/memory/doc.md']!.status, DriveSyncStatus.synced);

    // B's conditional upload hits the moved revision: the flush records
    // the EXPLICIT conflict (never an overwrite). No raw pull here — the
    // controller only pulls when no conflict dominates (the AC2 dance).
    final conflictedB = await engineB.flush(scopeFor(tenantB), tenantB);
    expect(
      conflictedB.files['/drive/memory/doc.md']!.status,
      DriveSyncStatus.conflict,
    );
    // B's local bytes are intact behind the conflict.
    final bContent = await envB.readTextFile('/memory/doc.md');
    expect(bContent.getOrThrow(), 'B version');

    // Resolution 1 — keep-local: B's bytes push and become remote truth.
    await engineB.resolveConflictKeepLocal(
      scopeFor(tenantB),
      tenantB,
      DrivePath.parse('/drive/memory/doc.md'),
    );
    final pushedB = await engineB.flush(scopeFor(tenantB), tenantB);
    expect(
      pushedB.files['/drive/memory/doc.md']!.status,
      DriveSyncStatus.synced,
    );
    expect(textAt(provider, '/drive/memory/doc.md'), 'B version');

    // Resolution 2 — accept-remote, exercised from A: A's own dirty edit
    // races B's newer remote revision (r3), the flush fences it into the
    // explicit conflict, and the resolution pulls the remote bytes.
    await envA.writeFile('/memory/doc.md', 'A strikes back');
    final racedA = await engineA.flush(scopeFor(tenant), tenant);
    expect(
      racedA.files['/drive/memory/doc.md']!.status,
      DriveSyncStatus.conflict,
      reason: 'a dirty path racing a remote move fences into a conflict',
    );
    final acceptedA = await engineA.resolveConflictAcceptRemote(
      scopeFor(tenant),
      tenant,
      DrivePath.parse('/drive/memory/doc.md'),
    );
    expect(
      acceptedA.files['/drive/memory/doc.md']!.status,
      DriveSyncStatus.synced,
    );
    final remoteContent = await envA.readTextFile('/memory/doc.md');
    expect(remoteContent.getOrThrow(), 'B version');
  });

  test('IT-DEV-5: an upload quota failure leaves local bytes intact and a '
      'retry after space frees syncs (AC6)', () async {
    final provider = _QuotaFaultProvider();
    final (engineA, storeA, _, envA) = await device(
      provider: provider,
      identity: tenant,
    );

    await envA.writeFile('/memory/big.md', 'payload');
    await expectLater(engineA.flush(scopeFor(tenant), tenant), completes);
    final snapshot = await storeA.load(scopeFor(tenant).mountKey);
    final state = snapshot.files['/drive/memory/big.md']!;
    expect(state.status, DriveSyncStatus.quotaExceeded);
    expect(state.dirty, isTrue, reason: 'retryable after space frees');
    expect(
      (await engineA.env.exists('/drive/memory/big.md')).getOrThrow(),
      isTrue,
      reason: 'local bytes intact',
    );
    expect(provider.uploadCalls, 1);

    // Space frees → the retry syncs.
    provider.quotaFault = false;
    await engineA.flush(scopeFor(tenant), tenant);
    final after = await storeA.load(scopeFor(tenant).mountKey);
    expect(after.files['/drive/memory/big.md']!.status, DriveSyncStatus.synced);
    expect(textAt(provider, '/drive/memory/big.md'), 'payload');
  });

  test(
    'IT-DEV-6: an append storm coalesces into ONE pending op (R5.2)',
    () async {
      final provider = LazyFakeProvider();
      final (engineA, storeA, _, envA) = await device(
        provider: provider,
        identity: tenant,
      );

      // Five appends through the env — the captures coalesce into one op
      // carrying the merged content.
      for (var i = 0; i < 5; i++) {
        await envA.appendFile('/memory/log.md', 'line $i\n');
      }
      final snapshot = await storeA.load(scopeFor(tenant).mountKey);
      final pendingForPath = snapshot.pending
          .where((op) => op.path.absolute == '/drive/memory/log.md')
          .toList();
      expect(pendingForPath, hasLength(1));
      expect(utf8.decode(pendingForPath.single.bytes), contains('line 4'));

      await engineA.flush(scopeFor(tenant), tenant);
      expect(textAt(provider, '/drive/memory/log.md'), contains('line 4'));
    },
  );

  test('IT-DEV-8: write→delete→re-create replays in order (no tombstone '
      'of the re-created file)', () async {
    final provider = LazyFakeProvider();
    final (engineA, _, _, envA) = await device(
      provider: provider,
      identity: tenant,
    );
    final scope = scopeFor(tenant);

    provider.seed(DrivePath.parse('/drive/memory/churn.md'), bytesOf('v0'));
    await engineA.pull(scope, tenant);
    await envA.writeFile('/memory/churn.md', 'v1');
    await engineA.flush(scope, tenant);
    await envA.remove('/memory/churn.md');
    await envA.writeFile('/memory/churn.md', 'v2');
    await engineA.flush(scope, tenant);
    // The re-created file must land on the drive — not a tombstone.
    expect(textAt(provider, '/drive/memory/churn.md'), 'v2');
    expect(provider.records['/drive/memory/churn.md']!.item.deleted, isFalse);
  });

  test('IT-DEV-7: the identity fence blocks stale-generation flushes and '
      'refencePending releases them (AC4)', () async {
    final provider = LazyFakeProvider();
    final (engineA, storeA, _, envA) = await device(
      provider: provider,
      identity: tenant,
    );
    final scope = scopeFor(tenant);
    final uploadsBefore = provider.uploadCalls;

    // Queued under generation 1.
    await envA.writeFile('/memory/fenced.md', 'queued while signed out');
    final snapshot = await storeA.load(scope.mountKey);
    expect(snapshot.pending.single.authGeneration, 1);

    // A flush under an ADVANCED fence (the sign-in fence) refuses typed.
    final nextGeneration = tenant.nextGeneration();
    await expectLater(
      engineA.flush(scope, nextGeneration),
      throwsA(
        isA<DriveProviderException>().having(
          (error) => error.kind,
          'kind',
          DriveErrorKind.providerReauthRequired,
        ),
      ),
    );
    expect(provider.uploadCalls, uploadsBefore);

    // refencePending (the controller's signIn move) re-fences the queue
    // and the SAME payload flushes under the new generation.
    await engineA.refencePending(scope, nextGeneration);
    await engineA.flush(scope, nextGeneration);
    final flushed = await storeA.load(scope.mountKey);
    expect(flushed.pending, isEmpty);
    expect(
      textAt(provider, '/drive/memory/fenced.md'),
      'queued while signed out',
    );
  });
}

/// A provider whose first upload fails typed quotaExceeded (AC6), then
/// succeeds (space freed).
final class _QuotaFaultProvider extends LazyFakeProvider {
  bool quotaFault = true;

  @override
  Future<DriveResult<RemoteDriveItem>> upload(DriveUploadRequest r) async {
    uploadCalls++;
    if (quotaFault) {
      return const DriveResult.failure(
        DriveProviderException(
          DriveErrorKind.quotaExceeded,
          'file exceeds provider limit (7 > 4)',
        ),
      );
    }
    return super.upload(r);
  }
}
