import 'dart:async';
import 'dart:collection';

/// Lets one writer at a time use the connection, in the order they asked.
///
/// SQLite has one transaction per connection, and an `await` inside it lets
/// other code run: a second `BEGIN` fails there, and a plain write joins a
/// transaction it knows nothing of. So both wait for their turn here.
class WriteQueue {
  /// The writers waiting for their turn.
  final Queue<Completer<void>> _waiting = Queue<Completer<void>>();

  /// Whether a writer has its turn, or was just given it.
  bool _isTaken = false;

  /// Marks the body of the running [hold] in its zone.
  ///
  /// Work the body leaves behind keeps the zone, so an older mark counts as
  /// outside.
  Object? _mark;

  /// Whether the caller runs inside the body of the open [hold].
  bool get isInside => _mark != null && identical(Zone.current[this], _mark);

  /// Runs [body] with the queue to itself until its future completes.
  ///
  /// It starts in this call when nothing else has the turn. Inside another
  /// [hold] it is part of that one and does not wait. Fails with a
  /// [StateError] when the queue closes before its turn.
  Future<T> hold<T>(Future<T> Function() body) async {
    if (isInside) return body();
    if (_isTaken) await _turn();

    _isTaken = true;
    final Object mark = _mark = Object();
    try {
      return await runZoned(body, zoneValues: {this: mark});
    } finally {
      _mark = null;
      _next();
    }
  }

  /// Turns away everybody who waits, for a connection that is gone: what they
  /// would write belongs to it, not to the one that follows.
  void close() {
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(
        StateError('The database connection closed before this write ran.'),
      );
    }
  }

  Future<void> _turn() {
    final Completer<void> turn = Completer<void>();
    _waiting.add(turn);

    return turn.future;
  }

  /// Hands the turn on without freeing it, so nobody new gets in between.
  void _next() {
    if (_waiting.isEmpty) {
      _isTaken = false;

      return;
    }

    _waiting.removeFirst().complete();
  }
}
