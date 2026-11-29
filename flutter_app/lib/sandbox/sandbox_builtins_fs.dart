part of 'sandbox_builtins.dart';

/// Reads a text file from the shell's filesystem. Returns `null` when the
/// file does not exist. The path is the verbatim command argument; the
/// closure resolves it against the shell's current directory.
typedef SandboxTextReader = Future<String?> Function(String path);

/// Writes bytes to a file in the shell's filesystem, creating parent
/// directories as needed. The path is the verbatim command argument; the
/// closure resolves it against the shell's current directory.
typedef SandboxBytesWriter =
    Future<void> Function(String path, List<int> bytes);

/// Reads a binary file from the shell's filesystem. Returns `null` when the
/// file does not exist. The path is the verbatim command argument; the
/// closure resolves it against the shell's current directory.
typedef SandboxBytesReader = Future<List<int>?> Function(String path);

/// Removes a file from the shell's filesystem; a missing file is ignored.
/// The path is the verbatim command argument; the closure resolves it
/// against the shell's current directory.
typedef SandboxFileRemover = Future<void> Function(String path);

/// One immediate child of a directory, listed by [SandboxDirLister].
typedef SandboxDirEntry = ({String name, bool isDirectory});

/// Lists the immediate children of the directory at [path], or returns
/// `null` when [path] is not a directory (or does not exist). The path is
/// the verbatim command argument; the closure resolves it against the
/// shell's current directory.
typedef SandboxDirLister = Future<List<SandboxDirEntry>?> Function(String path);

/// Creates a directory (with parents) in the shell's filesystem. The path
/// is the verbatim command argument; the closure resolves it against the
/// shell's current directory.
typedef SandboxDirMaker = Future<void> Function(String path);

extension SandboxBuiltinsFs on SandboxBuiltins {
  /// Runs the `xz` builtin: decompression only (`xz -d`, or `unxz` with
  /// [decompress] preset). Each `.xz` operand is replaced by its decoded
  /// sibling file (the original is removed unless `-k`); `-c` writes the
  /// decoded bytes to stdout instead and skips the suffix check, mirroring
  /// the codebase's `gzip -d`/`gunzip` behavior. Decoding goes through
  /// `package:archive`'s XZ decoder behind a magic-bytes check (the
  /// package's own error reporting is disabled, so corrupt payloads with a
  /// valid header decode silently — a known limitation). The compress
  /// direction is not supported. Exit codes: 0 success, 1 on
  /// missing/corrupt input, 2 usage error.
  Future<SandboxBuiltinResult> xz(
    List<String> args, {
    bool decompress = false,
  }) {
    return _decompress(
      'xz',
      args,
      decompress: decompress,
      suffix: '.xz',
      decode: (bytes) {
        _requireMagic(bytes, const [0xfd, 0x37, 0x7a, 0x58, 0x5a, 0x00]);
        return XZDecoder().decodeBytes(bytes);
      },
    );
  }

  /// Runs the `bzip2` builtin: decompression only (`bzip2 -d`, or `bunzip2`
  /// with [decompress] preset); behaves exactly like [xz] but for `.bz2`
  /// files via `package:archive`'s bzip2 decoder (same magic-bytes caveat).
  Future<SandboxBuiltinResult> bzip2(
    List<String> args, {
    bool decompress = false,
  }) {
    return _decompress(
      'bzip2',
      args,
      decompress: decompress,
      suffix: '.bz2',
      decode: (bytes) {
        _requireMagic(bytes, 'BZh'.codeUnits);
        return BZip2Decoder().decodeBytes(bytes);
      },
    );
  }
}
