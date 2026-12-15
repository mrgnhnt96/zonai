part of zonai_db;

extension UtilsX on ZonaiDb {
  File get _dbFile => __dbFile ??= fs.file(settings.zonaiSqlitePath);

  /// The `_log` table's own file. Created by SQLite on the first write
  /// through the attach, so it is not pre-created here.
  File get _logDbFile => __logDbFile ??= fs.file(settings.zonaiLogSqlitePath);

  /// The `_rate_limit` table's own file. Created lazily, as above.
  File get _rateLimitDbFile =>
      __rateLimitDbFile ??= fs.file(settings.zonaiRateLimitSqlitePath);

  Future<T?> _dispatchRules<T extends RuleResponse>(RuleRequest request) async {
    if (HostWorkerRegistries.useInProcessRules) {
      final response = await HostWorkerRegistries.rules!.dispatch(request);
      if (response is T) return response;
      throw StateError(
        'In-process rules returned ${response.runtimeType}, expected $T',
      );
    }
    try {
      return await _rules.send<T>(request);
    } on MessageHandlerFailedException catch (e, stack) {
      // A body the rules worker could not build a row from (a required column
      // left out, a value of the wrong type) is the caller's 400, not a crash.
      // In-process it is already the real exception and never lands here.
      if (decodeWorkerRefusal(e.refusal) case final refusal?) {
        Error.throwWithStackTrace(refusal, stack);
      }
      rethrow;
    }
  }

  Future<T> _dispatchOperation<T extends OperationResponse>(
    OperationRequest request,
  ) async {
    if (HostWorkerRegistries.useInProcessOperations) {
      final response = await HostWorkerRegistries.operations!.dispatch(request);
      if (response is T) return response;
      throw StateError(
        'In-process operations returned ${response.runtimeType}, expected $T',
      );
    }
    return _operations.send<T>(request);
  }

  Future<Raindrop> open() async {
    if (this.db case final db?) {
      return db;
    }

    return _opening ??= _openOnce().whenComplete(() => _opening = null);
  }

  Future<Raindrop> _openOnce() async {
    final dir = fs.directory(settings.dataPath);
    if (!dir.existsSync()) {
      dir.createSync(recursive: true);
    }

    if (!_dbFile.existsSync()) {
      logger.verbose(
        'Creating database file: ${_dbFile.path}',
        prefix: _prefix,
      );
      _dbFile.createSync(recursive: true);
    }

    logger.debug('Opening database: ${_dbFile.path}', prefix: _prefix);
    await ensureResqliteNativeInstalled();
    final delegate = await ResqliteDelegate.open(
      _dbFile.path,
      attach: {
        kLogDbSchema: _logDbFile.path,
        kRateLimitDbSchema: _rateLimitDbFile.path,
      },
      // Opt-in and absent by default -- see `Settings.logDatabaseMaxBytes`
      // for why a ceiling is not imposed on a deployment that never asked
      // for one. `_rate_limit` gets none at all: it is bounded by its own
      // retention window rather than by growth, and capping it would start
      // failing the writes that enforce the limits.
      maxBytes: {
        if (settings.logDatabaseMaxBytes case final bytes?) kLogDbSchema: bytes,
      },
    );
    final db = Raindrop(delegate);

    try {
      logger.verbose(
        'Applying (${InternalDbMigrate.migrations.length}) internal table migrations',
        prefix: _prefix,
      );
      await InternalDbMigrate.apply(db);
      await _ensureDisposableTables(db);
      await _createInternalCollections(db);

      logger.verbose('Retrieving migrations', prefix: _prefix);
      if (await migrate.migrations() case final migrations
          when migrations.isNotEmpty) {
        logger.verbose(
          'Found ${migrations.length} migrations',
          prefix: _prefix,
        );

        logger.debug('Migrating database', prefix: _prefix);
        await raindrop.migrate(db, migrations);
      }
    } catch (_) {
      await delegate.close();
      rethrow;
    }

    return this.db = db;
  }

  ResqliteDelegate get _resqlite {
    final db = this.db;
    if (db == null) {
      throw const DatabaseNotOpenException();
    }
    if (db.delegate case final ResqliteDelegate delegate) {
      return delegate;
    }
    throw StateError(
      'Expected ResqliteDelegate, got ${db.delegate.runtimeType}',
    );
  }

  Future<void> _createInternalCollections(Raindrop db) async {
    final sqlSync = SqliteInternalTableSync();

    for (final schema in InternalDbArtifacts.schemas) {
      // Disposable tables live in their own files and were created by
      // [_ensureDisposableTables], which has already run. Letting one through
      // here would create a *second* copy in `main` -- and `main` wins name
      // resolution, so every write would silently go back to the shared file
      // the split exists to keep it out of.
      if (_disposableTableSchemas.containsKey(schema.$.name)) continue;
      await sqlSync.ensureMatchingTable(db, schema);
    }
  }

