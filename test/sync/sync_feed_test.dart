import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:magic/magic.dart';
import 'package:magic_local_storage/magic_local_storage.dart';
import 'package:sqlite3/common.dart' show CommonDatabase;
import 'package:sqlite3/sqlite3.dart';

/// A minimal [SyncFeed] whose pending rows, adoption outcome, batch size and
/// page bound are all handed in by the test, so one class covers every QA
/// scenario instead of a subclass per test.
class _TestFeed extends SyncFeed {
  _TestFeed({
    required this.resource,
    this.batchSize = 500,
    this.maxPages = 100,
    this.pendingRows = const <SyncPushRow>[],
    this.filterPendingBySinceMillis = false,
    this._onAdoptRow,
  });

  @override
  final String resource;

  @override
  String get envelopeKey => 'rows';

  @override
  final int batchSize;

  @override
  final int maxPages;

  /// The rows [pending] answers.
  final List<SyncPushRow> pendingRows;

  /// Whether [pending] filters [pendingRows] by `sinceMillis` (a strict `>`,
  /// matching the documented reader). False keeps the old behaviour of
  /// answering [pendingRows] unconditionally, which most scenarios here do
  /// not need a real filter for; the mark-boundary scenarios do.
  final bool filterPendingBySinceMillis;

  final Future<bool> Function({
    required String account,
    required Map<String, dynamic> row,
  })?
  _onAdoptRow;

  /// Every row [adoptRow] was asked to write, in call order.
  final List<Map<String, dynamic>> adopted = <Map<String, dynamic>>[];

  @override
  String get feed => 'test-feed';

  @override
  Future<List<SyncPushRow>> pending({
    required String account,
    required int sinceMillis,
    required String scope,
  }) async => filterPendingBySinceMillis
      ? pendingRows.where((SyncPushRow row) => row.mark > sinceMillis).toList()
      : pendingRows;

  @override
  Future<bool> adoptRow({
    required String account,
    required Map<String, dynamic> row,
  }) async {
    adopted.add(row);
    if (_onAdoptRow != null) return _onAdoptRow(account: account, row: row);
    return true;
  }
}

