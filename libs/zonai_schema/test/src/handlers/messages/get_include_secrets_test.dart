import 'dart:async';

import 'package:test/test.dart';
import 'package:zonai_schema/src/handlers/cron/cron_request.dart';
import 'package:zonai_schema/src/handlers/messages/message_io.dart';
import 'package:zonai_schema/src/handlers/operations/db_operations.dart';
import 'package:zonai_schema/src/handlers/operations/operation_request.dart';
import 'package:zonai_schema/src/handlers/operations/operation_response.dart';
import 'package:zonai_schema/zonai_schema.dart';

/// The worker half of `get(..., includeSecrets: true)`: what goes on the wire,
/// and which columns the ops worker tells the host it may hand back.
///
/// The host half, which keeps or strips the values, is
/// `apps/zonai/test/src/db_mutator/zonai_db/list_include_secrets_test.dart`.
class _FakeMessageIo implements MessageIo {
  final _incoming = StreamController<Map<String, dynamic>>();
  final List<Map<String, dynamic>> sent = [];

  @override
  Stream<Map<String, dynamic>> get incoming => _incoming.stream;

  @override
  void send(Map<String, dynamic> message) => sent.add(message);

  void push(Map<String, dynamic> message) => _incoming.add(message);

  @override
  void dispose() => _incoming.close();
}

/// Runs [body] as the handler for a cron firing, through a real listen loop,
/// and returns the one `get` it put on the wire. Nothing answers the `get`;
/// the host would.
Future<Map<String, dynamic>> _wireGet(Future<void> Function() body) async {
  final io = _FakeMessageIo();
  final handled = Completer<void>();

  final handler = MessageHandler<CronRequest>(
    fromUnknownRequest: CronRequest.fromRequest,
    onMessage: (request) async {
      await body();
      handled.complete();
      return null;
    },
    io: io,
  );

  unawaited(handler.listen());
  await Future<void>.delayed(const Duration(milliseconds: 10));

  io.push(RunCronJobRequest(name: 'charge_pending').toJson());
  await handled.future;
  await Future<void>.delayed(const Duration(milliseconds: 10));
  addTearDown(io.dispose);

  final gets = io.sent
      .where((m) => '${m['path']}'.endsWith('.get_record'))
      .toList();
  expect(gets, hasLength(1), reason: 'the read must reach the wire at all');
  return gets.single;
}

final class _Charge {
  const _Charge({
    required this.id,
    required this.note,
    required this.token,
    required this.pin,
  });

  final UnknownId id;
  final String note;
  final String token;
  final String pin;
}

final class _ChargeTable extends Table<_Charge> {
  _ChargeTable(super.$)
    : id = $.id(
        'id',
        (s) => s.id,
        fromString: UnknownId.new,
        generate: () => UnknownId(Id.generate('chg')),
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

  final IdColumn<UnknownId> id;
  final TextColumn note;
  final ColumnType<String> token;
  final PasswordColumn pin;
}

final _charges = table('charges', _ChargeTable.new);

void main() {
  group('get on the wire', () {
    test('get.many(includeSecrets: true) asks the host for them', () async {
      final sent = await _wireGet(() async {
        get
            .many(
              tableName: 'charges',
              where: Eq('note', 'first'),
              includeSecrets: true,
            )
            .ignore();
      });

      expect(sent['includeSecrets'], isTrue);
    });

    test('get.one passes the opt-in through to many', () async {
      final sent = await _wireGet(() async {
        get
            .one(
              tableName: 'charges',
              where: Eq('note', 'first'),
              includeSecrets: true,
            )
            .ignore();
      });

      expect(sent['includeSecrets'], isTrue);
      expect(sent['limit'], 1);
    });

    test('without the opt-in the key is absent', () async {
      // Absent, not false, so a request from this worker reads the same to
      // an older host as every request before it.
      final sent = await _wireGet(() async {
        get.many(tableName: 'charges', where: Eq('note', 'first')).ignore();
      });

      expect(sent.containsKey('includeSecrets'), isFalse);
    });
  });

  group('GetRecordRequest JSON', () {
    test('round-trips includeSecrets', () {
      final json = GetRecordRequest(
        table: 'charges',
        where: Eq('note', 'first'),
        includeSecrets: true,
      ).toJson();

      expect(GetRecordRequest.fromJson(json).includeSecrets, isTrue);
    });

    test('a request from an older worker reads as false', () {
      final json = GetRecordRequest(
        table: 'charges',
        where: Eq('note', 'first'),
      ).toJson()..remove('includeSecrets');

      expect(GetRecordRequest.fromJson(json).includeSecrets, isFalse);
    });
  });

  group('sanitize metadata', () {
    Future<SanitizeOperationResponse> sanitize() async {
      final ops = DbOperations(operations: const [], tables: [_charges]);
      final response = await ops.dispatch(
        SanitizeOperationRequest(
          table: 'charges',
          objects: const [{}],
          preserveSecrets: true,
        ),
      );
      return response! as SanitizeOperationResponse;
    }

    test('every secret column is still a secret column', () async {
      expect(
        (await sanitize()).secretColumns,
        unorderedEquals(['token', 'pin']),
      );
    });

    test('only a \$.secret column is readable, never a \$.password', () async {
      expect((await sanitize()).readableSecretColumns, ['token']);
    });

    test('the readable list survives the wire', () async {
      final response = await sanitize();
      final decoded = SanitizeOperationResponse.fromJson(response.toJson());

      expect(decoded.readableSecretColumns, ['token']);
    });

    test('an answer from an older ops worker makes nothing readable', () async {
      // The host must fail closed: a missing list means "strip everything".
      final json = (await sanitize()).toJson()..remove('readableSecretColumns');

      expect(
        SanitizeOperationResponse.fromJson(json).readableSecretColumns,
        isEmpty,
      );
    });
  });
}