  /// Moves the disposable tables into their own database files, dropping
  /// whatever was in `main`.
  ///
  /// Deliberately not a data migration. These tables are disposable in the
  /// literal sense -- log lines past their retention window, rate-limit
  /// counters whose whole lifetime is one window -- and the deployments that
  /// need this most are the ones holding millions of rows on a volume with no
  /// room to copy anything. Dropping is also what returns their pages to
  /// `main`'s freelist, which is the first half of reclaiming that space; the
  /// second is a `VACUUM`, which `zonai db logs clear --vacuum` still runs
  /// against `main` for exactly this reason.
  ///
  /// Order matters and is the whole trick: the drop has to happen before the
  /// create, because an unqualified name resolves into an attached database
  /// only while `main` has no table by that name.
  ///
  /// Idempotent -- on every open after the first, every statement is a no-op.
  Future<void> _ensureDisposableTables(Raindrop db) async {
    final sqlSync = SqliteInternalTableSync();

    for (final schema in InternalDbArtifacts.schemas) {
      final table = schema.$.name;
      final sqliteSchema = _disposableTableSchemas[table];
      if (sqliteSchema == null) continue;

      if (await _mainHasTable(db, table)) {
        // `warn`, not `info`: this happens once per database and it discards
        // rows. An operator who did not expect that should see it.
        logger.warn(
          'Moving "$table" into its own database file. Existing rows are '
          'dropped; run `zonai db logs clear --vacuum` to return their disk '
          'space to the operating system.',
          prefix: _prefix,
        );
        // Drops the table's indexes with it.
        await db.execute('DROP TABLE IF EXISTS "main"."$table"');
      }

      await sqlSync.ensureMatchingTable(db, schema, sqliteSchema: sqliteSchema);

      // Recreated here rather than left to the generated migrations: those
      // ran against `main` and were dropped along with the table above.
      // Without them the dashboard's level/timestamp queries, every retention
      // cutoff, and the rate limiter's per-request bucket lookup all degrade
      // to full scans -- of the two tables written most often.
      for (final ddl in _disposableTableIndexes[table] ?? const <String>[]) {
        await db.execute(ddl.replaceAll(r'$schema', sqliteSchema));
      }
    }
  }

  Future<bool> _mainHasTable(Raindrop db, String table) async {
    final result = await db.execute(
      'SELECT 1 FROM "main".sqlite_master '
      "WHERE type = 'table' AND name = ? LIMIT 1",
      [table],
    );
    return result.rows.isNotEmpty;
  }

  /// Refuses unless [jwt] may perform [operation] on [table], and returns the
  /// verdict -- including the read scope a read must apply (see [_scoped]).
  Future<TableRulesResponse> _requireTableAccess(
    String table,
    TableOperation operation,
    Jwt? jwt,
  ) async {
    logger.verbose(
      'Checking table rules for $table $operation',
      prefix: _prefix,
    );
    _requireApiTokenScope(
      table,
      operation.name,
      jwt,
      allows: (scope) => scope.allowsOperation(operation),
    );
    final tableRules = await _tableRules(table, operation, jwt);

    if (!tableRules.canAccess) {
      throw TableAccessDeniedException(table: table, operation: operation.name);
    }

    // Assigned either way. Setting it only when true meant the flag latched:
    // once any operation reported "row checks unnecessary", every later
    // operation for that table and token skipped row rules too, including ones
    // whose own verdict said otherwise.
    _skipRowChecks['$table|${_jwtCacheKey(jwt)}'] = tableRules.skipRowChecks;
    return tableRules;
  }

  /// [where] narrowed by a read [scope] (`BaseRowRules.viewScope`).
  ///
  /// The scope is ANDed in, never substituted: the caller's own filter still
  /// applies, and a scope can only take rows away.
  Where? _scoped(Where? where, Where? scope) {
    if (scope == null) return where;
    if (where == null) return scope;
    return And([where, scope]);
  }

  /// The hard gate an API token passes before any rule is consulted.
  ///
  /// Deliberately **not** an input to the rules. A rule file is application
  /// code and may be as permissive as its author likes; the scope is
  /// server-side state that only an admin, or someone with filesystem access
  /// to the database, could have written. Evaluating it here means a token
  /// cannot be widened by editing a rule -- only by editing the row.
  ///
  /// Three things are checked, and the first is unconditional:
  ///
  ///  1. **No internal table, ever.** Not even under `"*"`, and naming one
  ///     explicitly is refused when the token is created. `_api_tokens` is
  ///     the reason this is absolute rather than scoped: a token that can
  ///     read it sees every other credential's row, and one that can write it
  ///     mints itself a wider token. `_jwt` and `_auth_challenges` are barely
  ///     better -- every live session id, and every outstanding auth
  ///     challenge.
  ///  2. The table is named, or `"*"` is.
  ///  3. The operation is named.
  ///
  /// The refusal is the **same** [TableAccessDeniedException] a rules denial
  /// raises. A distinct error would turn any token into a scanner for which
  /// collections exist.
  void _requireApiTokenScope(
    String table,
    String operation,
    Jwt? jwt, {
    required bool Function(ApiTokenScope scope) allows,
  }) {
    if (jwt is! ApiTokenJwt) return;

    final permitted =
        !InternalDbArtifacts.tableNames.contains(table) &&
        jwt.scope.allowsTable(table) &&
        allows(jwt.scope);

    if (permitted) return;

    logger.warn(
      'API token "${jwt.name}" (${jwt.tokenId.value}) is not scoped for '
      '$operation on "$table"',
      prefix: _prefix,
    );
    throw TableAccessDeniedException(table: table, operation: operation);
  }

