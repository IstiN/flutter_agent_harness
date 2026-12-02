// Copyright (c) 2026, the Flutter Agent Harness authors.
// Use of this source code is governed by a MIT license that can be found
// in the LICENSE file.

import 'package:fa/sandbox/env_factory.dart';

import 'package:flutter_agent_harness/flutter_agent_harness.dart';

/// The app's persistent drive store (gh-2573 review fix): the drive planes
/// (tree, content cache, staged outbox, delta cursor) live in the
/// platform env's sandbox — the same persistence home every other app
/// store uses (IndexedDB snapshot on web, plain files on IO) — so staged
/// offline uploads and the tree survive reloads instead of evaporating
/// with the process.
///
/// The env is the process-wide shared instance (see `createPlatformEnv`):
/// a second live web env would persist its own tree over the same
/// IndexedDB records and stomp both the drive planes and the agent's
/// files/sessions — the factory hands out one writer per process.
///
/// Memoized per process: every drive controller shares one store.
Future<LocalDriveStore>? _persistentStore;

Future<LocalDriveStore> resolvePersistentDriveStore() =>
    _persistentStore ??= _create();

Future<LocalDriveStore> _create() async =>
    EnvLocalDriveStore(env: await createPlatformEnv());
