# Release notes

The short, human summary of each CLI release, newest first. `tool/ci/release_notes.sh`
turns the top section into the GitHub release description, and refuses to
publish a version this file does not describe — see docs/releasing.md,
"The release summary".

Keep it to what somebody deciding whether to upgrade needs: what they can now
do, and what stopped being broken. The commit list is already one click away.

## 0.18.0

Includes everything planned for 0.17.0, which was never published.

- **Set the subject of every email Zonai sends.** `EmailConfig.subjects` takes
  your own line for the sign-in code, magic links, email verification, password
  reset and admin invite. Any you leave unset keep Zonai's.
- **`cron.start(name)` runs the job.** Called from a hook, an operation or
  another cron job, it used to do nothing and say nothing.
- **Only `<number>_<name>.sql` files run as migrations.** Any other `.sql` file
  in the migrations directory used to run too, including macOS's `._` files,
  and is now skipped with a warning. If you added one by hand, rename it.
- **Magic-link emails carry a plain-text part.**
- **Push reaches browsers and installed PWAs, with no Firebase.** A device row
  with platform `web` holds the browser's `PushSubscription` JSON, and
  `push.webPush` (a `WebPushConfig`: VAPID public key, private key, subject)
  sends to it over standard Web Push. A subscription the push service says is
  gone (`404`/`410`) is pruned; anything else is retried for that row only.
  The dashboard's test push can send to a web row. See the Push docs,
  "Reaching browsers with Web Push".
- **A create that leaves out a column with a default stores the default**
  instead of answering `400 "Column … is required"`, so creates keep working
  after a migration adds a `NOT NULL` column with a default.
- **An update sent without its `type` answers `400 invalid_body`**, not `500`.
- **A new project can sign in.** `zonai init` now scaffolds the `admins` row
  rules too; without them the dashboard said "Sign in failed".
- **`POST /crons/run` waits for a long job** (up to 15 minutes) instead of
  cutting the reply off at 10s, and cron and webhook workers are no longer
  taken for stuck after 1s.
- **A request to a route that doesn't exist gets CORS headers,** so the
  browser shows the `404` rather than a CORS error. `ZONAI_ALLOWED_ORIGINS`
  is now documented.
- **Cron and worker log lines reach `_log`**, not only lines logged inside a
  request.
- **Upgrade `zonai_schema` to `^0.11.1` with the CLI** (and `zonai_client` to
  0.3.8, which allows it), then re-run `zonai compile`: the two fixes to
  creates and updates run in your worker. This CLI refuses a project on an
  older schema.

## 0.16.1

- **Every sign-in email reaches the inbox.** Each email in a thread used to
  reuse the thread's root as its `Message-ID`, so every magic link sent to one
  address carried the same ID, and Gmail silently dropped each one after the
  first. Every email now gets its own `Message-ID` and names the thread in
  `References` (plus `In-Reply-To` for replies), so mail apps still group it.

## 0.16.0

- **An API token can run crons.** A token's scope can name the crons it may
  run (`"crons": ["match_esa"]`, or `"*"` for all), set with
  `zonai db token create --crons a,b`, the dashboard's token form, or
  `POST /admin/tokens`. Such a token may call `POST /crons/run` for its own
  crons (`403` for any other) and `GET /crons/list`, which lists only them. A
  scheduler can hold a crons-only token with no table access at all. Every
  existing token gets nothing new, and an admin session works as before.
- **`POST /crons/run` answers what the run wrote.** It returns the job's name,
  `ok`, `ms`, and the rows it changed per table and action, hook cascades
  included, and the writes are committed before it answers, so you can read
  them straight away. A failed run answers `500` (`404` for an unknown cron)
  with `ok: false`, its `error`, and what it wrote before failing.
  `zonai_client` 0.3.7's `cron.run` returns it as a `CronRunResult`.
- **Upgrade `zonai_schema` to `^0.10.0` with the CLI.** It defines the cron
  scope and `CronRunResult`, and `zonai_client` 0.3.7 needs it. This CLI
  refuses to run a project on an older schema.

## 0.15.0

- **zonai is now built with Dart 3.14.0, and your project needs Dart 3.14
  too.** Dart 3.14 changed the VM snapshot format, so workers compiled by 3.13
  can't be loaded by this CLI. `zonai compile` and `zonai build` exit 1 on a
  3.13 SDK and name both versions; every other command warns once. Upgrade
  your Dart SDK to 3.14, then re-run `zonai compile`. `--no-dart-sdk-check`
  silences the check, but workers from a mismatched SDK fall back to the
  worker process.
