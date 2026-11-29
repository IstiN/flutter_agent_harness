/// Keeps a remotely-published session list visually stable across roster
/// refreshes.
///
/// Roster frames arrive many times per minute (presence heartbeats, and a
/// full merge after every reconnect) and each frame carries fresh
/// `lastActivity` timestamps. Re-sorting by that timestamp on every frame
/// reordered the Devices pane under the user's finger ("sessions jump
/// around all the time"). This cache therefore sorts ONCE — the first time
/// a device's sessions are seen, most recently active first — and then
/// keeps the established layout:
///
/// * rows that survive a refresh keep their position, whatever their new
///   activity timestamps are;
/// * rows that disappear are hidden but REMEMBERED, so a session that
///   flickers out of one roster frame and comes back (a reconnect, a
///   catalog that has not caught up yet) returns to its old slot instead
///   of jumping;
/// * genuinely new rows are inserted at the top, most recently active
///   first among themselves.
final class StableSessionOrder {
  /// Every id ever seen, in display order. Ids missing from the latest
  /// frame stay here as ghosts so a returning row lands back in place.
  final List<String> _order = <String>[];

  /// Upper bound for remembered ghosts; live rows are never pruned.
  static const int _rememberedLimit = 500;

  /// Returns [entries] in the stable display order.
  ///
  /// [keyOf] is the session id, [byActivityDesc] orders two rows by most
  /// recent activity first and is used only for rows seen for the first
  /// time (including the very first frame).
  List<T> apply<T>(
    Iterable<T> entries,
    String Function(T entry) keyOf,
    int Function(T a, T b) byActivityDesc,
  ) {
    final byKey = <String, T>{for (final entry in entries) keyOf(entry): entry};
    final known = _order.toSet();
    final fresh = <T>[
      for (final entry in byKey.values)
        if (!known.contains(keyOf(entry))) entry,
    ];
    if (fresh.isNotEmpty) {
      fresh.sort(byActivityDesc);
      _order.insertAll(0, [for (final entry in fresh) keyOf(entry)]);
    }
    if (_order.length > _rememberedLimit) {
      _order.removeWhere(
        (id) =>
            !byKey.containsKey(id) && _order.indexOf(id) >= _rememberedLimit,
      );
    }
    return [
      for (final id in _order)
        if (byKey.containsKey(id)) byKey[id]!,
    ];
  }
}