void main() {
  setUp(() {
    MagicApp.reset();
    Magic.flush();
    Magic.singleton('log', () => LogManager());
    DatabaseManager().setConnection(sqlite3.openInMemory());
    CreateSyncCursorsTable().up();
  });

  tearDown(DatabaseManager().dispose);

  test("a 2-batch push where the second batch answers 500 advances the stored mark "
      "to the first batch's last mark and reports the failure", () async {
    int postCalls = 0;

    Http.fake((MagicRequest request) {
      if (request.method == 'POST') {
        postCalls++;
        if (postCalls == 1) return Http.response({'data': <Object?>[]}, 200);
        return Http.response({'message': 'server error'}, 500);
      }

      return Http.response({'data': <Object?>[], 'has_more': false}, 200);
    });

    final _TestFeed feed = _TestFeed(
      resource: 'items',
      batchSize: 2,
      pendingRows: const <SyncPushRow>[
        (data: {'id': 1}, mark: 100),
        (data: {'id': 2}, mark: 200),
        (data: {'id': 3}, mark: 300),
      ],
    );

    final SyncReport report = await feed.run(
      scope: 'scope-a',
      account: 'acc-1',
    );

    expect(report.complete, isFalse);
    expect(report.failure, contains('push failed with HTTP 500'));
    expect(report.pushed, 2);

    final SyncBookmarks bookmarks = const SyncLedger().read(
      scope: 'scope-a',
      feed: 'test-feed',
    );
    expect(
      bookmarks.pushMark,
      200,
      reason: 'only the first (succeeded) batch may advance the mark',
    );
    expect(
      bookmarks.pullCursor,
      isNull,
      reason: 'a failed push never reaches the pull half',
    );
  });

  test('rows that share a mark across a batch boundary are resent rather than '
      'lost: the mark never steps past the shared value until every row at it '
      'is sent', () async {
    int postCalls = 0;

    Http.fake((MagicRequest request) {
      if (request.method == 'POST') {
        postCalls++;
        if (postCalls == 1) return Http.response({'data': <Object?>[]}, 200);
        return Http.response({'message': 'server error'}, 500);
      }

      return Http.response({'data': <Object?>[], 'has_more': false}, 200);
    });

    final List<SyncPushRow> rows = <SyncPushRow>[
      for (int i = 0; i < 600; i++) (data: {'id': i}, mark: 1000),
    ];

    final _TestFeed feed = _TestFeed(
      resource: 'items',
      batchSize: 500,
      pendingRows: rows,
      filterPendingBySinceMillis: true,
    );

    final SyncReport firstRun = await feed.run(
      scope: 'scope-f',
      account: 'acc-1',
    );

    expect(firstRun.complete, isFalse);
    expect(firstRun.pushed, 500);

    final SyncBookmarks afterFirst = const SyncLedger().read(
      scope: 'scope-f',
      feed: 'test-feed',
    );
    expect(
      afterFirst.pushMark,
      lessThan(1000),
      reason:
          'every row in the accepted batch shares mark 1000 with the '
          'unsent 100, so the mark must not reach 1000 yet',
    );

    // The server now accepts everything, including the batch it refused
    // the first time.
    Http.fake((MagicRequest request) {
      if (request.method == 'POST') {
        return Http.response({'data': <Object?>[]}, 200);
      }

      return Http.response({'data': <Object?>[], 'has_more': false}, 200);
    });

    final SyncReport secondRun = await feed.run(
      scope: 'scope-f',
      account: 'acc-1',
    );

    expect(secondRun.complete, isTrue);
    expect(
      secondRun.pushed,
      greaterThanOrEqualTo(100),
      reason:
          'the 100 rows the mark stopped short of must be resent, the '
          'first 500 may be resent alongside them',
    );
  });

  test('an adoptRow that throws after a batch was accepted reports the rows '
      'that batch already pushed, not zero', () async {
    Http.fake((MagicRequest request) {
      if (request.method == 'POST') {
        return Http.response({
          'data': <Object?>[
            {'id': 1},
          ],
        }, 200);
      }

      return Http.response({'data': <Object?>[], 'has_more': false}, 200);
    });

    final _TestFeed feed = _TestFeed(
      resource: 'items',
      batchSize: 2,
      pendingRows: const <SyncPushRow>[
        (data: {'id': 1}, mark: 100),
        (data: {'id': 2}, mark: 200),
      ],
      onAdoptRow:
          ({required String account, required Map<String, dynamic> row}) async {
            throw StateError('cannot adopt this row');
          },
    );

    final SyncReport report = await feed.run(
      scope: 'scope-g',
      account: 'acc-1',
    );

    expect(report.complete, isFalse);
    expect(
      report.pushed,
      2,
      reason: 'the batch that threw was already accepted by the server',
    );
  });

  test("a pull over 3 pages stores the last page's cursor", () async {
    int getCalls = 0;

    Http.fake((MagicRequest request) {
      if (request.method == 'GET') {
        getCalls++;
        final bool last = getCalls == 3;
        return Http.response({
          'data': <Object?>[],
          'cursor': 'page-$getCalls',
          'has_more': !last,
        }, 200);
      }

      return Http.response({'data': <Object?>[]}, 200);
    });

    final _TestFeed feed = _TestFeed(resource: 'items');

    final SyncReport report = await feed.run(
      scope: 'scope-b',
      account: 'acc-1',
    );

    expect(report.complete, isTrue);
    expect(getCalls, 3);

    final SyncBookmarks bookmarks = const SyncLedger().read(
      scope: 'scope-b',
      feed: 'test-feed',
    );
    expect(bookmarks.pullCursor, 'page-3');
  });

  test('a pull that never ends stops at maxPages with a failure', () async {
    Http.fake((MagicRequest request) {
      if (request.method == 'GET') {
        return Http.response({
          'data': <Object?>[],
          'cursor': 'same',
          'has_more': true,
        }, 200);
      }

      return Http.response({'data': <Object?>[]}, 200);
    });

    final _TestFeed feed = _TestFeed(resource: 'items', maxPages: 3);

    final SyncReport report = await feed.run(
      scope: 'scope-c',
      account: 'acc-1',
    );

    expect(report.complete, isFalse);
    expect(report.failure, contains('3 pages'));
  });

  test(
    'an adoptRow that throws yields a failure report, not a throw',
    () async {
      Http.fake((MagicRequest request) {
        if (request.method == 'GET') {
          return Http.response({
            'data': <Object?>[
              {'id': 1},
            ],
            'has_more': false,
          }, 200);
        }

        return Http.response({'data': <Object?>[]}, 200);
      });

      final _TestFeed feed = _TestFeed(
        resource: 'items',
        onAdoptRow:
            ({
              required String account,
              required Map<String, dynamic> row,
            }) async {
              throw StateError('cannot adopt this row');
            },
      );

      final SyncReport report = await feed.run(
        scope: 'scope-d',
        account: 'acc-1',
      );

      expect(report.complete, isFalse);
      expect(report.failure, isNotNull);
    },
  );

  group('a switch to another database during a run', () {
    late CommonDatabase before;

    setUp(() {
      before = DatabaseManager().connection;
      addTearDown(before.close);
      Http.fake((MagicRequest request) {
        return Http.response({
          'data': [
            {'id': 1},
            {'id': 2},
          ],
          'cursor': 'past-both',
          'has_more': false,
        }, 200);
      });
    });

    void switchDatabase() {
      DatabaseManager().setConnection(sqlite3.openInMemory());
      CreateSyncCursorsTable().up();
    }

    SyncBookmarks bookmarks() =>
        const SyncLedger().read(scope: 'scope-a', feed: 'test-feed');

    test('between two rows ends it with a failure', () async {
      final List<CommonDatabase> adoptedIn = <CommonDatabase>[];
      final _TestFeed feed = _TestFeed(
        resource: 'items',
        onAdoptRow: ({required account, required row}) async {
          adoptedIn.add(DatabaseManager().connection);
          // The app switches on its own, not as part of adopting the row.
          Zone.root.scheduleMicrotask(switchDatabase);

          return true;
        },
      );

      final SyncReport report = await feed.run(
        scope: 'scope-a',
        account: 'acc-1',
      );

      expect(report.failure, isNotNull);
      expect(adoptedIn, [same(before)]);
      expect(bookmarks(), (pullCursor: null, pushMark: 0));
      expect(before.select('SELECT * FROM sync_cursors'), isEmpty);
    });

    group('with another sign-in', () {
      late String signedIn;
      late List<(String, String, Object?)> requests;

      /// Answers every request, after which the app signs in as `second`, on
      /// a database of its own.
      void switchAfter(String method) {
        signedIn = 'first';
        requests = <(String, String, Object?)>[];
        Http.fake((MagicRequest request) {
          requests.add((signedIn, request.method, request.data));
          if (request.method == method && signedIn == 'first') {
            switchDatabase();
            signedIn = 'second';
          }

          return Http.response({
            'data': <Object?>[],
            'cursor': 'next',
            'has_more': true,
          }, 200);
        });
      }

      test('sends no further batch', () async {
        switchAfter('POST');

        final SyncReport report = await _TestFeed(
          resource: 'items',
          batchSize: 1,
          pendingRows: const <SyncPushRow>[
            (data: {'id': 1}, mark: 100),
            (data: {'id': 2}, mark: 200),
          ],
        ).run(scope: 'scope-a', account: 'first');

        expect(requests, hasLength(1));
        expect(requests.single.$1, 'first');
        expect(report.failure, startsWith('sync failed'));
        expect(report.pushed, 1);
        expect(bookmarks(), (pullCursor: null, pushMark: 0));
      });

      test('asks for no page after the last batch', () async {
        switchAfter('POST');

        final SyncReport report = await _TestFeed(
          resource: 'items',
          pendingRows: const <SyncPushRow>[
            (data: {'id': 1}, mark: 100),
          ],
        ).run(scope: 'scope-a', account: 'first');

        expect(requests.map((request) => request.$2), ['POST']);
        expect(report.failure, startsWith('sync failed'));
      });

      test('asks for no further page', () async {
        switchAfter('GET');

        final SyncReport report = await _TestFeed(resource: 'items')
            .run(scope: 'scope-a', account: 'first');

        expect(requests.map((request) => request.$1), ['first']);
        expect(report.failure, startsWith('sync failed'));
      });

      test('sends nothing when it came while the rows were read', () async {
        switchAfter('none');
        final Future<SyncReport> run = _TestFeed(
          resource: 'items',
          pendingRows: const <SyncPushRow>[
            (data: {'id': 1}, mark: 100),
          ],
        ).run(scope: 'scope-a', account: 'first');
        switchDatabase();

        expect((await run).failure, startsWith('sync failed'));
        expect(requests, isEmpty);
      });
    });

    for (final (String half, int status) in [('pull', 200), ('push', 500)]) {
      test(
        'before the bookmark after a $half ends it with a failure',
        () async {
          Http.fake((MagicRequest request) {
            switchDatabase();

            return Http.response({'data': <Object?>[], 'cursor': 'x'}, status);
          });

          final SyncReport report = await _TestFeed(
            resource: 'items',
            pendingRows: half == 'push'
                ? const <SyncPushRow>[
                    (data: {'id': 1}, mark: 100),
                  ]
                : const <SyncPushRow>[],
          ).run(scope: 'scope-a', account: 'acc-1');

          expect(report.failure, startsWith('sync failed'));
          expect(DB.select('SELECT * FROM sync_cursors'), isEmpty);
        },
      );
    }
  });

  test(
    'a feed whose resource is "items" requests /items/sync and /items',
    () async {
      final FakeNetworkDriver fake = Http.fake(
        (MagicRequest request) =>
            Http.response({'data': <Object?>[], 'has_more': false}, 200),
      );

      final _TestFeed feed = _TestFeed(
        resource: 'items',
        pendingRows: const <SyncPushRow>[
          (data: {'id': 1}, mark: 1),
        ],
      );

      await feed.run(scope: 'scope-e', account: 'acc-1');

      fake.assertSent(
        (MagicRequest r) => r.method == 'POST' && r.url == '/items/sync',
      );
      fake.assertSent(
        (MagicRequest r) => r.method == 'GET' && r.url == '/items',
      );
    },
  );
}