- `zonai serve` with no terminal attached (CI, launchd, `< /dev/null`) no
  longer reads stdin for hotkeys. On macOS under Dart 3.14 that read left every
  worker the server started without a stdin, so it never answered `/health`.

## 0.14.1

- **Magic-link sign-ups get their own email.** A link sent to an address with
  no account now uses the `magic_link_sign_up` template with the subject
  "Create your <appName> account", instead of telling a new user to "Sign in".
  It gets the same variables as `magic_link`, including the request's
  `metadata`. The template is optional: until you add
  `magic_link_sign_up.html` to your email templates, sign-ups get the
  sign-in email exactly as before. New projects get a default one.

## 0.14.0

- **A command line can get its own session from a signed-in app.** `POST
  /auth/handoff` gives a signed-in user a one-time code, good once for five
  minutes and bound to a PKCE S256 challenge; `POST /auth/handoff/exchange`
  trades the code and its verifier for a separate session on the same account,
  which runs `onSignIn` and survives the approving session signing out. A
  wrong verifier spends the code. Signed-out callers, API tokens, tokens from
  an outside identity provider, admin and anonymous sessions, and a session
  for another table are refused. `zonai_client` 0.3.6 adds
  `auth.createHandoff` and `auth.exchangeHandoff`.
- **Handoff is rate limited** per IP and auth table, 30 per 15 minutes by
  default, overridable per auth table with `handoffCreatePolicy` and
  `handoffExchangePolicy`.
- **Upgrade `zonai_schema` to `^0.9.0` with the CLI:** the new rate-limit
  operations can't be read by a worker built against 0.8.x, so this CLI
  refuses to run a project on an older one. Re-run `zonai compile` after
  upgrading.

## 0.13.2

