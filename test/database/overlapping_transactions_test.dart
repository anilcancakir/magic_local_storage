import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:magic/magic.dart';
import 'package:magic_local_storage/magic_local_storage.dart';
import 'package:magic_local_storage/src/database/write_queue.dart';
import 'package:sqlite3/sqlite3.dart';

/// Creates a table beside `notes`.
class _CreateTags extends Migration {
  @override
  String get name => 'create_tags';

  @override
  void up() => Schema.create('tags', (Blueprint table) => table.id());

  @override
  void down() => Schema.dropIfExists('tags');
}

/// A feed that adopts rows the way the sync guide shows it.
class _NotesFeed extends SyncFeed {
  const _NotesFeed({this.isAtomic = false});

  /// Whether a row is adopted in a transaction of its own.
  final bool isAtomic;

  @override
  String get feed => 'notes';

  @override
  String get resource => 'notes';

  @override
  String get envelopeKey => 'notes';

  @override
  Future<List<SyncPushRow>> pending({
    required String account,
    required int sinceMillis,
    required String scope,
  }) async => const [];

  @override
  Future<bool> adoptRow({
    required String account,
    required Map<String, dynamic> row,
  }) async {
    Future<void> write() async => DB.statement(
      'INSERT INTO notes (text) VALUES (?)',
      <Object?>[row['text']],
    );
    await (isAtomic ? DB.transaction(write) : write());

    return true;
  }
}

