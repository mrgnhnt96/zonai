import 'dart:io' as io;

import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:test/test.dart';
import 'package:zonai/src/deps/fs.dart';
import 'package:zonai/src/deps/logger.dart';
import 'package:zonai/src/deps/settings.dart';
import 'package:zonai/src/domain/migrate.dart';
import 'package:zonai/src/domain/settings.dart';
import 'package:zonai_logger/zonai_logger.dart';

import '../../support/temp_directory.dart';

/// A project whose migrations were copied through a volume without extended
/// attributes got `._0000_init.sql` beside `0000_init.sql` -- macOS's
/// AppleDouble file, which holds metadata, not SQL. Every `.sql` in the
/// directory was taken as a migration, so it was run as one.
void main() {
  group('isMigrationFileName', () {
    for (final name in [
      '0000_init.sql',
      '0012_jwt_replaces.sql',
      '0010__zonai_v0_8_3_.sql',
      '000001733500000_timestamped.sql',
      '0001_UPPER.SQL',
    ]) {
      test('takes $name', () => expect(isMigrationFileName(name), isTrue));
    }

    for (final name in [
      '._0000_init.sql',
      'notes.sql',
      '0000init.sql',
      '0000_init.sql.bak',
      '_0000_init.sql',
    ]) {
      test('skips $name', () => expect(isMigrationFileName(name), isFalse));
    }
  });

  group('Migrate.migrations', () {
    late io.Directory projectRoot;
    late io.Directory migrationsDir;

    setUp(() {
      projectRoot = io.Directory.systemTemp.createTempSync('zonai_mig_files_');
      io.File(
        p.join(projectRoot.path, 'zonai.yaml'),
      ).writeAsStringSync('name: test\n');
      migrationsDir = io.Directory(
        p.join(projectRoot.path, '.zonai', 'migrations'),
      )..createSync(recursive: true);
    });

    tearDown(() {
      if (projectRoot.existsSync()) deleteTempDirectory(projectRoot);
    });

    late List<String> warnings;

    setUp(() => warnings = []);

    void write(String name, String body) =>
        io.File(p.join(migrationsDir.path, name)).writeAsStringSync(body);

    Future<List<String>> migrationNames() async {
      final settings = await runMergedScopedFuture(
        () async => Settings.load(projectRoot.path),
        override: {fsProvider.overrideWith(LocalFileSystem.new)},
      );
      final migrations = await runMergedScopedFuture(
        () => Migrate().migrations(),
        override: {
          fsProvider.overrideWith(LocalFileSystem.new),
          settingsProvider.overrideWith(() => settings),
          loggerProvider.overrideWith(() => _RecordingLogger(warnings)),
        },
      );
      return [for (final migration in migrations) migration.tag];
    }

    test('reads only the numbered migrations, in order', () async {
      write('0001_posts.sql', 'CREATE TABLE posts (id TEXT);');
      write('0000_init.sql', 'CREATE TABLE users (id TEXT);');
      io.File(
        p.join(migrationsDir.path, '._0000_init.sql'),
      ).writeAsBytesSync([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]);
      write('scratch.sql', 'DROP TABLE users;');

      expect(await migrationNames(), ['0000_init', '0001_posts']);
    });

    // Any `.sql` here used to run, so one a person added by hand is now
    // skipped. That must not be silent.
    test('warns about a skipped .sql, but not an AppleDouble file', () async {
      write('0000_init.sql', 'CREATE TABLE users (id TEXT);');
      write('seed.sql', 'INSERT INTO users VALUES (1);');
      io.File(
        p.join(migrationsDir.path, '._0000_init.sql'),
      ).writeAsBytesSync([0x00, 0x05, 0x16, 0x07]);

      await migrationNames();

      expect(warnings, [
        allOf(contains('seed.sql'), isNot(contains('._0000_init.sql'))),
      ]);
    });

    test('says nothing when every file is a migration', () async {
      write('0000_init.sql', 'CREATE TABLE users (id TEXT);');

      await migrationNames();

      expect(warnings, isEmpty);
    });
  });
}

class _RecordingLogger implements Logger {
  _RecordingLogger(this.warnings);

  final List<String> warnings;

  @override
  void warn(String message, {String? prefix}) => warnings.add(message);

  @override
  dynamic noSuchMethod(Invocation invocation) => null;
}
