import 'dart:convert';

import 'package:meta/meta.dart';
import 'package:zonai_schema/gen/raindrop/raindrop/dialect.dart';
// The narrow returning.dart, not the raindrop_sqlite.dart barrel: that barrel
// unconditionally exports sqlite_delegate.dart (needs package:sqlite3), and a
// `show` clause only filters NAMES -- the compiler still resolves every file in
// the export chain. See issue #24 and zonai_schema.dart's comment.
import 'package:zonai_schema/gen/raindrop/raindrop_sqlite/src/builders/returning.dart'
    show SQLiteInsertReturning;
import 'package:zonai_schema/gen/raindrop/raindrop/raindrop.dart' as rd;
import 'package:zonai_schema/src/table_extensions.dart';
// Not in the zonai_schema barrel -- imported directly, as db_operations.dart
// does, so a secret column is recognizable here.
import 'package:zonai_schema/src/transformers/secret_transformer.dart';
import 'package:zonai_schema/src/types/where_sql.dart';
import 'package:zonai_schema/zonai_schema.dart';

import '../false_delegate.dart';
import '../handlers/operations/operation_request.dart';

part 'table_translator.dart';
part 'view_operations.dart';

/// Type-erased view of [TableOperations] for APIs (e.g. [DbOperations])
/// that hold multiple schemas. [Iterable] parameters use this type so call
/// sites may pass `[ConcreteOperations(), ...]` without explicit casts.
abstract interface class _DbTable {
  const _DbTable();

  (String, List<Object?>) _translate(
    SqlDialect dialect,
    PerformOperationRequest request,
  );
}

