import 'package:test/test.dart';
import 'package:zonai_schema/zonai_schema.dart';

// Fixtures, not secrets: long and varied enough to pass the strength rules,
// and plainly fake so no secret scanner mistakes them for a credential.
const _jwtFixture = 'fixture-jwt-not-real-0123456789-abcdef';
const _pepperFixture = 'fixture-pepper-not-real-9876543210-uvwxyz';

EmailConfig _email({EmailSubjects subjects = const EmailSubjects()}) =>
    EmailConfig(
      host: 'localhost',
      port: 1025,
      username: '',
      password: '',
      from: const EmailAddress(address: 'noreply@example.test'),
      subjects: subjects,
    );

AppConfig _app(EmailSubjects subjects) => AppConfig(
  appName: 'Acme',
  jwtSecret: _jwtFixture,
  passwordSecret: _pepperFixture,
  email: _email(subjects: subjects),
);

/// A project could not change the subject of any email Zonai sends on its
/// own: the sign-in code always arrived as "Your confirmation code", whatever
/// the app was called (asked for by a consumer).
void main() {
  group(EmailSubjects, () {
    test('crosses the config worker boundary inside EmailConfig', () {
      const subjects = EmailSubjects(
        otp: 'Your Acme code',
        magicLink: 'Sign in to Acme',
        magicLinkSignUp: 'Welcome to Acme',
        verifyEmail: 'Confirm your Acme email',
        passwordReset: 'Reset your Acme password',
        adminInvite: 'Join the Acme admins',
      );

      final decoded = EmailConfig.fromJson(
        _email(subjects: subjects).toJson(),
      ).subjects;

      expect(decoded.toJson(), subjects.toJson());
      expect(decoded.otp, 'Your Acme code');
      expect(decoded.adminInvite, 'Join the Acme admins');
    });

    test('leaves out what is unset', () {
      expect(const EmailSubjects(otp: 'Code').toJson(), {'otp': 'Code'});
    });

    // A config worker built against an older zonai_schema sends no
    // `subjects` at all; every email keeps Zonai's subject.
    test('a config with no subjects key reads as all unset', () {
      final json = _email().toJson()..remove('subjects');

      expect(EmailConfig.fromJson(json).subjects.toJson(), isEmpty);
    });

    group('validate', () {
      test('accepts set and unset subjects', () {
        expect(
          _app(const EmailSubjects(otp: 'Your Acme code')).validate,
          returnsNormally,
        );
        expect(_app(const EmailSubjects()).validate, returnsNormally);
      });

      test('refuses an empty subject, naming it', () {
        expect(
          _app(const EmailSubjects(magicLink: '  ')).validate,
          throwsA(
            isA<StateError>().having(
              (e) => e.message,
              'message',
              contains('email.subjects.magicLink is empty'),
            ),
          ),
        );
      });

      // A line break would end the Subject header and start another.
      test('refuses a subject with a line break', () {
        for (final subject in ['Code\r\nBcc: x@example.test', 'Code\nmore']) {
          expect(
            _app(EmailSubjects(otp: subject)).validate,
            throwsA(
              isA<StateError>().having(
                (e) => e.message,
                'message',
                contains('email.subjects.otp contains a line break'),
              ),
            ),
          );
        }
      });
    });
  });

  group('built-in emails', () {
    const to = EmailAddress(address: 'user@example.test');
    const expiresIn = Duration(minutes: 10);

    test("keep Zonai's subject when none is given", () {
      expect(
        SendOtpEmail(
          to: to,
          table: 'users',
          code: '1',
          expiresIn: expiresIn,
        ).subject,
        'Your confirmation code',
      );
      expect(
        SendMagicLinkEmail(
          to: to,
          table: 'users',
          magicLinkUrl: 'https://example.test',
          expiresIn: expiresIn,
        ).subject,
        'Sign in',
      );
      expect(
        SendVerifyEmailEmail(
          to: to,
          table: 'users',
          verificationUrl: 'https://example.test',
          expiresIn: expiresIn,
        ).subject,
        'Verify your email',
      );
      expect(
        SendResetPasswordEmail(
          to: to,
          table: 'users',
          passwordResetUrl: 'https://example.test',
          expiresIn: expiresIn,
        ).subject,
        'Reset Password',
      );
      expect(
        SendAdminInviteEmail(
          to: to,
          table: 'users',
          inviteUrl: 'https://example.test',
          expiresIn: const Duration(days: 7),
        ).subject,
        "You've been invited as an admin",
      );
    });

    // What Zonai's own sends pass from `EmailSubjects`: null when the project
    // left it unset, which must still mean Zonai's subject.
    test('take a null subject as unset', () {
      expect(
        SendOtpEmail(
          to: to,
          table: 'users',
          subject: const EmailSubjects().otp,
          code: '1',
          expiresIn: expiresIn,
        ).subject,
        SendOtpEmail.defaultSubject,
      );
    });

    test('use the subject they are given', () {
      expect(
        SendOtpEmail(
          to: to,
          table: 'users',
          subject: 'Your Acme code',
          code: '1',
          expiresIn: expiresIn,
        ).subject,
        'Your Acme code',
      );
    });
  });
}
