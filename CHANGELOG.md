# Changelog

All notable changes to this project will be documented in this file.

## [Unreleased]

## [1.3.0] - 2026-12-31

### Added

- **A native connection takes SQLite's tuning from its config.** `busy_timeout`, `journal_mode` and `synchronous`, named as on Laravel's `sqlite` connection, and `cache_size`, all under `database.connections.<name>`, run as pragmas when the database opens; a key left out keeps SQLite's own setting. With `'journal_mode': 'wal'`, `'synchronous': 'normal'` and `'cache_size': -16000` a screen that reads 20,000 rows on an iPhone 11 took 89 ms instead of 119 ms. See [Tuning SQLite](https://anilcancakir.com/magic/docs/local_storage/basics/configuration#tuning-sqlite).
- **`'background_checkpoint': true` moves the write-ahead log into the database file from another isolate.** SQLite does that inside the commit that takes the log past 1,000 pages, so the UI isolate waited there for the disk. Over 40 commits of 500 rows on an iPhone 11 the slowest commit took 20 ms instead of 59 to 73 ms. Off by default, and it needs `'journal_mode': 'wal'`. Await the new `DatabaseManager().filesReleased()` after `dispose()` before you touch the files. (`lib/src/database/connectors/background_checkpoint.dart`)

### Changed

- **`DB.select` reads each value by its position.** It looked every column up by name again for every row.
- **sqlite3 3.9.2 or later is required.** Before it, an isolate that was stopped while it closed a database could crash the app, which `background_checkpoint` makes likelier.

## [1.2.0] - 2026-12-30

### Changed