- **A create missing a required column is a `400`, not a `500`.** A body that
  left out a non-null column, sent it as `null`, or sent a value of the wrong
  type used to throw inside the rules worker and answer `500`. It now answers
  the usual `400 invalid_body`, naming the column ("is required", "cannot be
  null", "cannot hold a <type>"). The check runs in the worker, so it needs
  `zonai_schema: ^0.8.4`. **Upgrade `zonai_schema` with the CLI:** this CLI
  refuses to run a project on an older one.
- **Write across tables in one transaction.** `POST /db/batch` takes a list of
  create, update and delete steps on any tables and applies all of them or
  none. Each step is checked by the same rules and hooks as its own route and
  rate limited as if sent alone; the first failing step rolls the batch back
  and is returned as that step's error. `zonai_client` 0.3.5 adds
  `db.batch`.
- **An older magic link no longer spends the newest one's attempt.** Opening
  an earlier link used to fail the newest link's check and use up its only
  attempt, so neither link signed anyone in. A replaced link now answers
  `401 magic_link_replaced`, the newest link still works, and
  `zonai_client` 0.3.5 throws `MagicLinkReplacedException` for it. Links
  already sent keep working.

## 0.13.1

- **A web SDK on a customer's site can read its replies.** A browser request
  from an origin not in `ZONAI_ALLOWED_ORIGINS` used to be stored and then
  shown to the page as a network error. It now gets
  `Access-Control-Allow-Origin: *` with no
  `Access-Control-Allow-Credentials`, so the page gets the reply but no
  cookies or HTTP auth go with it. A page that sends
  `credentials: 'include'` from such an origin is still refused by the
  browser; add it to `ZONAI_ALLOWED_ORIGINS`. Listed and loopback origins are
  unchanged.
- **Preflights follow the same rule.** An `OPTIONS` request used to reflect any
  origin with `Access-Control-Allow-Credentials: true`. It now gets the same
  answer as the real request.
- **Rate-limit creates per API key or per device.** A table's
  `TableRateLimits` can return `RateLimitCounter`s from `createCounters()`,
  each counting creates on one column of the submitted row with its own
  policy, so many devices behind one office or carrier IP no longer share one
  budget. A refusal counts against none of the counters, and the `429` names
  the one that refused in a new `counter` field. Tables that define no
  counters are limited per IP exactly as before. Needs `zonai_schema: ^0.8.3`.
- **A lost refresh reply no longer signs the user out.** A refresh used to
  retire the old token at once, so an app suspended mid-request was left
  holding a dead token. The old token now stays valid until the new one is
  first used. Adds a nullable `_jwt.replaces` column (internal migration,
  applied automatically).
- **`db.listen` in `zonai_client` 0.3.4 gets whole messages however the
  network splits them.** Live-query updates bigger than about 1 KB, or several
  arriving in one read, used to be dropped, so lists never loaded.
- **0.13.0 was never published.** Its release stopped on a failing check, so
  everything it carried ships here; upgrade straight from 0.12.1.

## 0.12.1

- **`GET /db`, `/db/list` and `/db/count` find rows by long numeric strings.**
  An `eq` or `in` lookup on a text column with an all-digit value past 19
  digits (order numbers, for example) found nothing, because the `?body=`
  value was coerced to a number. Those lookups now match, so a
  look-up-then-create no longer hits the unique index with a `409`.

## 0.12.0

- **Webhooks.** Put a `Webhook` class under `lib/src/webhooks` and it answers
  `POST /hooks/<name>`, unauthenticated and rate limited per IP. The handler
  gets the raw body, headers and caller IP, so it can check a Resend, Clerk or
  Svix signature with `WebhookSignature`, and its writes commit once it
  returns (dropped on a throw, `500`, or after 10s, `503`). Needs
  `zonai_schema: ^0.8.2`.
- **A failing worker no longer leaks its error text.** Callers get a bare
  `503 {"error": "Service unavailable"}`; the detail is logged server-side.
- **An `after*Success` hook can no longer fail a write that already saved.**
  Its error is logged and the saved row is returned, instead of an error that
  made clients retry into a unique-index conflict. The extensions worker's
  timeout is now 10s instead of 1s, since hooks do I/O.
- **`POST /db/many` no longer fails on tables with a `TableOperations`
  class.** It answered `500` (`Invalid request payload` in the log) while a
  single create worked. Needs `zonai_schema: ^0.8.2`; re-run `zonai compile`.

## 0.11.0

- **Photos can live in an S3-compatible bucket** such as Cloudflare R2
  (`zonai_schema` 0.8.0). Set `PhotosConfig(storage: S3PhotoStorage(...))`
  and supply `S3_ACCESS_KEY_ID` and `S3_SECRET_ACCESS_KEY` at runtime; local
  disk stays the default. With `redirect: true`, `GET /img/:id` answers a
  `302` to the bucket (a `publicBaseUrl` for public photos, a short-lived
  presigned link for restricted ones) instead of streaming through the
  server. `zonai db migrate-photos` copies existing local photos into the
  bucket, resumably, with `--dry-run` and `--delete-local`.
- **Photos are cacheable.** `GET /img/:id` sends a strong `ETag` and
  `Cache-Control` (`public` only when the rules allow anyone to view it) and
  answers `If-None-Match` with `304`.
- **A `before*` hook can refuse a write with a 4xx.** Throw an `HttpError`
  such as `HttpError.forbidden(code: ..., message: ...)` from `beforeCreate`,
  `beforeUpdate` or `beforeDelete` and the caller gets that status and
  message instead of a `500`. Move to `zonai_schema: ^0.8.0` and re-run
  `zonai compile`: workers built against 0.7.0 report a declined sign-up as
  a `500`.
- **Admin OTP and magic-link sends no longer reveal which addresses are
  admins.** An unknown address now answers `200`, like a real one, and keeps
  the same one-minute resend cooldown (password reset too).
- **Emails can answer a thread.** `email.send` takes `replyTo`,
  `messageId`, `inReplyTo`, `references` and a plain-text `text` part, and
  `Email.createMessageId` makes an id to store and match replies against
  (`zonai_schema` 0.8.1).
- **`WebhookSignature` checks Svix-signed webhooks** from Resend, Clerk and
  other Standard Webhooks senders, with timestamp tolerance and secret
  rotation (`zonai_schema` 0.8.1).

## 0.10.3

- **`zonai build`, `zonai update` and friends retry GitHub downloads.** A
  `429`, a `5xx` or a dropped connection is tried again up to three times
  instead of failing the build, which fixes intermittent
  `Failed to download binary` errors. Every download error now ends with the
  HTTP status GitHub answered, and a rate-limited `403` tells you to set
  `GITHUB_TOKEN` or `GH_TOKEN`.
- **A mail server with no credentials refuses to start** (`zonai_schema`
  0.7.0, breaking). With `email` configured, a missing `SMTP_USERNAME` on a
  remote host, or a username with no `SMTP_PASSWORD`, now fails at startup
  the way an empty `JWT_SECRET` does, instead of failing every reset and
  verification email in the background. Local catchers (a loopback host, or
  `allowInsecure`) still need no login. Move to `zonai_schema: ^0.7.0` and
  recompile to pick it up.
- **`zonai compile` no longer fails with `Undefined name 'HttpError'`.**
  `zonai_schema` 0.7.0 requires `revali_core` 3.1.0, so a lock file still
  holding 3.0.0 is upgraded instead of breaking the build.
- **Oracle Cloud deployment guide hardened:** trusted proxy setup so rate
  limits are per client, the admin dashboard kept off the public internet,
  tighter limits on routes that send email, and off-host backups.

## 0.10.2

- **`zonai serve` no longer serves workers older than their sources.** An
  edit made while the server was down, such as a row rule's `canDelete`, used
  to be served from the old build until something else triggered a compile.
  In dev, `serve` and `zonai dev` now compile those workers at startup.
  `serve --release` compiles nothing, so it refuses to start and names the
  stale workers. Run `zonai compile`, or pass `--allow-stale-workers` to serve
  them as they are. A `build/` bundle carries no sources and is never refused.
- **SMTP credentials can stay out of the binary.** With `zonai_schema` 0.6.1,
  `SMTP_USERNAME` and `SMTP_PASSWORD` in the process environment override the
  compiled-in values when `email` is configured, like `JWT_SECRET` already
  does. Run `dart pub upgrade zonai_schema` and recompile to pick it up.
- **`POST /auth/verify-email` works without a body again.** Sending the
  signed-in caller a verification email for their own address, which is what
  `zonai_client`'s `auth.sendVerifyEmail()` does with no arguments, answered
  `400` before reaching the handler. It now sends the email. Failures such as
  the one-minute cooldown (`429`) now reach the caller instead of being
  swallowed behind a `200`.
- **Clearer error when a helper file breaks flavor selection.** Every `.dart`
  file under the config path counts as a config, so a helper next to your
  config (say `email_env.dart`) made `zonai build --flavor prod` fail with
  "No config file found for flavor" and then a misleading "db_config.dart
  file not found". The error now lists the files it found and the flavor each
  name gives, explains the naming rule, and tells you to move helpers out.
  The misleading second error is gone.

## 0.10.1

- **`zonai serve` no longer breaks its workers when many files change at
  once.** Saving or checking out a burst of files under `config/`, `schemas/`
  or `rules/` used to start one overlapping compile per file. The compiles
  overwrote each other and could leave the rules worker broken until a
  restart. A burst is now one compile. An edit made during a compile still
  gets compiled, once, right after it.

## 0.10.0

**Upgrade `zonai_schema` to 0.6.0 and re-run `zonai compile`.** This CLI
requires it, and the security fixes below live in the schema your project
resolves. Then read the behaviour changes before you migrate.

- **Security: users can no longer verify themselves or change their own
  email.** The default user row rules let an owner change any column, so an
  app that allowed profile edits let a user set their own `is_verified` or
  swap in an address they never proved.
- **Security: counts no longer reveal rows the caller cannot see.**
  `/db/count`, a list's `total` and the count stream checked only the table
  rule. A count now covers only the rows the caller can view. A table whose
  row rules check each row must declare the new `viewScope` for counts to
  work at all, even if those rules allow every row. Otherwise `/db/count`
  answers `400 count_requires_view_scope`. If every row is visible, say so
  with `requiresPerRowCheck => false`, or scope to `NotNull('id')`.
- **Security: one account per address.** Auth tables now get the unique
  email index the docs always promised, emails are stored lowercased, and
  racing sign-ups (password, OTP or magic link) create one account.
- **Anonymous auth.** Create an account before its owner gives an address
  with `AnonymousAuth`, then upgrade it later and keep its id and data.
- **Safer updates.** `expect` makes an update apply only if the row is still
  what you read, and answers `412` otherwise. `$.revision(...)` adds a
  counter the server bumps on every write.
- **`zonai db migrate generate` refuses migrations that destroy data** unless
  you pass `--allow-destructive`. `--dry-run` warns about the loss too.
- **Fixes.**
  - Writes queued by `before*` hooks are saved instead of silently
    dropped.
  - Rules and hooks see a row's stored `created_at` / `updated_at`.
  - An unimplemented built-in email logs a warning instead of failing the
    request.
  - Email reaches a local SMTP catcher.
  - A malformed request body is a `400 invalid_body` instead of a `500`.
- **Behaviour changes.**
  - Before applying the migration that adds the unique email index, find
    addresses that differ only by case:
    `SELECT lower(email), count(*) FROM users GROUP BY lower(email) HAVING count(*) > 1;`
  - Signed-in users now see only their own user row by default. If your
    user row rules let users see each other, widen `viewScope` to match.
  - `Paginated.total` is `int?`: a list comes back without a total when the
    caller may not count every row.
  - Writes queued in `beforeSignUp` commit twice on OTP and magic-link
    sign-ups, so make them idempotent.
  - `beforeUpdate` now runs after the password-column check.
  - A table with a nullable email that isn't `AnonymousAuth` is refused at
    boot.
  - Flutter/FVM SDKs now get the Dart SDK check, so `zonai compile` and
    `zonai build` fail on a mismatched Dart. Switch SDKs, set `dartSdkPath`,
    or pass `--no-dart-sdk-check`.

## 0.9.4

- **Refreshing a session now only works for sessions zonai issued.** A token
  from an external identity provider could previously be exchanged at
  `refreshToken` for a zonai session; it is now refused.
- **Refresh finds the user by id, not email.** Refresh works on user tables
  without an email column, and a user whose email changed keeps refreshing.
- `zonai init` and the version check now require `zonai_schema` 0.5.0, and
  `zonai_client` 0.2.4 declares the same floor. Projects locked to an older
  schema get a clear upfront error instead of `migrate generate` crashing with
  "Unknown action: replay".

## 0.9.3

- **One server reaches development and production iOS builds.** Store a
  device's platform as `ios-sandbox` (new `DevicePlatform.iosSandbox` in
  `zonai_schema` 0.5.0) and it is sent to `api.sandbox.push.apple.com` with the
  same APNs key, beside `ios` rows going to production. Builds installed from
  Xcode or `flutter run` need it; TestFlight and App Store builds stay `ios`.
  `ApnsConfig.useSandbox` is now only the default host for `ios` rows.
