library zonai_db;

export 'package:zonai/src/domain/photo_storage/disk_photo_storage.dart'
    show resolvePhotoFile;

import 'dart:async';
import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:math';
import 'dart:typed_data';

import 'package:clock/clock.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:file/file.dart';
import 'package:meta/meta.dart' show visibleForTesting;
import 'package:zonai_schema/gen/raindrop/raindrop_sqlite/raindrop_sqlite.dart'
    show SQLiteInsertReturning, SQLiteDeleteReturning;
import 'package:zonai_schema/gen/raindrop/raindrop/raindrop.dart'
    as raindrop
    show migrate;
import 'package:zonai/src/db_mutator/zonai_db/resqlite/resqlite_delegate.dart';
import 'package:scoped_deps/scoped_deps.dart';
import 'package:zonai/deps.dart';
import 'package:zonai/src/db_mutator/host_worker_registries.dart';
import 'package:zonai/src/db_mutator/mailman.dart';
import 'package:zonai/src/db_mutator/zonai_db/concurrency_gate.dart';
import 'package:zonai/src/db_mutator/zonai_db/write_admission.dart';
import 'package:zonai/src/db_mutator/objected_row.dart';
import 'package:zonai/src/domain/constants.dart';
// The extra-column rules `zonai db admin add` already applies. Imported here
// so invite acceptance asks for exactly the set that command asks for -- two
// implementations of "what does an admin row need" is how the CLI and the
// invite screen end up disagreeing about a required column.
import 'package:zonai/src/utils/admin_create_shape.dart';
import 'package:zonai/src/domain/mutations.dart';
import 'package:zonai/src/domain/photo_storage/bucket_photo_storage.dart';
import 'package:zonai/src/domain/photo_storage/disk_photo_storage.dart';
import 'package:zonai/src/domain/photo_storage/photo_storage.dart';
import 'package:zonai/src/domain/photo_storage/s3_signer.dart';
import 'package:zonai/src/domain/photo_view.dart';
import 'package:zonai/src/email/magic_link_email.dart';
import 'package:zonai_schema/src/exceptions/hook_refused_exception.dart';
import 'package:zonai_schema/src/handlers/messages/worker_refusal.dart';
import 'package:zonai_schema/src/handlers/webhooks/webhook_message.dart';
import 'package:zonai_schema/src/internal/internal_db_artifacts.dart';
import 'package:zonai/src/internal/internal_db_migrate.dart';
import 'package:zonai_schema/src/internal/tables/anonymous_credential_table.dart';
import 'package:zonai_schema/src/internal/tables/api_token_table.dart';
import 'package:zonai_schema/src/internal/tables/auth_challenge_table.dart';
import 'package:zonai_schema/src/internal/tables/jwt_table.dart';
import 'package:zonai_schema/src/internal/tables/oauth_identity_table.dart';
import 'package:zonai_schema/src/internal/tables/password_reset_requirement_table.dart';
// `show logs`: this file already has a `Level` in scope from the logger, and
// logs_table.dart exports one of its own.
import 'package:zonai_schema/src/internal/tables/logs_table.dart' show logs;
import 'package:zonai_schema/src/internal/tables/photos_table.dart';
import 'package:zonai_schema/src/internal/tables/push_jobs_table.dart';
import 'package:zonai/src/push/push_caller.dart';
import 'package:zonai/src/push/push_courier.dart';
// `WhereX.sql` renders a caller's predicate to a parameterized SQL fragment.
// The push fan-out needs it to splice the caller's `where` into a projection
// it builds itself -- see `parts/push.dart`. Not re-exported by the barrel.
import 'package:zonai_schema/src/types/where_sql.dart';
import 'package:zonai_schema/src/internal/tables/rate_limit_table.dart'
    show rateLimits;
import 'package:zonai/src/messengers/config_mailman.dart';
import 'package:zonai/src/messengers/cron_mailman.dart';
import 'package:zonai/src/messengers/extensions_mailman.dart';
import 'package:zonai/src/messengers/operations_mailman.dart';
import 'package:zonai/src/messengers/rules_mailman.dart';
import 'package:zonai/src/messengers/webhook_mailman.dart';
import 'package:zonai/src/native/resqlite_native.dart';
import 'package:zonai/src/utils/hash_password.dart';
import 'package:zonai/src/utils/jwks_idp_verifier.dart';
import 'package:zonai/src/utils/jwt_generator.dart';
import 'package:zonai/src/utils/free_disk_space.dart';
import 'package:zonai/src/utils/oauth/apple_client_secret_signer.dart';
import 'package:zonai/src/utils/oauth/github_email_resolver.dart';
import 'package:zonai/src/utils/oauth/oauth_authorization_url_builder.dart';
import 'package:zonai/src/utils/oauth/oauth_exception.dart';
import 'package:zonai/src/utils/oauth/oauth_id_token_verifier.dart';
import 'package:zonai/src/utils/oauth/oauth_identity.dart' as oauth_claims;
import 'package:zonai/src/utils/oauth/oauth_pkce.dart';
import 'package:zonai/src/utils/oauth/oauth_provider_credentials.dart';
import 'package:zonai/src/utils/oauth/oauth_token_exchange_client.dart';
import 'package:zonai/src/utils/oauth/oauth_userinfo_client.dart';
import 'package:zonai/src/utils/photo_stream_utils.dart';
import 'package:zonai/src/utils/shared_secret_idp_verifier.dart';
import 'package:zonai_schema/src/handlers/cron/cron_request.dart';
import 'package:zonai_schema/src/handlers/cron/cron_response.dart';
import 'package:zonai_schema/src/handlers/extensions/extension_request.dart';
import 'package:zonai_schema/src/handlers/extensions/extension_response.dart';
import 'package:zonai_schema/src/handlers/operations/operation_request.dart';
import 'package:zonai_schema/src/handlers/operations/operation_response.dart';
import 'package:zonai_schema/src/handlers/rules/rule_request.dart';
import 'package:zonai_schema/src/handlers/rules/rule_response.dart';
import 'package:zonai_schema/zonai_schema.dart' hide logger, photos, Table;

import '../operation_result.dart';
import '../payloads/payloads.dart';
import '../sqlite_internal_table_sync.dart';

part 'parts/__auth_utils.dart';
part 'parts/__utils.dart';
part 'parts/api_token.dart';
part 'parts/admin/create_admin.dart';
part 'parts/admin/invite_admin.dart';
part 'parts/admin/list_admins.dart';
part 'parts/admin/remove_admin.dart';
part 'parts/admin/reset_admin_password.dart';
part 'parts/auth/anonymous.dart';
part 'parts/auth/auth.dart';
part 'parts/auth/challenge.dart';
part 'parts/auth/external_idp.dart';
part 'parts/auth/logout.dart';
part 'parts/auth/magic_link.dart';
part 'parts/auth/oauth.dart';
part 'parts/auth/otp.dart';
part 'parts/auth/password.dart';
part 'parts/auth/password_reset_requirement.dart';
part 'parts/auth/reset_password.dart';
part 'parts/auth/session_handoff.dart';
part 'parts/auth/verify_email.dart';
part 'parts/batch.dart';
part 'parts/cleanup_photos.dart';
part 'parts/clear_logs.dart';
part 'parts/count.dart';
part 'parts/create.dart';
part 'parts/custom.dart';
part 'parts/dashboard_metrics.dart';
part 'parts/run_cron_job.dart';
part 'parts/run_webhook.dart';
part 'parts/list_cron_jobs.dart';
part 'parts/delete.dart';
part 'parts/effects.dart';
part 'parts/expand.dart';
part 'parts/list.dart';
part 'parts/photo.dart';
part 'parts/purge.dart';
part 'parts/push.dart';
part 'parts/read.dart';
part 'parts/reclaim_log_space.dart';
part 'parts/resolve_photos.dart';
part 'parts/storage_metrics.dart';
part 'parts/stream_list.dart';
part 'parts/stream_one.dart';
part 'parts/update.dart';

