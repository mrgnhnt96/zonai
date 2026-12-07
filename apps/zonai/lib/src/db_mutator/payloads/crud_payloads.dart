part of payloads;

class JwtPayload extends Payload {
  const JwtPayload({required this.jwt});

  final String? jwt;
}

class FullJwtPayload extends Payload {
  const FullJwtPayload({required this.userJwt});

  final Jwt? userJwt;
}

class CreatePayload extends JwtPayload {
  const CreatePayload({required this.object, super.jwt});

  final Map<String, dynamic> object;
}

class CreateManyPayload extends JwtPayload {
  const CreateManyPayload({required this.objects, super.jwt});

  final List<Map<String, dynamic>> objects;
}

class UpdatePayload extends JwtPayload {
  const UpdatePayload({
    required this.where,
    required this.updates,
    this.limit,
    this.expect,
    super.jwt,
  });

  final Where where;
  final int? limit;
  final List<Update> updates;

  /// A precondition every target row must meet, or the update is refused
  /// whole with [PreconditionFailedException] and nothing is written.
  final Where? expect;
}

/// [where] is nullable — unlike [UpdatePayload], a custom operation may be
/// table-scoped with no target rows.
class CustomPayload extends JwtPayload {
  const CustomPayload({
    required this.operation,
    this.where,
    this.updates = const [],
    this.limit,
    super.jwt,
  });

  final String operation;
  final Where? where;
  final int? limit;
  final List<Update> updates;
}

class DeletePayload extends JwtPayload {
  const DeletePayload({required this.where, this.limit, super.jwt});

  final Where where;
  final int? limit;
}

class DeleteOnePayload extends JwtPayload implements DeletePayload {
  const DeleteOnePayload({
    required this.table,
    required this.id,
    this.column = 'id',
    super.jwt,
  }) : limit = 1;

  final String table;
  final String id;
  final String column;
  final int limit;

  @override
  Where get where => Eq(column, id);
}

/// Writes across tables that all land or none do -- see [BatchBody].
class BatchPayload extends JwtPayload {
  const BatchPayload({required this.operations, super.jwt});

  final List<BatchOperation> operations;
}

class ListPayload extends JwtPayload {
  ListPayload({
    required this.where,
    this.expand = const [],
    int? limit = maxLimit,
    super.jwt,
    this.offset,
    this.orderBy,
    this.groupBy,
  }) : limit = limit?.clamp(1, maxLimit) ?? maxLimit;

  static const maxLimit = 500;

  final Where? where;
  final int limit;
  final int? offset;
  final List<String> expand;
  final List<OrderByTerm>? orderBy;
  final String? groupBy;
}

class ListWithJwtPayload extends ListPayload implements FullJwtPayload {
  ListWithJwtPayload({
    required this.userJwt,
    super.expand,
    super.where,
    super.limit,
    super.offset,
    super.orderBy,
    super.groupBy,
    this.includeSecrets = false,
  });

  final Jwt? userJwt;

  /// Keep `$.secret` values in the rows -- a worker's
  /// `get(..., includeSecrets: true)`. Only the mailman builds this payload,
  /// from a worker's request; no HTTP route can set it.
  final bool includeSecrets;
  @override
  String? get jwt =>
      throw Exception('$ListWithJwtPayload does not support jwt');
}

class ViewPayload extends JwtPayload {
  const ViewPayload({required this.where, this.expand = const [], super.jwt});

  final Where where;
  final List<String> expand;
}

class CountPayload extends JwtPayload {
  const CountPayload({this.where, super.jwt});

  final Where? where;
}
