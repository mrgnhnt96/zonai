import 'dart:io' as io;

import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:test/test.dart';
import 'package:zonai/src/deps/fs.dart';
import 'package:zonai/src/deps/settings.dart';
import 'package:zonai/src/domain/migrate.dart';
import 'package:zonai/src/domain/settings.dart';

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
        },
      );
      return [for (final migration in migrations) migration.tag];
    }

    test('reads only the numbered migrations, in order', () async {
      void write(String name, String body) =>
          io.File(p.join(migrationsDir.path, name)).writeAsStringSync(body);

      write('0001_posts.sql', 'CREATE TABLE posts (id TEXT);');
      write('0000_init.sql', 'CREATE TABLE users (id TEXT);');
      io.File(
        p.join(migrationsDir.path, '._0000_init.sql'),
      ).writeAsBytesSync([0x00, 0x05, 0x16, 0x07, 0x00, 0x02, 0x00, 0x00]);
      write('scratch.sql', 'DROP TABLE users;');

      expect(await migrationNames(), ['0000_init', '0001_posts']);
    });
  });
}