- **A sandbox/production mismatch says so.** `BadDeviceToken` still clears the
  token, but its detail now names the host that refused it and the platform
  value that would have worked, instead of reading as a dead device.
- The dashboard's test send can target the APNs sandbox directly.

## 0.9.2

- **Push notifications are delivered.** Every earlier release with push failed
  each job before it reached FCM or APNs, logging `read(ScopedRef<PushCourier>)
  was called in a scope which does not contain a corresponding value`: the
  transports were never bound outside the test suite. That covered `push()`
  from hooks and crons, the `_drain_push_jobs` cron and the dashboard's test
  send. Jobs that failed this way stay failed — re-send them after upgrading.

## 0.9.1

- **Every refusal now tells a client when to come back.** A rate-limited `429`
  carries `retry-after` alongside `x-ratelimit-limit`, `x-ratelimit-remaining`
  and `x-ratelimit-reset`, and its body is now JSON naming the collection and
  operation that hit the limit. **If you match on the old plain-text body, key
  on the status code instead.** Both backpressure `503`s carry `retry-after`
  too. The one refusal that deliberately still does not is the email limiter,
  which does not know its own window and will not invent one.
- **A saturated read answers `503`, not `500`.** Through 0.9.0 a burst past the
  read-concurrency limit escaped uncaught and reached the client as an
  unclaimed `500` with no header and nothing useful in the body. It is now the
  same shaped refusal as the write side. Reaching it takes 256 genuinely
  concurrent reads, so most callers will never have seen it.