typedef _CrudResult = Map<String, Object?>;
typedef _CrudListResult = List<Map<String, Object?>>;
typedef _CrudPaginatedResult = Paginated<_CrudResult>;

const _prefix = '[ZONAI_DB]';

/// The `_log` table's SQLite name.
///
/// Always used unqualified in statements: it lives in the attached
/// [kLogDbSchema] database, and an unqualified name resolves there because
/// `main` no longer has a table by that name (see `_ensureDisposableTables`).
final _logTableName = logs.$.name;

/// Internal tables that live in a database file of their own, and the schema
/// each is attached under.
///
/// "Disposable" is the property that earns the split, and it is a real one
/// rather than a tidiness argument: high churn, bounded retention, and
/// nothing worth reconstructing after a crash. That combination is what makes
/// `unlink` a legitimate recovery step, keeps `VACUUM`'s exclusive lock off
/// application data, and makes a page cap expressible at all -- a cap bounds
/// a *file*, so on the shared database it would be hit by whichever write
/// arrived first, application inserts included.
///
/// `_auth_challenges` and `_cron_jobs` are the next candidates; see the
/// "table groups" entry in todo.md for the general version, which would let a
/// schema declare this instead of it being listed here.
final _disposableTableSchemas = <String, String>{
  logs.$.name: kLogDbSchema,
  rateLimits.$.name: kRateLimitDbSchema,
};

/// Indexes to recreate in the attached file, keyed by table.
///
/// These exist in the generated migrations too, but those ran against `main`
/// and were dropped along with the table when it moved. `$schema` is
/// substituted with the attached schema name -- an index has to be created in
/// the same database as its table.
final _disposableTableIndexes = <String, List<String>>{
  logs.$.name: [
    'CREATE UNIQUE INDEX IF NOT EXISTS "\$schema"."log_id_unique" '
        'ON "${logs.$.name}" ("id")',
    'CREATE INDEX IF NOT EXISTS "\$schema"."log_level_timestamp_index" '
        'ON "${logs.$.name}" ("level", "timestamp")',
  ],
  rateLimits.$.name: [
    // The rate limiter depends on this one for correctness, not just speed:
    // it retries an insert on constraint violation 19 to resolve the race
    // between two concurrent requests both missing the same bucket row.
    'CREATE UNIQUE INDEX IF NOT EXISTS "\$schema"."rate_limit_bucket_unique" '
        'ON "${rateLimits.$.name}" ("client_ip", "table", "operation")',
  ],
};

class ZonaiDb {
  /// [configResolver] replaces the config worker for tests.
  ///
  /// [_run] overrides `configResolverProvider` on every call, so a scope-level
  /// override outside it is ignored — which meant that until this existed,
  /// exercising anything that reads `AppConfig` required compiling a config
  /// worker. That is the same missing seam `PushCourier` exists to avoid on
  /// the transport side.
  ///
  /// [environment] replaces the process environment the S3 photo storage key
  /// pair is read from, for the same reason.
  ZonaiDb({
    @visibleForTesting ConfigResolver? configResolver,
    @visibleForTesting Map<String, String>? environment,
  }) : _fixedConfigResolver = configResolver,
       _environment = environment,
       _extensions = MailmanPool(ExtensionsMailman.new),
       _rules = MailmanPool(RulesMailman.new),
       _operations = MailmanPool(OperationsMailman.new),
       _config = ConfigMailman(),
       _jwt = JwtGenerator(),
       _hashPassword = HashPassword();

  Raindrop? db;

  /// Serializes concurrent [open] calls. resqlite segfaults if the same file
  /// is opened twice in parallel.
  Future<Raindrop>? _opening;

  // Pooled: every list/get/create/update/delete round-trips through rules
  // (access checks) and often operations (SQL building) and extensions
  // (hooks), each normally a single OS subprocess. One process serializes
  // every request behind one stdin/stdout pipe regardless of concurrency;
  // pooling spreads them across a handful of independent processes instead.
  // Not done for [ConfigMailman] (config resolution isn't the hot path
  // here) or the cron worker (a singleton scheduler -- pooling it would run
  // every job N times). See [MailmanPool]'s doc comment.
  final MailmanPool<ExtensionRequest, ExtensionResponse, ExtensionsMailman>
  _extensions;
  final MailmanPool<RuleRequest, RuleResponse, RulesMailman> _rules;
  final MailmanPool<OperationRequest, OperationResponse, OperationsMailman>
  _operations;
  final ConfigMailman _config;

  /// Set only by tests; see the constructor.
  final ConfigResolver? _fixedConfigResolver;

  /// Set only by tests; see the constructor.
  final Map<String, String>? _environment;

  /// The bucket backend for [_bucketConfig], kept so its pooled connections
  /// are reused across requests.
  BucketPhotoStorage? _bucket;
  S3PhotoStorage? _bucketConfig;
  final JwtGenerator _jwt;
  final HashPassword _hashPassword;

  /// Host-side caches so repeated list/get calls avoid Mailman IPC after the
  /// first resolve. Cleared implicitly when this [ZonaiDb] is disposed (new
  /// process / worker recompile restarts the server).
  /// Table-rule verdicts with the time each was decided, so
  /// [UtilsX._cachedTableRules] can expire one instead of serving it forever.
  final Map<String, ({TableRulesResponse response, DateTime at})>
  _tableAccessCache = {};
  final Map<String, bool> _skipRowChecks = {};
  final Map<String, PerformOperationResponse> _operationCache = {};
  final Map<
    String,
    ({
      List<String> secretColumns,
      List<String> readableSecretColumns,
      List<String> photoColumns,
    })
  >
  _sanitizeMetaCache = {};
  final Map<String, String?> _columnNameCache = {};

  /// Schema-derived admin powers per auth table, consulted by `_validateJwt`
  /// on every authenticated request. Safe to cache for the process lifetime:
  /// `AsAdmin` is declared in source, so changing it means a recompile and a
  /// restart.
  final Map<String, ({bool isAdmin, bool canEdit})> _adminStatusCache = {};

  /// When each API token's `last_used_at` was last written, so a hot token
  /// costs one write every [ApiTokenX.lastUsedThrottle] rather than one per
  /// request. In memory only: a restart just means the first request after it
  /// writes, which is the correct behaviour anyway.
  final Map<String, DateTime> _apiTokenLastUsed = {};

  /// When a code, link or reset was last asked for an address that has no
  /// account, keyed by type, table and address. Nothing is sent to such an
  /// address, so there is no challenge row to hold the one-minute resend
  /// cooldown. Without this, a second request inside the minute answered `200`
  /// for an unknown address and `429` for a real one. In memory only: a
  /// restart reopens at most one minute. `_holdSendWithoutAccount` drops
  /// entries once their minute is up.
  final Map<String, DateTime> _sendsWithoutAccount = {};

  /// Lazily detected: when the project has no extension Dart files (and no
  /// internal extensions), create/update/delete skip the extensions worker
  /// entirely.
  bool? _hasProjectExtensions;

  /// The most recently started push drain, or null if none has run.
  ///
  /// Each new drain awaits this one before starting, so passes serialize and
  /// every caller gets a pass that began after their call. See
  /// `_PushX._drainPushJobs`.
  Future<_DrainPushResult>? _pushDrain;

  /// Serializes mutating work so concurrent creates don't pile into
  /// SQLite's 5s busy_timeout. Admission to the chain is a separate step --
  /// [_writeAdmission], taken through [_admitWrite] before a write's
  /// expensive pre-work -- so a refusal costs nothing, and a caller past the
  /// cap waits briefly for a slot before it is refused with 503.
  Future<void>? _writeChain;
  static const _maxQueuedWrites = 64;

