/// Maps the Drive namespace `/drive/...` onto a native app container.
///
/// The engine and [HydratingEnv] address sandbox files as `/drive/<relative>`.
/// On disk those files live under [containerRoot]. `/project` is never
/// rewritten into the container: it stays the user-granted mount.
library;

import '../env/delegating_execution_env.dart';

/// Container-relative `/drive` mapping for desktop and mobile disk envs.
final class DriveContainerEnv extends ForwardingFs {
  DriveContainerEnv(super.delegate, {required this.containerRoot});

  final String containerRoot;

  @override
  String get cwd => delegate.cwd;

  static String _posix(String path) => path.replaceAll('\\', '/');

  @override
  String mapPath(String path) {
    final normalized = _posix(path);
    if (normalized == '/drive' || normalized.startsWith('/drive/')) {
      final relative = normalized == '/drive'
          ? ''
          : normalized.substring('/drive/'.length);
      if (relative == 'project' || relative.startsWith('project/')) {
        return '/project${relative == 'project' ? '' : relative.substring('project'.length)}';
      }
      final root = _posix(containerRoot);
      if (relative.isEmpty) return root;
      return root.endsWith('/') ? '$root$relative' : '$root/$relative';
    }
    return path;
  }
}