  /// How long a table-rule verdict may be reused before it is asked again.
  ///
  /// The cache had no expiry: a verdict decided on the first request stood for
  /// the life of the process. That is only sound for a rule that is a pure
  /// function of the token, and rules are not required to be — one reading the
  /// clock (an out-of-hours embargo), or the database (a `banned` flag, a
  /// revoked membership row), was answered from a decision made before the
  /// change and kept answering that way until a redeploy.
  ///
  /// Short enough that a revocation takes effect on a human timescale, long
  /// enough that a burst of requests from one caller still collapses to a
  /// single rules round trip -- which is what the cache is for.
  static const _tableAccessCacheTtl = Duration(seconds: 5);

  /// [_tableAccessCache] lookup honouring [_tableAccessCacheTtl].
  TableRulesResponse? _cachedTableRules(String cacheKey) {
    final cached = _tableAccessCache[cacheKey];
    if (cached == null) return null;

    if (clock.now().difference(cached.at) >= _tableAccessCacheTtl) {
      _tableAccessCache.remove(cacheKey);
      return null;
    }
    return cached.response;
  }

  void _cacheTableRules(String cacheKey, TableRulesResponse response) {
    final now = clock.now();
    // Keys are per session, so a session that ends leaves its entries behind,
    // and a lookup only evicts the key it reads. Prune every expired entry on
    // write: one pass per rules round trip, which the cache exists to make
    // rare, keeps the map bounded by sessions active within the TTL.
    _tableAccessCache.removeWhere(
      (_, cached) => now.difference(cached.at) >= _tableAccessCacheTtl,
    );
    _tableAccessCache[cacheKey] = (response: response, at: now);
  }

  Future<TableRulesResponse> _tableRules(
    String table,
    TableOperation operation,
    Jwt? jwt,
  ) async {
    final cacheKey = '$table|${operation.name}|${_jwtCacheKey(jwt)}';
    if (_cachedTableRules(cacheKey) case final cached?) {
      return cached;
    }

    final rules = await _dispatchRules<TableRulesResponse>(
      TableRulesRequest(table: table, operation: operation.name, jwt: jwt),
    );

    final response =
        rules ??
        TableRulesResponse(
          id: '-1',
          table: table,
          operation: operation.name,
          canAccess: false,
        );
    _cacheTableRules(cacheKey, response);
    return response;
  }

  /// Custom-operation counterpart of [_requireTableAccess] — [operation] is
  /// an arbitrary name (`TableOperations.custom`), not a [TableOperation],
  /// so it can't go through the enum-typed helper above.
  Future<void> _requireCustomTableAccess(
    String table,
    String operation,
    Jwt? jwt,
  ) async {
    logger.verbose(
      'Checking table rules for $table custom:$operation',
      prefix: _prefix,
    );
    _requireApiTokenScope(
      table,
      operation,
      jwt,
      allows: (scope) => scope.allowsCustomOperation(operation),
    );
    final tableRules = await _customTableRules(table, operation, jwt);

    if (!tableRules.canAccess) {
      throw TableAccessDeniedException(table: table, operation: operation);
    }

    // See [_requireTableAccess] for why this is assigned rather than only set.
    _skipRowChecks['$table|${_jwtCacheKey(jwt)}'] = tableRules.skipRowChecks;
  }

  Future<TableRulesResponse> _customTableRules(
    String table,
    String operation,
    Jwt? jwt,
  ) async {
    final cacheKey = '$table|$operation|${_jwtCacheKey(jwt)}';
    if (_cachedTableRules(cacheKey) case final cached?) {
      return cached;
    }

    final rules = await _dispatchRules<TableRulesResponse>(
      TableRulesRequest(table: table, operation: operation, jwt: jwt),
    );

    final response =
        rules ??
        TableRulesResponse(
          id: '-1',
          table: table,
          operation: operation,
          canAccess: false,
        );
    _cacheTableRules(cacheKey, response);
    return response;
  }

  Future<RowRulesResponse> _rowRules(
    String table,
    RowOperation operation,
    Map<String, dynamic> data,
    Jwt? jwt, {
    List<Update> updates = const [],
  }) async {
    if (_skipRowChecks['$table|${_jwtCacheKey(jwt)}'] == true) {
      return RowRulesResponse(
        id: '-1',
        table: table,
        operation: operation.name,
        canPerform: true,
      );
    }

    final rules = await _dispatchRules<RowRulesResponse>(
      RowRulesRequest(
        table: table,
        operation: operation.name,
        data: data,
        updates: updates,
        jwt: jwt,
      ),
    );

    return rules ??
        RowRulesResponse(
          id: '-1',
          table: table,
          operation: operation.name,
          canPerform: false,
        );
  }