  /// How long a write waits for a slot once all [_maxQueuedWrites] are held.
  ///
  /// Sized from the chain, not from the client. A full chain of 64 creates
  /// drains in ~21ms (0.33ms each, measured AOT on the stress fixture), so
  /// even the last of 64 waiters behind a full house is served in well under
  /// this window under ordinary contention, and the window only expires when
  /// the server genuinely cannot keep up -- the one case a 503 is the right
  /// answer. Kept short because it is also the ceiling on what the wait can
  /// add to an admitted write's tail latency: p99 may rise by up to this and
  /// no more. Without any wait the knee was a step, not a curve -- a refused
  /// closed-loop client fires again at once, and at concurrency 70 the server
  /// spent ~82% of its CPU issuing 503s (2997 ok/s at c=64 -> 545 at c=70).
  static const _writeAdmissionWait = Duration(milliseconds: 250);

  /// The waiter bound is the queue depth again: a flood holds 64 slots and 64
  /// waiters and is refused immediately -- and cheaply -- past that, so the
  /// wait cannot grow memory.
  late final WriteAdmission _writeAdmission = WriteAdmission(
    maxAdmitted: _maxQueuedWrites,
    maxWaiters: _maxQueuedWrites,
    waitWindow: _writeAdmissionWait,
    onRefused: () => const WriteBackpressureException(),
  );

  /// How many table-rule verdicts are cached, so a test can see expired ones
  /// leave.
  @visibleForTesting
  int get debugTableAccessCacheSize => _tableAccessCache.length;

  /// The write gate, reachable from a test so it can be filled without a
  /// database: proving that a refused write never reached the hasher needs
  /// every slot held, and there is deliberately no other way to hold one.
  @visibleForTesting
  WriteAdmission get writeAdmission => _writeAdmission;

  /// Caps concurrent read-path work (read/list/count). Reads aren't
  /// serialized like writes -- this just bounds how many can be in flight
  /// at once so a large enough burst fails fast with 503 instead of queueing
  /// unboundedly behind the rules-worker's single pipe (see the MailmanPool
  /// comment above). Set well above documented/benchmarked concurrency
  /// (stress/README.md's sweeps go up to 100) so normal load never trips it.
  static const _maxQueuedReads = 256;
  final ConcurrencyGate _readGate = ConcurrencyGate(
    maxConcurrent: _maxQueuedReads,
    onSaturated: () => const ReadBackpressureException(),
  );

  /// Keyed by `JwksIdpConfig.jwksUrl` so multiple configs against the
  /// same endpoint share a key cache and HTTP client. Constructed
  /// lazily by [_jwksVerifierFor]; disposed in [dispose].
  final Map<String, JwksIdpVerifier> _jwksVerifiers = {};

  /// Shared across every Apple token exchange this [ZonaiDb] performs, so
  /// the signed client-secret JWT is cached (per team/key/client) instead
  /// of freshly ES256-signed on every request -- see
  /// [AppleClientSecretSigner]'s own caching doc.
  final AppleClientSecretSigner _appleClientSecretSigner =
      AppleClientSecretSigner();

  /// GitHub's private-primary-email fallback, held as a field for the same
  /// reason [_appleClientSecretSigner] is: it is the seam a test substitutes
  /// at.
  ///
  /// It used to be constructed inline at the one call site, which made the
  /// fallback branch unreachable from any test — the class takes an
  /// `http.Client` precisely so it can be faked, and the caller passed none.
  /// The branch is not defensive code: `GET /user` really does return
  /// `email: null` whenever the account's primary address is private, which
  /// is GitHub's own default.
  ///
  /// Deliberately NOT reachable from a stub provider. The gate on the branch
  /// is `provider is BuiltInOAuthProvider && kind == github`, and
  /// `OAuthProvider.github()` hardcodes its endpoints so a developer cannot
  /// misconfigure them — widening that factory to serve a test would invert
  /// the guarantee it exists for. In-process substitution is the seam;
  /// `github_email_resolver_live_test.dart` covers what a fake cannot, which
  /// is whether our idea of GitHub's response is right.
  @visibleForTesting
  GitHubEmailResolver githubEmailResolver = GitHubEmailResolver();

  /// The provider `userInfo` call, held here for the same reason and fixed in
  /// the same change: it was `OAuthUserInfoClient()` constructed inline inside
  /// `_identityFromTokens`, which is the step immediately before the GitHub
  /// fallback. Leaving it inline would have made the fallback substitutable
  /// but still unreachable, since nothing could produce the `email: null`
  /// response that triggers it without calling api.github.com for real.
  @visibleForTesting
  OAuthUserInfoClient oauthUserInfoClient = OAuthUserInfoClient();

  /// `_identityFromTokens`, reachable from a test.
  ///
  /// The GitHub fallback lives inside that method, and every public route to
  /// it goes through a real token exchange against the provider's own
  /// hardcoded endpoints — so without this the branch could only be exercised
  /// by talking to github.com, or by widening `OAuthProvider.github()` to
  /// accept endpoint overrides, which would undo the reason built-in
  /// factories exist.
  ///
  /// Not a general-purpose API: it skips the challenge/state handling every
  /// real caller does first, which is exactly why it is only for tests.
  @visibleForTesting
  Future<oauth_claims.OAuthIdentity> resolveIdentityFromTokens({
    required OAuthProvider provider,
    String? idToken,
    String? accessToken,
    String? expectedNonce,
  }) async {
    return await _identityFromTokens(
      provider: provider,
      idToken: idToken,
      accessToken: accessToken,
      expectedNonce: expectedNonce,
    );
  }

  File? __dbFile;
  File? __logDbFile;
  File? __rateLimitDbFile;

  /// Closes the underlying [ResqliteDelegate] and clears the open [db].
  Future<void> close() async {
    final db = this.db;
    this.db = null;
    _opening = null;
    if (db?.delegate case ResqliteDelegate delegate) {
      await delegate.close();
    }
  }

  Future<void> dispose() async {
    await close();
    __dbFile = null;
    __logDbFile = null;
    __rateLimitDbFile = null;
    _extensions.dispose();
    _rules.dispose();
    _operations.dispose();
    _config.dispose();
    _tableAccessCache.clear();
    _skipRowChecks.clear();
    _operationCache.clear();
    _sanitizeMetaCache.clear();
    _columnNameCache.clear();
    _adminStatusCache.clear();
    _apiTokenLastUsed.clear();
    _sendsWithoutAccount.clear();
    _hasProjectExtensions = null;
    for (final verifier in _jwksVerifiers.values) {
      verifier.dispose();
    }
    _jwksVerifiers.clear();
  }

  Future<AppConfig> getConfig() async {
    return _run(() => configResolver.resolve());
  }

  Future<_AuthResult?> authenticate(String table, AuthPayload payload) async {
    return await _run(() => _authenticate(table, payload));
  }

  Future<_AuthResult?> refreshToken(String jwt) async {
    return await _run(() => _refreshToken(jwt));
  }

  /// Creates an anonymous account in [table] (which must mix in
  /// `AnonymousAuth`). The returned `credential` is shown once: it is the
  /// only way back into the account after the session expires.
  Future<({Map<String, Object?> user, String jwt, String credential})>
  signInAnonymously(
    String table, {
    Map<String, Object?>? object,
    String? jwt,
  }) async {
    return await _runWrite(
      () => _signInAnonymously(table, object: object, jwt: jwt),
    );
  }

  /// Trades an anonymous account's device credential for a fresh session.
  /// On the single-writer queue, like [confirmUpgrade]'s write: a resume
  /// must not read an account as still anonymous while an upgrade of it
  /// commits, or it would mint a session the upgrade meant to retire.
  Future<_AuthResult> resumeAnonymous(String credential) async {
    return await _runWrite(() => _resumeAnonymous(credential));
  }

  /// Sends a code to [email] for the anonymous session [jwt] to adopt.
  Future<void> requestUpgrade({
    required String? jwt,
    required String email,
  }) async {
    return await _run(() => _requestUpgrade(jwt: jwt, email: email));
  }