void main() {
  setUp(() {
    MagicApp.reset();
    Magic.flush();
    DatabaseManager().setConnection(sqlite3.openInMemory());
    DB.statement('CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT)');
    DB.statement(
      'CREATE TABLE sync_cursors (scope TEXT, feed TEXT, account TEXT, '
      'pull_cursor TEXT, push_mark INTEGER)',
    );
  });

  tearDown(DatabaseManager().dispose);

  Future<void> insert(String text) => DB.table('notes').insert({'text': text});

  Future<List<String>> notes() =>
      DB.table('notes').orderBy('id').pluck<String>('text');

  /// Opens a transaction that writes `open`, then waits for the completer.
  (Completer<void>, Future<void>) open() {
    final Completer<void> gate = Completer<void>();
    final Future<void> done = DB.transaction(() async {
      await insert('open');
      await gate.future;
    });

    return (gate, done);
  }

  /// Lets everything that is not waiting for something run.
  Future<void> settle() => Future<void>.delayed(Duration.zero);

  group('overlapping transactions', () {
    test('run one after the other, in the order they were called', () async {
      final List<String> steps = <String>[];

      Future<int> run(int number, int milliseconds) => DB.transaction(() async {
        steps.add('begin $number');
        await insert('$number');
        await Future<void>.delayed(Duration(milliseconds: milliseconds));
        steps.add('end $number');

        return number;
      });

      expect(await Future.wait([run(1, 20), run(2, 5), run(3, 0)]), [1, 2, 3]);
      expect(steps, [
        'begin 1',
        'end 1',
        'begin 2',
        'end 2',
        'begin 3',
        'end 3',
      ]);
      expect(await notes(), ['1', '2', '3']);
    });

    test('an error rolls back its own and lets the next one run', () async {
      final Future<void> failing = DB.transaction(() async {
        await insert('lost');
        await settle();
        throw const FormatException('no');
      });
      final Future<void> next = DB.transaction(() => insert('kept'));

      await expectLater(failing, throwsFormatException);
      await next;

      expect(await notes(), ['kept']);
      expect(DatabaseManager().connection.autocommit, isTrue);
    });

    test('a BEGIN that fails lets the next one run', () async {
      DB.beginTransaction();
      await expectLater(
        DB.transaction(() => insert('never')),
        throwsA(isA<SqliteException>()),
      );
      DB.rollback();

      await DB.transaction(() => insert('kept'));

      expect(await notes(), ['kept']);
    });
  });

  group('a nested transaction', () {
    test('fails with a message, and never waits for itself', () async {
      await DB
          .transaction(() async {
            await insert('outer');
            await expectLater(
              DB.transaction(() => insert('inner')),
              throwsA(
                isA<StateError>().having(
                  (StateError error) => error.message,
                  'message',
                  contains('SAVEPOINT'),
                ),
              ),
            );
          })
          .timeout(const Duration(seconds: 5));

      expect(await notes(), ['outer']);
    });

    test('is not one that starts after the outer has ended', () async {
      final Completer<void> gate = Completer<void>();
      late final Future<void> later;

      await DB.transaction(() async {
        await insert('outer');
        later = gate.future.then((_) => DB.transaction(() => insert('later')));
      });
      gate.complete();
      await later;

      expect(await notes(), ['outer', 'later']);
    });
  });

  group('a write from elsewhere', () {
    final Map<String, Future<void> Function()> writes = {
      'insert': () => insert('elsewhere'),
      'insertAll': () => DB.table('notes').insertAll([
        {'text': 'elsewhere'},
      ]),
      'update': () =>
          DB.table('notes').where('text', 'old').update({'text': 'elsewhere'}),
      'delete': () => DB.table('notes').where('text', 'old').delete(),
      'truncate': () => DB.table('notes').truncate(),
    };

    writes.forEach((String name, Future<void> Function() write) {
      test('$name() waits, and is not rolled back with it', () async {
        await insert('old');
        await write();
        final List<String> expected = await notes();
        DB.statement('DELETE FROM notes');
        await insert('old');

        final Completer<void> gate = Completer<void>();
        final Future<void> failing = DB.transaction(() async {
          await gate.future;
          throw const FormatException('no');
        });
        bool isWritten = false;
        final Future<void> written = write().then((_) => isWritten = true);
        await settle();
        expect(isWritten, isFalse);

        gate.complete();
        await expectLater(failing, throwsFormatException);
        await written;
        expect(await notes(), expected);
      });
    });

    test('that began just before the transaction stays out of it', () async {
      final Future<void> written = insert('before');
      final Future<void> failing = DB.transaction(() async {
        await settle();
        throw const FormatException('no');
      });

      await expectLater(failing, throwsFormatException);
      await written;

      expect(await notes(), ['before']);
    });

    for (final bool isKnown in [true, false]) {
      test('keeps its place before a transaction called in the same step, '
          'columns ${isKnown ? 'cached' : 'not read yet'}', () async {
        if (isKnown) await insert('0');
        final List<String> seen = <String>[];

        await Future.wait([
          insert('1'),
          DB.table('notes').where('text', '1').update({'text': '2'}),
          DB.transaction(() async => seen.addAll(await notes())),
        ]);

        expect(seen, [if (isKnown) '0', '2']);
      });
    }

    test('decides an upsert after the rollback, not before', () async {
      final QueryModelStore store = QueryModelStore();
      await store.insert('notes', {'id': 1, 'text': 'old'});

      final Completer<void> gate = Completer<void>();
      final Future<void> failing = DB.transaction(() async {
        await DB.table('notes').where('id', 1).delete();
        await gate.future;
        throw const FormatException('no');
      });
      await settle();
      final Future<void> written = store.upsert('notes', 'id', 1, {
        'id': 1,
        'text': 'new',
      });

      gate.complete();
      await expectLater(failing, throwsFormatException);
      await written;

      expect(await notes(), ['new']);
    });

    for (final bool isAtomic in [false, true]) {
      test('of a sync feed lands with its bookmark, '
          '${isAtomic ? 'in a transaction' : 'by a raw statement'}', () async {
        Http.fake({
          'notes*': Http.response({
            'data': [
              {'text': 'adopted'},
            ],
            'cursor': 'next',
            'has_more': false,
          }),
        });
        addTearDown(Http.unfake);
        final Completer<void> gate = Completer<void>();
        final Future<void> failing = DB.transaction(() async {
          await gate.future;
          throw const FormatException('no');
        });
        final Future<SyncReport> run = _NotesFeed(isAtomic: isAtomic)
            .run(scope: 's', account: 'a');
        await settle();

        gate.complete();
        await expectLater(failing, throwsFormatException);
        final SyncReport report = await run.timeout(const Duration(seconds: 5));

        expect(report.failure, isNull);
        expect(await notes(), ['adopted']);
        expect(
          const SyncLedger().read(scope: 's', feed: 'notes').pullCursor,
          'next',
        );
      });
    }

    test('keeps its place before a transaction called later', () async {
      final (Completer<void> gate, Future<void> first) = open();
      await settle();
      final Future<void> write = DB.table('notes').truncate();
      final Future<void> second = DB.transaction(() => insert('second'));

      gate.complete();
      await Future.wait([first, write, second]);

      expect(await notes(), ['second']);
    });

    test('that fails lets the next one run', () async {
      final (Completer<void> gate, Future<void> first) = open();
      await settle();
      final Future<void> bad = DB.table('notes').where('nope', 1).delete();
      final Future<void> next = insert('next');

      gate.complete();
      await expectLater(bad, throwsA(isA<SqliteException>()));
      await Future.wait([first, next]);

      expect(await notes(), ['open', 'next']);
    });

    test('of a sync bookmark waits as well', () async {
      const SyncLedger ledger = SyncLedger();
      final Completer<void> gate = Completer<void>();
      final Future<void> failing = DB.transaction(() async {
        await gate.future;
        throw const FormatException('no');
      });
      final Future<void> written = ledger.write(
        scope: 's',
        feed: 'f',
        account: 'a',
        pullCursor: 'c',
        pushMark: 1,
      );

      gate.complete();
      await expectLater(failing, throwsFormatException);
      await written;

      expect(ledger.read(scope: 's', feed: 'f').pushMark, 1);
    });

    test('of a migration waits as well', () async {
      final Completer<void> gate = Completer<void>();
      final Future<void> failing = DB.transaction(() async {
        await gate.future;
        throw const FormatException('no');
      });
      final Future<List<String>> migrated = Migrator().run([_CreateTags()]);

      gate.complete();
      await expectLater(failing, throwsFormatException);

      expect(await migrated, ['create_tags']);
      expect(await Schema.hasTable('tags'), isTrue);
    });
  });

  group('a migrator command waits for the open transaction', () {
    final Map<String, (Future<void> Function(List<Migration>), bool)> commands =
        {
          'rollback': (Migrator().rollback, false),
          'reset': (Migrator().reset, false),
          'refresh': (Migrator().refresh, true),
        };

    commands.forEach((
      String name,
      (Future<void> Function(List<Migration>), bool) command,
    ) {
      final (Future<void> Function(List<Migration>) run, bool keepsTable) =
          command;

      test('$name()', () async {
        final List<Migration> migrations = [_CreateTags()];
        await Migrator().run(migrations);
        await DB.table('tags').insert({'id': 1});

        final Completer<void> gate = Completer<void>();
        final Future<void> failing = DB.transaction(() async {
          await gate.future;
          throw const FormatException('no');
        });
        final Future<void> done = run(migrations);
        await settle();
        expect(await DB.table('tags').count(), 1);

        gate.complete();
        await expectLater(failing, throwsFormatException);
        await done.timeout(const Duration(seconds: 5));

        expect(await Schema.hasTable('tags'), keepsTable);
        if (keepsTable) expect(await DB.table('tags').count(), 0);
        expect(
          await Migrator().getExecuted(),
          keepsTable ? ['create_tags'] : isEmpty,
        );
      });
    });
  });

  group('without an overlap nothing changes', () {
    test('a transaction and a delete still begin in the call', () async {
      await insert('old');

      final Future<int> deleted = DB.table('notes').delete();
      expect(DB.select('SELECT * FROM notes'), isEmpty);
      expect(await deleted, 1);

      final Future<void> done = DB.transaction(() async {});
      expect(DatabaseManager().connection.autocommit, isFalse);
      await done;
    });

    test('a transaction opened by hand still takes plain writes', () async {
      DB.beginTransaction();
      await insert('by hand').timeout(const Duration(seconds: 5));
      DB.rollback();

      expect(await notes(), isEmpty);
    });
  });

  test('a new connection does not wait for the one before it', () async {
    unawaited(DB.transaction(() => Completer<void>().future));
    DatabaseManager().dispose();
    DatabaseManager().setConnection(sqlite3.openInMemory());
    DB.statement('CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT)');

    await insert('new').timeout(const Duration(seconds: 5));

    expect(await notes(), ['new']);
  });

  test('a callback that goes on after a reconnect reaches nothing', () async {
    final Map<String, Future<void> Function()> attempts = {
      'query': () => insert('old'),
      'statement': () async =>
          DB.statement("INSERT INTO notes (text) VALUES ('old')"),
      'transaction': () => DB.transaction(() => insert('old')),
    };
    final Completer<void> gate = Completer<void>();
    final List<String> refused = <String>[];
    late final Future<void> leftBehind;
    final Completer<void> ended = Completer<void>();

    final Future<void> old = DB.transaction(() async {
      leftBehind = ended.future.then((_) => insert('later'));
      await gate.future;
      for (final MapEntry<String, Future<void> Function()> attempt
          in attempts.entries) {
        try {
          await attempt.value();
        } on StateError {
          refused.add(attempt.key);
        }
      }
    });
    final Future<void> expectOld = expectLater(old, throwsStateError);

    DatabaseManager().dispose();
    DatabaseManager().setConnection(sqlite3.openInMemory());
    DB.statement('CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT)');
    gate.complete();
    await expectOld;

    expect(refused, attempts.keys);
    expect(await notes(), isEmpty);

    // Work that outlives the callback belongs to the app again.
    ended.complete();
    await leftBehind;
    expect(await notes(), ['later']);
  });

  test('a turn that was handed on is lost when the queue closes', () async {
    // Closes the queue at every step between the end of one turn and the
    // start of the next.
    for (int steps = 0; steps < 12; steps++) {
      final WriteQueue queue = WriteQueue();
      final Completer<void> gate = Completer<void>();
      bool isClosed = false;
      bool ranLate = false;
      final Future<void> first = queue.hold(() => gate.future);
      final Future<void> next = queue
          .hold(() async => ranLate = isClosed)
          .then<void>((_) {}, onError: (Object _) {});

      gate.complete();
      for (int step = 0; step < steps; step++) {
        await null;
      }
      queue.close();
      isClosed = true;
      await Future.wait([first, next]);

      expect(ranLate, isFalse, reason: 'closed after $steps steps');
    }
  });

  group('a turn that does not end', () {
    testWidgets('is warned about once, and breaks nothing', (tester) async {
      final FakeLogManager log = Log.fake();
      addTearDown(Log.unfake);
      final (Completer<void> gate, Future<void> first) = open();
      await tester.pump();
      final Future<void> waiting = insert('a');
      final Future<void> alsoWaiting = insert('b');

      await tester.pump(const Duration(seconds: 4));
      log.assertNothingLogged();
      await tester.pump(const Duration(seconds: 60));
      expect(log.entries, hasLength(1));
      expect(log.entries.single.level, 'warning');

      gate.complete();
      await Future.wait([first, waiting, alsoWaiting]);
      expect(await notes(), ['open', 'a', 'b']);
      expect(log.entries, hasLength(1));
    });

    testWidgets('is let through quietly without a log service', (tester) async {
      expect(Magic.bound('log'), isFalse);
      final (Completer<void> gate, Future<void> first) = open();
      await tester.pump();
      final Future<void> waiting = insert('a');

      await tester.pump(const Duration(seconds: 6));
      expect(tester.takeException(), isNull);

      gate.complete();
      await Future.wait([first, waiting]);
      expect(await notes(), ['open', 'a']);
    });

    testWidgets('is not warned about while nobody waits', (tester) async {
      final FakeLogManager log = Log.fake();
      addTearDown(Log.unfake);
      final (Completer<void> gate, Future<void> first) = open();

      await tester.pump(const Duration(seconds: 60));
      gate.complete();
      await first;

      log.assertNothingLogged();
    });
  });

  test('setting the connection that is already set changes nothing', () async {
    final (Completer<void> gate, Future<void> first) = open();
    await settle();
    final Future<void> waiting = insert('waiting');

    DatabaseManager().setConnection(DatabaseManager().connection);
    gate.complete();
    await Future.wait([first, waiting]);

    expect(await notes(), ['open', 'waiting']);
  });

  test('nothing left over from a closed connection reaches the next', () async {
    final (Completer<void> gate, Future<void> old) = open();
    await settle();
    final Future<void> waiting = DB.table('notes').truncate();
    final Future<void> expectWaiting = expectLater(waiting, throwsStateError);
    final Future<void> expectOld = expectLater(old, throwsStateError);

    DatabaseManager().dispose();
    DatabaseManager().setConnection(sqlite3.openInMemory());
    DB.statement('CREATE TABLE notes (id INTEGER PRIMARY KEY, text TEXT)');
    final (Completer<void> nextGate, Future<void> next) = open();
    await settle();

    gate.complete();
    await expectOld;
    await expectWaiting;
    expect(DatabaseManager().connection.autocommit, isFalse);
    nextGate.complete();
    await next;

    expect(await notes(), ['open']);
  });
}