- **Writes survive concurrent load instead of collapsing.** A write now
  reserves its queue slot *before* the identity check and the password hash,
  and waits briefly for one instead of being refused the instant the queue is
  full. At 100 concurrent creates a release build went from ~82 successful
  writes a second with 98% refused to ~1100–3200 a second with none refused,
  and p99 latency fell from ~790ms to ~43ms. **The behaviour change worth
  knowing:** a write that used to fail immediately may now wait up to 250ms and
  then succeed. The cliff is moved rather than removed — capacity is 64 in
  flight plus 64 waiting, so a client past ~128 concurrent writes still meets
  backpressure, now with a `retry-after` to act on.
- **The server stops writing a stack trace for every refusal it authored.**
  Shedding load used to cost about six times more than serving a request,
  because each deliberate `503` formatted and printed a full trace — so
  saturation fed itself and a saturated sweep could put 40MB in the serve log.
  Fixed upstream in `revali_router` 5.1.2, which this release requires. If you
  parse the serve log, note that a released build now logs nothing for a
  refusal: an empty log is no longer evidence that nothing was refused.

## 0.9.0

- **Reclaim space on any database, not just the log.** The Maintenance card's
  "Reclaim log space" is now "Reclaim space", with a picker built from this
  deployment's real files and their real reclaimable bytes. Reclaiming the main
  database asks for its filename typed first, because a `VACUUM` there takes an
  exclusive lock on application data. `ZonaiDb.reclaimSpace` and `POST
  /dashboard/maintenance/reclaim-space` take the target and the floor; the old
  `reclaim-log-space` route stays, redirecting onto the new one and behaving
  exactly as it did.