  /// Proves [code] and writes [email] onto the anonymous account behind
  /// [jwt], keeping its id. Only the "is this address taken" check and the
  /// write hold the single-writer queue; the code check, the app's hook and
  /// password hashing run before it, so a burst of bad confirms cannot stall
  /// every other write.
  Future<_AuthResult> confirmUpgrade({
    required String? jwt,
    required String email,
    required String code,
    String? password,
  }) async {
    final upgrade = await _run(
      () => _prepareUpgrade(
        jwt: jwt,
        email: email,
        code: code,
        password: password,
      ),
    );
    await _runWrite(() => _commitUpgrade(upgrade));
    return await _run(() => _upgradedSession(upgrade));
  }

  Future<void> sendResetPassword(
    String table,
    ResetPasswordAuthPayload payload,
  ) async {
    return await _run(() => _sendResetPassword(table, payload));
  }

  Future<void> sendAdminResetPassword(ResetPasswordAuthPayload payload) async {
    return await _run(() async {
      final table = await _adminCollectionFor(.password);
      await _sendResetPassword(table, payload);
    });
  }

  Future<void> sendVerifyEmail(
    String table, {
    required String email,
    Map<String, dynamic>? variables,
    Jwt? jwt,
  }) async {
    return await _run(
      () =>
          _sendVerifyEmail(table, email: email, variables: variables, jwt: jwt),
    );
  }

  Future<void> sendOtp(
    String table,
    SendOtpAuthPayload payload, {
    Jwt? jwt,
  }) async {
    return await _run(() => _sendOtp(table, payload, callerJwt: jwt));
  }

  Future<void> sendVerifyEmailAuthenticated(
    String jwtToken,
    SendVerifyEmailAuthPayload? payload,
  ) async {
    return await _run(() async {
      final jwt = await _extractJwt(JwtPayload(jwt: jwtToken));
      if (jwt == null) {
        throw StateError('Authentication is required to send verify email');
      }

      final table = switch (jwt.admin.isAdmin) {
        true when payload != null => payload.table,
        _ => jwt.table,
      };

      final targetEmail = switch (jwt.admin.isAdmin) {
        true when payload != null => payload.email,
        _ => await _emailFromJwt(table: table, jwt: jwt),
      };
      if (targetEmail == null) {
        throw StateError('Could not determine email address');
      }

      await _sendVerifyEmail(table, email: targetEmail, jwt: jwt);
    });
  }

  Future<_AuthResult?> confirmAuth(VerifyAuthPayload payload) async {
    return await _run(() async {
      switch (payload) {
        case final VerifyOtpAuthPayload payload:
          return await _verifyOtp(payload);
        case VerifyMagicLinkAuthPayload():
          return await _verifyMagicLink(payload);
        case ConfirmResetPasswordAuthPayload():
          await _confirmResetPassword(payload);
          return null;
        case VerifyEmailAuthPayload():
          await _verifyEmail(payload);
          return null;
        case CompleteOAuthAuthPayload():
          throw ArgumentError(
            'Call completeOAuth instead of confirmAuth to complete an OAuth flow',
          );
      }
    });
  }

  Future<_AuthResult?> authenticateAdmin(AuthPayload payload) async {
    return await _run(() => _authenticateAdmin(payload));
  }

  Future<String> adminPasswordTable() async {
    return await _run(() => _adminCollectionFor(.password));
  }

  /// The `AsAdmin` collection configured for `AuthType.oauth`, resolved the
  /// same way [adminPasswordTable] resolves the password one.
  ///
  /// The dashboard sign-in screen needs this to tell an admin-table provider
  /// apart from an app-table one: `ZonaiDb.oauthProviders` answers for
  /// *every* `OAuth`-enabled table, and only the admin table's providers can
  /// begin an admin sign-in.
  Future<String> adminOAuthTable() async {
    return await _run(() => _adminCollectionFor(.oauth));
  }

  /// The configured `AsAdmin` table and the auth types it actually
  /// supports -- unlike [adminPasswordTable]/[adminOAuthTable], this
  /// doesn't assume a particular sign-in method is configured. `admin add`
  /// (and its siblings that don't care about sign-in method) use this to
  /// decide what an admin account creation needs, e.g. whether a password
  /// is required.
  Future<(String table, List<AuthType> authTypes)> adminTable() async {
    return await _run(_adminTable);
  }

  Future<Map<String, Object?>> createAdmin({
    required String email,
    String? password,
    Map<String, dynamic>? object,
    bool verified = true,
  }) async {
    return await _run(
      () => _createAdmin(
        email: email,
        password: password,
        object: object,
        verified: verified,
      ),
    );
  }

  /// Mints an API token and returns the plaintext **once**.
  ///
  /// The credential is an opaque `zonai_pat_...` string; the row keeps only
  /// its SHA-256, so [MintedApiToken.secret] cannot be recovered from
  /// anywhere afterwards. Show it or lose it.
  ///
  /// [createdBy] is an admin user id, or `__cli__` for `zonai db token
  /// create` -- which needs no session, no password and no signing secret,
  /// only write access to the database file. That is the same trust boundary
  /// `zonai db admin add` already assumes, and it is what makes an API token
  /// obtainable without sign-in credentials at all.
  ///
  /// [expiresAt] of null means **never**. The pairing that makes that safe is
  /// [revokeApiToken]: resolution reads the row on every request, so a
  /// withdrawal lands on the next one.
  Future<MintedApiToken> createApiToken({
    required String name,
    required ApiTokenScope scope,
    required String createdBy,
    Map<String, dynamic> claims = const {},
    String? boundTable,
    String? boundUserId,
    DateTime? expiresAt,
  }) async {
    return await _run(
      () => _createApiToken(
        name: name,
        scope: scope,
        createdBy: createdBy,
        claims: claims,
        boundTable: boundTable,
        boundUserId: boundUserId,
        expiresAt: expiresAt,
      ),
    );
  }

  /// Every live token, newest first. Never the hash -- it is not on
  /// [ApiTokenEntry] in any readable form and could not be returned if it
  /// were asked for.
  Future<List<ApiTokenEntry>> listApiTokens({
    bool includeRevoked = false,
  }) async {
    return await _run(() => _listApiTokens(includeRevoked: includeRevoked));
  }

  /// Stops [id] working, on the next request, keeping the row as a record of
  /// what once had access. [id] may be a unique prefix.
  Future<ApiTokenEntry> revokeApiToken({required String id}) async {
    return await _run(() => _revokeApiToken(id: id));
  }

  /// [revokeApiToken] without the record: the row goes. [id] may be a unique
  /// prefix.
  Future<void> deleteApiToken({required String id}) async {
    return await _run(() => _deleteApiToken(id: id));
  }

  /// Requires [email]'s account in [table] to choose a new password before a
  /// password sign-in will mint a session for it, and revokes every session
  /// it currently holds (design §4.1).
  ///
  /// [byUserId] is the admin who set it, or `'cli'` from the server box.
  /// Throws when the account does not exist, or when [table] has no password
  /// column -- a requirement there would gate a sign-in path that does not
  /// exist.
  Future<void> requirePasswordReset({
    required String table,
    required String email,
    required PasswordResetReason reason,
    String? byUserId,
  }) async {
    return await _run(
      () => _requirePasswordReset(
        table: table,
        email: email,
        reason: reason,
        byUserId: byUserId,
      ),
    );
  }

  /// The requirement standing against one account, or null when it owes
  /// nothing. Read by the sign-in gate, and by the dashboard so an operator
  /// can see a requirement before deciding whether to clear it.
  Future<PasswordResetRequirement?> passwordResetRequirement({
    required String table,
    required String userId,
  }) async {
    return await _run(
      () => _passwordResetRequirement(table: table, userId: userId),
    );
  }

