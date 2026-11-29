part of 'sandbox_builtins.dart';

extension _SandboxBuiltinsPatchApply on SandboxBuiltins {
  /// Applies every file section of the patch in order, accumulating
  /// `patching file` lines ([stdout]) and hunk-failure diagnostics
  /// ([stderr]). Recoverable failures ("already exists", failed hunks)
  /// mark the run [failed] and continue; unrecoverable ones come back as
  /// [fatal] and abort.
  Future<(SandboxBuiltinResult?, String, String, bool)> _patchApplyAll(
    List<_PatchFile> files,
    String? target,
    int strip,
  ) async {
    final out = StringBuffer();
    final err = StringBuffer();
    var failed = false;
    for (final file in files) {
      final (fatal, fileFailed) = await _patchApplyFile(
        file,
        target,
        strip,
        out,
        err,
      );
      if (fatal != null) return (fatal, '', '', false);
      failed = failed || fileFailed;
    }
    return (null, out.toString(), err.toString(), failed);
  }

  /// Writes the patched content and logs `patching file <name>` on stdout.
  Future<void> _patchWriteResult(
    String name,
    StringBuffer out,
    ({List<String> lines, bool trailingNewline, List<int> failures}) applied,
  ) async {
    out.write('patching file $name\n');
    await writeBinaryFile(
      name,
      utf8.encode(_joinLines(applied.lines, applied.trailingNewline)),
    );
  }
}