- **`zonai compile` and `zonai build` refuse a mismatched Dart SDK.** They now
  exit 1 with a message naming both versions — "zonai was built with Dart
  3.13.2; you are on 3.12.0" — instead of producing workers that fail later at
  spawn. Every other command warns once and continues, and
  `--no-dart-sdk-check` turns the check off. This is the one thing here that can
  stop a command that used to succeed.
- Workers compiled by a Dart SDK that does not match the one zonai was built
  with are no longer loaded in-process. That combination could kill the running
  host outright with SIGABRT — no exception to catch, every in-flight request
  gone with it. The host now decides before the spawn and falls back to the
  worker process, which serves identically.
- `zonai compile` exits non-zero when a worker fails to compile. It used to
  report success on a project full of analyzer errors, and `zonai build` — which
  guards on that exit code — bundled whatever stale executables were already on
  disk.
- `zonai db migrate` and `zonai build` no longer die inside your project with
  `Couldn't resolve the package 'sqlite3'`. The vendored DDL driver reached
  `package:sqlite3` through an export chain nothing called; `zonai_schema` keeps
  that package a dev_dependency so a query-only client never has to resolve it.
- zonai is now built with Dart 3.13.2.

## 0.8.5

- The dashboard's "Most sessions" list is clickable — each user opens the same
  row-detail panel the tables screen opens, instead of printing an id to copy.
- Long tooltips stay inside the window. They wrap at their authored newlines,
  flip on both axes, and measure their real box rather than a hardcoded 44px.
- The dashboard scrollbar sits flush against the right edge of the viewport
  instead of 20px in from it.

## 0.8.4

- **API tokens.** A credential that needs no sign-in: `zonai db token
  create/list/revoke/delete` talks to the database file directly, `/admin/tokens`
  mints one over HTTP, and the dashboard has an API tokens screen (and a
  mint-a-bound-token action on an auth row's panel). Tokens are scoped to
  tables and operations, admin unless told otherwise, stored as a SHA-256, and
  record when they were last used.
- **Forced password reset.** An account can be made to owe a new password —
  from `zonai db`, from the server, and from the dashboard's own door. A
  password sign-in that owes one is refused with a `403
  password_reset_required` envelope, pinned in the swagger and typed in the
  client as `PasswordResetRequiredException`.
- **`beforeSignUp`.** `AuthExtension` can now decline a sign-up instead of only
  being told one happened, and the gate runs before the OTP and magic-link
  email rather than after.
- **Push from the dashboard.** Select rows in a table with a device-token
  column, compose one notification, and send it to every selected device.
- **`zonai ai update`.** Refreshes the reference files a project already has —
  which are version-stamped now, so a stale one is visible — without installing
  files for tools it never asked for.
- Fixes: the reads connection got the `busy_timeout` everything assumed it had;
  `POST /auth/confirm` is rate-limited; a disposed mailman worker no longer
  turns a dropped reply into a 10-second hang; a fire-and-forget email send owns
  its failure; a row's password reset goes to that row's own table; two
  conditionally-rendered auth components no longer break their own teardown;
  and the web build recovers from a stale asset graph instead of dying.
- `zonai_schema` 0.4.2 on pub.dev, with the changelog owed since 0.4.1.
