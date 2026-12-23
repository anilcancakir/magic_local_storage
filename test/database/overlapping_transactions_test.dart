import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:magic/magic.dart';
import 'package:magic_local_storage/magic_local_storage.dart';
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
}
