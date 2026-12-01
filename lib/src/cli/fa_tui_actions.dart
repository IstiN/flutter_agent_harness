
import 'package:dart_tui/dart_tui.dart' hide stripAnsi;
import 'package:meta/meta.dart';

import 'tui_repl.dart' show QueuedMessage;
import 'paste_image.dart';

import 'fa_tui.dart';

extension FaTuiModelActions on FaTuiModel {
  /// The host-submit command both submit shapes end with.
  /// Internal: shared across the fa_tui facade files.
  @internal
  Cmd submitCmd(String text, List<TuiImageAttachment> images) => () async {
    await callbacks.onSubmit(text, images: images);
    return null;
  };

  /// Busy-mode Enter: queues the message (kimi-cli semantics — it is run as
  /// a separate turn after the current one settles). Slash/bang commands go
  /// through the normal submit path since they execute instantly.
  /// [steer] marks the row as a steering interrupt (ctrl+s later flushes
  /// the whole queue through the steering path); it renders badged.
  /// Internal: shared across the fa_tui facade files.
  @internal
  FaTuiUpdate enqueue(String text, {bool steer = false}) {
    return (
      copyWith(
        inputText: '',
        cursor: 0,
        menuOpen: false,
        menuTokenStart: -1,
        queue: [
          ...queue,
          QueuedMessage(text, steer: steer),
        ],
      ),
      null,
    );
  }
}