  /// The requirement standing against one account, addressed by email.
  ///
  /// The by-email twin of [passwordResetRequirement]. An operator surface has
  /// an address, not an account id -- the dashboard's row panel reads this to
  /// show a standing requirement before deciding whether to clear it. Throws
  /// on an unknown address, like [requirePasswordReset] and
  /// [clearPasswordResetRequirement] and for the same reason.
  Future<PasswordResetRequirement?> passwordResetRequirementForEmail({
    required String table,
    required String email,
  }) async {
    return await _run(
      () => _passwordResetRequirementForEmail(table: table, email: email),
    );
  }

  /// Lifts a requirement the account has not satisfied (design §4.2) -- the
  /// escape hatch for one set on the wrong address. Returns whether a row was
  /// actually removed.
  Future<bool> clearPasswordResetRequirement({
    required String table,
    required String email,
  }) async {
    return await _run(
      () => _clearPasswordResetRequirement(table: table, email: email),
    );
  }

  Future<Map<String, Object?>> resetAdminPassword({
    required String email,
    required String newPassword,
  }) async {
    return await _run(
      () => _resetAdminPassword(email: email, newPassword: newPassword),
    );
  }

  /// [actingAdmin] is the signed-in caller for a dashboard-driven removal --
  /// omit it for the trusted CLI path (`zonai db admin remove`), which has
  /// no caller to check for self-removal against. Always revokes the
  /// removed admin's sessions (design §3.4) and always refuses to remove the
  /// table's last admin, regardless of caller (design §4 item 6).
  Future<Map<String, Object?>> removeAdmin({
    required String email,
    Jwt? actingAdmin,
  }) async {
    return await _run(
      () => _removeAdmin(email: email, actingAdmin: actingAdmin),
    );
  }

  Future<List<Map<String, Object?>>> listAdmins() async {
    return await _run(() => _listAdmins());
  }

  /// Design §3.1: refuses when [jwt] isn't admin on the resolved `AsAdmin`
  /// table, when an admin already exists for [email], and resends (rather
  /// than duplicates) a still-live invite.
  Future<Map<String, Object?>> inviteAdmin({
    required String email,
    required String jwt,
  }) async {
    return await _run(() => _inviteAdmin(email: email, jwt: jwt));
  }

  /// The same invite as [inviteAdmin], issued from `zonai db admin invite`
  /// where there is no session to check and none is wanted — see
  /// [_inviteAdminFromCli] for why that is a separate entry point and not a
  /// nullable `jwt`.
  ///
  /// The pairing worth knowing: `admin add` creates an admin outright and is
  /// how the first one exists at all; this creates nothing until the invitee
  /// proves the address, so it is the one to reach for when the address
  /// belongs to someone else.
  Future<Map<String, Object?>> inviteAdminFromCli({
    required String email,
  }) async {
    return await _run(() => _inviteAdminFromCli(email: email));
  }

  /// Design §3.4: sets `canConsume = false` on the live invite for [email],
  /// if any -- the link stops working.
  Future<void> revokeAdminInvite({
    required String email,
    required String jwt,
  }) async {
    return await _run(() => _revokeAdminInvite(email: email, jwt: jwt));
  }

  /// Pending invites for the resolved `AsAdmin` table: unconsumed and
  /// unexpired, never the secret hash.
  Future<List<Map<String, Object?>>> listAdminInvites({
    required String jwt,
  }) async {
    return await _run(() => _listAdminInvites(jwt: jwt));
  }

  /// [listAdminInvites] from `zonai db admin invites`, with no session to
  /// check — see [inviteAdminFromCli].
  Future<List<Map<String, Object?>>> listAdminInvitesFromCli() async {
    return await _run(_listAdminInvitesFromCli);
  }

  /// [revokeAdminInvite] from `zonai db admin revoke-invite`, with no
  /// session to check — see [inviteAdminFromCli].
  Future<void> revokeAdminInviteFromCli({required String email}) async {
    return await _run(() => _revokeAdminInviteFromCli(email: email));
  }

  /// Describes the invite [token] names **without consuming it**, or null
  /// when it names none that can still be used (design §7).
  ///
  /// The liveness probe the acceptance screen asks before it offers anything:
  /// [startAdminInviteOAuth] is the only other thing that can judge a token,
  /// and by the time it answers the browser has already left the dashboard.
  ///
  /// Unauthenticated on purpose — the invitee has no session, and the token
  /// is the authorization.
  ///
  /// Null covers expired, revoked, spent, forged and truncated alike, and
  /// telling them apart is not an omission to be fixed later: a probe that
  /// distinguished "expired" from "no such invite" would answer, for any
  /// address someone cared to try, whether that address has an invite
  /// pending. See [_describeAdminInvite].
  Future<AdminInviteDescription?> describeAdminInvite({
    required String token,
  }) async {
    return await _run(() => _describeAdminInvite(token: token));
  }

  /// Design §3.3: accepts the invite [token] names directly — creating the
  /// admin row, consuming the invite and returning a session — for admin
  /// tables that sign in with a password, an OTP or a magic link.
  ///
  /// [password] is required exactly when the invite's table declares
  /// `PasswordAuth`, and refused otherwise; [describeAdminInvite] is how the
  /// acceptance screen knows which before asking.
  ///
  /// Not a second way onto an OAuth-only table. Possession of the token
  /// proves control of the invited mailbox and nothing more, where
  /// [startAdminInviteOAuth]'s path additionally has a provider vouch that
  /// the identity signing in owns that address — so this refuses a table
  /// that declares OAuth alone rather than offering it a weaker door.
  Future<_AuthResult> acceptAdminInvite({
    required String token,
    String? password,
    Map<String, dynamic>? object,
  }) async {
    return await _run(
      () =>
          _acceptAdminInvite(token: token, password: password, object: object),
    );
  }

  /// Design §3.2 step 3: [startAdminOAuth]'s invite-bound counterpart --
  /// mints the same `oauthState` challenge but carries [inviteToken] in its
  /// metadata, so [completeOAuth] knows to attempt invite-bound provisioning
  /// (the one path an `isAdmin` callback is allowed to provision) instead of
  /// refusing outright.
  Future<String> startAdminInviteOAuth({
    required String inviteToken,
    required StartOAuthAuthPayload payload,
  }) async {
    return await _run(
      () => _startAdminInviteOAuth(inviteToken: inviteToken, payload: payload),
    );
  }

  /// Deletes log rows, optionally only those recorded before [before].
  /// Returns the number of rows removed.
  Future<int> clearLogs({DateTime? before}) async {
    return await _runWrite(() => _clearLogs(before: before));
  }

  /// Bulk-deletes rows from one of the framework's own tables, returning how
  /// many were removed. Serialized with other writes like any mutation.
  ///
  /// See [_purge] for why this may skip per-row rules, and which tables it
  /// refuses.
  Future<int> purge({
    required String table,
    required Where where,
    required Jwt? jwt,
  }) async {
    return await _runWrite(() => _purge(table: table, where: where, jwt: jwt));
  }

  /// Rewrites a database file so space freed by deletes is returned to the
  /// operating system. Serialized against other writes: the rewrite takes an
  /// exclusive lock for its duration, so letting it interleave would just
  /// push concurrent writers into SQLite's busy timeout.
  ///
  /// [schema] picks the file — `null` for the application database,
  /// [kLogDbSchema] for the log database. See [_vacuum].
  Future<void> vacuum({String? schema}) async {
    return await _runWrite(() => _vacuum(schema: schema));
  }

