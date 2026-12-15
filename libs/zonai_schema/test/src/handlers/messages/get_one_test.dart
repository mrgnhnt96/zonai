import 'dart:async';

import 'package:test/test.dart';
import 'package:zonai_schema/src/handlers/cron/cron_request.dart';
import 'package:zonai_schema/src/handlers/messages/message_io.dart';
import 'package:zonai_schema/zonai_schema.dart';

/// `get.one` answers with the first row the host returns, or null when it
/// returns none.
///
/// It used to end in `.single`, which throws a `StateError` on an empty list,
/// so a lookup that found nothing took down the hook or cron job instead of
/// letting it check for null.
final class _AnsweringMessageIo implements MessageIo {
  _AnsweringMessageIo(this.records);

  /// What the host answers every `get` with.
  final List<Map<String, Object?>> records;

  final _incoming = StreamController<Map<String, dynamic>>();

  @override
  Stream<Map<String, dynamic>> get incoming => _incoming.stream;

  @override
  void send(Map<String, dynamic> message) {
    if ('${message['path']}'.endsWith('.get_record')) {
      scheduleMicrotask(
        () => _incoming.add(
          GetRecordResponse(id: message['id'], records: records).toJson(),
        ),
      );
    }
  }

  void push(Map<String, dynamic> message) => _incoming.add(message);

  @override
  void dispose() => _incoming.close();
}

/// Runs `get.one` inside a cron firing, through a real listen loop, against a
/// host that answers with [records]. Returns what `get.one` completed with.
Future<({Map<String, Object?>? row, Object? error})> _getOne(
  List<Map<String, Object?>> records,
) async {
  final io = _AnsweringMessageIo(records);
  addTearDown(io.dispose);
  final done = Completer<({Map<String, Object?>? row, Object? error})>();

  final handler = MessageHandler<CronRequest>(
    fromUnknownRequest: CronRequest.fromRequest,
    onMessage: (request) async {
      try {
        final row = await get.one(
          tableName: 'charges',
          where: Eq('note', 'first'),
        );
        done.complete((row: row, error: null));
      } catch (e) {
        done.complete((row: null, error: e));
      }
      return null;
    },
    io: io,
  );

  unawaited(handler.listen());
  await Future<void>.delayed(const Duration(milliseconds: 10));
  io.push(RunCronJobRequest(name: 'charge_pending').toJson());

  return done.future.timeout(const Duration(seconds: 5));
}

void main() {
  test('get.one returns null when nothing matches', () async {
    final result = await _getOne(const []);

    expect(result.error, isNull);
    expect(result.row, isNull);
  });

  test('get.one returns the row when one matches', () async {
    final result = await _getOne(const [
      {'id': 'chg_1', 'note': 'first'},
    ]);

    expect(result.error, isNull);
    expect(result.row, {'id': 'chg_1', 'note': 'first'});
  });
}
