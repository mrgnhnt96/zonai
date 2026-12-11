/// The subject line of each email Zonai sends on its own: the sign-in code,
/// the magic link, email verification, password reset and the admin invite.
///
/// Leave one unset and that email keeps Zonai's subject. Set it in
/// [EmailConfig.subjects]:
///
/// ```dart
/// email: EmailConfig(
///   // ...
///   subjects: EmailSubjects(
///     otp: 'Your Acme sign-in code',
///     magicLink: 'Sign in to Acme',
///   ),
/// ),
/// ```
///
/// These apply where Zonai builds the email itself: the auth routes, the
/// default hooks, and `email.send.*` from a worker. An email an app builds
/// and sends with its own `subject` keeps that subject.
final class EmailSubjects {
  const EmailSubjects({
    this.otp,
    this.magicLink,
    this.magicLinkSignUp,
    this.verifyEmail,
    this.passwordReset,
    this.adminInvite,
  });

  factory EmailSubjects.fromJson(Map<String, dynamic>? json) {
    if (json == null) return const EmailSubjects();
    return EmailSubjects(
      otp: json['otp'] as String?,
      magicLink: json['magicLink'] as String?,
      magicLinkSignUp: json['magicLinkSignUp'] as String?,
      verifyEmail: json['verifyEmail'] as String?,
      passwordReset: json['passwordReset'] as String?,
      adminInvite: json['adminInvite'] as String?,
    );
  }

  /// The sign-in code (`otp_code`). Zonai's: "Your confirmation code".
  final String? otp;

  /// The magic link to an address that has an account (`magic_link`).
  /// Zonai's: "Sign in".
  final String? magicLink;

  /// The magic link to an address with no account yet
  /// (`magic_link_sign_up`). Zonai's: "Create your <appName> account".
  ///
  /// Used only when the app has that template. Without it the sign-up gets
  /// the sign-in email, and with it [magicLink].
  final String? magicLinkSignUp;

  /// Email verification (`verify_email`). Zonai's: "Verify your email".
  final String? verifyEmail;

  /// Password reset (`password_reset`). Zonai's: "Reset Password".
  final String? passwordReset;

  /// The admin invite (`admin_invite`).
  /// Zonai's: "You've been invited as an admin".
  final String? adminInvite;

  /// What makes a subject here unusable, if anything.
  ///
  /// An empty subject would send mail with nothing in the inbox line. A line
  /// break would end the `Subject` header early, and whatever followed it
  /// would be read as a header of its own.
  List<String> errors() => [
    for (final MapEntry(:key, :value) in _bySetting.entries)
      if (value != null)
        if (value.trim().isEmpty)
          'email.subjects.$key is empty — leave it unset to keep '
              "Zonai's subject"
        else if (value.contains(RegExp('[\r\n]')))
          'email.subjects.$key contains a line break',
  ];

  Map<String, String?> get _bySetting => {
    'otp': otp,
    'magicLink': magicLink,
    'magicLinkSignUp': magicLinkSignUp,
    'verifyEmail': verifyEmail,
    'passwordReset': passwordReset,
    'adminInvite': adminInvite,
  };

  Map<String, dynamic> toJson() => {
    for (final MapEntry(:key, :value) in _bySetting.entries)
      if (value != null) key: value,
  };
}
