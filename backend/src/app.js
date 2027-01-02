import http from 'node:http';
import { verifyBearerToken, signToken, isCurrentSession, sessionEnded } from './auth.js';
import { createAskLimiter, isAskContext } from './assistant.js';
import { readSortRequest, MAX_SORT } from './sorter.js';
import { idTokenSubject } from './apple.js';
import { MAX_SESSION_TTL_DAYS } from './config.js';
import { privacyPolicyHtml } from './privacy.js';

const json = (res, status, body) => { const data = JSON.stringify(body); res.writeHead(status, { 'content-type': 'application/json; charset=utf-8', 'content-length': Buffer.byteLength(data), 'cache-control': 'no-store', 'x-content-type-options': 'nosniff', 'referrer-policy': 'no-referrer' }); res.end(data); };
// toWellFormed: cutting an emoji in half leaves text the app's JSON decoder rejects, failing the whole response.
const cleanText = (value, max = 100) => typeof value === 'string' ? value.trim().slice(0, max).toWellFormed() : '';
const httpError = (status, message) => Object.assign(new Error(message), { status });
async function body(req) { let size = 0, chunks = []; for await (const chunk of req) { size += chunk.length; if (size > 32768) throw httpError(413, 'Request body too large'); chunks.push(chunk); } if (!chunks.length) return {}; try { return JSON.parse(Buffer.concat(chunks).toString('utf8')) ?? {}; } catch { throw httpError(400, 'Invalid JSON'); } }
const mapAccount = a => ({ id: a.account_id, name: cleanText(a.name), officialName: cleanText(a.official_name), type: a.type ?? 'other', subtype: a.subtype, mask: cleanText(a.mask, 8), currentBalance: a.balances?.current ?? null, availableBalance: a.balances?.available ?? null, currency: a.balances?.iso_currency_code || a.balances?.unofficial_currency_code || 'USD' });
const mapTransaction = t => ({ id: t.transaction_id, accountId: t.account_id, name: cleanText(t.merchant_name || t.name), amount: t.amount, currency: t.iso_currency_code || t.unofficial_currency_code || undefined, date: t.authorized_date || t.date, pending: Boolean(t.pending), category: t.personal_finance_category?.primary || 'GENERAL_MERCHANDISE' });
// Plaid no longer knows this Item, so there is nothing left to revoke remotely.
const ALREADY_REMOVED = new Set(['ITEM_NOT_FOUND', 'INVALID_ACCESS_TOKEN']);
// Also when the person took back access on their bank's website: only connecting it anew brings it back.
const GONE = new Set([...ALREADY_REMOVED, 'USER_PERMISSION_REVOKED']);
// Plaid's own messages are written for developers; these two need the person to do something.
const forPerson = error => !error.plaid ? error
  : GONE.has(error.code) ? Object.assign(httpError(409, 'This bank connection no longer works. Disconnect it and connect again.'), { code: error.code })
  : error.code === 'ITEM_LOGIN_REQUIRED' ? Object.assign(httpError(409, 'Your bank needs you to log in again. Tap Reconnect.'), { code: error.code }) : error;
// Plaid-style error codes only; numeric or system codes (23, ENOTDIR) never reach a client.
const ERROR_CODE = /^[A-Z][A-Z0-9_]{2,63}$/;
const publicCode = (error, status) => typeof error.code === 'string' && ERROR_CODE.test(error.code) && (status < 500 || error.plaid === true) ? error.code : undefined;
// The bank can't be reached again until the person logs in again or, for one Plaid no longer knows, connects it anew.
const NEEDS_PERSON = new Set(['ITEM_LOGIN_REQUIRED', ...GONE]);
const GLOBAL_ASK_KEY = '*';
// Ask failures that cost the user nothing useful (and, for 503/429, aren't billed): their quota slots are handed back.
// Failures that cost nothing (rate limits, outages, an upstream API error) hand their quota back; one that was or may be
// billed (error.billed: a reply with no usable text, or none in time) keeps it, or those could spend past the caps.
export const MAX_BANK_CONNECTIONS = 10;
// Requests to sort transactions per person per day, each with up to MAX_SORT of them.
export const SORT_DAILY_LIMIT = 100;
const ASK_UNCOUNTED = new Set([429, 502, 503]);
const APPLE_RETRY_MAX_AGE_MS = 30 * 24 * 60 * 60 * 1000;