  Future<void> _requireRowAccess(
    String table,
    RowOperation operation,
    Map<String, dynamic> data,
    Jwt? jwt, {
    List<Update> updates = const [],
  }) async {
    final result = await _rowRules(
      table,
      operation,
      data,
      jwt,
      updates: updates,
    );
    if (result.canPerform case false) {
      throw RowAccessDeniedException(
        table: table,
        operation: operation.toString(),
      );
    }
  }

  /// Batch equivalent of [_requireRowAccess] for multi-row reads.
  ///
  /// One rules-worker round-trip for the whole page instead of N sequential
  /// hops. Preserves fail-closed semantics: any denied row fails the call.
  /// Skipped entirely when table rules reported [TableRulesResponse.skipRowChecks].
  Future<void> _requireRowsAccess(
    String table,
    RowOperation operation,
    List<Map<String, dynamic>> rows,
    Jwt? jwt, {
    List<Update> updates = const [],
  }) async {
    if (rows.isEmpty) return;
    if (_skipRowChecks['$table|${_jwtCacheKey(jwt)}'] == true) return;

    final response = await _dispatchRules<BatchRowRulesResponse>(
      BatchRowRulesRequest(
        table: table,
        operation: operation.name,
        rows: rows,
        updates: updates,
        jwt: jwt,
      ),
    );

    final allowed = response?.canPerform;
    if (allowed == null || allowed.length != rows.length) {
      throw RowAccessDeniedException(
        table: table,
        operation: operation.toString(),
      );
    }

    for (final canPerform in allowed) {
      if (!canPerform) {
        throw RowAccessDeniedException(
          table: table,
          operation: operation.toString(),
        );
      }
    }
  }

  /// [rows] reduced to the ones [jwt] may perform [operation] on.
  ///
  /// The filtering counterpart to [_requireRowsAccess], for the streams. A
  /// one-shot read can fail the whole call when any row is denied, because the
  /// caller asked one question and gets one answer. A stream cannot: it is a
  /// long-lived subscription over a result set the caller does not control, so
  /// a row arriving that this caller may not see is an ordinary event, not an
  /// error. Tearing the stream down would also hand back a signal of its own --
  /// "something you cannot see just changed".
  ///
  /// Fails closed on a malformed or missing response, exactly as
  /// [_requireRowsAccess] does: no verdict means no rows.
  Future<List<Map<String, dynamic>>> _filterRowsAccess(
    String table,
    RowOperation operation,
    List<Map<String, dynamic>> rows,
    Jwt? jwt, {
    List<Update> updates = const [],
  }) async {
    if (rows.isEmpty) return const [];
    if (_skipRowChecks['$table|${_jwtCacheKey(jwt)}'] == true) return rows;

    final response = await _dispatchRules<BatchRowRulesResponse>(
      BatchRowRulesRequest(
        table: table,
        operation: operation.name,
        rows: rows,
        updates: updates,
        jwt: jwt,
      ),
    );

    final allowed = response?.canPerform;
    if (allowed == null || allowed.length != rows.length) {
      return const [];
    }

    return [
      for (final (index, row) in rows.indexed)
        if (allowed[index]) row,
    ];
  }

  /// A `where` matching exactly [authorized] and nothing else.
  ///
  /// Every mutating path here reads the rows it is about to change, runs row
  /// rules over that set, and then issues the write. The write used to replay
  /// the caller's `where` — which is a *different question* than the one the
  /// rules answered, and the two came apart in both directions:
  ///
  ///  - `PATCH /db` reads with `LIMIT 1` (one row authorized) and the `UPDATE`
  ///    it then issued carried no limit at all, so every row matching the
  ///    `where` was written. One row checked, three rewritten.
  ///  - `DELETE /db` authorized the newest row (the pre-read orders by
  ///    `created_at DESC LIMIT 1`) while the delete's `LIMIT 1` subquery had no
  ///    `ORDER BY`, so it removed whichever row SQLite reached first.
  ///
  /// Keying the write to the ids that were actually adjudicated closes both,
  /// and closes the race between the two statements as well: a row inserted
  /// after the read can no longer match a write authorized before it existed.
  ///
  /// Refuses rather than falling back when the rows cannot be identified. A
  /// fallback here would be the unconstrained write this exists to prevent, and
  /// it would take effect exactly on the tables nobody checked.
  Future<Where> _authorizedRowsWhere(
    String table,
    List<Map<String, Object?>> authorized,
  ) async {
    final idColumn = await _cachedColumnName(table, .id);
    if (idColumn == null) {
      throw StateError(
        'Cannot constrain a write on "$table" to the rows its rules '
        'authorized: the table has no id column to key them by.',
      );
    }

    final ids = [
      for (final row in authorized)
        if (row[idColumn] case final Object id) id,
    ];

    if (ids.length != authorized.length) {
      throw StateError(
        'Cannot constrain a write on "$table" to the rows its rules '
        'authorized: ${authorized.length - ids.length} of '
        '${authorized.length} rows have no "$idColumn" value.',
      );
    }

    // An empty set renders as `1 = 0` (see `WhereSql`), so a write authorized
    // against no rows matches no rows -- rather than degenerating into a
    // clause that matches all of them.
    return In(idColumn, ids);
  }

