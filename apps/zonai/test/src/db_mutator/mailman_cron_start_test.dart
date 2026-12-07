import 'dart:async';
import 'dart:io' as io;

import 'package:file/local.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:test/test.dart';
import 'package:zonai/src/db_mutator/mailman.dart';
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
import 'package:zonai_schema/src/handlers/cron/cron_request.dart';
import 'package:zonai_schema/src/handlers/messages/ipc_codec.dart';
import 'package:zonai_schema/src/handlers/messages/message_handler.dart'
    hide logger;
import 'package:zonai_schema/zonai_schema.dart' hide logger;

import '../commands/db/admin/fake_zonai_db.dart' show fakeSettings;

/// `cron.start(name)` in server code sends the host a [RunCronJobRequest].
/// The host only knew that request on the cron worker's own mailman, which
/// refuses it, so from an extension hook, an operation or a cron job the
/// worker was answered "Invalid worker request" and the job never ran.
///
/// The fake worker below answers `ping` with that request and then the pong,
/// in one stdout chunk, the way a hook calling `cron.start` would.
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

  Future<(_RecordingZonaiDb, _FakeProcess, Object?)> ping() async {
    final db = runScoped(
      _RecordingZonaiDb.new,
      values: {
        settingsProvider.overrideWith(() => fakeSettings),
        fsProvider.overrideWith(LocalFileSystem.new),
        cleanUpProvider,
        executableStopProvider,
      },
    );
    final launcher = _FakeLauncher();
    Object? outcome;

    await runScoped(
      () async {
        final mailman = Mailman<Request, Response>(
          debugName: 'cron-start',
          executablePath: executablePath,
          fromJson: (_) => throw UnimplementedError(),
        );
        try {
          outcome = await mailman.ping().timeout(const Duration(seconds: 3));
          await db.ran.future.timeout(const Duration(seconds: 3));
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

  test(
    'a worker that calls cron.start runs that cron, as the cron worker',
    () async {
      final (db, _, outcome) = await ping();

      expect(outcome, isTrue, reason: 'the reply after the request was lost');
      expect(db.runs, ['nightly_digest']);
      expect(db.jwts.single, isA<CronJwt>());
    },
  );

  // `cron.start` does not wait for the job, so nothing may be sent back for
  // it -- in particular not the "Invalid worker request" error it used to get.
  test('the worker gets no answer to it', () async {
    final (_, process, _) = await ping();

    expect(process.answered, isNot(contains(process.cronRequestId)));
  });
}

class _RecordingZonaiDb extends ZonaiDb {
  final runs = <String>[];
  final jwts = <Jwt>[];
  final ran = Completer<void>();

  @override
  Future<CronRunResult> runCronJob({
    required Jwt jwt,
    required String name,
  }) async {
    runs.add(name);
    jwts.add(jwt);
    if (!ran.isCompleted) ran.complete();
    return CronRunResult(name: name, ok: true, ms: 0, changes: const {});
  }
}

class _FakeLauncher extends Process {
  final process = _FakeProcess();

  @override
  Future<io.Process> start(
    String command,
    List<String> arguments, {
    String? workingDirectory,
    io.ProcessStartMode mode = io.ProcessStartMode.normal,
  }) async => process;
}

/// A worker that answers `ping` with `cron.start('nightly_digest')` and then
/// the pong, in ONE stdout chunk, and records the ids the host answers.
class _FakeProcess implements io.Process {
  _FakeProcess() {
    stdin = io.IOSink(_InboundFrames(_onMessage));
  }

  final _stdout = StreamController<List<int>>();
  final _exited = Completer<int>();

  final answered = <String>[];
  String? cronRequestId;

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
    final cron = RunCronJobRequest(name: 'nightly_digest');
    cronRequestId = cron.id;
    _stdout.add([
      ...IpcCodec.encode(cron.toJson()),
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