/// Thin helpers around [rd.Raindrop] builders for a single [schema].
///
/// Each method returns a Raindrop builder. Builders are awaitable (they
/// implement [Future] via `ToQuery`), or you can chain more clauses and then
/// await. For row counts on update/delete, use [rd.Raindrop.execute] with
/// [rd.QueryBuilder.toQuery]; for `RETURNING`, use the SQLite extensions from
/// `package:raindrop_sqlite/raindrop_sqlite.dart` before awaiting.
abstract base class TableOperations<S extends rd.Schema<R>, R>
    implements _DbTable {
  TableOperations(this.schema);

  final S schema;

  rd.TableMeta<S, R> get table => schema.$ as rd.TableMeta<S, R>;

  rd.Column<dynamic, dynamic> _requireColumn(String name) {
    for (final column in table.columns) {
      if (column.name == name) return column;
    }
    throw ColumnNotFoundException(table: table.name, columnName: name);
  }

  /// Every column a caller may filter, sort or group on, checked against this
  /// table's schema before any of it reaches SQL.
  ///
  /// Two things go wrong without it, and they are different problems that this
  /// one check happens to close together:
  ///
  ///  - An unknown name was interpolated straight into the statement with only
  ///    `"` → `""` escaping (`WhereSql._col`), so a bogus column produced a
  ///    SQL error surfacing as a 500 — and a `?` inside an identifier desynced
  ///    the parameter binding downstream. Resolving the name against the schema
  ///    means only real identifiers are ever quoted into a statement, and the
  ///    caller gets a 400 naming the column instead.
  ///  - A secret column was filterable even though its value is stripped from
  ///    every response, which is a blind oracle rather than a leak — see
  ///    [SecretColumnFilterException].
  rd.Column<dynamic, dynamic> _requireFilterableColumn(String name) {
    final column = _requireColumn(name);
    if (column.transformer is SecretTransformer) {
      throw SecretColumnFilterException(table: table.name, columnName: name);
    }
    return column;
  }

  /// Validates every column [where] references, at any nesting depth.
  void _validateWhere(Where? where) {
    if (where == null) return;
    switch (where) {
      case Eq(:final column) ||
          Null(:final column) ||
          NotNull(:final column) ||
          Gt(:final column) ||
          Lt(:final column) ||
          Gte(:final column) ||
          Lte(:final column) ||
          In(:final column) ||
          NotIn(:final column) ||
          Contains(:final column) ||
          StartsWith(:final column) ||
          EndsWith(:final column) ||
          NotContains(:final column):
        _requireFilterableColumn(column);
      case And(:final conditions) || Or(:final conditions):
        for (final condition in conditions) {
          _validateWhere(condition);
        }
    }
  }

  static rd.Raindrop? __db;
  static rd.Raindrop get _db => __db ??= rd.Raindrop(FalseDelegate());

  @nonVirtual
  late rd.Raindrop db = _db;

  rd.InsertWithValuesBuilder<rd.Schema<R>, R, R> insert(
    Map<String, dynamic> data,
  ) {
    return db.insert(into: schema).values([table.safeCreate(data)]).returning();
  }

  rd.InsertWithValuesBuilder<rd.Schema<R>, R, R> insertMany(List<R> entities) {
    return db.insert(into: schema).values(entities).returning();
  }

  rd.UpdateWhereBuilder<rd.Schema<R>, R, void> update(
    List<Update> updates, {
    required Where where,
  }) {
    _validateWhere(where);
    final updateables = <Updateable<dynamic>>[];

    final inferredColumns = <String>{};
    final watchedUpdateColumns =
        <(rd.Column<dynamic, dynamic>, UpdatedWhenTransformer)>[];
    for (final column in table.columns) {
      switch (column.transformer) {
        case CreatedAtTransformer():
          inferredColumns.add(column.name);
        case UpdatedAtTransformer():
          inferredColumns.add(column.name);
          updateables.add(UpdateableColumn(column, _nowFor(column)));
        case RevisionTransformer():
          // Every update, whatever it changed: a revision says "this is not
          // the row you read", and any write makes that true.
          inferredColumns.add(column.name);
          updateables.add(
            UpdateableColumn(column, rd.SQL([column, const rd.RawSQL('+'), 1])),
          );
        case SequenceTransformer():
          // Every update, like a revision: a sync cursor paging by sequence
          // must see any write to the row again. Inserts take the same value
          // through [_assignSequences].
          inferredColumns.add(column.name);
          updateables.add(
            UpdateableColumn(column, SequenceTransformer.nextValue(column)),
          );
        case final UpdatedWhenTransformer t:
          inferredColumns.add(column.name);
          watchedUpdateColumns.add((column, t));
        case _:
      }
    }

    if (watchedUpdateColumns.isNotEmpty) {
      final updatingColumns = <String>{};
      for (final update in updates) {
        switch (update) {
          case ColumnUpdate(:final column):
            updatingColumns.add(column.split('.').first);
          case ObjectUpdate(:final object):
            updatingColumns.addAll(object.keys);
        }
      }
      for (final (column, transformer) in watchedUpdateColumns) {
        if (updatingColumns.contains(transformer.watchedColumn)) {
          updateables.add(UpdateableColumn(column, _nowFor(column)));
        }
      }
    }

    _refuseServerManagedWrites([
      for (final update in updates)
        ...switch (update) {
          ColumnUpdate(:final column) => [column.split('.').first],
          ObjectUpdate(:final object) => object.keys,
        },
    ]);

    updateLoop:
    for (final update in updates) {
      switch (update) {
        case ColumnUpdate(:final column, :final value):
          final pathParts = column.split('.');
          if (pathParts.length == 1) {
            if (_convertUpdateValue(column, value, inferredColumns)
                case final converted?) {
              updateables.add(converted);
            }
          } else {
            if (pathParts.any((p) => p.isEmpty)) {
              throw ArgumentError.value(
                column,
                'column',
                'Dotted column path must not contain empty segments',
              );
            }
            final base = pathParts.first;
            if (inferredColumns.contains(base)) {
              continue updateLoop;
            }
            final col = _requireColumn(base);
            if (col.transformer is! MapTransformer) {
              throw ArgumentError(
                'Dotted column "$column" is only supported on JSON map columns '
                '("${col.name}"): use SchemaBuilder.map / mapAs. '
                'Got ${col.transformer.runtimeType}.',
              );
            }
            if (_convertNestedJsonPathUpdate(
                  col,
                  pathParts.sublist(1),
                  value,
                  column,
                )
                case final converted?) {
              updateables.add(converted);
            }
          }
        case final ObjectUpdate update:
          for (final MapEntry(:key, :value) in update.object.entries) {
            if (inferredColumns.contains(key)) {
              continue;
            }

            if (tryParseUpdateValue(value) case final nested?) {
              if (_convertUpdateValue(key, nested, inferredColumns)
                  case final converted?) {
                updateables.add(converted);
              }
            } else {
              final col = _requireColumn(key);
              if (col.transformer is MapTransformer && value is Map) {
                updateables.add(
                  UpdateableColumn(
                    col,
                    _jsonObjectPatchExpression(
                      col,
                      Map<String, dynamic>.from(value),
                    ),
                  ),
                );
              } else {
                updateables.add(
                  UpdateableColumn(col, _decodeUpdateWireValue(col, value)),
                );
              }
            }
          }
      }
    }

    return db
        .update(schema)
        .setAll(updateables)
        .where(_whereFilter(where, table.name));
  }

  /// Refuses [columns] that name a column the server maintains (a
  /// `$.revision` or a `$.sequence`). Skipping them silently -- what happens to `updatedAt` --
  /// leaves a client believing it set a value it did not, which for a
  /// revision is the difference between a conflict detected and one missed.
  void _refuseServerManagedWrites(Iterable<String> columns) {
    for (final name in columns) {
      for (final column in table.columns) {
        if (column.name == name &&
            (column.transformer is RevisionTransformer ||
                column.transformer is SequenceTransformer)) {
          throw ServerManagedColumnWriteException(
            table: table.name,
            columnName: name,
          );
        }
      }
    }
  }

  /// [query], with every `$.sequence` column of this table assigned its next
  /// value in the `INSERT` it renders.
  ///
  /// The value is the subquery [SequenceTransformer.nextValue], which raindrop
  /// renders inline when a column encodes to it. A sequence column encodes to
  /// it only inside [SequenceTransformer.assigning], so this wraps the insert
  /// body's rendering in that and nothing else: a `WHERE seq > 5` elsewhere
  /// must still bind `5`.
  ///
  /// Applied here, to the compiled query, rather than in [insert] and
  /// [insertMany]: those return builders an app's override can rebuild, and
  /// whatever it returns is what this receives. So an override keeps the
  /// sequence whether or not it calls through, and whatever value its rows
  /// carry for the column is replaced.
  Query<dynamic> _assignSequences(Query<dynamic> query) {
    final body = query.clauses[InsertSlot.body];
    if (body is! InsertBodyClause || body.into.name != table.name) {
      return query;
    }
    final assignments = <SequenceTransformer, rd.SQL>{
      for (final column in table.columns)
        if (column.transformer case final SequenceTransformer transformer)
          transformer: SequenceTransformer.nextValue(column),
    };
    if (assignments.isEmpty) return query;
    return Query<dynamic>(
      shape: query.shape,
      clauses: {
        ...query.clauses,
        InsertSlot.body: _SequenceAssigningClause(body, assignments),
      },
    );
  }

  /// `now`, encoded the way [UpdateableColumn] expects, for a server-managed
  /// timestamp column (`updatedAt`/`updatedWhen`).
  ///
  /// Same contract as [_decodeUpdateWireValue] -- `UpdateableColumn.value` is
  /// "an encoded literal" -- but only the encode half applies here: this value
  /// is server-generated, so it is already the column's Dart type and there is
  /// no wire shape to decode first. Passing the bare [DateTime] bound it
  /// straight into the statement's parameters, where it reached the IPC codec
  /// and failed with "Don't know how to serialize DateTime" *after* the write
  /// had been issued -- so the row was written and the reply was lost.
  Object? _nowFor(rd.Column<dynamic, dynamic> column) =>
      column.encode(DateTime.now());

  /// Turns an API/wire value (e.g. a [String] id) into the encoded operand
  /// [UpdateableColumn] now expects.
  ///
  /// Its `value` is documented as "an encoded literal", so the caller has to
  /// encode; it used to be encoded for us. Decode first so a wire-shaped value
  /// becomes the column's Dart type, then encode that back to storage form --
  /// a round-trip, but the two halves are not inverses for every column and
  /// skipping either one binds the wrong shape.
  Object? _decodeUpdateWireValue(
    rd.Column<dynamic, dynamic> col,
    Object? value,
  ) {
    if (value == null) return null;
    return col.encode(col.decode(value));
  }

  UpdateableColumn? _convertUpdateValue(
    String columnName,
    UpdateValue value,
    Set<String> inferredColumns,
  ) {
    if (inferredColumns.contains(columnName)) {
      return null;
    }
    final col = _requireColumn(columnName);
    switch (value) {
      case Literal(:final value):
        return UpdateableColumn(col, _decodeUpdateWireValue(col, value));
      case Increment():
        if (col.transformer is MapTransformer) {
          throw ArgumentError(
            'Increment is not supported on JSON map columns: '
            '$columnName',
          );
        }
        return UpdateableColumn(col, SQL([col, const RawSQL('+'), 1]));
      case Decrement():
        if (col.transformer is MapTransformer) {
          throw ArgumentError(
            'Decrement is not supported on JSON map columns: '
            '$columnName',
          );
        }
        return UpdateableColumn(col, SQL([col, const RawSQL('-'), 1]));
      case Add(:final value):
        if (col.transformer is ListTransformer) {
          return UpdateableColumn(col, _jsonListAppendExpression(col, value));
        }
        if (col.transformer is MapTransformer) {
          throw ArgumentError(
            'Add is not supported on JSON map columns: '
            '$columnName',
          );
        }
        return UpdateableColumn(col, SQL([col, const RawSQL('+'), value]));
      case Remove(:final value):
        if (col.transformer is ListTransformer) {
          return UpdateableColumn(
            col,
            _jsonListRemoveMatchingExpression(col, value),
          );
        }
        if (col.transformer is MapTransformer) {
          throw ArgumentError(
            'Remove is not supported on JSON map columns: '
            '$columnName',
          );
        }
        return UpdateableColumn(col, SQL([col, const RawSQL('-'), value]));
      case AddAll(:final values):
        if (col.transformer is! ListTransformer) {
          throw ArgumentError(
            'AddAll is only supported on list columns (ListTransformer): '
            '$columnName',
          );
        }
        return UpdateableColumn(col, _jsonListAppendAllExpression(col, values));
      case RemoveAll(:final values):
        if (col.transformer is! ListTransformer) {
          throw ArgumentError(
            'RemoveAll is only supported on list columns (ListTransformer): '
            '$columnName',
          );
        }
        return UpdateableColumn(
          col,
          _jsonListRemoveAllMatchingExpression(col, values),
        );
    }
  }

  /// SQLite JSON path (`$.a.b` or `$["a-b"]` for non-identifier keys).
  static String _sqliteJsonObjectPath(List<String> segments) {
    final buf = StringBuffer(r'$');
    for (final s in segments) {
      if (RegExp(r'^[A-Za-z_][A-Za-z0-9_]*$').hasMatch(s)) {
        buf.write('.$s');
      } else {
        buf.write('[${jsonEncode(s)}]');
      }
    }
    return buf.toString();
  }

  UpdateableColumn? _convertNestedJsonPathUpdate(
    Column<dynamic, dynamic> col,
    List<String> pathSegments,
    UpdateValue value,
    String columnSpec,
  ) {
    return switch (value) {
      Literal(:final value) => UpdateableColumn(
        col,
        _jsonObjectSetExpression(col, pathSegments, value),
      ),
      _ => throw ArgumentError(
        'Only literal UpdateValue is supported for nested JSON map paths '
        '("$columnSpec"): ${value.runtimeType}',
      ),
    };
  }

  /// `json_set(COALESCE(col,'{}'), path, value)` for a nested key.
  rd.SQL _jsonObjectSetExpression(
    rd.Column<dynamic, dynamic> col,
    List<String> pathSegments,
    Object? value,
  ) {
    final path = _sqliteJsonObjectPath(pathSegments).replaceAll("'", "''");
    return rd.SQL([
      const rd.RawSQL('json_set(COALESCE('),
      col,
      rd.RawSQL(", '{}'), '$path'"),
      const rd.RawSQL(', '),
      value,
      const rd.RawSQL(')'),
    ]);
  }

  /// RFC 7396 JSON merge patch into an object column (plain [ObjectUpdate]).
  rd.SQL _jsonObjectPatchExpression(
    rd.Column<dynamic, dynamic> col,
    Map<String, dynamic> patch,
  ) {
    final wire = jsonEncode(patch);
    return rd.SQL([
      const rd.RawSQL('json_patch(COALESCE('),
      col,
      const rd.RawSQL(", '{}'), "),
      wire,
      const rd.RawSQL(')'),
    ]);
  }

  /// `json_insert(COALESCE(col,'[]'), '$[' || json_array_length(...) || ']',
  /// ?)` — appends one JSON value to the stored array.
  rd.SQL _jsonListAppendExpression(
    rd.Column<dynamic, dynamic> col,
    Object? value,
  ) {
    return rd.SQL([
      const rd.RawSQL('json_insert(COALESCE('),
      col,
      const rd.RawSQL(r", '[]'), '$[' || json_array_length(COALESCE("),
      col,
      const rd.RawSQL(r", '[]')) || ']'"),
      const rd.RawSQL(', '),
      value,
      const rd.RawSQL(')'),
    ]);
  }

  /// Drops every array element equal to `value` (SQLite json_each comparison),
  /// preserving order among kept elements.
  rd.SQL _jsonListRemoveMatchingExpression(
    rd.Column<dynamic, dynamic> col,
    Object? value,
  ) {
    return rd.SQL([
      const rd.RawSQL(
        'COALESCE((SELECT json_group_array(e.value) FROM json_each(COALESCE(',
      ),
      col,
      const rd.RawSQL(", '[]')) AS e WHERE e.value != "),
      value,
      const rd.RawSQL("), '[]')"),
    ]);
  }

  /// Concatenates the stored JSON array with [values] (each appended in order).
  rd.SQL _jsonListAppendAllExpression(
    rd.Column<dynamic, dynamic> col,
    List<Object?> values,
  ) {
    final wire = jsonEncode(values);
    return rd.SQL([
      const rd.RawSQL(
        'COALESCE((SELECT json_group_array(elem) FROM (SELECT value AS elem FROM '
        'json_each(COALESCE(',
      ),
      col,
      const rd.RawSQL(
        r", '[]')) UNION ALL SELECT value AS elem FROM json_each(",
      ),
      wire,
      const rd.RawSQL('))), \'[]\')'),
    ]);
  }

  /// Removes every element whose [json_each] `value` appears in [values].
  rd.SQL _jsonListRemoveAllMatchingExpression(
    rd.Column<dynamic, dynamic> col,
    List<Object?> values,
  ) {
    final wire = jsonEncode(values);
    return rd.SQL([
      const rd.RawSQL(
        'COALESCE((SELECT json_group_array(e.value) FROM json_each(COALESCE(',
      ),
      col,
      const rd.RawSQL(
        r", '[]')) AS e WHERE e.value NOT IN (SELECT value FROM json_each(",
      ),
      wire,
      const rd.RawSQL('))), \'[]\')'),
    ]);
  }

  rd.SelectFromBuilder<rd.Schema<R>, R, int> count({Where? where}) {
    _validateWhere(where);
    final pkColumn = table.columns.firstWhere((c) => c.isPrimaryKey);
    final counting = _CountColumn(pkColumn);

    rd.SelectFromBuilder<rd.Schema<R>, R, int> builder = db
        .select(counting)
        .from(schema);

    if (where != null) {
      builder = builder.where(_whereFilter(where, table.name));
    }

    return builder;
  }

  /// [selectFrom] with optional filter and pagination applied first.
  rd.SelectFromBuilder<rd.Schema<R>, R, R> list({
    Where? where,
    int? limit,
    int? offset,
    List<OrderByTerm>? orderBy,
    Selectable<dynamic>? groupBy,
  }) {
    _validateWhere(where);
    var builder = db.select().from(schema);

    if (where != null) {
      builder = builder.where(_whereFilter(where, table.name));
    }

    // A caller-supplied sort is as much of an oracle as a filter: ordering by
    // a password hash leaks its relative position one page at a time, and the
    // rows come back in full. Only the caller's terms are checked -- the
    // default below is the schema's own choice, not the caller's.
    for (final term in orderBy ?? const <OrderByTerm>[]) {
      _requireFilterableColumn(term.column);
    }

    final resolvedOrderBy = orderBy ?? _defaultOrderByFor(table);
    if (resolvedOrderBy != null && resolvedOrderBy.isNotEmpty) {
      builder = builder.orderBy({
        for (final term in resolvedOrderBy)
          table[term.column]: term.direction == SortDirection.asc
              ? Order.asc
              : Order.desc,
      });
    }

    if (limit != null) {
      builder = builder.limit(limit);
    }

    if (offset != null) {
      builder = builder.offset(offset);
    }

    if (groupBy != null) {
      builder = builder.groupBy(groupBy);
    }

    return builder;
  }

  rd.DeleteWhereBuilder<rd.Schema<R>, R, void> delete(
    Where where, {
    int? limit,
  }) {
    _validateWhere(where);
    if (limit == null) {
      return db.delete(from: schema).where(_whereFilter(where, table.name));
    }

    // sqlite3mc amalgamation cannot parse `DELETE … LIMIT` unless lemon was
    // regenerated with SQLITE_ENABLE_UPDATE_DELETE_LIMIT (a plain -D at C
    // compile time is not enough — compileoption_used can report 1 while the
    // parser still rejects LIMIT). Rewrite to the always-supported form:
    //   DELETE FROM t WHERE pk IN (SELECT pk FROM t WHERE … LIMIT n)
    final pkColumn = table.columns.firstWhere((c) => c.isPrimaryKey);
    final pkRef =
        '"${_escapeIdent(table.name)}"."${_escapeIdent(pkColumn.name)}"';
    final tableRef = '"${_escapeIdent(table.name)}"';
    final (innerWhereSql, params) = where.sql(table.name);

    // `LIMIT n` with no `ORDER BY` picks n arbitrary rows. The caller that
    // asked for a limited delete already read the rows it meant to remove --
    // through [list], which orders by [_defaultOrderByFor] -- so an unordered
    // subquery here selects a *different* n than the one that was authorized:
    // a `deleteOne` authorized the newest row and removed the oldest. Ordering
    // both the same way is what makes the two agree.
    final orderBy = _defaultOrderByFor(table);
    final orderBySql = orderBy == null || orderBy.isEmpty
        ? ''
        : ' ORDER BY ${[for (final term in orderBy) '"${_escapeIdent(table.name)}"."${_escapeIdent(term.column)}" '
                '${term.direction == SortDirection.asc ? 'ASC' : 'DESC'}'].join(', ')}';

    final rewritten =
        '$pkRef IN (SELECT $pkRef FROM $tableRef WHERE $innerWhereSql'
        '$orderBySql LIMIT $limit)';
    return db.delete(from: schema).where(_sqlWithParams(rewritten, params));
  }

  rd.ToQuery<rd.Schema<R>, R> custom(
    String operation, {
    Where? where,
    List<Update> updates = const [],
  }) {
    throw UnimplementedError(
      'Custom operation has not been implemented: $operation',
    );
  }

  /// What [custom] will actually write, for the row rule that has to authorize
  /// it. Override this whenever [custom] writes anything the caller did not
  /// send.
  ///
  /// A row rule exists to decide whether the **resulting** row is allowed, so
  /// `canUpdate` and `customOperations` are handed a `before` and an `after`.
  /// `after` is computed by replaying a `List<Update>` over `before`
  /// (`TableUpdateSimulation.simulateUpdate`) — and for a custom operation the
  /// only such list zonai has is the caller's. [custom] returns a whole query,
  /// not a list of updates, so nothing else about it is introspectable: an
  /// operation whose writes are the server's own idea is invisible to the rule
  /// that guards it.
  ///
  /// The consequence is a trap with no local signal, because every part looks
  /// right in isolation. Take a redemption counter incremented server-side:
  ///
  /// ```dart no-analyze
  /// // The operation. The caller sends no updates at all -- the increment is
  /// // the server's, and deliberately not the caller's to influence.
  /// @override
  /// ToQuery<Schema<Invite>, Invite> custom(String operation, {Where? where, List<Update> updates = const []}) =>
  ///     operation == redeem ? _redeem(where) : super.custom(operation, where: where, updates: updates);
  ///
  /// // The rule. Correct as written, and it will refuse every redemption:
  /// // `after` is a copy of `before`, so `useCount` never moved.
  /// bool canRedeem(Jwt? jwt, Invite before, Invite after) =>
  ///     after.useCount == before.useCount + 1;
  /// ```
  ///
  /// Overriding this closes it, by telling the rules half what the operations
  /// half is going to do:
  ///
  /// ```dart no-analyze
  /// @override
  /// List<Update> customUpdates(String operation, {Where? where, List<Update> updates = const []}) =>
  ///     operation == redeem
  ///         ? [ColumnUpdate(InviteColumns.useCount.name, const Increment())]
  ///         : super.customUpdates(operation, where: where, updates: updates);
  /// ```
  ///
  /// Declare the same [Update]s the query performs. They are simulated, never
  /// executed — the query in [custom] remains the only thing that writes — so a
  /// declaration that drifts from the query makes the rule adjudicate the wrong
  /// row rather than corrupting one. Keeping them together in one `switch` on
  /// [operation] is the cheapest way to keep them honest.
  ///
  /// The default returns the caller's [updates] unchanged, which is right for
  /// an operation that only reshapes what it was handed. When it returns empty
  /// for an operation that does write, the row rule is warned at evaluation
  /// time rather than silently deciding on an unchanged row.
  List<Update> customUpdates(
    String operation, {
    Where? where,
    List<Update> updates = const [],
  }) => updates;

  /// [custom], with the caller's `where` validated first and the default
  /// implementation's [UnimplementedError] reported as a client error.
  ///
  /// A name no `custom` override handles is a caller naming an operation that
  /// does not exist; letting the raw [UnimplementedError] escape made that a
  /// 500, which reads as a server fault and tells the caller nothing.
  Query<dynamic> _customQuery(
    String operation, {
    Where? where,
    List<Update> updates = const [],
  }) {
    _validateWhere(where);
    try {
      return custom(operation, where: where, updates: updates).compiled();
    } on UnimplementedError {
      throw CustomOperationNotImplementedException(
        table: table.name,
        operation: operation,
      );
    }
  }

  @override
  (String, List<Object?>) _translate(
    SqlDialect dialect,
    PerformOperationRequest request,
  ) {
    final query = _query(request);
    return dialect.translate(query);
  }

  /// Builds the [Query] for [request] so callers (e.g. [DbOperations]) can run
  /// [SqlDialect.translate] with the concrete schema row types for [S]/[R].
  Query<dynamic> _query(PerformOperationRequest request) {
    return switch (request) {
      CountOperationRequest(:final where) => count(where: where).compiled(),
      CreateOperationRequest(:final object) => () {
        _refuseServerManagedWrites(object.keys);
        return _assignSequences(insert(object).compiled());
      }(),
      CreateManyOperationRequest(:final objects) => () {
        for (final object in objects) {
          _refuseServerManagedWrites(object.keys);
        }
        return _assignSequences(
          insertMany([
            for (final object in objects) table.safeCreate(object),
          ]).compiled(),
        );
      }(),
      UpdateOperationRequest(:final where, :final updates) => update(
        updates,
        where: where,
      ).compiled(),
      DeleteOperationRequest(:final where, :final limit) => delete(
        where,
        limit: limit,
      ).compiled(),
      ReadOperationRequest(:final where) => list(
        limit: 1,
        where: where,
      ).compiled(),
      ListOperationRequest(
        :final where,
        :final limit,
        :final offset,
        :final orderBy,
        :final groupBy,
      ) =>
        list(
          where: where,
          limit: limit,
          offset: offset,
          orderBy: orderBy,
          groupBy: groupBy != null
              ? table[_requireFilterableColumn(groupBy).name]
              : null,
        ).compiled(),
      CustomOperationRequest(:final where, :final operation, :final updates) =>
        _customQuery(operation, where: where, updates: updates),
      PerformOperationRequest(:final operation) => throw StateError(
        'Invalid operation: $operation',
      ),
    };
  }
}