  /// Custom-operation counterpart of [_requireRowAccess] — [operation] is an
  /// arbitrary name (`TableOperations.custom`), not a [RowOperation].
  Future<void> _requireCustomRowAccess(
    String table,
    String operation,
    Map<String, dynamic> data,
    Jwt? jwt, {
    List<Update> updates = const [],
  }) async {
    if (_skipRowChecks['$table|${_jwtCacheKey(jwt)}'] == true) return;

    final rules = await _dispatchRules<RowRulesResponse>(
      RowRulesRequest(
        table: table,
        operation: operation,
        data: data,
        updates: updates,
        jwt: jwt,
      ),
    );

    if ((rules?.canPerform ?? false) case false) {
      throw RowAccessDeniedException(table: table, operation: operation);
    }
  }

  Future<PerformOperationResponse> _getOperation(
    OperationRequest request,
  ) async {
    final cacheKey = _operationCacheKey(request);
    if (cacheKey != null) {
      final cached = _operationCache[cacheKey];
      if (cached != null) return cached;
    }

    final response = await _dispatchOperation<PerformOperationResponse>(
      request,
    );
    if (cacheKey != null) {
      _operationCache[cacheKey] = response;
    }
    return response;
  }

  /// Cached [GetColumnNameRequest] results (including `null` = column absent).
  Future<String?> _cachedColumnName(String table, ColumnName columnName) async {
    final key = '$table|${columnName.name}';
    if (_columnNameCache.containsKey(key)) {
      return _columnNameCache[key];
    }

    final response = await _dispatchOperation<ColumnNameResponse>(
      GetColumnNameRequest(table: table, columnName: columnName),
    );
    return _columnNameCache[key] = response.name;
  }

  /// No-ops when the project has no extension handlers registered.
  ///
  /// The one place a hook's deliberate refusal is recovered: a
  /// [HookRefusedException] from a `before*` hook, or a
  /// [SignUpDeclinedException] from `beforeSignUp`. In-process they arrive as
  /// the real objects and pass straight through. From a worker they arrive as
  /// a [MessageHandlerFailedException] whose structured `refusal` field the
  /// worker set (see `worker_refusal.dart`), and are rebuilt here with the
  /// hook's own stack trace. Every other failure is rethrown untouched, so a
  /// hook that crashed stays a 500.
  Future<void> _runExtension(ExtensionRequest request) async {
    try {
      if (HostWorkerRegistries.useInProcessExtensions) {
        await HostWorkerRegistries.extensions!.dispatch(request);
        return;
      }
      if (!_detectProjectExtensions()) {
        return;
      }
      await _extensions.send<NoActionExtensionResponse>(request);
    } on MessageHandlerFailedException catch (e, stack) {
      if (decodeWorkerRefusal(e.refusal) case final refusal?) {
        final hookStack = switch (e.causeStackTrace) {
          final String trace => StackTrace.fromString(trace),
          null => stack,
        };
        Error.throwWithStackTrace(refusal, hookStack);
      }
      rethrow;
    }
  }

  /// Runs an `after*Success` hook, whose write has already committed.
  ///
  /// The row is saved by the time this runs, so a hook that throws or a worker
  /// that times out cannot undo it. Failing the request here told the client
  /// its write was lost when it was not, and a retry then collided with the
  /// row it had already made. The failure is logged instead, and the writes
  /// that hook queued before failing are dropped, as they always were: a hook
  /// that did not finish should not have half of its effects applied.
  Future<void> _runAfterSuccessExtension(ExtensionRequest request) async {
    final queued = mutations.count;
    try {
      await _runExtension(request);
    } catch (e, stack) {
      mutations.discardFrom(queued);
      logger.error(
        '$_prefix: ${request.runtimeType} failed after the write was saved; '
        "the write stands and the hook's queued writes were dropped",
        e,
        stack,
      );
    }
  }

  bool _detectProjectExtensions() {
    if (HostWorkerRegistries.hasExtensions) {
      return _hasProjectExtensions = true;
    }
    if (_hasProjectExtensions case final cached?) {
      return cached;
    }

    if (InternalDbArtifacts.extensions.isNotEmpty) {
      return _hasProjectExtensions = true;
    }

    // The compiled worker is what a deployed/built server actually ships and
    // spawns -- a `zonai build` bundle (or the scratch-dir shape used by
    // integration tests) has no `lib/` source tree at all, so checking only
    // the source directory below would report "no extensions" and silently
    // skip every beforeCreate/beforeUpdate hook.
    if (fs.file(settings.compiledExtensionsPath).existsSync()) {
      return _hasProjectExtensions = true;
    }

    final dir = fs.directory(settings.extensionsPath);
    if (dir.existsSync()) {
      for (final entity in dir.listSync(recursive: true)) {
        if (entity is File && entity.path.endsWith('.dart')) {
          return _hasProjectExtensions = true;
        }
      }
    }

    logger.warn(
      'No extensions detected (checked ${settings.compiledExtensionsPath} '
      'and ${settings.extensionsPath}) -- beforeCreate/beforeUpdate hooks '
      'will not run for this process',
      prefix: _prefix,
    );
    return _hasProjectExtensions = false;
  }

