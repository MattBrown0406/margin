const hosts = { sandbox: 'https://sandbox.plaid.com', production: 'https://production.plaid.com' };
// Plaid asks clients to restart pagination from the original cursor when data changes mid-sync.
const MUTATION_DURING_PAGINATION = 'TRANSACTIONS_SYNC_MUTATION_DURING_PAGINATION';
export const MAX_PAGES = 20;
// The app works each balance back to January 1, so a bank connected late in the year has to reach past it. Half a year at least;
// Plaid can't be asked for more once a bank is connected.
export const daysOfHistory = now => Math.max(180, Math.ceil((now - Date.UTC(now.getUTCFullYear(), 0, 1)) / 86_400_000) + 31);

export class PlaidClient {
  constructor(config, fetchImpl = fetch) { this.config = config; this.fetch = fetchImpl; }
  async call(path, body) {
    if (!this.config.plaidClientId || !this.config.plaidSecret) throw Object.assign(new Error('Plaid credentials are not configured'), { status: 503 });
    const response = await this.fetch(`${hosts[this.config.plaidEnv]}${path}`, { method: 'POST', headers: { 'content-type': 'application/json' }, body: JSON.stringify({ client_id: this.config.plaidClientId, secret: this.config.plaidSecret, ...body }), signal: AbortSignal.timeout(15000) });
    const data = await response.json().catch(() => ({}));
    if (!response.ok) { const error = new Error(data.error_message || 'Plaid request failed'); error.status = data.error_code === 'ITEM_LOGIN_REQUIRED' ? 409 : 502; error.code = data.error_code; error.plaid = true; throw error; }
    return data;
  }
  createLinkToken(userId, accessToken) { return this.call('/link/token/create', { user: { client_user_id: userId }, client_name: 'Stabilis', ...(accessToken ? { access_token: accessToken } : { products: ['transactions'], transactions: { days_requested: daysOfHistory(new Date()) } }), country_codes: ['US'], language: 'en', ...(this.config.plaidRedirectUri ? { redirect_uri: this.config.plaidRedirectUri } : {}) }); }
  exchange(publicToken) { return this.call('/item/public_token/exchange', { public_token: publicToken }); }
  accounts(accessToken) { return this.call('/accounts/get', { access_token: accessToken }); }
  remove(accessToken) { return this.call('/item/remove', { access_token: accessToken }); }
  syncPage(accessToken, cursor) { return this.call('/transactions/sync', { access_token: accessToken, cursor: cursor || undefined, count: 500 }); }
  // restartCursor: when a previous call stopped at the page cap mid-update, the cursor that update began from. Plaid
  // requires a mutation-during-pagination restart from the update's first cursor, not from where we resumed.
  async syncAll(accessToken, initialCursor, restartCursor = initialCursor, maxRestarts = 3) {
    // `restarted`: the result starts over from restartCursor, so anything saved earlier in this update is superseded.
    let cursor = initialCursor, restarted = false;
    for (let attempt = 0; ; attempt++) {
      try { return { ...(await this.syncPages(accessToken, cursor)), restarted }; }
      catch (error) { if (error.code !== MUTATION_DURING_PAGINATION || attempt >= maxRestarts) throw error; cursor = restartCursor; restarted = true; }
    }
  }
  // Stops after MAX_PAGES with hasMore: true and the cursor reached, so a very large first sync makes progress over
  // several requests instead of failing the same way every time. The store keys transactions by id, so pages
  // fetched again after a restart are applied idempotently.
  async syncPages(accessToken, initialCursor) {
    let cursor = initialCursor || null, hasMore = false, pages = 0;
    const added = [], modified = [], removed = [], accounts = new Map();
    do {
      const page = await this.syncPage(accessToken, cursor);
      added.push(...page.added);
      modified.push(...page.modified);
      removed.push(...page.removed);
      for (const account of page.accounts ?? []) accounts.set(account.account_id, account);
      cursor = page.next_cursor;
      hasMore = Boolean(page.has_more);
      pages++;
    } while (hasMore && pages < MAX_PAGES);
    return { cursor, added, modified, removed, accounts: [...accounts.values()], hasMore };
  }
}
