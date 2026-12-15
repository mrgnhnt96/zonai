import 'dart:io' as io;

import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'package:resqlite/resqlite.dart' as rs;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:test/test.dart';
import 'package:zonai/deps.dart';
import 'package:zonai/gen/version.dart';
import 'package:zonai/src/db_mutator/host_worker_registries.dart';
import 'package:zonai/src/db_mutator/payloads/payloads.dart';
import 'package:zonai/src/db_mutator/zonai_db/zonai_db.dart';
import 'package:zonai/src/domain/settings.dart';
import 'package:zonai_logger/zonai_logger.dart';
import 'package:zonai_schema/src/handlers/extensions/db_extensions.dart';
import 'package:zonai_schema/src/handlers/operations/db_operations.dart';
import 'package:zonai_schema/src/handlers/rules/db_rules.dart';
import 'package:zonai_schema/src/internal/operations/api_token_operations.dart';
import 'package:zonai_schema/src/internal/rules/api_token_row_rules.dart';
import 'package:zonai_schema/src/internal/rules/api_token_table_rules.dart';
import 'package:zonai_schema/src/internal/tables/api_token_table.dart';
import 'package:zonai_schema/zonai_schema.dart' hide logger, Table;
import 'package:zonai_schema/zonai_schema.dart' as schema show Table;

import '../../../support/temp_directory.dart';

/// What a worker's `get(..., includeSecrets: true)` gets back, with the
/// operations in-process and a row holding both kinds of secret.
///
/// The mailman turns that `get` into `ZonaiDb.list` with a
/// [ListWithJwtPayload] carrying `includeSecrets`. A `$.secret` value comes
/// back. A `$.password` hash never does. A list without the opt-in, and any
/// list a client can send, strips both, as it always has.
void main() {
  late io.Directory projectRoot;
  late Settings settings;

  setUpAll(() {
    final lib = io.File('lib/gen/native/${rs.defaultLibraryFileName}');
    if (lib.existsSync() && !rs.isInstalled) {
      rs.install(lib.absolute.path);
    }

    projectRoot = createCanonicalTempSync('zonai_include_secrets_');
    // ZonaiDb.open() refuses a project with no migrations directory. The app
    // table below is created by hand, so an empty one is all it needs.
    io.Directory(
      p.join(projectRoot.path, '.zonai', 'migrations'),
    ).createSync(recursive: true);
    io.File(
      p.join(projectRoot.path, 'zonai.yaml'),
    ).writeAsStringSync('version: $kVersion\n');
    settings = runMergedScoped(
      () => Settings.load(projectRoot.path),
      override: {fsProvider.overrideWith(LocalFileSystem.new)},
    );
  });

  tearDownAll(() {
    HostWorkerRegistries.clear();
    if (projectRoot.existsSync()) deleteTempDirectory(projectRoot);
  });

  setUp(() {
    HostWorkerRegistries.operations = DbOperations(
      operations: [_ChargeOperations(), ApiTokenOperations()],
      tables: [_charges, apiTokens],
    );
    HostWorkerRegistries.rules = DbRules(
      rules: [
        _ChargeTableRules(),
        _ChargeRowRules(),
        // The framework's own rules for `_api_tokens`, as an app's generated
        // registry carries them: an admin may read the table.
        ApiTokenTableRules(),
        ApiTokenRowRules(),
      ],
    );
    HostWorkerRegistries.extensions = DbExtensions(extensions: []);
  });

  Future<void> run(Future<void> Function(ZonaiDb db) body) async {
    if (!rs.isInstalled) {
      markTestSkipped('resqlite native library not found');
      return;
    }
    await runMergedScopedFuture(
      () async {
        final db = ZonaiDb(configResolver: ConfigResolver.fixed(_config));
        try {
          final sql = await db.open();
          await sql.execute('DROP TABLE IF EXISTS "charges"');
          await sql.execute(
            'CREATE TABLE "charges" ("id" TEXT PRIMARY KEY, '
            '"note" TEXT NOT NULL, "token" TEXT NOT NULL, '
            '"pin" TEXT NOT NULL)',
          );
          await sql.execute(
            'INSERT INTO "charges" ("id", "note", "token", "pin") '
            "VALUES ('chg_1', 'first', 'tok_live_1', 'argon2-hash')",
          );
          // A framework table with a `$.secret` column an admin may read.
          await sql.execute('DELETE FROM "_api_tokens"');
          await sql.execute(
            'INSERT INTO "_api_tokens" ("id", "name", "token_hash", '
            '"token_prefix", "scope", "claims", "created_at", "created_by") '
            "VALUES ('1_pat', 'ci', 'sha256-of-token', 'zonai_ab', '{}', "
            "'{}', 0, 'usr_1')",
          );
          await body(db);
        } finally {
          await db.dispose();
        }
      },
      override: {
        fsProvider.overrideWith(LocalFileSystem.new),
        loggerProvider.overrideWith(() => Logger(level: .error)),
        settingsProvider.overrideWith(() => settings),
        processProvider,
        cleanUpProvider,
        executableStopProvider,
        migrateProvider,
      },
    );
  }

  Future<Map<String, Object?>> only(ZonaiDb db, ListPayload payload) async {
    final page = await db.list('charges', payload);
    return page.items.single;
  }

  test('a worker get with includeSecrets keeps the \$.secret value', () async {
    await run((db) async {
      final row = await only(
        db,
        ListWithJwtPayload(userJwt: CronJwt(), includeSecrets: true),
      );

      expect(row['note'], 'first');
      expect(row['token'], 'tok_live_1');
    });
  });

  test('includeSecrets never returns a \$.password hash', () async {
    await run((db) async {
      final row = await only(
        db,
        ListWithJwtPayload(userJwt: CronJwt(), includeSecrets: true),
      );

      expect(row.containsKey('pin'), isFalse);
    });
  });

  test('a worker get without the opt-in strips both, as before', () async {
    await run((db) async {
      final row = await only(db, ListWithJwtPayload(userJwt: CronJwt()));

      expect(row['note'], 'first');
      expect(row.containsKey('token'), isFalse);
      expect(row.containsKey('pin'), isFalse);
    });
  });

  test('a client list strips both', () async {
    await run((db) async {
      final row = await only(db, ListPayload(where: null));

      expect(row['note'], 'first');
      expect(row.containsKey('token'), isFalse);
      expect(row.containsKey('pin'), isFalse);
    });
  });

  test('includeSecrets never returns a framework table\'s secret', () async {
    // `_api_tokens` lets an admin read it, a `CronJwt` is an admin, and
    // `token_hash` is a `\$.secret` column. The opt-in is for the app's own
    // secrets: on a framework table it is ignored.
    await run((db) async {
      final page = await db.list(
        '_api_tokens',
        ListWithJwtPayload(userJwt: CronJwt(), includeSecrets: true),
      );
      final row = page.items.single;

      expect(row['name'], 'ci');
      expect(row.containsKey('token_hash'), isFalse);
    });
  });

  test('the opt-in on one call does not leak into the next', () async {
    // The secret-column metadata is cached per table. A list with the opt-in
    // followed by one without must still strip: the cache holds names, not a
    // decision.
    await run((db) async {
      await only(
        db,
        ListWithJwtPayload(userJwt: CronJwt(), includeSecrets: true),
      );
      final row = await only(db, ListWithJwtPayload(userJwt: CronJwt()));

      expect(row.containsKey('token'), isFalse);
    });
  });
}

