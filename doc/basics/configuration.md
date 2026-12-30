# Configuration

Choose the database file with the `database` config, and learn how `DatabaseManager` opens SQLite on native platforms and on the web.

- [Basic Usage](#basic-usage)
- [Quick Reference](#quick-reference)
- [Tuning SQLite](#tuning-sqlite)
- [Platforms](#platforms)
- [DatabaseManager](#databasemanager)
- [The Provider](#the-provider)
- [Gotchas](#gotchas)
- [Related Documentation](#related-documentation)

<a name="basic-usage"></a>
## Basic Usage

`databaseConfig`, exported from the package barrel, is the default config. The installer registers `() => databaseConfig` in `configFactories`; to change the file name, register your own map under the same key instead:

```dart
import 'package:magic/magic.dart';
import 'package:magic_local_storage/magic_local_storage.dart';

Future<void> main() async {
  await Magic.init(
    configs: [
      {
        'database': {
          'default': 'sqlite',
          'connections': {
            'sqlite': {'driver': 'sqlite', 'database': 'notes.db', 'prefix': ''},
          },
        },
        'app': {
          'providers': [
            (app) => DatabaseServiceProvider(app),
          ],
        },
      },
    ],
  );
}
```

<a name="quick-reference"></a>
## Quick Reference

| Key | Type | Default | Meaning |
|:----|:-----|:--------|:--------|
| `database.default` | `String` | `sqlite` | The connection name `DatabaseManager.init` opens. |
| `database.connections.<name>.database` | `String` | `magic_app.db` | The database file name (native) or the IndexedDB store name (web). |
| `database.connections.<name>.driver` | `String` | `sqlite` | Carried for Laravel's shape; the manager always opens SQLite. |
| `database.connections.<name>.prefix` | `String` | empty | Carried for Laravel's shape; table names are not prefixed. |
| `database.connections.<name>.busy_timeout` | `int` | SQLite's | Milliseconds a statement waits for another connection's lock. Entering `wal` for the first time does not wait for a writer: it fails at once with `database is locked`. Native only, as are the next four. |
| `database.connections.<name>.journal_mode` | `String` | SQLite's (`delete`) | `wal` lets a read go on while another connection writes, and a commit writes less. |
| `database.connections.<name>.synchronous` | `String` | SQLite's (`full`) | `normal` syncs less often; with `wal` a power cut can lose the last commits and never damages the file. |
| `database.connections.<name>.cache_size` | `int` | SQLite's (`-2000`) | The page cache: a negative number is KiB, a positive one pages. |
| `database.connections.<name>.background_checkpoint` | `bool` | `false` | With `wal`, moves the log into the database file from another isolate, so a commit does not wait for it. Does nothing in another journal mode. |

Without any `database` config the manager still opens `magic_app.db` on the `sqlite` connection, so `databaseConfig` is a convenience rather than a requirement.

<a name="tuning-sqlite"></a>
## Tuning SQLite

SQLite's own settings suit a small database. An app that reads thousands of rows while a page builds gains from the first three keys here, and one that also writes thousands gains from the fourth:

```dart
Map<String, dynamic> get databaseConfig => {
  'database': {
    'default': 'sqlite',
    'connections': {
      'sqlite': {
        'driver': 'sqlite',
        'database': 'notes.db',
        'prefix': '',
        'journal_mode': 'wal',
        'synchronous': 'normal',
        'cache_size': -16000,
        'background_checkpoint': true,
      },
    },
  },
};
```

SQLite ignores a journal mode it does not know and reads an unknown `synchronous` as a weaker one, with no error, so check the spelling: `delete`, `truncate`, `persist`, `memory`, `wal` or `off`, and `off`, `normal`, `full` or `extra`.

With `wal` the database is up to three files: a `-wal` and a `-shm` file stand beside it while it is open, and after a process that was killed. Copy, move or delete the three together, and only while the connection is closed. With `background_checkpoint` an isolate can hold them for a moment longer, so `await DatabaseManager().filesReleased()` after `dispose()` first. Do not wait for the `-wal` file to go away: it can stay. The mode is stored in the file, so taking the key out does not go back; set `'journal_mode': 'delete'` for that. The keys do nothing on the web.

In `wal` mode a commit goes to the log, and the log has to be moved into the database file now and then. SQLite does that inside the commit that takes the log past 1,000 pages, so a large sync on the UI isolate drops frames there. With `background_checkpoint` a short-lived isolate moves it over a connection of its own, at most once a second after a commit. The connection still moves the log itself once it reaches 10,000 pages, 40 MB at SQLite's page size, so the `-wal` file can grow to about that, and further under one larger transaction or while a read stays open. An app that links the system's SQLite in place of the bundled one needs 3.51.3 or later here: before it, two connections to one database could in rare cases damage it. A move that fails is logged as a warning, no row is lost, and the next commit tries again.

<a name="platforms"></a>
## Platforms

| Platform | Backend | Where the data lives |
|:---------|:--------|:---------------------|
| Android, iOS, macOS, Windows, Linux | `sqlite3` over FFI | A file named by `database` in the application documents directory, which survives restarts and updates. |
| tvOS | `sqlite3` over FFI | A file named by `database` under `MagicPaths.appData()`, which is `app_data` under the cache directory. The system may purge it when storage runs low and never backs it up, so keep only data the app can rebuild or sync again. The app adds `path_provider_tvos`, see [Installation](../getting-started/installation.md#requirements). |
| Web | `sqlite3.wasm` | An IndexedDB-backed file system named by `database`, so rows survive a page reload. |

The platform factory is chosen at compile time, so the same code runs on every target. On the web the wasm loads from the fixed root path `/sqlite3.wasm`, so the server must serve the file at the origin root: `web/sqlite3.wasm` is found there when the app is served from the site root, and an app served from a sub-path must also map `/sqlite3.wasm` at the origin root; see [Installation](../getting-started/installation.md#web-setup).

<a name="databasemanager"></a>
## DatabaseManager

`DatabaseManager` is a singleton over the active `CommonDatabase`. Resolve it with `Magic.make<DatabaseManager>('db')` or call `DatabaseManager()`; both return the same instance.

```dart
import 'package:magic_local_storage/magic_local_storage.dart';

Future<void> main() async {
  final DatabaseManager manager = DatabaseManager();

  print(manager.isInitialized);
  print(await manager.getColumns('users')); // [id, name, email, created_at, updated_at]
  print(await manager.hasColumn('users', 'email'));

  manager.clearSchemaCache('users'); // omit the name to clear every table
  manager.dispose(); // closes the connection
}
```

| Member | Meaning |
|:-------|:--------|
| `init()` | Opens the configured connection once and dispatches core's `DatabaseConnected` event; a second call does nothing. |
| `connection` | The `CommonDatabase`; throws a `StateError` before `init()` completes. |
| `getColumns(table)`, `hasColumn(table, column)` | Column names from `PRAGMA table_info`, cached per table. |
| `clearSchemaCache([table])` | Forgets the cached columns; `Schema` and `Migrator` call it after every change. |
| `dispose()` | Closes the connection and clears the cache. |
| `filesReleased()` | Completes when no isolate holds the files of a closed connection any more; await it before you copy, move or delete them. |

The query builder and the model store filter every write against `getColumns`, so a stale cache after a manual `ALTER TABLE` drops the new column silently. Use `Schema.table` for column changes, or call `clearSchemaCache` yourself.

<a name="the-provider"></a>
## The Provider

`DatabaseServiceProvider.register()` binds `db` (the `DatabaseManager`) and `local_model_store` (a `QueryModelStore`) as singletons. `boot()` awaits `DatabaseManager.init()` and logs `Database ready [sqlite]`. A connection failure therefore surfaces during `Magic.init`, before `runApp`.

The `DatabaseConnected` event and its `db_events` siblings stay in core, so a listener written against them needs no change.

<a name="gotchas"></a>
## Gotchas

| Mistake | Fix |
|:--------|:----|
| Using `:memory:` as the `database` value in tests | The native factory joins the name onto `MagicPaths.appData()`. Open `sqlite3.openInMemory()` yourself and pass it to `DatabaseManager().setConnection`, see [Testing](../guides/testing.md). |
| Forgetting `web/sqlite3.wasm` on a web target | The first boot fails with a WebAssembly error. Run `local_storage:install` again. |
| Expecting `driver` to switch databases | Only SQLite is supported; `driver` is not read. |
| Calling `DatabaseManager().connection` before boot | It throws `Database not initialized`; wait for `Magic.init` or call `await DatabaseManager().init()`. |

<a name="related-documentation"></a>
## Related Documentation

- [Installation](../getting-started/installation.md): register the provider and the web wasm.
- [Queries](./queries.md): the `DB` facade over this connection.
- [Testing](../guides/testing.md): an in-memory connection per test.
