import 'dart:async';

import 'package:meta/meta.dart';
import 'package:zonai_schema/gen/raindrop/raindrop/raindrop.dart';
import 'package:zonai_schema/src/transformers/server_generated_transformer.dart';

extension SequenceColumnDefinition<S> on SchemaBuilder<S> {
  /// A per-table counter the server sets on every insert and every update, to
  /// one more than the largest value in the table at that moment.
  ///
  /// It orders **commits**: SQLite has one writer, so the statement that reads
  /// the largest value is the one that commits the next. A reader that pages by
  /// `(sequence, id) > cursor` therefore never skips a row written while it was
  /// paging, which a timestamp cannot promise: two writers can stamp the same
  /// instant, or commit out of the order they stamped in.
  ///
  /// Values are unique per **statement**, not per row. Every row a multi-row
  /// create or update touches gets the same value, and the next statement's is
  /// higher. That is why the cursor pairs it with the primary key.
  ///
  /// Server-maintained, like [RevisionColumnDefinition.revision]: a create or
  /// update that sets it is refused with a `400`.
  ///
  /// `INTEGER NOT NULL DEFAULT 0`, so adding it to a table that already has
  /// rows migrates them to `0`, before every value the server assigns.
  ///
  /// No index comes with it; declare one beside it. Without it, every write
  /// scans the table for the largest value, and so does every page a reader
  /// asks for. One on the sequence and the primary key serves both:
  ///
  /// ```dart
  /// final tasks = table('tasks', TaskTable.new, (t) {
  ///   index('tasks_seq_id_index').on(t.seq, t.id);
  /// });
  /// ```
  ColumnType<int> sequence(String name, Field<S, int> field) {
    return custom<int, Object, int>(
      name,
      field,
      // Not const: each column needs its own instance, because the value it
      // encodes inside [SequenceTransformer.assigning] is looked up by it.
      transformer: SequenceTransformer(),
      sqlType: 'INTEGER',
      defaultValue: 0,
    );
  }
}

/// Marks a column as a server-maintained sequence; see
/// [SequenceColumnDefinition.sequence].
///
/// A [ServerGeneratedTransformer], so the dashboard shows it read-only and the
/// generated client treats it as set by the server.
///
/// Its [encode] is the identity, so comparing a sequence column to a number
/// binds the number. The one exception is while an `INSERT` is rendered inside
/// [assigning]: there it encodes to the subquery that assigns the value, which
/// raindrop renders inline. That is how an insert picks up the value without a
/// second statement.
class SequenceTransformer implements ServerGeneratedTransformer<int, Object> {
  // ignore: prefer_const_constructors_in_immutables, see `sequence` above.
  SequenceTransformer();

  static final _assignments = Object();

  /// Runs [render] with every transformer in [assignments] encoding to its
  /// value, whatever it is handed.
  ///
  /// For `TableOperations`, around the rendering of an `INSERT` body. Scoped
  /// to that render on purpose: anywhere else, a sequence column compared to
  /// a number must bind that number.
  @internal
  static T assigning<T>(
    Map<SequenceTransformer, SQL> assignments,
    T Function() render,
  ) {
    return runZoned(render, zoneValues: {_assignments: assignments});
  }

  /// `(SELECT COALESCE(MAX(<column>), 0) + 1 FROM <table>)`, the value a
  /// statement writing [column] assigns it.
  ///
  /// Every row of one statement reads the same `MAX`, so they all get the same
  /// value; see [SequenceColumnDefinition.sequence].
  static SQL nextValue(Column<dynamic, dynamic> column) {
    String quote(String name) => '"${name.replaceAll('"', '""')}"';
    return SQL([
      RawSQL(
        '(SELECT COALESCE(MAX(${quote(column.name)}), 0) + 1 '
        'FROM ${quote(column.table.name)})',
      ),
    ]);
  }

  @override
  Object encode(int input) {
    final assignments = Zone.current[_assignments];
    if (assignments is Map<SequenceTransformer, SQL>) {
      if (assignments[this] case final value?) return value;
    }
    return input;
  }

  @override
  int decode(Object input) => input as int;
}
