import 'dart:async';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:magic/magic.dart';
import 'package:magic_local_storage/src/database/connectors/background_checkpoint.dart';
import 'package:magic_local_storage/src/database/connectors/connection_factory_io.dart';
import 'package:magic_local_storage/src/database/database_manager.dart';
import 'package:sqlite3/sqlite3.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const MethodChannel channel = MethodChannel(
    'plugins.flutter.io/path_provider',
  );
  late Directory documents;
  late Directory cache;

  setUp(() {
    documents = Directory.systemTemp.createTempSync('connection_factory_io_');
    cache = Directory.systemTemp.createTempSync('connection_factory_cache_');
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          return switch (call.method) {
            'getApplicationDocumentsDirectory' => documents.path,
            'getApplicationCacheDirectory' => cache.path,
            _ => null,
          };
        });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    MagicPlatform.debugTvOSOverride = null;
    documents.deleteSync(recursive: true);
    cache.deleteSync(recursive: true);
  });

  test('opens the database file in the documents directory', () async {
    final Database db = await ConnectionFactory().connect({
      'database': 'probe.db',
    });
    addTearDown(db.close);

    expect(File('${documents.path}/probe.db').existsSync(), isTrue);
  });

  test('on tvOS opens the database file under the cache directory', () async {
    MagicPlatform.debugTvOSOverride = true;

    final Database db = await ConnectionFactory().connect({
      'database': 'probe.db',
    });
    addTearDown(db.close);

    expect(File('${cache.path}/app_data/probe.db').existsSync(), isTrue);
    expect(File('${documents.path}/probe.db').existsSync(), isFalse);
  });

  group('background_checkpoint', () {
    late Completer<void> started;

    setUp(() => started = Completer<void>());

    /// Tells [started] about each move from the timer that starts it: one that
    /// fails is over sooner than a poll can see it.
    Timer createTimer(
      Zone self,
      ZoneDelegate parent,
      Zone zone,
      Duration duration,
      void Function() callback,
    ) => parent.createTimer(zone, duration, () {
      callback();
      if (duration != BackgroundCheckpoint.delay) return;
      started.complete();
      started = Completer<void>();
    });

    Future<Database> connect({required String journal}) async {
      final Database db = await runZoned(
        () => ConnectionFactory().connect({
          'database': 'probe.db',
          'journal_mode': journal,
          'background_checkpoint': true,
        }),
        zoneSpecification: ZoneSpecification(createTimer: createTimer),
      );
      addTearDown(db.close);

      return db;
    }

    int limitOf(Database db) =>
        db.select('PRAGMA wal_autocheckpoint').first.values.first! as int;

    test('moves the log into the file while the connection is open', () async {
      final Database db = await connect(journal: 'wal');
      final File file = File('${documents.path}/probe.db');
      db.execute('CREATE TABLE notes (body TEXT)');
      db.execute('INSERT INTO notes VALUES (?)', ['x' * 100000]);
      expect(file.lengthSync(), lessThan(100000));

      final Stopwatch waited = Stopwatch()..start();
      while (file.lengthSync() < 100000 && waited.elapsed.inSeconds < 10) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      expect(file.lengthSync(), greaterThan(100000));
      expect(
        db.select('SELECT length(body) AS n FROM notes').first['n'],
        100000,
      );
    });

    test('leaves the connection a limit of its own', () async {
      final Database db = await connect(journal: 'wal');

      expect(limitOf(db), 10000);
    });

    /// Completes as the next move of the log starts, and fails after a while.
    Future<void> moveStarts() =>
        started.future.timeout(const Duration(seconds: 10));

    /// A table with one row of 20 MB, whose move takes a while.
    void fill(Database db) {
      db.execute('CREATE TABLE notes (body TEXT)');
      db.execute('INSERT INTO notes VALUES (?)', ['x' * 20000000]);
    }

    test('a commit during a move is moved after it', () async {
      final Database db = await connect(journal: 'wal');
      fill(db);
      await moveStarts();
      db.execute('INSERT INTO notes VALUES (?)', ['y' * 1000000]);
      await BackgroundCheckpoint.settled();
      await moveStarts();
      await BackgroundCheckpoint.settled();

      expect(
        File('${documents.path}/probe.db').lengthSync(),
        greaterThan(21000000),
      );
    });

    test('a move that fails is logged, and the rows stay', () async {
      final FakeLogManager log = Log.fake();
      addTearDown(Log.unfake);
      final Database db = await connect(journal: 'wal');
      db.execute('CREATE TABLE notes (body TEXT)');
      File('${documents.path}/probe.db')
          .renameSync('${documents.path}/moved.db');
      await moveStarts();
      await BackgroundCheckpoint.settled();

      log.assertLoggedCount(1);
      expect(db.select('SELECT count(*) AS n FROM notes').first['n'], 0);
    });

    test('a new connection waits for a move the last one left', () async {
      final Database first = await connect(journal: 'wal');
      fill(first);
      await moveStarts();
      first.close();

      final Database db = await connect(journal: 'wal');

      expect(BackgroundCheckpoint.isRunning, isFalse);
      expect(db.select('SELECT count(*) AS n FROM notes').first['n'], 1);
    });

    test('the files are free once they are said to be', () async {
      final Database db = await connect(journal: 'wal');
      fill(db);
      await moveStarts();
      db.close();
      expect(BackgroundCheckpoint.isRunning, isTrue);

      await DatabaseManager().filesReleased();

      expect(BackgroundCheckpoint.isRunning, isFalse);
    });

    test(
      'a move that fails after the connection closed says nothing',
      () async {
        final FakeLogManager log = Log.fake();
        addTearDown(Log.unfake);
        final Database db = await connect(journal: 'wal');
        db.execute('CREATE TABLE notes (body TEXT)');
        File('${documents.path}/probe.db')
            .renameSync('${documents.path}/moved.db');
        await moveStarts();
        db.close();
        await BackgroundCheckpoint.settled();

        log.assertNothingLogged();
      },
    );

    test('does nothing without a write-ahead log', () async {
      final Database db = await connect(journal: 'delete');

      expect(limitOf(db), 1000);
    });
  });

  test('a mistyped quoted column raises no such column', () async {
    final Database db = await ConnectionFactory().connect({
      'database': 'probe.db',
    });
    addTearDown(db.close);
    db.execute('CREATE TABLE t (a INTEGER)');
    db.execute('INSERT INTO t VALUES (1)');

    expect(
      () => db.select('SELECT * FROM t WHERE "nope" = ?', ['nope']),
      throwsA(
        isA<SqliteException>().having(
          (e) => e.message,
          'message',
          contains('no such column'),
        ),
      ),
    );
  });

  Object? pragma(Database db, String name) =>
      db.select('PRAGMA $name').single.values.single;

  test('a refused key closes the file and says why', () async {
    await expectLater(
      ConnectionFactory().connect({
        'database': 'probe.db',
        'journal_mode': 'wal; CREATE TABLE extra (a INTEGER)',
      }),
      throwsArgumentError,
    );

    final Database db = await ConnectionFactory().connect({
      'database': 'probe.db',
    });
    addTearDown(db.close);
    expect(db.select('SELECT name FROM sqlite_master'), isEmpty);
  });

  test('the sqlite keys of the config reach the connection', () async {
    final Database db = await ConnectionFactory().connect({
      'database': 'probe.db',
      'journal_mode': 'wal',
      'synchronous': 'normal',
      'busy_timeout': 1500,
      'cache_size': -16000,
    });
    addTearDown(db.close);

    expect(pragma(db, 'journal_mode'), 'wal');
    expect(pragma(db, 'synchronous'), 1);
    expect(pragma(db, 'busy_timeout'), 1500);
    expect(pragma(db, 'cache_size'), -16000);
  });

  test('a key left out or null keeps what sqlite opens with', () async {
    final Database plain = sqlite3.open('${documents.path}/plain.db');
    addTearDown(plain.close);
    final Database db = await ConnectionFactory().connect({
      'database': 'probe.db',
      'journal_mode': null,
    });
    addTearDown(db.close);

    for (final String name in [
      'journal_mode',
      'synchronous',
      'busy_timeout',
      'cache_size',
    ]) {
      expect(pragma(db, name), pragma(plain, name), reason: name);
    }
  });
}