  String? _operationCacheKey(OperationRequest request) {
    // Only cache pure SQL-build reads — mutation SQL often embeds row values.
    return switch (request) {
      CountOperationRequest(:final table, :final where, :final jwt) =>
        'count|$table|${jsonEncode(where?.toJson())}|${_jwtCacheKey(jwt)}',
      ListOperationRequest(
        :final table,
        :final where,
        :final limit,
        :final offset,
        :final orderBy,
        :final groupBy,
        :final jwt,
      ) =>
        'list|$table|${jsonEncode(where?.toJson())}|$limit|$offset|'
            '${jsonEncode([for (final term in orderBy ?? const <OrderByTerm>[]) term.toJson()])}|$groupBy|${_jwtCacheKey(jwt)}',
      ReadOperationRequest(:final table, :final where, :final jwt) =>
        'read|$table|${jsonEncode(where.toJson())}|${_jwtCacheKey(jwt)}',
      _ => null,
    };
  }

  /// Identity of a [jwt] for caching purposes: two tokens share a key only if
  /// every input a rule can read is the same.
  ///
  /// It used to be `userId|isAdmin|canEdit`, which is not the whole token. Two
  /// consequences, both silent:
  ///
  ///  - `claims` was ignored, so a rule reading `jwt.claims['role']` was
  ///    decided once and that verdict served every later token for the same
  ///    user — a claim revoked between two requests kept working.
  ///  - `table` was ignored, so in an app with more than one auth collection,
  ///    user `1` of `admins` and user `1` of `customers` collided outright and
  ///    got each other's decisions.
  String _jwtCacheKey(Jwt? jwt) {
    if (jwt == null) return '';
    // Two API tokens with the same admin flags and the same claims are the
    // same key by every field below -- `table` and `userId` are the shared
    // `__api_token__` sentinel for an unbound one. So the token id has to be
    // in the key, or one token's rule verdict (and its `skipRowChecks`) is
    // served to another with a different scope.
    final apiToken = jwt is ApiTokenJwt ? jwt.tokenId.value : '';
    // The session, not only the user. A rule may read anything on the token
    // -- `isAnonymous`, `jwt.user` -- and upgrading an anonymous account keeps
    // its user id while changing both. Keyed by the id alone, the upgraded
    // account was answered from its anonymous session's verdicts for the
    // rest of the TTL. Every sign-in and every upgrade mints a new session,
    // so the session id makes those verdicts unreachable. `isAnonymous` is
    // named as well because it is re-derived from the session record rather
    // than read off the token.
    return '${jwt.table}|${jwt.userId.value}|${jwt.jwtId.value}'
        '|${jwt.isAnonymous}|${jwt.admin.isAdmin}'
        '|${jwt.admin.canEdit}|${jsonEncode(jwt.claims)}|$apiToken';
  }

  Never _throwDatabaseError(
    Object? error, {
    required String table,
    required CrudException Function([Object? cause]) failure,
  }) {
    if (error == null) {
      throw failure(null);
    }

    throw mapDatabaseError(
      error,
      table: table,
      orElse: (cause) => failure(cause),
    );
  }

  Future<Map<String, Object?>> _sanitizeRow(
    String table,
    Map<String, Object?> row, {
    Jwt? jwt,
  }) async {
    final rows = await _sanitizeRows(table, [row], jwt: jwt);
    return rows.single;
  }

  /// Strips every secret column from [rows] before they reach a client.
  ///
  /// [jwt] no longer buys an exemption. It used to: an admin (or any token with
  /// `canEdit`) was handed the raw column, on the reasoning that the admin edit
  /// UI needs to see what it is editing. It does not — a `PasswordColumn` holds
  /// an Argon2 hash, which no UI can render or round-trip, and `/db/list` as an
  /// admin-flagged reader put that hash in the response body. An offline
  /// cracking target is worth more to an attacker than the account it came
  /// from, because people reuse passwords across systems this one never sees.
  ///
  /// The metadata round trip below still passes `preserveSecrets: true`, but it
  /// sends an empty object: it asks which columns are secret, it does not ask
  /// for their values.
  ///
  /// [keepReadableSecrets] is server code's opt-in (a worker's
  /// `get(..., includeSecrets: true)`): `$.secret` values stay, and every other
  /// secret column, a password hash above all, is still stripped.
  ///
  /// The opt-in is ignored on a framework table. `_api_tokens.token_hash` and
  /// `_anonymous_credentials.secret_hash` are `$.secret` columns whose tables
  /// an admin may read, and a cron job's `CronJwt` is an admin: honoring the
  /// flag there would hand server code every credential hash. Those values
  /// are the framework's, not the app's, so no `get` ever returns them.
  Future<List<Map<String, Object?>>> _sanitizeRows(
    String table,
    List<Map<String, Object?>> rows, {
    Jwt? jwt,
    bool keepReadableSecrets = false,
  }) async {
    if (rows.isEmpty) {
      return const [];
    }

    final meta = await _sanitizeMetaFor(table);
    final strip = {...meta.secretColumns}
      ..removeAll(
        keepReadableSecrets && !InternalDbArtifacts.tableNames.contains(table)
            ? meta.readableSecretColumns
            : const [],
      );
    final cleaned = <Map<String, Object?>>[
      for (final row in rows)
        {
          for (final MapEntry(:key, :value) in row.entries)
            if (!strip.contains(key)) key: value,
        },
    ];
    return _resolvePhotoFields(cleaned, meta.photoColumns);
  }

