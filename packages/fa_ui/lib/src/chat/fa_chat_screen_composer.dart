part of 'fa_chat_screen.dart';

extension _FaChatScreenComposer on _FaChatScreenState {
  Widget _buildComposer(BuildContext context) {
    final composerBuilder = widget.composerBuilder;
    final composer = composerBuilder != null
        ? composerBuilder(context, widget.service, _dropBridge)
        : ChatComposer(
            service: widget.service,
            features: widget.features,
            mentionOptionsBuilder: widget.mentionOptionsBuilder,
            dropBridge: _dropBridge,
          );
    // Measure the agents/header slot WITH the composer. The transcript's
    // bottom inset then reserves it automatically instead of letting the
    // floating header cover the newest message.
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.inputHeader case final header?)
          Padding(padding: const EdgeInsets.only(bottom: 4), child: header),
        composer,
      ],
    );
    final duo =
        FaDuoLayoutScope.maybeOf(context)?.isDuo ??
        FaDuoControlRail.isActive(context);
    if (!duo) return content;
    return Align(
      alignment: Alignment.bottomCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560),
        child: SizedBox(width: double.infinity, child: content),
      ),
    );
  }

  /// The drop highlight rides in a Stack above the body so the border
  /// overlay never shifts the transcript layout (AC3).
  Widget _wrapDropHighlight(Widget body) {
    return Stack(
      children: [
        Positioned.fill(child: body),
        if (_dropHovering)
          Positioned.fill(
            child: IgnorePointer(
              child: Container(
                key: const ValueKey('faChatDropHighlight'),
                margin: const EdgeInsets.all(4),
                decoration: BoxDecoration(
                  border: Border.all(
                    color: fahChatColorsOf(context).indigo,
                    width: 2,
                  ),
                  borderRadius: BorderRadius.circular(12),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