  /// Rewrites [schema]'s database file if enough of it is dead space and the
  /// volume has room, reporting what it did either way. See [_reclaimSpace].
  ///
  /// [schema] is `main` for the application database, [kLogDbSchema] for the
  /// log database, or [kRateLimitDbSchema] for the rate-limit database;
  /// anything else throws rather than quietly rewriting the wrong file.
  ///
  /// [minReclaimableBytes] is the floor below which the rewrite is not worth
  /// doing, and it is the caller's to choose — see [kCronReclaimFloorBytes]
  /// for why an unattended cron and a human pressing a button do not want the
  /// same number.
  ///
  /// Serialized like any other write: the rewrite takes an exclusive lock for
  /// its duration, so letting it interleave would only push concurrent
  /// writers into SQLite's busy timeout.
  ///
  /// Introduced in 0.9.0. `reclaimLogSpace` predates it and stays.
  Future<SpaceReclamation> reclaimSpace({
    required String schema,
    required int minReclaimableBytes,
  }) async {
    // Resolved before entering the write queue, and deliberately so. Inside
    // `_runWrite` every failure is rewrapped as a StateError reading "Failed
    // to run database operation" -- true of a full disk, wrong for a caller
    // who named a database that does not exist. The target arrives from a
    // request payload, so the caller surfacing this has to tell a bad
    // argument from a broken database, and only one of those is its fault.
    _schemaFile(schema);

    return await _runWrite(
      () => _reclaimSpace(
        schema: schema,
        minReclaimableBytes: minReclaimableBytes,
      ),
    );
  }

  /// Rewrites the log database if enough of it is dead space and the volume
  /// has room, reporting what it did either way.
  ///
  /// The log-only form of [reclaimSpace], kept as a thin delegation rather
  /// than replaced. It is what `CronMailman` answers `ReclaimLogSpaceRequest`
  /// with, and that message deliberately stays on the wire: `zonai_schema`
  /// and the CLI release on independent cadences, so `CleanupLogsCron`
  /// swallows an unrecognised-path error to let a newer schema run against an
  /// older binary. Renaming this would break that in the direction the
  /// swallow cannot cover.
  ///
  /// Passing [kCronReclaimFloorBytes] here is what keeps the cron's behaviour
  /// byte-for-byte what it was before the floor became a parameter.
  Future<LogSpaceReclamation> reclaimLogSpace() async {
    final result = await reclaimSpace(
      schema: kLogDbSchema,
      minReclaimableBytes: kCronReclaimFloorBytes,
    );
    return (
      reclaimableBytes: result.reclaimableBytes,
      reclaimedBytes: result.reclaimedBytes,
      vacuumed: result.vacuumed,
      skipped: result.skipped,
    );
  }

  /// Where photo bytes are kept, as `PhotosConfig.storage` selects: files
  /// under [Settings.imagesPath] by default, or an S3-compatible bucket.
  Future<PhotoStorage> resolvePhotoStorage() => _run(_photoStorage);

  Future<PhotoStorage> _photoStorage() async {
    final config = await configResolver.resolve();
    return switch (config.photos.storage) {
      LocalPhotoStorage() => DiskPhotoStorage(
        fs: fs,
        root: settings.imagesPath,
      ),
      final S3PhotoStorage storage => _bucketFor(storage),
    };
  }

  BucketPhotoStorage _bucketFor(S3PhotoStorage config) {
    if (_bucket case final bucket? when _bucketConfig == config) return bucket;

    // The config worker already refused to start without the key pair (see
    // `AppConfig.validate`), so a missing one here is a server started some
    // other way; fail with the same message rather than send unsigned requests.
    final environment = _environment ?? Platform.environment;
    final errors = config.errors(environment: environment);
    if (errors.isNotEmpty) throw StateError(errors.join('\n'));

    _bucketConfig = config;
    return _bucket = BucketPhotoStorage(
      endpoint: Uri.parse(config.endpoint.trim()),
      bucket: config.bucket,
      region: config.region,
      credentials: S3Credentials(
        accessKeyId: environment[S3PhotoStorage.accessKeyIdVariable]!.trim(),
        secretAccessKey: environment[S3PhotoStorage.secretAccessKeyVariable]!
            .trim(),
      ),
    );
  }

  /// The bytes of photo [id], read through the same rules as [viewPhoto].
  Future<List<int>> readPhoto(String id, {required String? token}) async {
    final view = await viewPhoto(id, token: token);
    return [for (final chunk in await view.openRead().toList()) ...chunk];
  }

  /// The photo [id] with the caching details `GET /img/:id` sends with it.
  Future<PhotoView> viewPhoto(String id, {required String? token}) {
    return _run(() => _getPhoto(id, token: token));
  }

  Future<Map<String, Object?>> createPhoto({
    required String? token,
    required PhotoCreateMeta meta,
    required String? contentType,
    required Stream<List<int>> image,
  }) async {
    return await _run(
      () => _createPhoto(
        token: token,
        meta: meta,
        contentType: contentType,
        image: image,
      ),
    );
  }

  Future<void> updatePhoto({
    required String? token,
    required String id,
    required Stream<List<int>> image,
  }) async {
    return await _run(() => _updatePhoto(token: token, id: id, image: image));
  }

  Future<void> deletePhoto({required String? token, required String id}) async {
    return await _run(() => _deletePhoto(token: token, id: id));
  }

  Future<int> cleanupUnreferencedPhotos() async {
    return await _run(_cleanupUnreferencedPhotos);
  }

  /// Records a push fan-out, returning its id — or null when the project has
  /// no `AppConfig.push`.
  ///
  /// [caller] is what authorizes this, not [jwt]: see [PushCaller]. Adding a
  /// call site to this method is a decision `push_entry_point_test.dart` will
  /// make you take deliberately.
  Future<PushJobId?> enqueuePush({
    required PushMessage message,
    required String table,
    required String column,
    required Where? where,
    required Jwt? jwt,
    required PushCaller caller,
    String? platformColumn,
  }) async {
    return await _run(
      () => _enqueuePush(
        message: message,
        table: table,
        column: column,
        where: where,
        jwt: jwt,
        caller: caller,
        platformColumn: platformColumn,
      ),
    );
  }

  Future<_DrainPushResult> drainPushJobs() async {
    return await _run(_drainPushJobs);
  }

  /// Sends one notification to one token, synchronously, and reports what the
  /// provider said about that recipient.
  ///
  /// The dashboard's test-send verb. Uses the same courier and config the
  /// fan-out uses and writes nothing — no job row, no prune, no
  /// `onPushRejected`. See [_sendTestPush] for why this is not an
  /// [enqueuePush] with a narrow `where`.
  Future<PushTestSendResult> sendTestPush({
    required PushMessage message,
    required String table,
    required String column,
    required String token,
    required DevicePlatform? platform,
    required Jwt? jwt,
  }) async {
    return await _run(
      () => _sendTestPush(
        message: message,
        table: table,
        column: column,
        token: token,
        platform: platform,
        jwt: jwt,
      ),
    );
  }

  Future<DashboardMetrics> dashboardMetrics({
    required Jwt jwt,
    int? since,
    bool excludeAdmin = false,
  }) async {
    return await _run(
      () =>
          _dashboardMetrics(jwt: jwt, since: since, excludeAdmin: excludeAdmin),
    );
  }

  /// How much space zonai is using, and how much is left.
  ///
  /// Not folded into [dashboardMetrics]: this shells out to `df`, walks the
  /// photos directory and makes two pragma round trips per database file, and
  /// the dashboard polls its metrics on a timer.
  Future<StorageMetrics> storageMetrics({required Jwt jwt}) async {
    return await _run(() => _storageMetrics(jwt: jwt));
  }

  /// Runs the cron called [name] now and answers what it wrote. An admin may
  /// run any cron; an API token only one its scope names
  /// (`ApiTokenScope.crons`).
  Future<CronRunResult> runCronJob({
    required Jwt jwt,
    required String name,
  }) async {
    return await _run(() => _runCronJob(jwt: jwt, name: name));
  }

  /// Runs the app's webhook called [name] on one `POST /hooks/:name`
  /// delivery. [HandleWebhookResponse.found] is false when there is none.
  Future<HandleWebhookResponse> runWebhook({
    required String name,
    required Uint8List body,
    required Map<String, String> headers,
    required String ip,
  }) async {
    return await _run(
      () => _runWebhook(name: name, body: body, headers: headers, ip: ip),
    );
  }

