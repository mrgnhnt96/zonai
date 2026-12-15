import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:zonai/deps.dart';
import 'package:zonai/src/db_mutator/payloads/payloads.dart';
import 'package:zonai/src/db_mutator/zonai_db/zonai_db.dart';
import 'package:zonai/src/domain/settings.dart';
import 'package:zonai_logger/zonai_logger.dart';
import 'package:zonai_schema/zonai_schema.dart';
import '../support/e2e_fixture.dart';
import '../support/temp_directory.dart';

/// `$.sequence` orders commits, under `ZONAI_HTTP_WORKERS > 1`.
///
/// With several HTTP workers, each serving isolate builds its own [ZonaiDb]
/// (`zonaiDbProvider` caches it in an isolate-local global), so each has its
/// own write chain and its own worker processes. Nothing in zonai orders
/// writes across them; only SQLite's single writer does. This test stands up
/// exactly that: [_workers] isolates, each with its own [ZonaiDb] on one
/// project, issuing interleaved creates and updates at once.
///
/// Commit order is observed independently of the column under test: a
/// test-only trigger appends every written row's `seq` to an `AUTOINCREMENT`
/// log, inside the writing statement. A log entry's position is therefore the
/// order its statement committed in.
///
/// Reuses the `e2e/data_plane_access_repro` fixture, whose `notes` table
/// carries a `seq` column.
void main() {
  group('sequence column e2e', () {
    late Directory projectRoot;
    late Settings settings;
    late String dbPath;

    setUpAll(() async {
      if (!_runningOnDartVm) return;

      var fixtureRoot = Directory(
        p.normalize(
          p.join(
            Directory.current.path,
            '..',
            '..',
            'e2e',
            'data_plane_access_repro',
          ),
        ),
      );
      if (!fixtureRoot.existsSync()) {
        fixtureRoot = Directory(p.normalize('e2e/data_plane_access_repro'));
      }
      expect(
        fixtureRoot.existsSync(),
        isTrue,
        reason: 'fixture missing at ${fixtureRoot.path}',
      );

      projectRoot = createCanonicalTempSync('zonai_sequence_e2e_');
      final repoRoot = fixtureRoot.parent.parent;
      copyFixtureTree(fixtureRoot, projectRoot);
      rewriteFixturePubspec(
        projectRoot: projectRoot,
        repoRoot: repoRoot,
        packageName: 'zonai_data_plane_access_repro',
      );

      final pubGet = await Process.run(Platform.resolvedExecutable, const [
        'pub',
        'get',
      ], workingDirectory: projectRoot.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}\n${pubGet.stdout}');

      settings = await _loadSettings(projectRoot.path);
      dbPath = await runMergedScopedFuture(
        () async => settings.zonaiSqlitePath,
        override: {fsProvider.overrideWith(LocalFileSystem.new)},
      );
      await runMergedScopedFuture(() async {
        for (final args in const [
          ['compile'],
          ['db', 'migrate', 'generate', '--name', 'initialize'],
          ['db', 'migrate', 'apply'],
        ]) {
          await runZonaiInFixture(projectRoot, [
            ...args,
            '--no-version-check',
            '--no-schema-version-check',
          ]);
        }
      }, override: _e2eScopeOverrides(settings));

      // The commit-order observer. Test-only: it is not part of the schema.
      sqlite3.open(dbPath)
        ..execute('''
          CREATE TABLE seq_commit_log (
            n INTEGER PRIMARY KEY AUTOINCREMENT,
            note_id TEXT NOT NULL,
            title TEXT NOT NULL,
            seq INTEGER NOT NULL
          );
          CREATE TRIGGER seq_log_insert AFTER INSERT ON notes BEGIN
            INSERT INTO seq_commit_log (note_id, title, seq)
              VALUES (NEW.id, NEW.title, NEW.seq);
          END;
          CREATE TRIGGER seq_log_update AFTER UPDATE ON notes BEGIN
            INSERT INTO seq_commit_log (note_id, title, seq)
              VALUES (NEW.id, NEW.title, NEW.seq);
          END;
        ''')
        ..dispose();
    });

    tearDownAll(() {
      if (!_runningOnDartVm) return;
      deleteTempDirectory(projectRoot);
    });

    test('across $_workers isolates, commit order never lowers seq, and a '
        '(seq, id) reader misses no row', () async {
      if (!_runningOnDartVm) return;

      // Tokens and a few shared rows, made before the writers start, so
      // every writer also updates rows another isolate is writing.
      final (:admin, :owner, :shared) = await _withDb(projectRoot.path, (
        db,
      ) async {
        final admin = await _signUp(db, 'admins', 'seq-admin@example.com');
        final owner = await _signUp(db, 'users', 'seq-owner@example.com');
        final shared = <String>[
          for (var i = 0; i < 4; i++)
            '${(await _create(db, admin.jwt, owner.id, 'shared$i'))['id']}',
        ];
        return (admin: admin.jwt, owner: owner, shared: shared);
      });

      // Each writer readies its own ZonaiDb (worker processes and all), then
      // waits for one shared start, so the writes overlap rather than
      // following each isolate's staggered start-up.
      final root = projectRoot.path;
      final ready = ReceivePort();
      // Only the SendPort may cross into an isolate, never the ReceivePort.
      final readyPort = ready.sendPort;
      final writers = [
        for (var w = 0; w < _workers; w++)
          Isolate.run(
            () =>
                _write(root, w, admin, owner.jwt, owner.id, shared, readyPort),
          ),
      ];
      // A writer that dies before it is ready fails the test, not hangs it.
      final starts = await Future.any([
        ready.take(_workers).cast<SendPort>().toList(),
        Future.wait(writers).then<List<SendPort>>(
          (_) => throw StateError('writers finished before the start'),
        ),
      ]);
      ready.close();
      var writing = true;
      late final Future<List<int>> allWritten;

      // The reader pages by `(seq, id) > cursor` while the writes run, and
      // keeps the last seq it saw for each row.
      final seen = <String, int>{};
      var pages = 0;
      await _withDb(root, (db) async {
        await _warmUp(db, owner.jwt);
        for (final start in starts) {
          start.send(null);
        }
        allWritten = Future.wait(writers).whenComplete(() => writing = false);
        var cursor = (seq: -1, id: '');
        while (true) {
          final stillWriting = writing;
          final page = await db.list(
            'notes',
            ListPayload(
              where: Or([
                Gt('seq', cursor.seq),
                And([Eq('seq', cursor.seq), Gt('id', cursor.id)]),
              ]),
              orderBy: const [
                OrderByTerm(column: 'seq'),
                OrderByTerm(column: 'id'),
              ],
              limit: 7,
              jwt: owner.jwt,
            ),
          );
          pages++;
          for (final row in page.items) {
            seen['${row['id']}'] = row['seq']! as int;
            cursor = (seq: row['seq']! as int, id: '${row['id']}');
          }
          // Done only on an empty page that began after the last write.
          if (page.items.isEmpty && !stillWriting) break;
          if (page.items.isEmpty) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
        }
      });
      final written = await allWritten;

      final db = sqlite3.open(dbPath);
      addTearDown(db.dispose);
      final log = [
        for (final row in db.select(
          'SELECT n, note_id, title, seq FROM seq_commit_log ORDER BY n',
        ))
          (
            id: row['note_id'] as String,
            title: row['title'] as String,
            seq: row['seq'] as int,
          ),
      ];
      // The fixture declares the (seq, id) index `$.sequence` asks for, and
      // the value each write computes is read through it, not a table scan.
      final plan = db
          .select(
            'EXPLAIN QUERY PLAN '
            'SELECT COALESCE(MAX("seq"), 0) + 1 FROM "notes"',
          )
          .map((row) => row['detail'])
          .join('\n');
      expect(plan, contains('notes_seq_id_index'));

      final finalSeqs = {
        for (final row in db.select('SELECT id, seq FROM notes'))
          row['id'] as String: row['seq'] as int,
      };

      // The writes really happened, from every isolate, and interleaved.
      final writes = written.fold<int>(0, (sum, n) => sum + n);
      expect(writes, _workers * _opsPerWorker);
      expect(log.length, greaterThanOrEqualTo(writes));
      expect(finalSeqs.length, 4 + _workers * (_opsPerWorker ~/ 2));

      // The isolates' writes really raced: commits from different workers
      // interleave, rather than one worker finishing before the next began.
      final byWorker = [
        for (final e in log)
          if (RegExp(r'^w(\d+)-').firstMatch(e.title) case final m?) m.group(1),
      ];
      var switches = 0;
      for (var i = 1; i < byWorker.length; i++) {
        if (byWorker[i] != byWorker[i - 1]) switches++;
      }
      expect(byWorker.toSet(), hasLength(_workers));
      expect(switches, greaterThan(_workers * 2));

      // Commit A before commit B => seq(A) <= seq(B), over every pair: a
      // non-decreasing log is exactly that.
      for (var i = 1; i < log.length; i++) {
        expect(
          log[i].seq,
          greaterThanOrEqualTo(log[i - 1].seq),
          reason: 'commit ${i + 1} (${log[i]}) after ${log[i - 1]}',
        );
      }
      // And each row's last logged value is the one it holds.
      final lastLogged = {for (final e in log) e.id: e.seq};
      expect(lastLogged, finalSeqs);

      // The reader missed no row, and saw each in its final state.
      expect(seen, finalSeqs);
      // It really did read while the writes ran.
      expect(pages, greaterThan(2));
    }, timeout: const Timeout(Duration(minutes: 10)));
  });
}