const _config = AppConfig(
  appName: 'include-secrets-fixture',
  passwordSecret: 'test-password-secret',
  jwtSecret: 'test-jwt-secret',
);

final class _ChargeId implements Id {
  const _ChargeId(this.value);

  static _ChargeId generate() => _ChargeId(Id.generate('chg'));

  @override
  final String value;

  @override
  String toString() => value;
}

final class _Charge {
  _Charge({
    required this.id,
    required this.note,
    required this.token,
    required this.pin,
  });

  final _ChargeId id;
  final String note;
  final String token;
  final String pin;
}

final class _ChargeTable extends schema.Table<_Charge> {
  _ChargeTable(super.$)
    : id = $.id(
        'id',
        (s) => s.id,
        fromString: _ChargeId.new,
        generate: _ChargeId.generate,
      ),
      note = $.text('note', (s) => s.note),
      token = $.secret('token', (s) => s.token),
      pin = $.password('pin', (s) => s.pin);

  @override
  _Charge fromRow(RowReader read) => _Charge(
    id: read(id),
    note: read(note),
    token: read(token),
    pin: read(pin),
  );

  final IdColumn<_ChargeId> id;
  final TextColumn note;
  final ColumnType<String> token;
  final PasswordColumn pin;
}

final _charges = table('charges', _ChargeTable.new);

final class _ChargeOperations extends TableOperations<_ChargeTable, _Charge> {
  _ChargeOperations() : super(_charges);
}

final class _ChargeTableRules extends TableRules<_ChargeTable, _Charge> {
  _ChargeTableRules() : super(_charges);

  @override
  Future<bool> canView(Jwt? jwt) async => true;

  @override
  Future<bool> canList(Jwt? jwt) async => true;
}

final class _ChargeRowRules extends RowRules<_ChargeTable, _Charge> {
  _ChargeRowRules() : super(_charges);

  @override
  Future<bool> canView(Jwt? jwt, _Charge row) async => true;
}