  Future<
    ({
      List<String> secretColumns,
      List<String> readableSecretColumns,
      List<String> photoColumns,
    })
  >
  _sanitizeMetaFor(String table) async {
    final cached = _sanitizeMetaCache[table];
    if (cached != null) return cached;

    // Warm the cache with a metadata-only round trip (empty object, keep secrets).
    final response = await _dispatchOperation<SanitizeOperationResponse>(
      SanitizeOperationRequest(
        table: table,
        objects: const [{}],
        preserveSecrets: true,
      ),
    );
    return _sanitizeMetaCache[table] = (
      secretColumns: response.secretColumns,
      readableSecretColumns: response.readableSecretColumns,
      photoColumns: response.photoColumns,
    );
  }

  Future<List<_SideEffect>> _getEffect(MutationRequest mut) async {
    switch (mut) {
      case final DeleteRecordRequest mut:
        final (objects, :deleteOperation) = await _deleteOperation(
          mut.table,
          DeletePayload(where: mut.where, limit: mut.limit),
          mut.jwt,
        );

        if (objects.isEmpty) {
          return [];
        }

        logger.trace('(SIDE EFFECT) Deleting records: ${objects.length}');

        return [
          _DeleteSideEffect(
            request: mut,
            objects: objects,
            operation: deleteOperation,
          ),
        ];

      // perform operation
      case final UpdateRecordRequest mut:
        final (
          objects,
          :refetchOperation,
          :updateOperation,
        ) = await _updateOperation(
          mut.table,
          UpdatePayload(where: mut.where, updates: mut.updates),
          mut.jwt,
        );

        // `refetchOperation` is null exactly when nothing matched, which
        // `objects.isEmpty` already covers -- the check is here so the field
        // below can stay non-nullable rather than defer the question.
        if (objects.isEmpty || refetchOperation == null) {
          return [];
        }

        logger.trace('(SIDE EFFECT) Updating records: ${objects.length}');

        return [
          _UpdateSideEffect(
            request: mut,
            before: objects,
            operation: updateOperation,
            refetchOperation: refetchOperation,
          ),
        ];

      case final CreateRecordRequest mut:
        if (mut.objects.isEmpty) {
          return [];
        }

        await _requireTableAccess(mut.table, .create, mut.jwt);
        final futures = <Future<_CreateSideEffect>>[];
        for (final object in mut.objects) {
          final operation = _createOperation(
            mut.table,
            CreatePayload(object: object),
            mut.jwt,
          );

          futures.add(
            operation.then(
              (value) => _CreateSideEffect(request: mut, operation: value),
            ),
          );
        }

        logger.debug('(SIDE EFFECT) Creating records: ${mut.objects.length}');

        return await Future.wait(futures);
    }
  }

  Future<(Object? error, OperationResult? result)> _execute(
    (String, List<Object?>) query,
  ) async {
    await open();

    final db = this.db;
    if (db == null) {
      throw const DatabaseNotOpenException();
    }

    // Deliberately does NOT touch the queued worker mutations. It used to
    // extract the whole queue here and then run
    // `effects.whereType<PerformOperationResponse>()` over a `List<_SideEffect>`
    // -- a type none of its elements has -- so every write a `before*` hook
    // queued was drained by the next query (reads included) and dropped.
    // Nothing failed and nothing logged.
    //
    // The queue belongs to [_executeEffects], which every mutating path calls
    // after its main write and which already does what this could not: runs
    // each effect's own rules and hooks, and drains what those queue in turn.
    // Consequence: a before-hook's write commits after the main write, not in
    // its transaction -- and if the main write fails, the caller throws before
    // reaching [_executeEffects], so the queued write never lands.
    DatabaseResult? result;
    try {
      await db.transaction((tx) async {
        final (q, v) = query;
        result = await tx.execute(q, v);
      });
    } catch (e) {
      return (e, null);
    }

    return (null, OperationResult(result));
  }

