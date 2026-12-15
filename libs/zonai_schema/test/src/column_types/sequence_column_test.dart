import 'package:sqlite3/sqlite3.dart';
import 'package:test/test.dart';
import 'package:zonai_schema/gen/raindrop/raindrop/introspect.dart';
import 'package:zonai_schema/gen/raindrop/raindrop_sqlite/src/builders/returning.dart';
import 'package:zonai_schema/gen/raindrop/raindrop_sqlite/src/sqlite_dialect.dart';
import 'package:zonai_schema/src/handlers/operations/db_operations.dart';
import 'package:zonai_schema/src/handlers/operations/operation_request.dart';
import 'package:zonai_schema/src/handlers/operations/operation_response.dart';
import 'package:zonai_schema/src/table_extensions.dart';
import 'package:zonai_schema/zonai_schema.dart';

final class _Doc {
  const _Doc({required this.id, required this.title, required this.seq});

  final UnknownId id;
  final String title;
  final int seq;
}

final class _DocTable extends Table<_Doc> {
  _DocTable(super.$)
    : id = $.id(
        'id',
        (s) => s.id,
        fromString: UnknownId.new,
        generate: () => UnknownId(Id.generate('doc')),
      ),
      title = $.text('title', (s) => s.title),
      seq = $.sequence('seq', (s) => s.seq);

  final IdColumn<UnknownId> id;
  final TextColumn title;
  final ColumnType<int> seq;

  @override
  _Doc fromRow(RowReader read) =>
      _Doc(id: read(id), title: read(title), seq: read(seq));
}

final _docs = table('docs', _DocTable.new);

/// An app's own operations, overriding `insert` without calling through: the
/// sequence is still assigned, because it is applied to the compiled query.
final class _OverridingDocOperations extends TableOperations<_DocTable, _Doc> {
  _OverridingDocOperations() : super(_docs);

  @override
  InsertWithValuesBuilder<Schema<_Doc>, _Doc, _Doc> insert(
    Map<String, dynamic> data,
  ) {
    // Carries a value of its own for the column, which must not survive.
    final row = _Doc(
      id: UnknownId('d-override'),
      title: '${data['title']}!',
      seq: 999,
    );
    return db.insert(into: schema).values([row]).returning();
  }
}

Future<PerformOperationResponse> _dispatch(
  OperationRequest request, {
  List<TableOperations> operations = const [],
}) async {
  final ops = DbOperations(operations: operations, tables: [_docs]);
  return (await ops.dispatch(request))! as PerformOperationResponse;
}

const _next = '(SELECT COALESCE(MAX("seq"), 0) + 1 FROM "docs")';

