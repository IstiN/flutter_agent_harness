import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';
import 'package:test/test.dart';

void main() {
  group('DriveProviderError taxonomy', () {
    test('conflict carries the current revision', () {
      const error = DriveConflictError('rev-7');
      expect(error.currentRevision, 'rev-7');
      expect(error, isA<DriveProviderError>());
    });

    test('quotaExceeded carries used and limit', () {
      const error = DriveQuotaExceededError(1073741824, 10737418240);
      expect(error.used, 1073741824);
      expect(error.limit, 10737418240);
    });

    test('each typed error is a DriveProviderError', () {
      final errors = <DriveProviderError>[
        const DriveConflictError('r'),
        const DriveQuotaExceededError(1, 2),
        const DriveGraceReadonlyError(),
        const DriveNotFoundError('f1'),
        const DriveUnauthenticatedError(),
        const DriveTooLargeError(1024),
        const DriveTransientError(503),
        const DriveInvalidResponseError('bad payload'),
        const DriveStaleCursorError(),
      ];
      for (final error in errors) {
        expect(error.message, isNotEmpty);
        expect('$error', contains(error.runtimeType.toString()));
      }
    });

    test('switch exhaustiveness compiles over the sealed set', () {
      const DriveProviderError error = DriveGraceReadonlyError();
      final kind = switch (error) {
        DriveConflictError() => 'conflict',
        DriveQuotaExceededError() => 'quota',
        DriveGraceReadonlyError() => 'grace',
        DriveNotFoundError() => 'notFound',
        DriveUnauthenticatedError() => 'unauthenticated',
        DriveTooLargeError() => 'tooLarge',
        DriveTransientError() => 'transient',
        DriveInvalidResponseError() => 'invalid',
        DriveStaleCursorError() => 'staleCursor',
      };
      expect(kind, 'grace');
    });
  });

  group('DriveUploadIntent', () {
    DriveUploadIntent intent({
      String path = '/a.txt',
      int size = 3,
      String sha256 =
          'aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa aa',
      String operationId = 'op-12345678',
      String? baseRevision,
    }) => DriveUploadIntent(
      path: path,
      size: size,
      sha256: sha256.replaceAll(' ', ''),
      operationId: operationId,
      baseRevision: baseRevision,
    );

    test('accepts a valid intent and keeps fields', () {
      final value = intent(baseRevision: 'rev-1');
      expect(value.path, '/a.txt');
      expect(value.size, 3);
      expect(value.baseRevision, 'rev-1');
      expect(value.operationId, 'op-12345678');
    });

    test('rejects invalid sha256, path and operationId', () {
      expect(() => intent(sha256: 'zz-not-hex'), throwsArgumentError);
      expect(() => intent(path: 'relative.txt'), throwsArgumentError);
      expect(() => intent(operationId: 'short'), throwsArgumentError);
      expect(() => intent(size: -1), throwsArgumentError);
    });
  });

  group('DriveItemMeta', () {
    test('withName recomputes the path suffix', () {
      const meta = DriveItemMeta(
        id: 'f1',
        path: '/docs/a.txt',
        name: 'a.txt',
        isFolder: false,
        size: 3,
        revision: 'r1',
      );
      final renamed = meta.withName('b.txt');
      expect(renamed.path, '/docs/b.txt');
      expect(renamed.name, 'b.txt');
      expect(renamed.id, 'f1');
      expect(renamed.revision, 'r1');
    });

    test('root-level rename keeps the leading slash', () {
      const meta = DriveItemMeta(
        id: 'f2',
        path: '/a.txt',
        name: 'a.txt',
        isFolder: false,
        size: 1,
        revision: 'r',
      );
      expect(meta.withName('b.txt').path, '/b.txt');
    });
  });

  group('DriveQuota', () {
    test('usage fraction clamps to 0..1', () {
      expect(const DriveQuota(used: 5, limit: 10).usageFraction, 0.5);
      expect(const DriveQuota(used: 20, limit: 10).usageFraction, 1.0);
      expect(const DriveQuota(used: 0, limit: 0).usageFraction, 0);
    });
  });

  group('stream seam', () {
    test('download returns a byte stream the caller can drain', () async {
      // The interface carries Stream<List<int>> — verify composition shape
      // with a minimal inline provider.
      final provider = _InlineProvider();
      final chunks = await provider.download('f1').fold<BytesBuilder>(
        BytesBuilder(),
        (builder, chunk) {
          builder.add(chunk);
          return builder;
        },
      );
      expect(chunks.takeBytes(), Uint8List.fromList(utf8.encode('hello')));
    });
  });
}

final class _InlineProvider implements RemoteDriveProvider {
  @override
  String get providerId => 'inline';

  @override
  DriveProviderCapabilities get capabilities =>
      const DriveProviderCapabilities(supportsChanges: false);

  @override
  Future<DriveChangeBatch> changes(String cursor) => throw UnimplementedError();

  @override
  Future<DriveListResult> list(
    String folderPath, {
    bool recursive = false,
    int? limit,
    int offset = 0,
  }) async => const DriveListResult(items: []);

  @override
  Future<DriveUploadHandle> openUpload(DriveUploadIntent intent) =>
      throw UnimplementedError();

  @override
  Stream<List<int>> download(String id, {String? revision}) =>
      Stream.value(utf8.encode('hello'));

  @override
  Future<DriveItemMeta> meta(String id) => throw UnimplementedError();

  @override
  Future<List<DriveItemVersion>> versions(String id) async => [];

  @override
  Future<DriveItemMeta> rename(String id, String newPath, {String? ifMatch}) =>
      throw UnimplementedError();

  @override
  Future<void> delete(String id, {String? baseRevision}) async {}

  @override
  Future<DriveQuota> quota() async => const DriveQuota(used: 0, limit: 1);
}
