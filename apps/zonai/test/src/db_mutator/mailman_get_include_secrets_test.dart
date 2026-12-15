import 'dart:async';
import 'dart:io' as io;

import 'package:file/local.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:test/test.dart';
import 'package:zonai/src/db_mutator/mailman.dart';
import 'package:zonai/src/db_mutator/payloads/payloads.dart';
import 'package:zonai/src/db_mutator/zonai_db/zonai_db.dart';
import 'package:zonai/src/deps/clean_up.dart';
import 'package:zonai/src/deps/executable_stop.dart';
import 'package:zonai/src/deps/fs.dart';
import 'package:zonai/src/deps/logger.dart';
import 'package:zonai/src/deps/mutations.dart';
import 'package:zonai/src/deps/process.dart';
import 'package:zonai/src/deps/settings.dart';
import 'package:zonai/src/deps/zonai_db.dart';
import 'package:zonai/src/domain/process.dart';
import 'package:zonai_schema/src/handlers/messages/ipc_codec.dart';
import 'package:zonai_schema/src/handlers/messages/message_handler.dart'
    hide logger;
import 'package:zonai_schema/zonai_schema.dart' hide logger;

import '../commands/db/admin/fake_zonai_db.dart' show fakeSettings;

/// A worker's `get(..., includeSecrets: true)` reaches the host as a
/// [GetRecordRequest]. The mailman must hand the opt-in to `ZonaiDb.list`, which
/// is what keeps or strips the values (`list_include_secrets_test.dart`).
///
/// The fake worker below answers `ping` with that request and then the pong,
/// in one stdout chunk, the way a cron calling `get` would.
void main() {
  late io.Directory tempDir;
  late String executablePath;

  setUp(() {
    tempDir = io.Directory.systemTemp.createTempSync('mailman_cron_start');
    executablePath = '${tempDir.path}${io.Platform.pathSeparator}worker.exe';
    io.File(executablePath).writeAsStringSync('not a real worker');
  });

  tearDown(() {
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  Future<(_RecordingZonaiDb, _FakeProcess, Object?)> ping({
    required bool includeSecrets,
  }) async {
    final db = runScoped(
      _RecordingZonaiDb.new,
      values: {
        settingsProvider.overrideWith(() => fakeSettings),
        fsProvider.overrideWith(LocalFileSystem.new),
        cleanUpProvider,
        executableStopProvider,
      },
    );
    final launcher = _FakeLauncher(includeSecrets: includeSecrets);
    Object? outcome;

    await runScoped(
      () async {
        final mailman = Mailman<Request, Response>(
          debugName: 'get-secrets',
          executablePath: executablePath,
          fromJson: (_) => throw UnimplementedError(),
        );
        try {
          outcome = await mailman.ping().timeout(const Duration(seconds: 3));
          await db.listed.future.timeout(const Duration(seconds: 3));
        } on Object catch (e) {
          outcome = e;
        } finally {
          await mailman.dispose();
        }
      },
      values: {
        settingsProvider.overrideWith(() => fakeSettings),
        fsProvider.overrideWith(LocalFileSystem.new),
        processProvider.overrideWith(() => launcher),
        zonaiDbProvider.overrideWith(
          () =>
              () => db,
        ),
        cleanUpProvider,
        executableStopProvider,
        loggerProvider,
        mutationsProvider,
      },
    );

    return (db, launcher.process, outcome);
  }

  test('a get with includeSecrets reaches list with the opt-in', () async {
    final (db, process, outcome) = await ping(includeSecrets: true);

    expect(outcome, isTrue, reason: 'the reply after the request was lost');
    expect(db.payloads.single.includeSecrets, isTrue);
    expect(db.payloads.single.userJwt, isA<CronJwt>());
    expect(process.answered, contains(process.getRequestId));
  });

  test('a get without it reaches list without it', () async {
    final (db, _, _) = await ping(includeSecrets: false);

    expect(db.payloads.single.includeSecrets, isFalse);
  });
}

class _RecordingZonaiDb extends ZonaiDb {
  final payloads = <ListWithJwtPayload>[];
  final listed = Completer<void>();

  @override
  Future<Paginated<Map<String, Object?>>> list(
    String table,
    ListPayload payload,
  ) async {
    payloads.add(payload as ListWithJwtPayload);
    if (!listed.isCompleted) listed.complete();
    return Paginated(items: const [], total: 0);
  }
}

class _FakeLauncher extends Process {
  _FakeLauncher({required bool includeSecrets})
    : process = _FakeProcess(includeSecrets: includeSecrets);

  final _FakeProcess process;

  @override
  Future<io.Process> start(
    String command,
    List<String> arguments, {
    String? workingDirectory,
    io.ProcessStartMode mode = io.ProcessStartMode.normal,
  }) async => process;
}

/// A worker that answers `ping` with a cron's `get` of `charges` and then the
/// pong, in ONE stdout chunk, and records the ids the host answers.
class _FakeProcess implements io.Process {
  _FakeProcess({required this.includeSecrets}) {
    stdin = io.IOSink(_InboundFrames(_onMessage));
  }

  final _stdout = StreamController<List<int>>();
  final _exited = Completer<int>();

  final bool includeSecrets;
  final answered = <String>[];
  String? getRequestId;

  @override
  Stream<List<int>> get stdout => _stdout.stream;

  @override
  late final io.IOSink stdin;

  @override
  Stream<List<int>> get stderr => const Stream<List<int>>.empty();

  @override
  Future<int> get exitCode => _exited.future;

  @override
  int get pid => 4244;

  @override
  bool kill([io.ProcessSignal signal = io.ProcessSignal.sigterm]) {
    if (!_exited.isCompleted) _exited.complete(-15);
    return true;
  }

  void _onMessage(Map<String, dynamic> message) {
    final path = message['path'] as String?;
    if (path != null && path.startsWith(Response.prefix)) {
      answered.add(message['id'] as String);
      return;
    }
    if (path != '${Request.prefix}.ping') return;
    final get = GetRecordRequest(
      table: 'charges',
      where: Eq('note', 'first'),
      includeSecrets: includeSecrets,
      jwt: CronJwt(),
    );
    getRequestId = get.id;
    _stdout.add([
      ...IpcCodec.encode(get.toJson()),
      ...IpcCodec.encode(PongResponse(id: message['id'] as String).toJson()),
    ]);
  }
}

class _InboundFrames implements StreamConsumer<List<int>> {
  _InboundFrames(this._onFrame);

  final void Function(Map<String, dynamic>) _onFrame;
  final _frames = IpcFrameBuffer();

  @override
  Future<void> addStream(Stream<List<int>> stream) =>
      stream.forEach((chunk) => _frames.push(chunk).forEach(_onFrame));

  @override
  Future<void> close() async {}
}