// Retries Apple refresh-token revocations that failed during account deletion: an entry is dropped once Apple
// accepts it, kept when the retry fails, and dropped with a warning once it is 30 days old. Safe to overlap:
// without credentials (appleTokens null) entries only wait or expire;
// revoking twice is harmless and entries are dropped by identity.
export async function retryPendingAppleRevocations({ store, appleTokens, now = () => Date.now() }) {
  const done = [], result = { revoked: 0, kept: 0, expired: 0 };
  for (const entry of await store.pendingAppleRevocations()) {
    if (!(now() - Date.parse(entry.queuedAt) < APPLE_RETRY_MAX_AGE_MS)) { console.warn(`Giving up on an Apple token revocation queued at ${entry.queuedAt} (older than 30 days)`); done.push(entry); result.expired++; continue; }
    if (!appleTokens) { result.kept++; continue; }
    try { if (!entry.refreshToken) throw new Error('queued token could not be decrypted'); await appleTokens.revoke(entry.refreshToken); done.push(entry); result.revoked++; }
    catch (error) { console.warn(`Apple token revocation retry failed: ${error?.message || 'unknown error'}`); result.kept++; }
  }
  if (done.length) await store.dropPendingAppleRevocations(done);
  return result;
}

// apple/appleTokens/assistant/sorter are optional: without them their routes answer 503 (or, for appleTokens,
// Apple token exchange/revocation is skipped) and everything else works. `now` is injectable for tests.
export function createApp({ config, plaid, store, apple = null, appleTokens = null, assistant = null, sorter = null, askLimiter = createAskLimiter(), sortLimiter = createAskLimiter({ limit: SORT_DAILY_LIMIT }), askGlobalLimiter = createAskLimiter({ limit: config.askDailyGlobalLimit || 2000 }), now = () => Date.now(), checkEveryMs = 15_000 }) {
  // Anyone can ask these, and each reads the whole data file: once in a while is enough.
  const everySoOften = work => { let last = null, at = -Infinity; return () => { const time = performance.now(); if (!last || time - at >= checkEveryMs) { at = time; last = work(); } return last; }; };
  const problemNow = everySoOften(() => store.problem()), hasAppleTokens = everySoOften(() => store.hasAppleTokens().catch(() => false));
  const nowS = () => Math.floor(now() / 1000);
  const warn = (message, error) => console.warn(`${message}: ${error?.message || 'unknown error'}`);
  // Revokes the Item at Plaid (tolerating Items Plaid already forgot) before dropping it locally,
  // so a failed revoke never leaves a billed Item we can no longer reach.
  const disconnect = async (userId, itemId) => {
    try { await plaid.remove(await store.getAccessToken(userId, itemId)); } catch (error) { if (!ALREADY_REMOVED.has(error.code)) throw error; }
    await store.removeItem(userId, itemId);
  };
  const handle = async (req, res) => {
    try {
      const url = URL.parse(req.url || '/', 'http://localhost');
      if (!url) return json(res, 404, { error: 'Not found' });
      const { pathname, searchParams } = url;
      if ((req.method === 'GET' || req.method === 'HEAD') && pathname === '/privacy') { const appleRevocation = Boolean(appleTokens?.configured) || Boolean(config.appleCredentialsProblem) || await hasAppleTokens(), page = privacyPolicyHtml({ appleRevocation }); res.writeHead(200, { 'content-type': 'text/html; charset=utf-8', 'content-length': Buffer.byteLength(page), 'cache-control': 'public, max-age=3600', 'x-content-type-options': 'nosniff', 'content-security-policy': "default-src 'none'; style-src 'unsafe-inline'" }); return res.end(req.method === 'HEAD' ? undefined : page); }
      if (req.method === 'GET' && pathname === '/health') {
        // Without its saved connections the service can do nothing else, so it's down (503, and Render keeps the last deploy). The reason stays in the log.
        const problem = await problemNow();
        if (problem) console.warn(`Not healthy: ${problem.reason}`);
        return json(res, problem?.fatal ? 503 : 200, { ok: !problem, plaidEnvironment: config.plaidEnv, credentialsConfigured: Boolean(config.plaidClientId && config.plaidSecret), appleRevocation: appleTokens?.configured ? (appleTokens.rejected ? 'rejected' : 'on') : config.appleCredentialsProblem ? 'misconfigured' : 'off' });
      }
      if (req.method === 'POST' && pathname === '/v1/auth/apple') {
        if (!apple || !config.appleBundleId || !config.jwtSecret || config.jwtSecret.length < 32) throw httpError(503, 'Sign in with Apple is not configured');
        const input = await body(req), identityToken = typeof input.identityToken === 'string' ? input.identityToken : '', nonce = typeof input.nonce === 'string' ? input.nonce : '', authorizationCode = input.authorizationCode ?? '';
        if (!identityToken || identityToken.length > 4096 || !nonce || nonce.length > 128) throw httpError(400, 'identityToken and nonce are required');
        if (typeof authorizationCode !== 'string' || authorizationCode.length > 1024) throw httpError(400, 'authorizationCode must be a string of at most 1024 characters');
        const claims = await apple.verify(identityToken, nonce), userId = `apple:${claims.sub}`;
        // Kept so account deletion can revoke the user's Apple tokens; never allowed to fail sign-in. The code is
        // only trusted for this user when the id_token Apple returns for it names the same subject.
        if (authorizationCode && appleTokens?.configured) {
          try {
            const { refreshToken, idToken } = await appleTokens.exchange(authorizationCode);
            if (refreshToken && idTokenSubject(idToken) === claims.sub) await store.saveAppleRefreshToken(userId, refreshToken, new Date(now()).toISOString());
            else if (refreshToken) console.warn('Apple authorization code does not belong to the signed-in user; refresh token not stored');
          } catch (error) { warn('Apple authorization code exchange failed', error); }
        }
        // gen ties the session to the user's current generation; revoking (sign-out, deletion) bumps it.
        const gen = await store.sessionGeneration(userId), iat = nowS(), exp = iat + Math.min(config.sessionTtlDays || 30, MAX_SESSION_TTL_DAYS) * 86400;
        const sessionToken = signToken({ sub: userId, ...(config.jwtIssuer ? { iss: config.jwtIssuer } : {}), ...(config.jwtAudience ? { aud: config.jwtAudience } : {}), gen, iat, exp }, config.jwtSecret);
        return json(res, 200, { sessionToken, expiresAt: new Date(exp * 1000).toISOString(), userId });
      }
      const session = verifyBearerToken(req.headers.authorization, config.jwtSecret, now(), { issuer: config.jwtIssuer, audience: config.jwtAudience });
      const userId = session.sub;
      if (!isCurrentSession(session.gen, await store.sessionGeneration(userId))) {
        // Tells another device of someone who deleted their account that there are no banks to sign back in for.
        throw Object.assign(sessionEnded(), Object.keys((await store.getUser(userId)).items).length ? {} : { code: 'NO_CONNECTIONS' });
      }

      if (req.method === 'POST' && pathname === '/v1/plaid/link-token') {
        // With an itemId this creates an update-mode token so the user can repair a broken login.
        const input = await body(req), itemId = cleanText(input.itemId, 128);
        const accessToken = itemId ? await store.getAccessToken(userId, itemId) : undefined;
        // Refused before the person logs in to their bank for nothing.
        if (!itemId && store.wrongKey(await store.read())) throw httpError(503, 'Bank connections are temporarily unavailable');
        // Each new link is a billed Plaid Item; a person never needs more than a handful.
        if (!itemId && Object.keys((await store.getUser(userId)).items).length >= MAX_BANK_CONNECTIONS) throw httpError(409, `You can connect up to ${MAX_BANK_CONNECTIONS} banks. Disconnect one to add another.`);
        const result = await plaid.createLinkToken(userId, accessToken);
        return json(res, 200, { linkToken: result.link_token, expiration: result.expiration });
      }
      if (req.method === 'POST' && pathname === '/v1/plaid/exchange') {
        const input = await body(req), publicToken = cleanText(input.publicToken, 512), institutionName = cleanText(input.institutionName) || 'Connected institution';
        if (!publicToken) throw httpError(400, 'publicToken is required');
        const exchanged = await plaid.exchange(publicToken);
        // Persist the access token before any further call can fail, so the Item is never orphaned
        // (still billed by Plaid but impossible to disconnect).
        // saveItem refuses once this session has ended (401) or while the account is being deleted (409); the
        // new Item is then removed at Plaid so nothing billed is left behind.
        try { await store.saveItem(userId, { itemId: exchanged.item_id, accessToken: exchanged.access_token, institutionName, accounts: [] }, session.gen, { maxItems: MAX_BANK_CONNECTIONS }); }
        catch (error) { try { await plaid.remove(exchanged.access_token); } catch (removeError) { warn('Could not remove an unsaved Plaid Item', removeError); } throw error; }
        let accounts = [];
        try { accounts = (await plaid.accounts(exchanged.access_token)).accounts.map(mapAccount); await store.updateItem(userId, exchanged.item_id, { accounts }); }
        catch { /* Accounts are refreshed on the next sync. */ }
        // The same accounts connected again would count twice: new ids, so nothing else can tell. The first connection stays.
        const others = Object.entries((await store.getUser(userId)).items).filter(([id, item]) => id !== exchanged.item_id && item.institutionName.toLowerCase() === institutionName.toLowerCase());
        const twin = cleanText(input.institutionName) && accounts.find(a => a.mask && others.some(([, item]) => (item.accounts ?? []).some(b => b.mask === a.mask && b.type === a.type && b.name === a.name)));
        if (twin) {
          const already = `${institutionName} is already connected (${twin.name} •••• ${twin.mask})`;
          try { await disconnect(userId, exchanged.item_id); }
          catch (error) { warn('Could not remove a bank connected twice', error); throw httpError(409, `${already}, and the second copy couldn't be removed just now. Disconnect one of them under Bank accounts, or everything there counts twice.`); }
          // (Some banks end the first connection when there's a second login: it then asks to reconnect.)
          throw httpError(409, `${already}, so it wasn't added again. If it has stopped updating, tap Reconnect if it's shown, or disconnect it and connect again. To add another account there, connect again and choose only the new one.`);
        }
        return json(res, 201, { itemId: exchanged.item_id, institutionName, accounts });
      }
      if (req.method === 'GET' && pathname === '/v1/plaid/accounts') {
        // ?refresh=1 asks Plaid for its latest saved balances first (it usually updates them once a day); a bank that can't be reached keeps its saved ones, marked stale.
        const refresh = searchParams.get('refresh') === '1', stale = new Set();
        if (refresh) await Promise.all(Object.keys((await store.getUser(userId)).items).map(async itemId => {
          try { await store.updateItem(userId, itemId, { accounts: (await plaid.accounts(await store.getAccessToken(userId, itemId))).accounts.map(mapAccount), requiresAttention: false }); }
          catch (error) { stale.add(itemId); if (NEEDS_PERSON.has(error.code)) await store.updateItem(userId, itemId, { requiresAttention: true }); }
        }));
        const user = await store.getUser(userId);
        const connections = Object.entries(user.items).map(([itemId, item]) => ({ ...(refresh ? { balancesStale: stale.has(itemId) } : {}), itemId, institutionName: item.institutionName, accounts: item.accounts, linkedAt: item.linkedAt, lastSyncedAt: item.lastSyncedAt || null, requiresAttention: Boolean(item.requiresAttention) }));
        return json(res, 200, { connections });
      }
      if (req.method === 'POST' && pathname === '/v1/plaid/sync') {
        const input = await body(req), itemId = cleanText(input.itemId, 128);
        if (!itemId) throw httpError(400, 'itemId is required');
        const user = await store.getUser(userId), item = Object.hasOwn(user.items, itemId) ? user.items[itemId] : undefined;
        if (!item) throw httpError(404, 'Bank connection not found');
        let accessToken, synced;
        const startCursor = item.cursor ?? null;
        // An update cut off at the page cap resumes from its cursor but restarts from where that update began.
        try { accessToken = await store.getAccessToken(userId, itemId); synced = await plaid.syncAll(accessToken, startCursor, 'paginationStart' in item ? item.paginationStart : startCursor); }
        catch (error) { if (NEEDS_PERSON.has(error.code)) await store.updateItem(userId, itemId, { requiresAttention: true }); throw error; }
        // Transaction pages list only accounts with activity. Refresh the complete inventory at
        // the end of a sync so an idle savings or investment account stays in net worth.
        let accounts = synced.accounts?.map(mapAccount), completeAccounts = false;
        if (!synced.hasMore) {
          try { accounts = (await plaid.accounts(accessToken)).accounts.map(mapAccount); completeAccounts = true; }
          catch { /* Keep the complete cached list and apply any balances from the pages. */ }
        }
        const result = await store.applySync(userId, itemId, { ...synced, startCursor, accounts, completeAccounts });
        const transactions = result.transactions.map(mapTransaction).sort((a, b) => String(b.date).localeCompare(String(a.date)));
        return json(res, 200, { added: result.added, modified: result.modified, removed: result.removed, hasMore: result.hasMore, accounts: result.accounts, transactions });
      }
      const removeMatch = pathname.match(/^\/v1\/plaid\/connections\/([^/]+)$/);
      if (req.method === 'DELETE' && removeMatch) {
        let itemId; try { itemId = decodeURIComponent(removeMatch[1]); } catch { throw httpError(400, 'Invalid connection id'); }
        await disconnect(userId, itemId);
        return json(res, 200, { disconnected: true });
      }
      if (req.method === 'DELETE' && pathname === '/v1/account') {
        // Resumable: until the last step the session stays valid, so after any failure the client retries this DELETE.
        // a) Mark the account as being deleted: saveItem now refuses (409) and a racing link is removed at Plaid.
        const deletion = await store.beginDeletion(userId, session.gen);
        // b) Revoke every Item at Plaid; a non-recoverable failure stops here with the remaining Items kept.
        // If it stops, the account is unmarked so an abandoned deletion doesn't block new links; a retry marks it again.
        try {
          for (const itemId of Object.keys((await store.getUser(userId)).items)) {
            // A 404 means another request disconnected it meanwhile, which is what we wanted.
            try { await disconnect(userId, itemId); } catch (error) { if (error.status !== 404) throw error; }
          }
        }
        catch (error) { await store.cancelDeletion(userId, deletion).catch(() => {}); throw error; }
        // c) Revoke the Apple refresh token; on failure, or while the credentials for it are missing or wrong, it is
        // queued for retryPendingAppleRevocations, never lost.
        try {
          const refreshToken = await store.getAppleRefreshToken(userId);
          if (refreshToken) { if (!appleTokens?.configured) throw new Error('the Sign in with Apple credentials are not set'); await appleTokens.revoke(refreshToken); }
        } catch (error) { warn('Apple token revocation failed; queued for retry', error); 
          try { await store.queueAppleRevocation(userId, new Date(now()).toISOString()); }
          catch (failure) { await store.cancelDeletion(userId, deletion).catch(() => {}); throw failure; }
        }
        // d) One atomic step: refuses (409) if an Item is still stored, else deletes the user and ends every session.
        try { await store.deleteUser(userId); }
        catch (error) { await store.cancelDeletion(userId, deletion).catch(() => {}); throw error; }
        return json(res, 200, { deleted: true });
      }
      if (req.method === 'DELETE' && pathname === '/v1/session') {
        // Sign out everywhere: every session issued up to now stops working.
        await store.revokeSessions(userId);
        return json(res, 200, { signedOut: true });
      }
      if (req.method === 'POST' && pathname === '/v1/ask') {
        if (!assistant) throw httpError(503, "Ask Stabilis isn't configured");
        const input = await body(req), question = typeof input.question === 'string' ? input.question.trim() : '', context = input.context;
        if (!question || question.length > 500) throw httpError(400, 'question must be 1-500 characters');
        let size = Infinity;
        if (isAskContext(context)) try { size = JSON.stringify(context).length; } catch { /* rejected below */ }
        if (size > 8000) throw httpError(400, 'context must be an object of at most 8000 characters');
        if (!askLimiter.take(userId)) throw httpError(429, 'Daily question limit reached');
        if (!askGlobalLimiter.take(GLOBAL_ASK_KEY)) { askLimiter.release(userId); throw httpError(429, 'Ask Stabilis is at capacity today'); }
        let answer;
        try { answer = await assistant.answer({ question, context }); }
        catch (error) { if (ASK_UNCOUNTED.has(Number(error.status)) && !error.billed) { askLimiter.release(userId); askGlobalLimiter.release(GLOBAL_ASK_KEY); } throw error; }
        return json(res, 200, { answer });
      }
      if (req.method === 'POST' && pathname === '/v1/sort') {
        if (!sorter) throw httpError(503, "Sorting with AI isn't configured");
        const request = readSortRequest(await body(req));
        if (!request) throw httpError(400, `Send 1-${MAX_SORT} transactions with their ledgers, and the category lists`);
        if (!sortLimiter.take(userId)) throw httpError(429, 'Daily sorting limit reached. The rest can be sorted tomorrow.');
        // One daily cap for everything that costs money at Anthropic.
        if (!askGlobalLimiter.take(GLOBAL_ASK_KEY)) { sortLimiter.release(userId); throw httpError(429, 'Sorting is at capacity today'); }
        let sorted;
        try { sorted = await sorter.sort(request, await store.getUser(userId)); }
        catch (error) { if (ASK_UNCOUNTED.has(Number(error.status)) && !error.billed) { sortLimiter.release(userId); askGlobalLimiter.release(GLOBAL_ASK_KEY); } throw error; }
        return json(res, 200, { sorted });
      }
      return json(res, 404, { error: 'Not found' });
    } catch (caught) {
      const error = forPerson(caught), status = Number(error.status) || 500;
      // Why Plaid refused, by its code alone: the person only sees that the service is unavailable.
      if (caught.plaid && status >= 500) console.warn(`Plaid refused a request: ${publicCode(caught, status) || 'no reason given'}`);
      // Only our own fixed messages (expose) may describe a 5xx; anything else could leak upstream detail.
      const safeMessage = status >= 500 && status !== 503 && !error.expose ? 'Bank service temporarily unavailable' : error.message;
      return json(res, status, { error: safeMessage, code: publicCode(error, status) });
    }
  };
  // Requests still being worked on, including ones whose caller has hung up, which server.close() doesn't wait for.
  const running = new Set();
  const server = http.createServer((req, res) => { const work = handle(req, res).finally(() => running.delete(work)); running.add(work); });
  server.finishRunning = async () => { while (running.size) await Promise.allSettled(running); };
  return server;
}
