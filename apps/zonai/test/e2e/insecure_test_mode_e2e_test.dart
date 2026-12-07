import 'dart:convert';
import 'dart:io';

import 'package:clock/clock.dart';
import 'package:file/local.dart';
import 'package:path/path.dart' as p;
import 'package:scoped_deps/scoped_deps.dart';
import 'package:test/test.dart';
import 'package:zonai/deps.dart';
import 'package:zonai/src/db_mutator/payloads/payloads.dart';
import 'package:zonai/src/db_mutator/zonai_db/zonai_db.dart';
import 'package:zonai/src/domain/constants.dart';
import 'package:zonai/src/domain/settings.dart';
import 'package:zonai/src/email/courier.dart';
import 'package:zonai_logger/zonai_logger.dart';
import 'package:zonai_schema/zonai_schema.dart';

import '../support/e2e_fixture.dart';
import '../support/temp_directory.dart';

/// The emailed-challenge backdoor, closed.
///
/// `_sendOtp` used to read `switch (kIsCompiled) { false => '123456', ... }`,
/// and the three link flows the same way with `dev-magic-link`,
/// `dev-reset-password` and `dev-verify-email`. `kIsCompiled` asks whether the
/// binary was produced by `dart compile exe` — a fact about the *build*, not
/// about whether anyone can reach the process. Every source or VM deployment
/// therefore accepted `123456` as the OTP for any address on file: account
/// takeover by knowing an email.
///
/// It is now keyed on `ZONAI_INSECURE_TEST_MODE`, read from the environment at
/// runtime, which `zonai serve` refuses to start under.
///
/// These tests drive a real compiled project through the public `ZonaiDb` API,
/// so what is asserted is whether the fixed code *works as a credential* — not
/// whether some flag has some value.
void main() {
  group('insecure test mode (e2e)', () {
    late Directory projectRoot;
    late Settings settings;
    late AppConfig appConfig;

    setUpAll(() async {
      if (!_runningOnDartVm) return;

      var fixtureRoot = Directory(
        p.normalize(
          p.join(
            Directory.current.path,
            '..',
            '..',
            'e2e',
            'insecure_test_mode',
          ),
        ),
      );
      if (!fixtureRoot.existsSync()) {
        fixtureRoot = Directory(p.normalize('e2e/insecure_test_mode'));
      }
      expect(
        fixtureRoot.existsSync(),
        isTrue,
        reason: 'fixture missing at ${fixtureRoot.path}',
      );

      projectRoot = createCanonicalTempSync('zonai_insecure_test_mode_e2e_');
      final repoRoot = fixtureRoot.parent.parent;
      copyFixtureTree(fixtureRoot, projectRoot);
      rewriteFixturePubspec(
        projectRoot: projectRoot,
        repoRoot: repoRoot,
        packageName: 'zonai_insecure_test_mode',
      );

      final pubGet = await Process.run(Platform.resolvedExecutable, const [
        'pub',
        'get',
      ], workingDirectory: projectRoot.path);
      expect(pubGet.exitCode, 0, reason: '${pubGet.stderr}\n${pubGet.stdout}');

      settings = await runMergedScopedFuture(
        () async => Settings.load(projectRoot.path),
        override: {fsProvider.overrideWith(LocalFileSystem.new)},
      );
      appConfig = const AppConfig(
        appName: 'Insecure Test Mode E2E',
        passwordSecret: 'insecure-test-mode-e2e-pw-Zt4Rq8mNvXcB3wKdHs6yLpJ2',
        jwtSecret: 'insecure-test-mode-e2e-jwt-Gf7YbQ5nTz9KwMr2VxHd4CsLp8Ja',
        baseUrl: 'http://localhost:8080',
      );

      await runMergedScopedFuture(() async {
        await runZonaiInFixture(projectRoot, const [
          'compile',
          '--no-version-check',
          '--no-schema-version-check',
        ]);
        await runZonaiInFixture(projectRoot, const [
          'db',
          'migrate',
          'generate',
          '--name',
          'initialize',
          '--no-version-check',
          '--no-schema-version-check',
        ]);
        await runZonaiInFixture(projectRoot, const [
          'db',
          'migrate',
          'apply',
          '--no-version-check',
          '--no-schema-version-check',
        ]);
      }, override: _e2eScopeOverrides(settings));
    });

    tearDown(() => debugInsecureTestMode = null);

    tearDownAll(() {
      if (!_runningOnDartVm) return;
      debugInsecureTestMode = null;
      deleteTempDirectory(projectRoot);
    });

    // This test running from source is the point: before the fix, running from
    // source is exactly the condition under which `123456` was the OTP.
    test('an OTP request from source does not hand out 123456', () async {
      if (!_runningOnDartVm) return;

      debugInsecureTestMode = null;
      expect(
        kInsecureTestMode,
        isFalse,
        reason: 'the test runner sets no ZONAI_INSECURE_TEST_MODE',
      );

      await _withDb(settings, appConfig, (db) async {
        const email = 'otp-off@example.com';

        await db.authenticate('users', const SendOtpAuthPayload(email: email));

        await expectLater(
          db.confirmAuth(
            const VerifyOtpAuthPayload(email: email, code: kInsecureTestOtp),
          ),
          throwsA(isA<InvalidOrExpiredCodeException>()),
          reason:
              'the fixed dev OTP must not redeem a real challenge — this is '
              'the account-takeover-by-email-address finding',
        );
      });
    }, timeout: const Timeout(Duration(minutes: 3)));

    // The other half: the hook must still work where it is legitimately
    // wanted, or it will simply be reintroduced by hand.
    test('with the mode on, the fixed OTP redeems — and signs in', () async {
      if (!_runningOnDartVm) return;

      debugInsecureTestMode = true;

      await _withDb(settings, appConfig, (db) async {
        const email = 'otp-on@example.com';

        await db.authenticate('users', const SendOtpAuthPayload(email: email));

        final session = await db.confirmAuth(
          const VerifyOtpAuthPayload(email: email, code: kInsecureTestOtp),
        );

        expect(
          session,
          isNotNull,
          reason: 'the opt-in hook must still be usable when asked for',
        );
      });
    }, timeout: const Timeout(Duration(minutes: 3)));

    test('the same is true of the magic link', () async {
      if (!_runningOnDartVm) return;

      await _withDb(settings, appConfig, (db) async {
        const offEmail = 'magic-off@example.com';
        const onEmail = 'magic-on@example.com';

        debugInsecureTestMode = null;
        await db.authenticate(
          'users',
          const SendMagicLinkAuthPayload(email: offEmail),
        );
        await expectLater(
          db.confirmAuth(
            VerifyMagicLinkAuthPayload(
              secret: _linkToken(kInsecureTestMagicLinkSecret, offEmail),
            ),
          ),
          throwsA(isA<InvalidOrExpiredCodeException>()),
          reason: 'the fixed dev magic-link secret must not redeem',
        );

        debugInsecureTestMode = true;
        await db.authenticate(
          'users',
          const SendMagicLinkAuthPayload(email: onEmail),
        );
        expect(
          await db.confirmAuth(
            VerifyMagicLinkAuthPayload(
              secret: _linkToken(kInsecureTestMagicLinkSecret, onEmail),
            ),
          ),
          isNotNull,
        );
      });
    }, timeout: const Timeout(Duration(minutes: 3)));

    test(
      'two challenges in a row do not collide, i.e. they are random',
      () async {
        if (!_runningOnDartVm) return;

        debugInsecureTestMode = null;

        await _withDb(settings, appConfig, (db) async {
          // Distinct addresses because a resend inside a minute is rate-limited.
          const first = 'random-a@example.com';
          const second = 'random-b@example.com';

          await db.authenticate(
            'users',
            const SendOtpAuthPayload(email: first),
          );
          await db.authenticate(
            'users',
            const SendOtpAuthPayload(email: second),
          );

          // A challenge issued for one address must not redeem for the other.
          // Under the old fixed value it always would have, since both were
          // literally `123456`.
          await expectLater(
            db.confirmAuth(
              const VerifyOtpAuthPayload(email: second, code: kInsecureTestOtp),
            ),
            throwsA(isA<InvalidOrExpiredCodeException>()),
          );
        });
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );

    // Two verifies of one code for a new address can both reach sign-up: the
    // account check runs before the code is verified, and neither sees the
    // other's row. Like a racing password sign-up (#56), the loser must be
    // answered as a sign-in of the account the winner created -- never a
    // second row, and never a constraint error. The fixed insecure-mode code
    // is what makes both verifies valid.
    for (final flow in ['OTP', 'magic link']) {
      test(
        'two racing $flow verifies for a new address make one account',
        () async {
          if (!_runningOnDartVm) return;

          debugInsecureTestMode = true;
          await _withDb(settings, appConfig, (db) async {
            final email =
                'race-${flow.replaceAll(' ', '-')}-'
                '${DateTime.now().microsecondsSinceEpoch}@example.com';
            final VerifyAuthPayload verify;
            if (flow == 'OTP') {
              await db.authenticate('users', SendOtpAuthPayload(email: email));
              verify = VerifyOtpAuthPayload(
                email: email,
                code: kInsecureTestOtp,
              );
            } else {
              await db.authenticate(
                'users',
                SendMagicLinkAuthPayload(email: email),
              );
              verify = VerifyMagicLinkAuthPayload(
                secret: _linkToken(kInsecureTestMagicLinkSecret, email),
              );
            }

            Future<Object?> confirm() async {
              try {
                return await db.confirmAuth(verify);
              } on Object catch (e) {
                return e;
              }
            }

            final outcomes = await Future.wait([confirm(), confirm()]);

            // One challenge may be spent by the other verify first; that answer
            // is fine. Anything else -- a constraint error above all -- is not.
            final unexpected = [
              for (final o in outcomes)
                if (o is! ({String jwt, Map<String, Object?> user}) &&
                    o is! InvalidOrExpiredCodeException)
                  o,
            ];
            expect(unexpected, isEmpty, reason: 'outcomes: $outcomes');

            final ids = {
              for (final o in outcomes)
                if (o case (jwt: String _, :final Map<String, Object?> user))
                  user['id'],
            };
            expect(
              ids,
              hasLength(1),
              reason: 'one account, not two: $outcomes',
            );
          });
        },
        timeout: const Timeout(Duration(minutes: 3)),
      );
    }
    // A project's `EmailConfig.subjects` reach the emails Zonai sends on its
    // own; one left unset keeps Zonai's subject.
    test("the project's email subjects reach the auth emails", () async {
      if (!_runningOnDartVm) return;

      debugInsecureTestMode = null;
      final withSubjects = AppConfig(
        appName: appConfig.appName,
        passwordSecret: appConfig.passwordSecret,
        jwtSecret: appConfig.jwtSecret,
        baseUrl: appConfig.baseUrl,
        email: EmailConfig(
          host: 'localhost',
          port: 1025,
          username: '',
          password: '',
          from: const EmailAddress(address: 'noreply@example.com'),
          subjects: const EmailSubjects(
            otp: 'Your E2E sign-in code',
            magicLink: 'Sign in to E2E',
          ),
        ),
      );
      String address(String kind) =>
          '$kind-${DateTime.now().microsecondsSinceEpoch}@example.com';

      final courier = _CapturingCourier();
      await _withDb(settings, withSubjects, courier: courier, (db) async {
        await db.authenticate(
          'users',
          SendOtpAuthPayload(email: address('subject-otp')),
        );
        await db.authenticate(
          'users',
          SendMagicLinkAuthPayload(email: address('subject-link')),
        );
      });
      expect(
        [for (final email in courier.sent) email.subject],
        ['Your E2E sign-in code', 'Sign in to E2E'],
      );

      final defaults = _CapturingCourier();
      await _withDb(settings, appConfig, courier: defaults, (db) async {
        await db.authenticate(
          'users',
          SendOtpAuthPayload(email: address('default-otp')),
        );
      });
      expect(defaults.sent.single.subject, SendOtpEmail.defaultSubject);
    }, timeout: const Timeout(Duration(minutes: 3)));

    // #124. A second send expires the first challenge. Opening the FIRST
    // email's link used to look the challenge up by address, land on the
    // SECOND one, fail its hash and spend its only attempt -- so neither link
    // signed anyone in. The link names its own challenge now, so the old one
    // answers "replaced" and the new one is untouched.
    test('an older magic link does not burn the newest one', () async {
      if (!_runningOnDartVm) return;

      debugInsecureTestMode = null;
      final courier = _CapturingCourier();
      await _withDb(settings, appConfig, courier: courier, (db) async {
        final email =
            'replaced-${DateTime.now().microsecondsSinceEpoch}@example.com';
        final start = clock.now();

        await db.authenticate('users', SendMagicLinkAuthPayload(email: email));
        // Past the one-minute resend cooldown, inside the 10-minute expiry.
        await withClock(
          Clock.fixed(start.add(const Duration(minutes: 2))),
          () =>
              db.authenticate('users', SendMagicLinkAuthPayload(email: email)),
        );
        final [older, newer] = courier.magicLinkTokens;

        await withClock(
          Clock.fixed(start.add(const Duration(minutes: 3))),
          () async {
            await expectLater(
              db.confirmAuth(VerifyMagicLinkAuthPayload(secret: older)),
              throwsA(isA<MagicLinkReplacedException>()),
            );

            expect(
              await db.confirmAuth(VerifyMagicLinkAuthPayload(secret: newer)),
              isNotNull,
              reason: 'the newest link must still sign in',
            );
          },
        );
      });
    }, timeout: const Timeout(Duration(minutes: 3)));

    // Links already in inboxes when this shipped are `secret:email`, as are
    // the ones insecure-test-mode clients build by hand. Those are still
    // looked up by address, so a wrong one must not spend the newest attempt.
    test('a wrong secret:email link does not burn the newest one', () async {
      if (!_runningOnDartVm) return;

      debugInsecureTestMode = null;
      final courier = _CapturingCourier();
      await _withDb(settings, appConfig, courier: courier, (db) async {
        final email =
            'legacy-${DateTime.now().microsecondsSinceEpoch}@example.com';

        await db.authenticate('users', SendMagicLinkAuthPayload(email: email));

        await expectLater(
          db.confirmAuth(
            VerifyMagicLinkAuthPayload(secret: _linkToken('wrong', email)),
          ),
          throwsA(isA<InvalidOrExpiredCodeException>()),
        );

        expect(
          await db.confirmAuth(
            VerifyMagicLinkAuthPayload(secret: courier.magicLinkTokens.single),
          ),
          isNotNull,
        );
      });
    }, timeout: const Timeout(Duration(minutes: 3)));
  });

  group('insecureTestModeFromEnvironment', () {
    test('unset is off', () {
      expect(insecureTestModeFromEnvironment(const {}), isFalse);
    });

    test('set to anything meaningful is on', () {
      for (final value in ['1', 'true', 'yes', 'please']) {
        expect(
          insecureTestModeFromEnvironment({kInsecureTestModeVariable: value}),
          isTrue,
          reason: '"$value" should enable the mode',
        );
      }
    });

    // A deploy tool that renders every known flag, `false` included, must not
    // switch the backdoor ON by mentioning it.
    test('an explicit off value is off, not "present therefore on"', () {
      for (final value in ['', '  ', '0', 'false', 'FALSE', 'no', 'off']) {
        expect(
          insecureTestModeFromEnvironment({kInsecureTestModeVariable: value}),
          isFalse,
          reason: '"$value" must not enable the mode',
        );
      }
    });
  });
}

/// The `secret:email` pair, base64'd, exactly as `_sendMagicLink` builds it.
String _linkToken(String secret, String email) =>
    base64Encode('$secret:$email'.codeUnits);

Future<void> _withDb(
  Settings settings,
  AppConfig appConfig,
  Future<void> Function(ZonaiDb db) body, {
  Courier? courier,
}) async {
  late ZonaiDb db;
  await runMergedScopedFuture(
    () async {
      db = ZonaiDb(configResolver: ConfigResolver.fixed(appConfig));
      try {
        await body(db);
      } finally {
        await db.dispose();
      }
    },
    override: {
      ..._e2eScopeOverrides(settings, appConfig: appConfig, courier: courier),
      zonaiDbProvider.overrideWith(
        () =>
            () => db,
      ),
    },
  );
}

bool get _runningOnDartVm =>
    p.basename(Platform.resolvedExecutable).toLowerCase().startsWith('dart');

Set<ScopedRef<dynamic>> _e2eScopeOverrides(
  Settings settings, {
  AppConfig? appConfig,
  Courier? courier,
}) {
  return {
    fsProvider.overrideWith(LocalFileSystem.new),
    loggerProvider.overrideWith(() => Logger(level: .error)),
    settingsProvider.overrideWith(() => settings),
    processProvider,
    migrateProvider,
    mutationsProvider,
    cleanUpProvider,
    executableStopProvider,
    // The challenge flows send an email. `AppConfig.email` is null here, so
    // the courier logs and returns — but it still has to exist.
    if (courier != null)
      courierProvider.overrideWith(() => courier)
    else
      courierProvider,
    if (appConfig != null)
      configResolverProvider.overrideWith(
        () => ConfigResolver.fixed(appConfig),
      ),
  };
}

/// Keeps every email instead of sending it, so a test can open the link.
class _CapturingCourier extends Courier {
  _CapturingCourier() : super(emailTemplatesPath: '');

  final sent = <Email>[];

  /// The `s=` token of each magic-link email, oldest first.
  List<String> get magicLinkTokens => [
    for (final email in sent)
      if (email is SendMagicLinkEmail)
        Uri.parse(
          email.variables['magicLinkUrl'] as String,
        ).queryParameters['s']!,
  ];

  @override
  void sendInBackground(Email email) => sent.add(email);
}