  Future<List<String>> listCronJobs({required Jwt jwt}) async {
    return await _run(() => _listCronJobs(jwt: jwt));
  }

  Future<void> sendEmail(Email email) async {
    await _run(() => courier.send(email));
  }

  Future<List<AuthType>> adminSupportedAuthTypes() async {
    return await _run(_adminSupportedAuthTypes);
  }

  /// Every `(table, OAuthProviderPublic)` pair across every `OAuth`-enabled
  /// table -- what the dashboard and Dart client list sign-in buttons from.
  Future<List<OAuthProviderPublic>> oauthProviders() async {
    return await _run(_oauthProviders);
  }

  /// §3.1 step 1: mints the `oauthState` challenge and returns the
  /// authorization URL to redirect the user to.
  Future<String> startOAuth(String table, StartOAuthAuthPayload payload) async {
    return await _run(() => _startOAuth(table, payload));
  }

  /// Admin-dashboard counterpart of [startOAuth]: resolves the `AsAdmin`
  /// table configured for `AuthType.oauth` the same way
  /// [sendAdminResetPassword] resolves one for password reset, and flags the
  /// minted challenge so its callback never auto-provisions a new admin.
  Future<String> startAdminOAuth(StartOAuthAuthPayload payload) async {
    return await _run(() async {
      final table = await _adminCollectionFor(.oauth);
      return await _startOAuth(table, payload, isAdmin: true);
    });
  }

  /// Ends a flow the provider rejected and returns the `redirect_to` recorded
  /// at start, or `null` if no consumable challenge matches [state].
  Future<String?> abandonOAuth(String state) async {
    return await _run(() => _abandonOAuth(state));
  }

  /// §3.1 step 2: consumes the challenge, exchanges the code, resolves
  /// identity, and mints the session.
  Future<_OAuthCallbackResult> completeOAuth(
    CompleteOAuthAuthPayload payload,
  ) async {
    return await _run(() => _completeOAuthCallback(payload));
  }

  Future<Map<String, TableSchemaShape>> schemaShapes() async {
    return await _run(() async {
      final response = await _dispatchOperation<AllTableSchemaShapesResponse>(
        GetAllTableSchemaShapesRequest(),
      );
      return response.shapes;
    });
  }

  Future<Map<String, TableCollectionActions>> collectionActions({
    Jwt? jwt,
  }) async {
    return await _run(() async {
      final response = await _dispatchRules<AllTableCollectionActionsResponse>(
        GetAllTableCollectionActionsRequest(jwt: jwt),
      );
      return response?.actions ?? const {};
    });
  }

  /// A one-time code, good for five minutes, that buys another client a
  /// session of its own for the account behind [jwt]. [codeChallenge] is the
  /// PKCE challenge of the secret that client holds.
  Future<_SessionHandoff> createSessionHandoff({
    required String? jwt,
    required String table,
    required String codeChallenge,
    required String codeChallengeMethod,
  }) async {
    return await _run(
      () => _createSessionHandoff(
        jwt: jwt,
        table: table,
        codeChallenge: codeChallenge,
        codeChallengeMethod: codeChallengeMethod,
      ),
    );
  }

  /// Spends a [createSessionHandoff] [code] and mints a new, separate
  /// session for its account, running the sign-in hook.
  Future<_AuthResult> exchangeSessionHandoff({
    required String table,
    required String code,
    required String codeVerifier,
  }) async {
    return await _run(
      () => _exchangeSessionHandoff(
        table: table,
        code: code,
        codeVerifier: codeVerifier,
      ),
    );
  }

  Future<void> logout(String jwt) async {
    return await _run(() => _logout(jwt));
  }

  Future<void> logoutAll(String jwt) async {
    return await _run(() => _logoutAll(jwt));
  }

  Future<_CrudResult> create(String table, CreatePayload payload) async {
    // Admitted FIRST -- before the scope, the bearer-token check and the
    // Argon2 hash -- so a write that is going to be refused is refused before
    // it has cost anything. The slot is reserved, not merely checked, and held
    // through the hash and the chained INSERT: a check-then-hash-then-enqueue
    // would let a hundred requests pass the check and all of them enqueue.
    final slot = await _admitWrite();
    try {
      // Hash Argon2 outside the writer lock so concurrent creates aren't
      // serialized behind password hashing.
      return await _run(() async {
        // `allowApiToken: true` because this IS the `/db` create path -- it
        // resolves the identity a second time, ahead of `_create`, only to
        // decide whether a password may be hashed into the row. Without it an
        // API token was refused here before ever reaching `parts/create.dart`,
        // which does opt in: a `--write` token could read but never create.
        final jwt = await _extractJwt(payload, allowApiToken: true);
        final changed = await _hashPasswordCreate(table, payload.object);
        if (changed) {
          if (jwt == null || !jwt.admin.isAdmin || jwt.admin.canEdit == false) {
            throw PasswordUpdateForbiddenException(table: table);
          }
        }
        return await _chainWrite(() => _create(table, payload));
      });
    } finally {
      slot.release();
    }
  }

  Future<_CrudListResult> createMany(
    String table,
    CreateManyPayload payload,
  ) async {
    // See [create]: the slot comes first and outlives the hashes.
    final slot = await _admitWrite();
    try {
      return await _run(() async {
        // See [create] -- same pre-check, same reason it must accept a token.
        final jwt = await _extractJwt(payload, allowApiToken: true);
        var anyPasswordHashed = false;
        for (final object in payload.objects) {
          if (await _hashPasswordCreate(table, object)) {
            anyPasswordHashed = true;
          }
        }
        if (anyPasswordHashed) {
          if (jwt == null || !jwt.admin.isAdmin || jwt.admin.canEdit == false) {
            throw PasswordUpdateForbiddenException(table: table);
          }
        }
        return await _chainWrite(() => _createMany(table, payload));
      });
    } finally {
      slot.release();
    }
  }

  /// Resolves a bearer credential to the identity behind it.
  ///
  /// [allowApiToken] is **false by default, and that default is the security
  /// boundary.** Every route handler that authorizes with this -- dashboard,
  /// admin, maintenance, cron, email, push -- gets the safe answer without
  /// asking for it, and refuses an API token with
  /// [ApiTokenNotAcceptedHereException]. Only the data paths (`/db`, and its
  /// streams) pass true, and they do it inside `_extract*`, not here.
  /// `/crons` uses [parseCronJwt], which admits only a token scoped to crons.
  ///
  /// Pass true to introspect a credential deliberately -- `zonai db token`
  /// asking "what is this?" -- never to authorize one.
  Future<Jwt?> parseJwt(String? jwt, {bool allowApiToken = false}) async {
    return await _run(
      () => _extractJwt(JwtPayload(jwt: jwt), allowApiToken: allowApiToken),
    );
  }

  /// [parseJwt] for `/crons`: also accepts an API token whose scope names at
  /// least one cron (`ApiTokenScope.crons`), and refuses every other token
  /// with [ApiTokenNotAcceptedHereException], as [parseJwt] does.
  ///
  /// Which crons a token may run is decided by [runCronJob] and
  /// [listCronJobs], not here.
  Future<Jwt?> parseCronJwt(String? jwt) async {
    return await _run(
      () => _extractJwt(JwtPayload(jwt: jwt), allowCronToken: true),
    );
  }

  /// Signature and claims, without the revocation lookup -- read-only UI
  /// display only, never data access.
  ///
  /// An API token has no cheaper form: its claims, its scope and its validity
  /// are one row, so this resolves it in full, exactly as [parseJwt] would.
  /// It is not an authorization decision either way -- the only caller is the
  /// tracing component, which wants an id to label a log line with.
  Future<Jwt?> parseJwtClaimsOnly(String? jwt) async {
    return await _run(() => _extractJwtClaimsOnly(jwt));
  }