  /// Commits the queued worker writes, and the writes their hooks queue in
  /// turn. [onWritten] hears each table's rows as their transaction commits:
  /// one per created row, and the rows an update or delete matched.
  Future<void> _executeEffects({
    void Function(String table, String action, int rows)? onWritten,
  }) async {
    final db = this.db;
    if (db == null) {
      throw const DatabaseNotOpenException();
    }

    const maxIterations = 10;
    var iterations = 0;
    List<MutationRequest> remainingEffects = mutations.extract;
    while (remainingEffects.isNotEmpty && iterations < maxIterations) {
      logger.trace(
        'Executing effects: ${remainingEffects.length} (iterations: $iterations)',
        prefix: _prefix,
      );
      final List<List<_SideEffect>> groupedEffects;
      try {
        groupedEffects = await Future.wait([
          for (final mut in remainingEffects) _getEffect(mut),
        ]);
      } on HookRefusedException catch (e, stack) {
        // A write a hook queued, refused by its table's `before*` hook. The
        // request's own write has already been saved by now, so answering
        // with the refusal's 4xx would tell the client nothing happened, and
        // a client that retries would write twice. It is a server error.
        Error.throwWithStackTrace(
          StateError(
            'A write queued by a hook was refused (${e.error.statusCode} '
            '${e.error.code}) after the request\'s own write was saved',
          ),
          stack,
        );
      }
      final effects = groupedEffects.expand((e) => e).toList();

      final operationResults = <_SideEffect, OperationResult>{};

      await db.transaction((tx) async {
        for (final effect in effects) {
          final result = await tx.execute(
            effect.operation.query,
            effect.operation.values,
          );
          operationResults[effect] = OperationResult(result);
        }
      });

      if (onWritten != null) {
        for (final effect in effects) {
          switch (effect) {
            case _CreateSideEffect(:final request):
              onWritten(request.table, 'create', 1);
            case _UpdateSideEffect(:final request, :final before):
              onWritten(request.table, 'update', before.length);
            case _DeleteSideEffect(:final request, :final objects):
              onWritten(request.table, 'delete', objects.length);
          }
        }
      }

      for (final effect in effects) {
        switch (effect) {
          case _DeleteSideEffect():
            await _postDelete(
              effect.request.table,
              effect.request.jwt,
              objects: effect.objects,
            );
          case _CreateSideEffect():
            final rows = operationResults[effect]?.rows ?? const [];
            final raw = rows.isEmpty ? null : rows.first.toMap();
            if (raw != null) {
              final created = await _sanitizeRow(
                effect.request.table,
                raw,
                jwt: effect.request.jwt,
              );
              await _postCreate(
                effect.request.table,
                effect.request.jwt,
                object: created,
              );
            } else {
              logger.error('(SIDE EFFECT) Unexpected error during create');
            }
          case _UpdateSideEffect(:final refetchOperation):
            // `updateResult.rows` always returns empty, need to refetch the
            // records -- keyed by the ids read before the write, never by
            // replaying the where. See `_refetchOperation`: a `mutate.update`
            // that rewrites the column it matched on would otherwise read back
            // nothing and hand `_postUpdate` a before/after pair of different
            // lengths.
            final (_, updatedResult) = await _execute((
              refetchOperation.query,
              refetchOperation.values,
            ));

            final afterRows = updatedResult?.rows
                .map((e) => e.toMap())
                .toList();

            if (afterRows != null) {
              final after = await _sanitizeRows(
                effect.request.table,
                afterRows,
                jwt: effect.request.jwt,
              );

              await _postUpdate(
                effect.request.table,
                effect.request.jwt,
                before: effect.before,
                after: after,
              );
            } else {
              logger.error('(SIDE EFFECT) Unexpected error during update');
            }
        }
      }

      remainingEffects = mutations.extract;
      iterations++;
    }
  }

  Stream<OperationResult> _stream(String query, List<Object?> values) async* {
    await open();

    final db = this.db;
    if (db == null) {
      throw const DatabaseNotOpenException();
    }

    try {
      logger.verbose('Streaming query: $query', prefix: _prefix);
      final stream = _resqlite.streamQuery(query, values);
      await for (final result in stream) {
        yield OperationResult(result);
      }

      logger.verbose('Stream completed: $query', prefix: _prefix);
    } catch (e) {
      logger.error('Error streaming query: $query');
    }
  }
}

sealed class _SideEffect {
  const _SideEffect({required this.operation});

  final PerformOperationResponse operation;
}

class _DeleteSideEffect extends _SideEffect {
  const _DeleteSideEffect({
    required this.request,
    required super.operation,
    required this.objects,
  });

  final DeleteRecordRequest request;
  final List<Map<String, Object?>> objects;
}

class _CreateSideEffect extends _SideEffect {
  const _CreateSideEffect({required this.request, required super.operation});

  final CreateRecordRequest request;
}

class _UpdateSideEffect extends _SideEffect {
  const _UpdateSideEffect({
    required this.request,
    required this.refetchOperation,
    required this.before,
    required super.operation,
  });

  final PerformOperationResponse refetchOperation;
  final UpdateRecordRequest request;
  final List<Map<String, Object?>> before;
}
