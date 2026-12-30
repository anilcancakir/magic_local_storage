/// Database configuration, registered as a `configFactories` entry.
///
/// Magic core no longer merges a database default, so an app that registers
/// `DatabaseServiceProvider` lists this factory (or its own `database` map) in
/// `Magic.init(configFactories: [...])`. Without it the manager still opens
/// `magic_app.db` on the `sqlite` connection.
///
/// The database file lives under `MagicPaths.appData()` on native platforms
/// (the documents directory, or purgeable cache storage on tvOS); on web it is
/// backed by `sqlite3.wasm` and IndexedDB.
///
/// A native connection also takes `busy_timeout`, `journal_mode`,
/// `synchronous` and `cache_size`, each run as the pragma of its name when the
/// database opens, and `background_checkpoint`, which moves the write-ahead log
/// into the file from another isolate. None is set here: an app that wants them
/// registers its own map.
Map<String, dynamic> get databaseConfig => {
  'database': {
    'default': 'sqlite',
    'connections': {
      'sqlite': {'driver': 'sqlite', 'database': 'magic_app.db', 'prefix': ''},
    },
  },
};
