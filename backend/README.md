# Stabilis bank-sync service

A small read-only Plaid backend for Margin. The iOS app never receives Plaid secrets or long-lived access tokens.

## Security boundary

- Plaid Link handles bank credentials, OAuth, and MFA.
- The app receives a short-lived Link token and returns a one-time public token.
- This service exchanges the public token, encrypts the access token with AES-256-GCM, and stores it server-side.
- Every account/sync/disconnect route requires a signed user session.
- Only `transactions` is requested. Transfer, payment, identity, investments, and liabilities permissions are not requested.
- No access token, Plaid secret, or bank credential is returned to the app or written to logs.
- When a bank login expires, sync returns 409 and the connection is flagged `requiresAttention`; `POST /v1/plaid/link-token` with `{ "itemId" }` returns an update-mode token to repair it.
- A sync fetches at most 20 pages (10,000 changes). Beyond that it saves its progress and returns `hasMore: true`; call sync again to continue. The cursor the update began from is kept, so a `TRANSACTIONS_SYNC_MUTATION_DURING_PAGINATION` restart begins there, as Plaid requires, and replaces whatever that unfinished update had saved. A sync that finishes after a newer one of the same Item is discarded rather than rolling the cursor back.
- `TOKEN_ENCRYPTION_KEY` is required in every environment, and `PLAID_ENV` must be `sandbox` or `production` (Plaid retired `development`).

## Routes

All JSON. Errors are `{ "error": string, "code"?: string }`. `code` is only ever a Plaid-style upper-case code (for example `ITEM_LOGIN_REQUIRED`): passed through for 4xx errors and for Plaid's own errors, never for other 5xx.