- **magic 2 is allowed: the range is `>=1.3.0 <3.0.0`.** Nothing changes for an app that stays on magic 1. An app that moves to magic 2 repairs its local rows before the first save, as [Rows Already Stored](https://anilcancakir.com/magic/docs/getting-started/upgrade#stored-rows) says, and compares a model's date column with UTC text. (`pubspec.yaml`, `doc/basics/queries.md`)

## [1.1.0] - 2026-12-23

### Fixed

- **`DB.transaction` calls that overlap run one after the other.** The app shares one connection, so when a second call began while the first waited on an `await`, its `BEGIN` failed with `cannot start a transaction within a transaction`, and a plain write from elsewhere landed inside the open transaction and was rolled back with it. Calls now queue in the order they were made, and `QueryBuilder` and local model writes, `SyncFeed.adoptRow`, `SyncLedger.write` and `Migrator` runs from outside the callback wait for the open transaction. An error frees the queue, and work that does not overlap runs as before. `DB.statement`, `DB.insert`, `DB.update`, `DB.delete` and `Schema` are synchronous and cannot wait, so they still land in an open transaction. A `DB.transaction` inside the callback of another one still fails, now with a `StateError` that says what to do instead of a `SqliteException`. A callback that awaits a write started outside it now waits forever, where a transaction failed before: start that work inside the callback, or await it first. (`lib/src/database/write_queue.dart`, `lib/src/facades/db.dart`) (#15)
- **A transaction whose connection was closed no longer goes on in the next one.** Its callback wrote into the new database, and its commit or rollback closed a transaction there. Now every query it still makes, and the call itself, fail with a `StateError`, and so does a write that still waited for the closed connection. (`lib/src/database/write_queue.dart`, `lib/src/database/database_manager.dart`, `lib/src/facades/db.dart`) (#15)
- **A sync run ends when its database is closed.** It went on in the database that followed: the rest of its rows and its bookmark landed there, so that one started past rows it never got, and the report named no failure. The run now checks its database before every request and every write, and stops with a `failure` once it is closed or replaced. (`lib/src/sync/sync_feed.dart`, `lib/src/database/write_queue.dart`, `doc/guides/sync.md`) (#15)

### Added

- **One warning in the log when writes have waited five seconds behind the same transaction.** A callback that awaits a request, or a write that waits for the callback itself, holds up every other write of the app, which would otherwise show nowhere. (`lib/src/database/write_queue.dart`) (#15)

## [1.0.2] - 2026-12-01

### Fixed

- **The database opens on an Apple TV.** The native connection factory resolves the database directory through `MagicPaths.appData()` instead of the documents directory, so on tvOS, which denies writes to Documents on a device, the file lives in `app_data` under the cache directory; every other platform still uses the documents directory. The system may purge the cache directory when storage runs low, so keep only rebuildable data in a tvOS database. The package no longer declares `path_provider` itself, since nothing under `lib/` imports it any more. The `magic` floor rises to `^1.3.0`, the release that ships `MagicPaths`. (`lib/src/database/connectors/connection_factory_io.dart`, `pubspec.yaml`)

### Changed

- **The README shows the plugin's own logo instead of the Magic logo.** `.github/logo.png`, a 512 pixel PNG of the mark the docs site serves, replaces `.github/magic-logo.svg`. (`README.md`, `.github/`)

## [1.0.1] - 2026-11-15

### Fixed

- Saving a `useLocal` model, or calling `insert` or `update`, on a table that does not exist yet now throws a `StateError` naming the table instead of reporting success, so `save()` returns `false` before the migration ran; a table created later is seen without a restart.
- Plain table and column names (letters, digits and underscores, optionally dotted such as `users.id` or `cache.items`) are quoted in `Schema.create`, `Schema.table`, `Schema.drop`, `Schema.rename` and the query builder's `where`, `orderBy`, `value`, `pluck`, `insert` and `update`, so a column named `order`, `group` or `index` works; any other text, such as `lower(email)` or `name COLLATE NOCASE`, is written as given, so a caller passing an expression sees no change. A string default containing `'` no longer breaks `CREATE TABLE`, and a schema-qualified table such as `cache.items` is now read and written.
- `where` rejects an operator outside `=`, `==`, `!=`, `<>`, `<`, `<=`, `>`, `>=`, `like`, `not like`, `glob`, `not glob`, `match`, `is` and `is not`, and `orderBy` a direction other than `asc` or `desc`, with an `ArgumentError`, so neither can carry SQL.
- A connection opened by the provider treats a double-quoted name as an identifier only, so a mistyped quoted column fails with `no such column` instead of matching a string literal.
- `where(column, '=', null)` no longer binds `'='` as the value: a `null` value compiles to `IS NULL` with `=`, `==`, `is` or two arguments and to `IS NOT NULL` with `!=`, `<>` or `is not`, and throws an `ArgumentError` with any other operator.
- `make:migration`, `make:seeder` and `make:factory` refuse a name with `..`, an empty segment, a backslash or a colon instead of writing outside `lib/database/`.
- Corrected the sqlite3 repository links and the wasm compatibility notes, the example's web setup, and the `llms.txt` setup sample, which now calls `Magic.init`.
- The documentation and the agent skill now match the code: a write to a table that does not exist throws a `StateError` (so `save()` returns `false` on a local-only model and `Factory.create()` throws) rather than dropping every attribute or answering `0`; with `useLocal` and `useRemote` both on, `find` falls back to the API on a miss and `all` only when the local read throws; `SyncFeed.run` logs only a thrown exception, not a refused HTTP response; the testing guide no longer lists `Http.unfake()` among the statics a container reset leaves; and the web wasm is always requested at the origin root `/sqlite3.wasm`, so an app served from a sub-path must still serve the file there.
- The agent skill listing is shorter.

### Changed

- The `make:migration` skeleton's `down()` throws `UnsupportedError` until you write the rollback, so a rollback can no longer forget a migration that is still applied.
- `local_storage:install` downloads the `sqlite3.wasm` of the `sqlite3` release the project resolved, falling back to 3.9.1 when it cannot read it.
- The package page is `https://anilcancakir.com/magic/local_storage` and the documentation links sit under `https://anilcancakir.com/magic/docs/local_storage`.

## [1.0.0] - 2026-11-14

### Added

- **First release.** The SQLite layer for Magic apps, moved out of `magic` core 1.0.0. A model with `useLocal => true` needs this package.
- `DB` and `Schema` facades on one local SQLite connection, with `Migration` and `Migrator`, `Seeder`, `Factory` and `Seeding.run`, and a `QueryBuilder` behind `Model.query()`.
- `QueryModelStore`, the storage behind every `useLocal` model, replaceable at the `LocalModelStore` container key.
- `SyncFeed` and `SyncLedger`: a push-then-pull sync skeleton.
- `DatabaseServiceProvider` and the `databaseConfig` config factory.
- Generators `make:migration`, `make:seeder` and `make:factory`, and `local_storage:install`, which downloads `web/sqlite3.wasm` for a project with a `web/` folder.
- A `dowel` plugin provider (`MagicLocalStorageDowelProvider`) that `dart run magic:dowel plugin:install magic_local_storage` registers.
- Native through FFI, web through `sqlite3.wasm`. Built on `sqlite3` 3.9.1, `path_provider` ^2.1.6, `path` ^1.9.1 and `dowel` ^1.0.0. Requires Dart 3.13, Flutter 3.47 and `magic` ^1.0.0.
