import 'dart:async';
import 'dart:isolate';

import 'package:magic/magic.dart';
import 'package:sqlite3/sqlite3.dart';

/// Moves what the write-ahead log of a connection holds into its database file
/// from another isolate.
///
/// SQLite does it inside the commit that takes the log past a limit, so a
/// connection on the UI isolate waits there for the disk: two syncs and every
/// changed page. A `PASSIVE` checkpoint on a second connection blocks neither
/// a reader nor a writer.
class BackgroundCheckpoint {
  BackgroundCheckpoint._(this._path);

  /// The pages the log may reach before the connection moves them itself, for
  /// a write that outruns the isolate: 40 MB at SQLite's page size.
  static const int fallbackPages = 10000;

  /// How long after a commit the log is moved, so a run of commits costs one
  /// isolate a second and not one each.
  static const Duration delay = Duration(seconds: 1);

  final String _path;

  Timer? _timer;
  bool _isRunning = false;
  bool _isWaiting = false;
  bool _isClosed = false;

  /// Follows the commits of [db], the open connection to the file at [path],
  /// until it closes. Does nothing for a database that is not in `wal` mode.
  static void follow(Database db, String path) {
    final Object? mode = db.select('PRAGMA journal_mode').first.values.first;
    if (mode != 'wal') return;

    db.select('PRAGMA wal_autocheckpoint = $fallbackPages');
    final BackgroundCheckpoint checkpoint = BackgroundCheckpoint._(path);
    db.commits.listen(
      (_) => checkpoint._onCommit(),
      onDone: checkpoint._onClosed,
    );
  }

  void _onCommit() {
    if (_isRunning) {
      _isWaiting = true;

      return;
    }

    _timer ??= Timer(delay, _run);
  }

  Future<void> _run() async {
    _timer = null;
    _isRunning = true;
    try {
      await _checkpoint(_path);
    } on Exception catch (error) {
      // The log keeps every row, and the next commit tries again.
      Log.warning('The write-ahead log was not moved: $error');
    } finally {
      _isRunning = false;
    }

    if (!_isWaiting || _isClosed) return;
    _isWaiting = false;
    _onCommit();
  }

  void _onClosed() {
    _isClosed = true;
    _timer?.cancel();
  }

  /// Static, so the closure sent to the isolate holds the path and no timer.
  static Future<void> _checkpoint(String path) => Isolate.run(() {
    // Never creates the file: one deleted meanwhile stays deleted.
    final Database db = sqlite3.open(path, mode: OpenMode.readWrite);
    try {
      db.select('PRAGMA wal_checkpoint(PASSIVE)');
    } finally {
      db.close();
    }
  }, debugName: 'sqlite checkpoint');
}