const _workers = 4;
const _opsPerWorker = 60;

/// One HTTP worker: its own [ZonaiDb], so its own write chain. Alternates a
/// create (as [admin]) with an update (as the rows' owner) -- of its own rows, of the [shared] ones, and now and
/// then of two rows at once. Returns how many writes it made.
Future<int> _write(
  String root,
  int worker,
  String admin,
  String ownerJwt,
  String owner,
  List<String> shared,
  SendPort ready,
) {
  return _withDb(root, (db) async {
    await _warmUp(db, ownerJwt);
    final start = ReceivePort();
    ready.send(start.sendPort);
    await start.first;
    final mine = <String>[];
    var writes = 0;
    for (var i = 0; i < _opsPerWorker; i++) {
      if (i.isEven) {
        final row = await _create(db, admin, owner, 'w$worker-$i');
        mine.add('${row['id']}');
      } else {
        final ids = switch (i % 3) {
          0 => [mine.last],
          1 => [shared[(worker + i) % shared.length]],
          _ => [mine.last, shared[i % shared.length]],
        };
        await db.update(
          'notes',
          UpdatePayload(
            where: In('id', ids),
            updates: [Update.column('title', .literal('w$worker-$i'))],
            jwt: ownerJwt,
          ),
        );
      }
      writes++;
    }
    return writes;
  });
}

