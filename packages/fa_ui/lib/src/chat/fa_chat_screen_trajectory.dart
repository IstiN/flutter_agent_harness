part of 'fa_chat_screen.dart';

extension _FaChatScreenTrajectory on _FaChatScreenState {
  /// The screen-level trajectory controller, created (and subscribed to the
  /// service's snapshot stream) on first use.
  TrajectoryController get _trajectory {
    if (_trajectoryController == null) {
      final controller = TrajectoryController();
      controller.resolveHiddenRecords = widget.service.resolveHiddenRecords;
      _trajectoryController = controller;
      _trajectorySubscription = widget.service.trajectory.listen(
        _onTrajectorySnapshot,
      );
    }
    return _trajectoryController!;
  }

  void _unbindTrajectory() {
    _trajectorySubscription?.cancel();
    _trajectorySubscription = null;
    final controller = _trajectoryController;
    final route = _trajectoryRoute;
    _trajectoryRoute = null;
    _trajectoryController = null;
    _trajectoryLoaded = false;
    if (controller == null) return;
    if (!mounted) {
      // Screen teardown: children have unmounted; dispose directly.
      controller.dispose();
      return;
    }
    if (route != null && route.isActive) {
      // A pushed wide-trajectory route still renders the old session:
      // close it outside the build phase, and dispose its controller
      // only once the pop has fully completed so it never listens to a
      // disposed ChangeNotifier.
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (route.isActive && route.isCurrent) route.navigator?.pop();
      });
      route.popped.whenComplete(controller.dispose);
    } else {
      // Post-frame: the in-flight build may still unmount a narrow
      // trajectory page bound to this controller.
      WidgetsBinding.instance.addPostFrameCallback((_) => controller.dispose());
    }
  }

  /// Wide entry: pushes the full-screen master-detail route (AC1).
  void _openTrajectoryRoute() {
    final route = MaterialPageRoute<void>(
      builder: (_) => TrajectoryScreen(
        controller: _trajectory,
        loaded: _trajectoryLoaded,
        scope: TrajectoryProjectionScope(
          above: widget.service.historyAboveCount,
          below: widget.service.historyBelowCount,
          total: widget.service.historyTotalCount,
        ),
        onRecordActivate: (record) =>
            widget.service.jumpToMessage(record.recordId),
        onClose: () => Navigator.pop(context),
      ),
    );
    _trajectoryRoute = route;
    Navigator.push(context, route).whenComplete(() {
      if (_trajectoryRoute == route) _trajectoryRoute = null;
    });
  }
}