/// Renders [_inner] with [_assignments] in force; see
/// [TableOperations._assignSequences].
final class _SequenceAssigningClause extends Clause {
  const _SequenceAssigningClause(this._inner, this._assignments);

  final Clause _inner;
  final Map<SequenceTransformer, rd.SQL> _assignments;

  @override
  String render(RenderContext context) =>
      SequenceTransformer.assigning(_assignments, () => _inner.render(context));
}

final class _CountColumn extends rd.Expression<int> {
  _CountColumn(this._column);

  final rd.Column<dynamic, dynamic> _column;

  @override
  rd.SQL build() => rd.SQL.function('COUNT', [_column]);
}

/// Default CRUD operations for a collection with no custom operations file.
final class _DefaultTableOperations
    extends TableOperations<rd.Schema<Object?>, Object?> {
  _DefaultTableOperations(rd.Schema<Object?> schema) : super(schema);
}

/// Default auth operations for a collection with no custom operations file.
final class _DefaultAuthTableOperations
    extends TableOperations<AuthTable<Object?>, Object?>
    with AuthOperations<AuthTable<Object?>, Object?> {
  _DefaultAuthTableOperations(AuthTable<Object?> schema) : super(schema);
}

/// Builds default [TableOperations] for [schema] when no user-defined file exists.
TableOperations defaultOperationsFor(rd.Schema<Object?> schema) {
  if (schema is AuthTable<Object?>) {
    return _DefaultAuthTableOperations(schema);
  }
  return _DefaultTableOperations(schema);
}