/// A read, so the [ZonaiDb]'s worker processes are up before timing matters.
Future<void> _warmUp(ZonaiDb db, String jwt) =>
    db.list('notes', ListPayload(where: Eq('id', 'none'), limit: 1, jwt: jwt));

Future<Map<String, Object?>> _create(
  ZonaiDb db,
  String jwt,
  String owner,
  String title,
) => db.create(
  'notes',
  CreatePayload(object: {'title': title, 'owner_id': owner}, jwt: jwt),
);

Future<({String jwt, String id})> _signUp(
  ZonaiDb db,
  String table,
  String email,
) async {
  final signUp = await db.authenticate(
    table,
    PasswordAuthPayload(email: email, password: 'sequence-password-1'),
  );
  expect(signUp, isNotNull);
  return (jwt: signUp!.jwt, id: '${signUp.user['id']}');
}

/// Runs [body] with a [ZonaiDb] of its own on the project at [root], scoped
/// the way the server scopes one. Safe to call from any isolate: everything it
/// needs is rebuilt from [root].
Future<T> _withDb<T>(String root, Future<T> Function(ZonaiDb db) body) async {
  final settings = await _loadSettings(root);
  late ZonaiDb db;
  return runMergedScopedFuture(
    () async {
      db = ZonaiDb();
      try {
        return await body(db);
      } finally {
        await db.dispose();
      }
    },
    override: {
      ..._e2eScopeOverrides(settings, appConfig: _appConfig()),
      zonaiDbProvider.overrideWith(
        () =>
            () => db,
      ),
    },
  );
}

Future<Settings> _loadSettings(String root) => runMergedScopedFuture(
  () async => Settings.load(root),
  override: {fsProvider.overrideWith(LocalFileSystem.new)},
);

AppConfig _appConfig() => AppConfig(
  appName: 'Sequence E2E',
  passwordSecret: 'e2e-password-pepper',
  jwtSecret: 'e2e-zonai-jwt-secret',
  baseUrl: 'http://localhost:8080',
);

bool get _runningOnDartVm =>
    p.basename(Platform.resolvedExecutable).toLowerCase().startsWith('dart');

Set<ScopedRef<dynamic>> _e2eScopeOverrides(
  Settings settings, {
  AppConfig? appConfig,
}) {
  return {
    fsProvider.overrideWith(LocalFileSystem.new),
    loggerProvider.overrideWith(() => Logger(level: .error)),
    settingsProvider.overrideWith(() => settings),
    processProvider,
    migrateProvider,
    mutationsProvider,
    cleanUpProvider,
    executableStopProvider,
    if (appConfig != null)
      configResolverProvider.overrideWith(
        () => ConfigResolver.fixed(appConfig),
      ),
  };
}
