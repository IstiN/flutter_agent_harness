part of 'fa_chat_screen.dart';

extension _FaChatScreenFilesPanel on _FaChatScreenState {
  /// Whether the docked panel's content is on screen at all — opening,
  /// settled open, or mid-exit. Presence (not the target flag) mounts
  /// the slot so the exit animates out instead of vanishing.
  bool get _filesPanelMounted =>
      _filesPanelOpen ||
      _filesPanelReveal.status == AnimationStatus.forward ||
      (_filesPanelReveal.status == AnimationStatus.reverse &&
          _filesPanelReveal.value > 0);

  /// The curved reveal for the current tick (the sidebar's curve).
  double get _filesPanelRevealValue =>
      Curves.easeInOutCubic.transform(_filesPanelReveal.value);

  double _liveFilesPanelWidth(double viewportWidth) =>
      _clampFilesPanelWidth(_filesPanelWidth, viewportWidth);

  /// The files panel content builder: the constructor override, else the
  /// host hook.
  WidgetBuilder? get _fileBrowserBuilder =>
      widget.fileBrowserBuilder ?? FaChatHost.fileBrowserBuilder;

  /// The files end drawer (narrow layouts only — wide uses the side
  /// panel in the body row); null hides it.
  Widget? _buildEndDrawer(bool isWide, WidgetBuilder? fileBrowserBuilder) {
    if (isWide || fileBrowserBuilder == null) return null;
    return Drawer(
      width: kFaChatFilesPanelWidth,
      child: SafeArea(child: fileBrowserBuilder(context)),
    );
  }
}