base mixin AuthOperations<S extends AuthTable<R>, R> on TableOperations<S, R> {
  Future<Claims> addClaims({required Jwt jwt}) async {
    return Claims(jwt.claims);
  }

  /// Per-collection JWT lifetime override. `null` uses [AppConfig.jwtExpiresIn].
  Duration? get jwtExpiresIn => null;

  Future<MagicLinkConfig> magicLinkConfig() async {
    return MagicLinkConfig();
  }

  Future<ResetPasswordConfig> resetPasswordConfig() async {
    return ResetPasswordConfig();
  }

  Future<VerifyEmailConfig> verifyEmailConfig() async {
    return VerifyEmailConfig();
  }
}

class MagicLinkConfig {
  MagicLinkConfig({
    this.path = '/auth/magic-link',
    this.expiresIn = const Duration(minutes: 10),
  });

  factory MagicLinkConfig.fromJson(Map<String, dynamic> json) {
    return MagicLinkConfig(
      path: json['path'] as String,
      expiresIn: Duration(seconds: json['expiresIn'] as int),
    );
  }

  /// The path to the magic link endpoint.
  ///
  /// Can include the base url if the domain differs from the app config's
  /// base url.
  final String path;

  /// The duration for which the magic link is valid.
  final Duration expiresIn;

