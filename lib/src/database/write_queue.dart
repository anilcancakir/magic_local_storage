import 'dart:async';
import 'dart:collection';

import 'package:magic/magic.dart';

/// Lets one writer at a time use the connection, in the order they asked.
///
/// SQLite has one transaction per connection, and an `await` inside it lets
/// other code run: a second `BEGIN` fails there, and a plain write joins a
/// transaction it knows nothing of. So both wait for their turn here.
class WriteQueue {
  /// The zone key a [hold] keeps its [_Turn] under.
  static final Object _zoneKey = Object();

  /// How long somebody waits behind one turn before it is worth a warning.
  static const Duration _patience = Duration(seconds: 5);

  /// The writers waiting for their turn.
  final Queue<Completer<void>> _waiting = Queue<Completer<void>>();

  /// Whether a writer has its turn, or was just given it.
  bool _isTaken = false;

  /// Whether the connection of this queue is gone.
  bool _isClosed = false;

  /// Warns about the turn that keeps the others waiting.
  Timer? _warning;

  /// The turn the caller runs in, null outside every [hold].
  ///
  /// Work a body leaves behind keeps the zone, but not the turn.
  static _Turn? get _turn {
    final Object? turn = Zone.current[_zoneKey];

    return turn is _Turn && turn.isOpen ? turn : null;
  }

  /// Whether the caller runs inside a [hold] whose connection is gone.
  static bool get isCutOff => _turn?.queue._isClosed ?? false;

  /// Throws a [StateError] when the caller [isCutOff], so its work does not go
  /// on in the database that follows.
  static void refuseCutOff() {
    if (!isCutOff) return;

    throw StateError(
      'The database connection this transaction ran on was closed, so nothing '
      'of it was saved. Run it again on the new connection.',
    );
  }

  /// Whether the caller runs inside the body of the open [hold].
  bool get isInside => identical(_turn?.queue, this);

  /// Runs [body] with the queue to itself until its future completes.
  ///
  /// It starts in this call when nothing else has the turn. Inside another
  /// [hold] it is part of that one and does not wait. Fails with a
  /// [StateError] when the queue closes before its turn.
  Future<T> hold<T>(Future<T> Function() body) async {
    refuseCutOff();
    if (isInside) return body();
    if (_isTaken) await _wait();
    // It can close between the end of the turn before and this line.
    ensureOpen();

    _isTaken = true;
    final _Turn turn = _Turn(this);
    try {
      return await runZoned(body, zoneValues: {_zoneKey: turn});
    } finally {
      turn.isOpen = false;
      _next();
    }
  }

  /// Turns away everybody who waits, for a connection that is gone: what they
  /// would write belongs to it, not to the one that follows.
  void close() {
    _isClosed = true;
    _warning?.cancel();
    while (_waiting.isNotEmpty) {
      _waiting.removeFirst().completeError(_closedError());
    }
  }

  /// Throws a [StateError] when the connection of this queue is gone.
  void ensureOpen() {
    if (_isClosed) throw _closedError();
  }

  static StateError _closedError() {
    return StateError('The database connection closed before this could run.');
  }

  Future<void> _wait() {
    final Completer<void> turn = Completer<void>();
    _waiting.add(turn);
    _warning ??= Timer(_patience, _warn);

    return turn.future;
  }

  /// Hands the turn on without freeing it, so nobody new gets in between.
  void _next() {
    _warning?.cancel();
    _warning = null;
    if (_waiting.isEmpty) {
      _isTaken = false;

      return;
    }

    _waiting.removeFirst().complete();
    if (_waiting.isNotEmpty) _warning = Timer(_patience, _warn);
  }

  void _warn() {
    // Nobody awaits a timer, so an error in it would reach nobody who can
    // handle it, and an app need not bind a log.
    if (!Magic.bound('log')) return;

    Log.warning(
      'Database writes have waited ${_patience.inSeconds} seconds for one '
      'transaction, migration run or adopted row to end, and every other write '
      'of the app waits with them. Its callback probably awaits a request, or '
      'a write that was started outside it and so waits for it in turn.',
    );
  }
}

/// One [WriteQueue.hold], as the code inside it sees it.
class _Turn {
  _Turn(this.queue);

  final WriteQueue queue;

  /// Whether the body still runs.
  bool isOpen = true;
}