  /// Runs every write in [payload] or none of them -- see [BatchBody] for
  /// what each step checks and when its hooks run.
  ///
  /// Throws [InvalidBodyException] for a batch over [BatchBody.maxOperations]
  /// steps, or one that deletes from `_photos`. Otherwise fails with the
  /// failing step's own exception, exactly as its single write would.
  Future<List<BatchResult>> batch(BatchPayload payload) async {
    _requireBatchShape(payload.operations);
    if (payload.operations.isEmpty) return const [];

    // See [create]: the slot comes first and outlives the hashes.
    final slot = await _admitWrite();
    try {
      return await _run(() async {
        final jwt = await _extractJwt(payload, allowApiToken: true);
        await _hashBatchPasswords(payload.operations, jwt);
        return await _chainWrite(() => _batch(payload.operations, jwt));
      });
    } finally {
      slot.release();
    }
  }

  Future<_CrudListResult> update(String table, UpdatePayload payload) async {
    return await _runWrite(() => _update(table, payload));
  }

  Future<_CrudListResult> custom(String table, CustomPayload payload) async {
    return await _runWrite(() => _custom(table, payload));
  }

  Future<int> delete(String table, DeletePayload payload) async {
    return await _runWrite(() => _delete(table, payload));
  }

  Future<_CrudResult> read(String table, ViewPayload payload) async {
    return await _runRead(() => _read(table, payload));
  }

  Future<_CrudPaginatedResult> list(String table, ListPayload payload) async {
    return await _runRead(() => _list(table, payload));
  }

  Future<int> count(String table, CountPayload payload) async {
    return await _runRead(() => _count(table, payload));
  }

  Stream<int> streamCount(String table, CountPayload payload) async* {
    yield* await _runStream(() => _streamCount(table, payload));
  }

  Stream<Map<String, Object?>> streamOne(
    String table,
    ViewPayload payload,
  ) async* {
    yield* _runStream(() => _streamOne(table, payload));
  }

  Stream<List<Map<String, Object?>>> streamList(
    String table,
    ListPayload payload,
  ) async* {
    yield* _runStream(() => _streamList(table, payload));
  }

  Future<T> _run<T>(Future<T> Function() body) async {
    try {
      final m = Mutations();
      return await runMergedScopedFuture(
        body,
        includeIfAbsent: {
          cleanUpProvider,
          executableStopProvider,
          externalIdpProvisioningGateProvider,
          // The push transports. Every push path — the enqueue-time kick, the
          // `_drain_push_jobs` cron, the dashboard test send — reads them from
          // inside this scope, and nothing else in a production process binds
          // them: until they were listed here every job failed with a
          // `StateError` before reaching either. A test's override still wins.
          pushCourierProvider,
          apnsCourierProvider,
          webPushCourierProvider,
          // Every DB operation funnels through here, including the four
          // fire-and-forget email sends whose only signal to an operator is a
          // log line. `logger` reads without an `orElse`, so a caller that
          // registered no logger would trade the missing warning for a
          // `StateError` on a future nobody awaits. Absent one, this falls
          // back to a default `Logger` -- warnings still reach stderr.
          loggerProvider,
        },
        override: {
          mutationsProvider.overrideWith(() => m),
          configResolverProvider.overrideWith(
            () => _fixedConfigResolver ?? ConfigResolver(mailman: _config),
          ),
        },
      );
    } on ExecutableUnavailableException {
      rethrow;
    } on WorkerProcessFailedException {
      rethrow;
    } on AuthException {
      rethrow;
    } on ApiTokenException {
      rethrow;
    } on CrudException {
      rethrow;
    } on PhotoException {
      rethrow;
    } on SchemaException {
      rethrow;
    } on SignUpDeclinedException {
      // The app's own refusal, thrown from `beforeSignUp`. Without this arm
      // it falls to the catch-all below and reaches the caller as
      // `StateError('Failed to run database operation: ...')` -- a 500 for a
      // sign-up the app deliberately declined, with the reason it chose
      // rewritten into an internal error.
      rethrow;
    } on PermissionException {
      rethrow;
    } on WriteBackpressureException {
      rethrow;
    } on HookRefusedException {
      // A `before*` hook's deliberate refusal of the request's own write. The
      // server answers it with the hook's 4xx (`onHookRefused`). Only this
      // type passes: a raw `HttpError` from any other hook, or from outside
      // 4xx, falls to the catch-all and is a 500, in-process and in a worker
      // alike.
      rethrow;
    } on InvalidBodyException {
      // A body the row could not be built from: a required column left out
      // or null, or a value its column cannot hold. The caller's 400
      // (`onInvalidBody`), raised before any rule or hook ran.
      rethrow;
    } catch (e, stack) {
      final mapped = mapDatabaseError(
        e,
        table: 'unknown',
        orElse: (cause) =>
            StateError('Failed to run database operation: $cause'),
      );
      Error.throwWithStackTrace(mapped, stack);
    }
  }

  /// Runs [body] on the single-writer queue: reserves a slot ([_admitWrite]),
  /// runs [body] in its own scope at its turn on the chain ([_chainWrite]),
  /// and releases the slot. Prevents concurrent writes from stacking into
  /// SQLite's 5s `busy_timeout`; when the queue is saturated, waits up to
  /// [_writeAdmissionWait] for a slot and then fails with
  /// [WriteBackpressureException] (HTTP 503).
  Future<T> _runWrite<T>(Future<T> Function() body) async {
    final slot = await _admitWrite();
    try {
      return await _chainWrite(() => _run(body));
    } finally {
      slot.release();
    }
  }

  /// Reserves a slot on the write chain -- the single choke point every write
  /// passes through, so nothing bypasses backpressure. Take it *before* the
  /// expensive part of the write (token verification, Argon2), hold it across
  /// the [_chainWrite], and release it in a `finally`. Refusals arrive with an
  /// empty stack trace, and `WriteAdmission._refuse` says why that matters.
  Future<WriteSlot> _admitWrite() => _writeAdmission.admit();

  /// Runs [body] at its turn on the single-writer chain. Admission is the
  /// caller's business: hold a [WriteSlot] from [_admitWrite] across this.
  Future<T> _chainWrite<T>(Future<T> Function() body) async {
    final previous = _writeChain;
    final done = Completer<void>();
    _writeChain = done.future;
    try {
      await previous;
      return await body();
    } finally {
      done.complete();
    }
  }

  /// Runs [body], failing immediately with [ReadBackpressureException]
  /// (HTTP 503) if too many reads are already concurrently in flight.
  /// Unlike [_runWrite], admitted reads run concurrently, not serialized --
  /// this only bounds *how many* can be in flight at once.
  Future<T> _runRead<T>(Future<T> Function() body) {
    return _readGate.run(() => _run(body));
  }

  Stream<T> _runStream<T>(Stream<T> Function() body) async* {
    try {
      final m = Mutations();
      yield* await runMergedScopedFuture(
        () async => body(),
        includeIfAbsent: {
          cleanUpProvider,
          executableStopProvider,
          externalIdpProvisioningGateProvider,
          pushCourierProvider,
          apnsCourierProvider,
          webPushCourierProvider,
          // Kept in step with [_run]'s set.
          loggerProvider,
        },
        override: {
          mutationsProvider.overrideWith(() => m),
          configResolverProvider.overrideWith(
            () => _fixedConfigResolver ?? ConfigResolver(mailman: _config),
          ),
        },
      );
    } on ExecutableUnavailableException {
      rethrow;
    } on WorkerProcessFailedException {
      rethrow;
    } on AuthException {
      rethrow;
    } on CrudException {
      rethrow;
    } on PhotoException {
      rethrow;
    } on SchemaException {
      rethrow;
    } on PermissionException {
      rethrow;
    } catch (e, stack) {
      final mapped = mapDatabaseError(
        e,
        table: 'unknown',
        orElse: (cause) => StateError('Failed to run database stream: $cause'),
      );
      Error.throwWithStackTrace(mapped, stack);
    }
  }
}