  Map<String, dynamic> toJson() {
    return {'path': path, 'expiresIn': expiresIn.inSeconds};
  }
}

class VerifyEmailConfig {
  VerifyEmailConfig({
    this.path = '/auth/verify-email',
    this.expiresIn = const Duration(hours: 24),
  });

  factory VerifyEmailConfig.fromJson(Map<String, dynamic> json) {
    return VerifyEmailConfig(
      path: json['path'] as String,
      expiresIn: Duration(seconds: json['expiresIn'] as int),
    );
  }

  /// The path to the verify email endpoint.
  ///
  /// Can include the base url if the domain differs from the app config's
  /// base url.
  final String path;

  /// The duration for which the verify email link is valid.
  final Duration expiresIn;

  Map<String, dynamic> toJson() {
    return {'path': path, 'expiresIn': expiresIn.inSeconds};
  }
}

class ResetPasswordConfig {
  ResetPasswordConfig({
    this.path = '/auth/reset-password',
    this.expiresIn = const Duration(minutes: 10),
  });

  factory ResetPasswordConfig.fromJson(Map<String, dynamic> json) {
    return ResetPasswordConfig(
      path: json['path'] as String,
      expiresIn: Duration(seconds: json['expiresIn'] as int),
    );
  }

  /// The path to the reset password endpoint.
  ///
  /// Can include the base url if the domain differs from the app config's
  /// base url.
  final String path;

