---
title: "Side Effects: get"
description: Reading rows from any table inside an extension or cron job.
---

`get` is a side-effect API for reading rows from any table inside an extension hook or cron job. Unlike `mutate`, it runs immediately: you `await` it and get the rows as they are now. Writes you queued with `mutate` earlier in the same hook have not happened yet, so `get` does not see them.

Reads act as the hook's `jwt` (in a cron job, `CronJwt`) without you passing it. Pass `jwt:` explicitly to read as a different identity.

## get.one

Fetches a single row matching a condition. Returns `null` if no row matches:

```dart in:extension-comment
@override
Future<void> afterCreateSuccess(Comment comment, Jwt? jwt) async {
  final post = await get.one(
    tableName: 'posts',
    where: Eq('id', comment.postId.value),
  );

  if (post != null) {
    logger.info('Comment added to post: ${post['title']}');
  }
}
```

## get.many

Fetches multiple rows. Returns an empty list if none match:

```dart in:extension-user
@override
Future<void> beforeDelete(User user, Jwt? jwt) async {
  final orders = await get.many(
    tableName: 'orders',
    where: Eq('user_id', user.id.value),
    limit: 1,
  ) ?? [];

  if (orders.isNotEmpty) {
    throw const HttpError.conflict(
      code: 'user_has_orders',
      message: 'Cannot delete user with orders',
    );
  }
}
```

Optional `limit` and `offset` parameters support pagination.

## Return Type

`get.one` returns `Future<Map<String, Object?>?>` and `get.many` returns `Future<List<Map<String, Object?>>?>`. The results are untyped maps — access fields with `['fieldName']` notation, not dot-property access:

```dart in:side-effects
final row = await get.one(tableName: 'users', where: Eq('id', userId));
final email = row?['email'] as String?;
```

## The Where Clause

`Eq('column', value)` is the simplest condition. More complex queries can be composed using `And`, `Or`, `Gt`, `Lt`, and other `Where` constructors.

## Rules Apply

`get` calls enforce the same table and row rules as a client read, using the hook's JWT. If the requesting user cannot view a table, a `get` call for that table inside an extension will be denied.

## Secret Columns

A `$.secret` column is stripped from every row a client reads, and from `get` too unless you ask for it. Pass `includeSecrets: true` to `get.one` or `get.many` to keep its values. Use it for a value a client may write but only server code may read, such as a payment processor's token that a cron job charges against:

```dart in:side-effects
final request = await get.one(
  tableName: 'payment_requests',
  where: Eq('user_id', userId),
  includeSecrets: true,
);
final token = request?['processor_token'] as String?;
```

- **Only server code can ask.** The flag travels from your hook or cron job to the server over the worker channel. No HTTP request can set it.
- **Rules still apply.** The read is checked as the hook's JWT (in a cron job, `CronJwt`), the same as without the flag.
- **A `$.password` column is never returned,** with or without the flag. It holds a hash, which server code has no use for.
- **A framework table's secrets are never returned.** The flag is for your own tables. On a built-in table such as `_api_tokens` or `_anonymous_credentials` it is ignored, and their credential hashes stay stripped.
- **You still can't filter on a secret column.** Look the row up by another column, as above.
- **Whatever you return reaches the client.** Don't put the value in an operation's response or a hook's error message.

A server older than this release ignores the flag, and the column is stripped as before.

## Common Uses

- Fetch the user row to personalize an email after a sign-up
- Check for related rows before allowing a deletion
- Load additional context before sending a notification
- Fetch rows that need processing in a cron job