void main() {
  group(r'$.sequence', () {
    test('is INTEGER NOT NULL DEFAULT 0, so existing rows migrate to 0', () {
      final snapshot = buildSnapshot([_docs], dialect: const SQLiteDialect());
      final tables = snapshot['tables']! as Map;
      final columns = (tables['docs']! as Map)['columns']! as Map;
      final seq = columns['seq']! as Map;

      expect(seq['type'], 'INTEGER');
      expect(seq['isNullable'], isFalse);
      expect(seq['default'], '0');
    });

    group('renders', () {
      test('a create with the next value inline, not bound', () async {
        final response = await _dispatch(
          CreateOperationRequest(
            table: 'docs',
            object: {'id': 'd1', 'title': 'a'},
            jwt: null,
          ),
        );

        expect(
          response.query,
          'INSERT INTO "docs" ("id", "title", "seq") '
          r'VALUES ($1, $2, '
          '$_next) RETURNING "id", "title", "seq"',
        );
        expect(response.values, ['d1', 'a']);
      });

      test('a createMany with the next value on every row', () async {
        final response = await _dispatch(
          CreateManyOperationRequest(
            table: 'docs',
            objects: [
              {'id': 'd1', 'title': 'a'},
              {'id': 'd2', 'title': 'b'},
            ],
            jwt: null,
          ),
        );

        expect(
          response.query,
          'INSERT INTO "docs" ("id", "title", "seq") '
          r'VALUES ($1, $2, '
          '$_next), '
          r'($3, $4, '
          '$_next) RETURNING "id", "title", "seq"',
        );
        expect(response.values, ['d1', 'a', 'd2', 'b']);
      });

      test('an update with the next value, whatever it changed', () async {
        final response = await _dispatch(
          UpdateOperationRequest(
            table: 'docs',
            where: const Eq('id', 'd1'),
            updates: [Update.column('title', .literal('b'))],
            jwt: null,
          ),
        );

        expect(
          response.query,
          'UPDATE "docs" SET "seq" = $_next, '
          r'"title" = $1 WHERE "docs"."id" = $2',
        );
        expect(response.values, ['b', 'd1']);
      });

      test("an app's insert override, without its own value", () async {
        final response = await _dispatch(
          CreateOperationRequest(
            table: 'docs',
            object: {'title': 'a'},
            jwt: null,
          ),
          operations: [_OverridingDocOperations()],
        );

        expect(response.query, contains(_next));
        expect(response.values, isNot(contains(999)));
      });
    });

    test('compared to a number elsewhere, binds the number', () async {
      // The subquery is scoped to the insert body: anywhere else a sequence
      // column must encode as the integer it is.
      final response = await _dispatch(
        ListOperationRequest(
          table: 'docs',
          where: const Gt('seq', 5),
          limit: 10,
          offset: null,
          jwt: null,
        ),
      );

      expect(response.query, isNot(contains('MAX')));
      expect(response.values, contains(5));
      final column = _docs.$.columns.firstWhere((c) => c.name == 'seq');
      expect(column.encode(5), 5);
    });

    group('a client write is refused, not ignored', () {
      Future<void> refused(OperationRequest request) => expectLater(
        _dispatch(request),
        throwsA(isA<ServerManagedColumnWriteException>()),
      );

      test('on create', () async {
        await refused(
          CreateOperationRequest(
            table: 'docs',
            object: {'title': 'a', 'seq': 7},
            jwt: null,
          ),
        );
      });

      test('on createMany, from any one row', () async {
        await refused(
          CreateManyOperationRequest(
            table: 'docs',
            objects: [
              {'title': 'a'},
              {'title': 'b', 'seq': 7},
            ],
            jwt: null,
          ),
        );
      });

      test('on update, by column', () async {
        await refused(
          UpdateOperationRequest(
            table: 'docs',
            where: const Eq('id', 'd1'),
            updates: [Update.column('seq', .literal(9))],
            jwt: null,
          ),
        );
      });

      test('on update, by object', () async {
        await refused(
          UpdateOperationRequest(
            table: 'docs',
            where: const Eq('id', 'd1'),
            updates: [
              Update.object({'title': 'b', 'seq': 9}),
            ],
            jwt: null,
          ),
        );
      });
    });

    test('a row read back from the database keeps its sequence', () {
      final row = _docs.$.safeCreate({
        'id': 'd1',
        'title': 'a',
        'seq': 5,
      }, stored: true);

      expect(row.seq, 5);
    });

    test('shows as a read-only integer in the schema shape', () {
      final shape = tableSchemaShapeFromTable(_docs.$);
      final seq = shape.columns.firstWhere((c) => c.name == 'seq');

      expect(seq.kind, ColumnShapeKind.integer);
      expect(seq.isReadOnly, isTrue);
    });

    group('in SQLite, values are per statement and commit-ordered', () {
      late Database db;

      setUp(() {
        db = sqlite3.openInMemory()
          ..execute(
            'CREATE TABLE "docs" ("id" TEXT PRIMARY KEY, "title" TEXT NOT NULL, '
            '"seq" INTEGER NOT NULL DEFAULT 0)',
          );
      });
      tearDown(() => db.dispose());

      Future<List<Map<String, Object?>>> run(OperationRequest request) async {
        final response = await _dispatch(request);
        return [
          for (final row in db.select(response.query, response.values))
            {...row},
        ];
      }

      Map<String, int> seqs() => {
        for (final row in db.select('SELECT id, seq FROM docs'))
          row['id'] as String: row['seq'] as int,
      };

      test('every row of one statement shares a value, and the next statement '
          'is higher', () async {
        await run(
          CreateOperationRequest(
            table: 'docs',
            object: {'id': 'a', 'title': 'a'},
            jwt: null,
          ),
        );
        final many = await run(
          CreateManyOperationRequest(
            table: 'docs',
            objects: [
              {'id': 'b', 'title': 'b'},
              {'id': 'c', 'title': 'c'},
            ],
            jwt: null,
          ),
        );
        await run(
          UpdateOperationRequest(
            table: 'docs',
            where: const In('id', ['a', 'b']),
            updates: [Update.column('title', .literal('x'))],
            jwt: null,
          ),
        );
        await run(
          CreateOperationRequest(
            table: 'docs',
            object: {'id': 'd', 'title': 'd'},
            jwt: null,
          ),
        );

        // RETURNING hands back the assigned value, not the placeholder.
        expect([for (final row in many) row['seq']], [2, 2]);
        expect(seqs(), {'a': 3, 'b': 3, 'c': 2, 'd': 4});
      });
    });
  });
}