  /// The duration for which the reset password is valid.
  final Duration expiresIn;

  Map<String, dynamic> toJson() {
    return {'path': path, 'expiresIn': expiresIn.inSeconds};
  }
}

class JwtConfig {
  const JwtConfig({
    required this.claims,
    required this.isAdmin,
    required this.canEdit,
    this.expiresIn,
  });

  factory JwtConfig.fromJson(Map<String, dynamic> json) {
    return JwtConfig(
      claims: Claims.fromJson(json['claims'] as Map<String, dynamic>),
      isAdmin: json['isAdmin'] as bool,
      canEdit: json['canEdit'] as bool,
      expiresIn: json['expiresIn'] == null
          ? null
          : Duration(seconds: json['expiresIn'] as int),
    );
  }

  final Claims claims;
  final bool isAdmin;
  final bool canEdit;

  /// When set, overrides [AppConfig.jwtExpiresIn] for this collection.
  final Duration? expiresIn;

  Map<String, dynamic> toJson() {
    return {
      'claims': claims.toJson(),
      'isAdmin': isAdmin,
      'canEdit': canEdit,
      'expiresIn': ?expiresIn?.inSeconds,
    };
  }
}

/// Default sort when a caller's `orderBy` is omitted: newest records first.
///
/// Prefers [CreatedAtTransformer] columns, then auto-increment primary keys,
/// then any primary key.
List<OrderByTerm>? _defaultOrderByFor(rd.TableMeta<dynamic, dynamic> table) {
  for (final column in table.columns) {
    if (column.transformer is CreatedAtTransformer) {
      return [OrderByTerm(column: column.name, direction: SortDirection.desc)];
    }
  }

  for (final column in table.columns) {
    if (column.isPrimaryKey && column.autoIncrement) {
      return [OrderByTerm(column: column.name, direction: SortDirection.desc)];
    }
  }

  for (final column in table.columns) {
    if (column.isPrimaryKey) {
      return [OrderByTerm(column: column.name, direction: SortDirection.desc)];
    }
  }

  return null;
}