| Route | Auth | Body | Success |
| --- | --- | --- | --- |
| `GET /health` | none | | `200 { ok, plaidEnvironment, credentialsConfigured, appleRevocation }` (`on`, `off`, `misconfigured`, or `rejected` when Apple turned the credentials down); `503` with `ok: false`, and the reason in the log, when the data file can't be read or the encryption key isn't the one its tokens were saved with; `200` with `ok: false` when it can be read but not written |
| `POST /v1/auth/apple` | none | `{ identityToken, nonce, authorizationCode? }` | `200 { sessionToken, expiresAt, userId }` |
| `POST /v1/plaid/link-token` | bearer | `{ itemId? }` | `200 { linkToken, expiration }` |
| `POST /v1/plaid/exchange` | bearer | `{ publicToken, institutionName? }` | `201 { itemId, institutionName, accounts }` |
| `GET /v1/plaid/accounts` | bearer | | `200 { connections }`; with `?refresh=1`, balances are fetched from Plaid first and each connection has `balancesStale` (true when its bank couldn't be reached and the balances are the saved ones) |
| `POST /v1/plaid/sync` | bearer | `{ itemId }` | `200 { added, modified, removed, hasMore, accounts, transactions }` |
| `DELETE /v1/plaid/connections/:itemId` | bearer | | `200 { disconnected: true }` |
| `DELETE /v1/account` | bearer | | `200 { deleted: true }` |
| `DELETE /v1/session` | bearer | | `200 { signedOut: true }` |
| `POST /v1/ask` | bearer | `{ question, context }` | `200 { answer }` |

### Sign in with Apple → Margin session

`POST /v1/auth/apple` takes the identity token from `ASAuthorizationAppleIDCredential` and the **raw** nonce the app generated (the app sends `sha256(nonce)` hex to Apple). The service verifies the token's RS256 signature against Apple's JWKS (`https://appleid.apple.com/auth/keys`, cached for an hour; concurrent requests share one fetch, an unknown `kid` triggers at most one refetch per minute, and if Apple is unreachable the cached keys keep being used), `iss`, `aud` (= `APPLE_BUNDLE_ID`), `exp`, `iat` (no more than 10 minutes in the future or 1 day old), the hashed `nonce` (required), and `sub`. Each identity token is single use: its nonce is remembered (in memory, per process) until the token expires, and a replay gets `401`. It then mints an HS256 session JWT signed with `MARGIN_JWT_SECRET` (`sub = "apple:<Apple sub>"`, `gen` = the user's current session generation, `iat`, `iss`/`aud` from `MARGIN_JWT_ISSUER`/`MARGIN_JWT_AUDIENCE`, `exp` after `MARGIN_SESSION_TTL_DAYS`), which every bearer route accepts.

- `authorizationCode` (optional, string ≤ 1024 chars) is the `ASAuthorizationAppleIDCredential.authorizationCode`. When `APPLE_TEAM_ID`, `APPLE_KEY_ID` and `APPLE_PRIVATE_KEY` are set, it is exchanged at `https://appleid.apple.com/auth/token` (ES256 client secret). Apple's refresh token is stored encrypted on the user record, so account deletion can revoke it, only when the `sub` of the `id_token` Apple returns for that code matches the verified identity token's `sub`; otherwise a warning is logged and nothing is stored. (The `id_token` payload is decoded without re-verifying its signature: it comes straight from Apple over TLS in answer to our client-authenticated request.) A failed exchange is logged and does not fail sign-in.
- `400` missing `identityToken` (≤ 4096 chars) or `nonce` (≤ 128 chars), or an invalid `authorizationCode`
- `401` "Apple sign-in could not be verified" for any token problem
- `503` "Sign in with Apple is not configured" without `APPLE_BUNDLE_ID` or a 32+ character `MARGIN_JWT_SECRET`; `503` when Apple's keys can't be fetched

### Sessions and revocation

Every bearer route rejects an ended session with `401` "Your session has ended. Sign in again." (with `code: "NO_CONNECTIONS"` when the user has no banks connected, for example after deleting the account). Each user has a **session generation**: an integer, 0 until the user first revokes, kept outside the user record (so it outlives account deletion) and bumped by one, atomically, by every revocation. A session is valid only while its `gen` claim equals the current generation; a token without `gen` (for example one from an external issuer) counts as generation 0, so it stops working the first time its user revokes. No clocks are involved: signing in again right after a revocation works, and a second revocation in the same second still ends that new session.

Data files written by the earlier timestamp scheme still load: every user listed in their `revocations` starts at generation 1 (so sessions minted before the upgrade stay ended for users who had revoked, and those users sign in again), and the old field is dropped on the next write.

- `DELETE /v1/session` signs the caller out everywhere (bumps the generation, ending all of that user's sessions issued so far).
- `MARGIN_SESSION_TTL_DAYS` is 1–90 (default 30).

### Account deletion

`DELETE /v1/account` is resumable: the caller's session stays valid until the very last step, so after any failure the app retries the same request.

1. The user record is marked `deleting`. From then on a link (`POST /v1/plaid/exchange`) is refused with `409` "Account is being deleted" and the just-exchanged Item is removed at Plaid, so nothing billed is left behind. The flag is cleared if deletion fails or the service restarts, so an abandoned deletion doesn't block new links; a retry sets it again.
2. Each linked Item is revoked at Plaid (`/item/remove`; Items Plaid already forgot are treated as removed) and deleted locally. Any other Plaid failure stops the request with that error; the remaining Items and the session are kept.
3. A stored Apple refresh token is revoked at `https://appleid.apple.com/auth/revoke`. If that fails, or Apple credentials aren't configured, the encrypted token moves to a top-level `pendingAppleRevocations` queue (`{ token, queuedAt }`, outliving the user record) and deletion continues. The server goes through the queue at start and then hourly: with Apple credentials it tries each entry again and drops it once Apple accepts it. With or without them, an entry is dropped with a warning after 30 days. An Apple refresh token from a sign-in that lands mid-deletion goes straight to that queue.
4. One atomic store step deletes the user record and bumps the session generation together, ending every session; it refuses with `409` if an Item is somehow still stored, so an Item is never dropped without being revoked at Plaid.

Deleting an account with no data also returns `200`. A link that completes after its session ended is refused with `401` and its Item is likewise removed at Plaid.

### Sorting transactions

`POST /v1/sort` (bearer) asks Claude what up to 50 saved bank transactions are. Body: `transactions` (`[{ id, ledger }]`, ledger `personal` or `business`), `personalCategories`, `businessCategories`, `incomeTypes` (names, ≤ 100 each of ≤ 80 characters) and optional `examples` (≤ 30 of `{ description, amount, type }`). Answers `200 { sorted: [{ id, ledger, kind, category, sure }] }`, where `kind` is `expense`, `income`, `pay`, `refund` or `transfer`.

- Only ids come from the phone; descriptions and amounts are looked up in what the service has for that person. Runs of four or more digits are removed, and account names, last four digits and balances are never sent.
- An answer is dropped unless its kind fits the transaction and its category is one of the names sent, so the list can be shorter than the request.
- `429` after 100 requests per user in a rolling 24 hours, or when the shared `ASK_DAILY_GLOBAL_LIMIT` is used up; requests that cost nothing hand their slots back. `502` upstream failure or an unfinished reply; `503` without `ANTHROPIC_API_KEY`.

### Ask Stabilis

`POST /v1/ask` sends the budget snapshot the phone computed (`context`, a plain JSON object at most 6 levels deep with at most 400 keys and array items in total, ≤ 8000 characters serialized) and a `question` (1–500 characters) to Claude, which explains the app's verdict in ≤ 120 words. The snapshot leaves the device and is sent to Anthropic, so disclose this in the privacy policy.

- `400` invalid `question` or `context`
- `422` "Stabilis can't help with that question." when Claude declines
- `429` "Daily question limit reached" after 30 questions per user in a rolling 24 hours (a question that fails with `429`, `503` or an unbilled `502` (not one that ran out of time) hands its per-user and global slots back; answers, `422` refusals, and billed replies with no usable text count); `429` "Ask Stabilis is at capacity today" after `ASK_DAILY_GLOBAL_LIMIT` (default 2000) questions across all users in a rolling 24 hours (both in memory, per process); `429` "Assistant is busy, try again shortly" when Anthropic rate-limits
- `502` upstream failure (including a reply cut off before any text); `503` "Ask Stabilis isn't configured" without `ANTHROPIC_API_KEY`

Each question is capped at `max_tokens: 3000` with `effort: "low"`, and a failed call is not retried. A reply cut off at the token cap returns the text written so far.

Ask Stabilis uses the official `@anthropic-ai/sdk` package, loaded only on the first question. Run `npm install` in `backend/` before enabling it; the other routes and the tests need no dependencies.

## Local tests

```bash
cd backend
npm test
```

## Production requirements

1. Create a Plaid account and request Production access.
2. Generate independent secrets:
   - `MARGIN_JWT_SECRET`: at least 32 random characters
   - `MARGIN_JWT_ISSUER`: your trusted authentication issuer
   - `MARGIN_JWT_AUDIENCE`: the bank API audience (for example `margin-bank-api`)
   - `TOKEN_ENCRYPTION_KEY`: `openssl rand -hex 32`. Keep a copy: saved bank connections open only with it, and with another one the service reports itself unhealthy and saves nothing new. If it is lost for good, start over: point `DATA_FILE` at a new file name on the same disk and change `MARGIN_JWT_SECRET` in the same deploy (sessions that were signed out are listed in the old file), sign in and connect the banks again, then remove the old Items in the Plaid dashboard
3. Provide `PLAID_CLIENT_ID` and the environment-specific `PLAID_SECRET` through the deployment platform's encrypted secret store.
   - `APPLE_BUNDLE_ID`: the iOS bundle identifier (required in production)
   - `APPLE_TEAM_ID`, `APPLE_KEY_ID`, `APPLE_PRIVATE_KEY`: a Sign in with Apple key (.p8 PEM, which must be a P-256 EC key; however its line breaks survived being pasted), so account deletion revokes the user's Apple tokens (App Store guideline 5.1.1(v)); set all three or none. A mistake here turns revocation off and is reported in the log and by `/health`; it doesn't stop the service
   - `MARGIN_SESSION_TTL_DAYS`: session lifetime in days (default 30, 1–90)
   - `ASK_DAILY_GLOBAL_LIMIT`: Ask Stabilis questions and sorting requests per rolling day across all users (default 2000)
   - `ANTHROPIC_API_KEY` (and optionally `ANTHROPIC_MODEL`, default `claude-sonnet-5-5`) to enable Ask Stabilis and sorting, after `npm install`
4. Replace the file store with a transactional managed database or mount encrypted persistent storage with backups.
5. User sessions come from `POST /v1/auth/apple`; never bundle `MARGIN_JWT_SECRET` in the app.
6. Configure an HTTPS domain and Plaid OAuth Universal Link.
7. Add a privacy policy (including that Ask Stabilis sends the budget snapshot, and sorting sends transactions, to Anthropic) and provider-required disclosures. In-app account deletion is `DELETE /v1/account`.
8. Verify Bank of America in Plaid Production Link with the account owner on a physical iPhone.

This repository intentionally contains no live credentials.
