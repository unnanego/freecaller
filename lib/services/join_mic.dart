/// The microphone while the room join is publishing it (LiveKitService.connect).
///
/// Until that lands there is nothing to switch on or off, so a change made
/// meanwhile is only noted here and applied afterwards. Each join holds a token:
/// one that was overtaken by the next call must not touch that call's note.
class JoinMic {
  Object? _join;
  bool _wanted = false;

  /// A join is starting. Before its first wait, or a mute pressed during that
  /// wait would find neither a note nor a room and be lost.
  Object begin({required bool enabled}) {
    _wanted = enabled;
    return _join = Object();
  }

  /// Notes the change if a join is under way; false if there is none.
  bool note(bool enabled) {
    if (_join == null) return false;
    _wanted = enabled;
    return true;
  }

  bool isPending(Object join) => identical(_join, join);

  /// What the user wants now, if [join] is still the one under way.
  bool? wanted(Object join) => isPending(join) ? _wanted : null;

  /// Ends [join] and returns what was wanted; null if it was over already.
  bool? finish(Object join) {
    final result = wanted(join);
    if (result != null) _join = null;
    return result;
  }

  void clear() => _join = null;
}