/// Builds a parameterized [SQL] filter from a [Where] condition.
///
/// Values are bound as parameters (not inlined), so the DB driver handles
/// escaping. Column and table identifiers are double-quote escaped.
///
/// [tableName] qualifies every column reference; pass `null` for an
/// unqualified reference (see [WhereX.sql]).
SQL _whereFilter(Where where, String? tableName) {
  final (sql, params) = where.sql(tableName);
  return _sqlWithParams(sql, params);
}

/// Splits [sql] at its bind placeholders and interleaves [params].
///
/// Scans for `?` rather than `split('?')`, because a `?` is only a placeholder
/// where SQL would read it as one. Splitting on every `?` counted the ones
/// inside quoted identifiers and string literals too, so a column named `a?b`
/// produced one more chunk than there were parameters and shifted every
/// binding after it by one — values landing against the wrong columns, which
/// is a silently wrong answer rather than an error.
SQL _sqlWithParams(String sql, List<Object?> params) {
  final chunks = <Object?>[];
  final buffer = StringBuffer();
  var next = 0;

  void flush() {
    // trimRight: raindrop adds a separator space between chunks, so trailing
    // spaces in RawSQL parts would produce double-spaces before parameters.
    final part = buffer.toString().trimRight();
    if (part.isNotEmpty) chunks.add(RawSQL(part));
    buffer.clear();
  }

  for (var i = 0; i < sql.length; i++) {
    final char = sql[i];

    // A quoted region -- `"ident"`, `'literal'` or `` `ident` `` -- is copied
    // through verbatim, doubled quotes (the escape form) included.
    if (char == '"' || char == "'" || char == '`') {
      buffer.write(char);
      for (i++; i < sql.length; i++) {
        buffer.write(sql[i]);
        if (sql[i] != char) continue;
        if (i + 1 < sql.length && sql[i + 1] == char) {
          buffer.write(sql[++i]);
          continue;
        }
        break;
      }
      continue;
    }

    if (char == '?' && next < params.length) {
      flush();
      chunks.add(params[next++]);
      continue;
    }

    buffer.write(char);
  }

  flush();
  return SQL(chunks);
}

String _escapeIdent(String name) => name.replaceAll('"', '""');

class Claims {
  const Claims(this.claims);

  factory Claims.fromJson(Map<String, dynamic> json) {
    return Claims(json['claims'] as Map<String, dynamic>);
  }

  final Map<String, dynamic> claims;

  Map<String, dynamic> toJson() {
    return {'claims': jsonDecode(jsonEncode(claims))};
  }
}
