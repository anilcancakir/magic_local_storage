# Queries

Run raw SQL, build queries with the fluent `QueryBuilder` and group writes in a transaction through the `DB` facade.

- [Basic Usage](#basic-usage)
- [Quick Reference](#quick-reference)
- [Raw Queries](#raw-queries)
- [Query Builder](#query-builder)
- [Transactions](#transactions)
- [Schema Awareness](#schema-awareness)
- [Gotchas](#gotchas)
- [Related Documentation](#related-documentation)

<a name="basic-usage"></a>
## Basic Usage

```dart
import 'package:magic_local_storage/magic_local_storage.dart';

Future<void> main() async {
  final int id = await DB.table('users').insert({'name': 'Ada', 'email': 'ada@example.com'});

  final List<Map<String, dynamic>> adults = await DB.table('users')
      .where('age', '>=', 18)
      .orderBy('name')
      .limit(10)
      .get();

  print('$id, ${adults.length}');
}
```

<a name="quick-reference"></a>
## Quick Reference

| Call | Returns | Meaning |
|:-----|:--------|:--------|
| `DB.table(name)` | `QueryBuilder` | Starts a query on a table. |
| `DB.select(sql, [params])` | `List<Map<String, dynamic>>` | Synchronous raw `SELECT`. |
| `DB.insert(sql, [params])` | `int` | Raw insert; the last inserted row id. |
| `DB.update(sql, [params])`, `DB.delete(sql, [params])` | `int` | Raw write; the number of changed rows. |
| `DB.statement(sql, [params])` | `void` | Raw statement with no result: DDL, `PRAGMA`, savepoints. |
| `DB.transaction(callback)` | `Future<T>` | Runs the callback in one transaction, after any that is open. |
| `DB.beginTransaction()`, `DB.commit()`, `DB.rollback()` | `void` | Manual control. |

<a name="raw-queries"></a>
## Raw Queries

Raw calls are synchronous: `DatabaseManager().connection` is a local SQLite handle, so nothing waits on a network. Bind values with `?` placeholders and pass them as the second argument; never interpolate user input into the SQL string.

```dart
import 'package:magic_local_storage/magic_local_storage.dart';

void main() {
  final List<Map<String, dynamic>> adults = DB.select('SELECT * FROM users WHERE age > ?', [18]);

  final int id = DB.insert('INSERT INTO users (name, email) VALUES (?, ?)', ['Ada', 'ada@example.com']);
  final int changed = DB.update('UPDATE users SET name = ? WHERE id = ?', ['Grace', id]);
  final int removed = DB.delete('DELETE FROM users WHERE id = ?', [id]);

  DB.statement('CREATE INDEX idx_users_email ON users(email)');

  print('${adults.length} $changed $removed');
}
```

<a name="query-builder"></a>
## Query Builder

`DB.table(name)` returns a `QueryBuilder`. Chain constraints, then end with a method that runs the query.

| Constraint | Meaning |
|:-----------|:--------|
| `select(columns)` | Restricts the columns; the default is `*`. Each entry is a raw SQL fragment, see below. |
| `where(column, value)`, `where(column, operator, value)` | An `AND` condition; two arguments mean `=`. |
| `whereNull(column)`, `whereNotNull(column)` | `IS NULL` and `IS NOT NULL`. |
| `orderBy(column, [direction])` | `asc` by default, `asc` or `desc` in any case; repeat for a second sort key. |
| `limit(count)`, `offset(count)` | Paging. |

`where` accepts the operators `=`, `==`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `like`, `not like`, `glob`, `not glob`, `match`, `is` and `is not`, in any case; any other operator, `in` included, throws an `ArgumentError`, and so does an `orderBy` direction other than `asc` or `desc`. A `null` value becomes `IS NULL` with `=`, `==` or `is` (and in the two-argument form) and `IS NOT NULL` with `!=`, `<>` or `is not`; with any other operator it throws an `ArgumentError`.

A plain name, letters, digits and underscores with optional dotted parts (`order`, `users.id`, `cache.items`), is quoted as an identifier wherever the builder takes a table or column: `table`, `where`, `whereNull`, `whereNotNull`, `orderBy`, `value`, `pluck`, `insert` and `update`. So a keyword column such as `order` or `group` works, and `value('order')` and `pluck('order')` read it back under its bare name. Anything else is written exactly as given, so an expression keeps working: `orderBy('name COLLATE NOCASE')`, `orderBy('RANDOM()')`, `where('lower(email)', email)`, `where('date(created_at)', '>=', day)` and `json_extract(data, '$.a')`; a hand-quoted `'"order"'` stays as written. `select([...])` entries are always raw SQL, so an expression such as `COUNT(*) AS total` works there and a keyword column has to be quoted by hand: `select(['"order"'])`.

| Terminal | Returns | Meaning |
|:---------|:--------|:--------|
| `get()` | `Future<List<Map<String, dynamic>>>` | Every matching row. |
| `first()` | `Future<Map<String, dynamic>?>` | The first row, or `null`. |
| `value<T>(column)` | `Future<T?>` | One column of the first row. |
| `pluck<T>(column)` | `Future<List<T>>` | One column of every row. |
| `count()`, `exists()` | `Future<int>`, `Future<bool>` | Aggregate checks. |
| `insert(map)` | `Future<int>` | The new row id; `0` when no key matches a column. |
| `insertAll(records)` | `Future<void>` | One insert per record. |
| `update(map)`, `delete()` | `Future<int>` | The number of changed rows. |
| `truncate()` | `Future<void>` | Deletes every row of the table. |

```dart
import 'package:magic_local_storage/magic_local_storage.dart';

Future<void> main() async {
  final Map<String, dynamic>? user = await DB.table('users').where('email', 'ada@example.com').first();
  final List<String> names = await DB.table('users').whereNotNull('email').orderBy('name', 'desc').pluck<String>('name');
  final bool taken = await DB.table('users').where('name', 'Ada').exists();

  await DB.table('users').where('id', 1).update({'name': 'Grace'});
  await DB.table('users').whereNull('email').delete();

  print('$user $names $taken');
}
```

Values are converted on the way in: `bool` becomes `1` or `0`, `DateTime` and `Carbon` become ISO 8601 text, and a `Map` or `List` becomes JSON text. Reads return the raw SQLite values, so a boolean column comes back as `0` or `1`; a `Model` cast turns them back, see [Models](./models.md).

> [!WARNING]
> SQLite compares dates as text. On magic 2 a `Model` stores `created_at`, `updated_at` and every `datetime` column as UTC text (`2026-01-02T07:00:00.000Z`), while the builder writes a local `DateTime` or `Carbon` as local text without a zone. Give such a column the same text, in `where` and also in `insert` and `update`, or rows are missed without an error:
>
> ```dart
> import 'package:magic/magic.dart';
> import 'package:magic_local_storage/magic_local_storage.dart';
>
> Future<void> main() async {
>   final Carbon today = Carbon.now().startOfDay();
>   final rows = await DB.table('notes').where('created_at', '>=', UtcDateTimeCast.textOf(today)).get();
>
>   print(rows);
> }
> ```
>
> `date(created_at)` answers the UTC day there. For a day of the device, compare with the text of its first moment and of the next day's. An app coming from magic 1 has rows in the old text: read [Rows Already Stored](https://anilcancakir.com/magic/docs/getting-started/upgrade#stored-rows) before the first save.

<a name="transactions"></a>
## Transactions

`DB.transaction` runs the callback between `BEGIN` and `COMMIT` and rolls back when it throws, rethrowing your error.

```dart
import 'package:magic_local_storage/magic_local_storage.dart';

Future<void> main() async {
  await DB.transaction(() async {
    final int userId = await DB.table('users').insert({'name': 'Ada'});
    await DB.table('profiles').insert({'user_id': userId, 'bio': 'Mathematician'});
  });
}
```

Do not call `DB.commit()` or `DB.rollback()` inside the callback: the block owns the transaction, and anything written afterwards would run outside it. When the callback fails after closing it, the rollback is skipped so your error is not replaced by `cannot rollback - no transaction is active`; on success the call throws a `StateError` naming the mistake, because returning normally would claim the block was atomic.

### Overlapping Work

All of the app shares one connection. When a background sync and somebody tapping save meet, `DB.transaction` calls run one after the other, in the order they were made. A `QueryBuilder` or model write, `SyncLedger.write` or a `Migrator` run from outside the callback waits for the open transaction, so it is not rolled back with it. An error frees the queue for the next one.

- `DB.statement`, `DB.insert`, `DB.update`, `DB.delete` and `Schema` are synchronous and cannot wait. Called from elsewhere while a transaction is open, they still land in it; write through `DB.table` where work can overlap. `SyncFeed.adoptRow` has its turn already, so a raw statement is safe there.
- Reads do not wait, and see what the open transaction has written so far.
- Every other write of the app waits until the callback ends, so keep it short and to the database, with no request in it. After five seconds the log gets one warning; nothing is cut short.
- Do not await work inside the callback that was started outside it and writes, such as an earlier `DB.transaction` call: it waits for this transaction, and this transaction waits for it.
- Work started inside the callback counts as inside while the transaction is open, awaited or not: its writes are rolled back with it, and a `DB.transaction` of its own throws. Await everything the callback starts.
- `.timeout()` on the call cancels nothing: the callback goes on and can still commit, so a retry can write twice.
- When the connection is closed, writes that still wait fail with a `StateError`, and so does everything an open callback does from then on. Neither reaches a connection opened later.

### Manual Control

To interleave other work between statements, use the manual API throughout instead of mixing the two. It takes no part in the queue: every write made meanwhile lands in the transaction, and a `DB.transaction` call throws.

```dart
import 'package:magic_local_storage/magic_local_storage.dart';

Future<void> main() async {
  DB.beginTransaction();

  try {
    await DB.table('accounts').where('id', 1).update({'balance': 90});
    await DB.table('transfers').insert({'account_id': 1, 'amount': 10});
    DB.commit();
  } catch (_) {
    DB.rollback();
    rethrow;
  }
}
```

### Nesting

`BEGIN` does not nest, so `DB.transaction` inside the callback of another one throws a `StateError`. Write directly there, since it is already part of the open transaction. A block that has to run inside someone else's transaction uses a `SAVEPOINT` through `DB.statement`, which is what `Migrator` and `SyncLedger` do.

<a name="schema-awareness"></a>
## Schema Awareness

`QueryBuilder.insert` and `update` drop every key that is not a column of the table, using the cached `PRAGMA table_info` of `DatabaseManager`. A map that carries a computed or remote-only attribute therefore never fails the write; the price is that a typo in a column name is dropped without an error. When `insert` returns `0`, none of your keys matched a column.

A table with no columns does not exist, so `insert` and `update` on it throw a `StateError` naming the table, usually because its migration has not run yet. The manager caches only tables that exist, so a table created afterwards, even by a raw `DB.statement`, is seen by the next write.

<a name="gotchas"></a>
## Gotchas

| Mistake | Fix |
|:--------|:----|
| Passing input as a table, column, operator or direction | Only values are bound. A plain name is quoted but still chooses what is read, and any other text is raw SQL: whitelist names before they reach `table`, `where`, `orderBy` or `select`. |
| `where('age', '>', null)` | It throws an `ArgumentError`; a `null` value only pairs with `=`, `==`, `!=`, `<>`, `is` and `is not`. |
| `where('id', 'in', [1, 2])` | `in` is not supported and throws an `ArgumentError`; use a raw `DB.select` with one `?` per value. |
| Writing to a table before its migration ran | It throws a `StateError` naming the table; run `Migrator().run` first. |
| Looking for an `OR` condition | Constraints are always `AND`ed; write the `OR` in a raw `DB.select`. |
| `insertAll` for an atomic bulk write | It is one insert per record; wrap it in `DB.transaction`. |
| `DB.commit()` inside `DB.transaction` | Remove it; the block commits for you. |
| `DB.transaction` inside `DB.transaction` | It throws a `StateError`; write directly, the block is already atomic. |
| A request inside `DB.transaction` | Every other write waits for it; fetch first, then open the transaction. |
| Retrying after `DB.transaction(...).timeout(...)` | The first call can still commit; let it end instead. |
| `DB.statement` for a write that can meet a transaction from elsewhere | It cannot wait and is rolled back with that transaction; write through `DB.table`. |
| Awaiting `DB.select` | It is synchronous and returns the list directly. |
| Expecting booleans back from a raw read | SQLite stores `0` and `1`; cast with a model or compare to `1`. |

<a name="related-documentation"></a>
## Related Documentation

- [Models](./models.md): `useLocal` models over the same connection.
- [Migrations](./migrations.md): creating the tables you query.
- [Configuration](./configuration.md): the connection behind `DB`.
- [Testing](../guides/testing.md): assertions with `DB.table`.
