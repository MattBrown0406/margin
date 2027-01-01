import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import path from 'node:path';
import { isCurrentSession, sessionEnded } from './auth.js';

function keyFromHex(hex) {
  if (!/^[a-f0-9]{64}$/i.test(hex)) throw new Error('TOKEN_ENCRYPTION_KEY must be 64 hexadecimal characters');
  return Buffer.from(hex, 'hex');
}

export function encryptToken(value, keyHex) {
  const iv = crypto.randomBytes(12), key = keyFromHex(keyHex), cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  const encrypted = Buffer.concat([cipher.update(value, 'utf8'), cipher.final()]);
  return { v: 1, iv: iv.toString('base64url'), tag: cipher.getAuthTag().toString('base64url'), data: encrypted.toString('base64url') };
}
export function decryptToken(record, keyHex) {
  const decipher = crypto.createDecipheriv('aes-256-gcm', keyFromHex(keyHex), Buffer.from(record.iv, 'base64url'));
  decipher.setAuthTag(Buffer.from(record.tag, 'base64url'));
  return Buffer.concat([decipher.update(Buffer.from(record.data, 'base64url')), decipher.final()]).toString('utf8');
}

// Ids come from tokens and request bodies; only own keys count, so "toString" etc. never resolve to Object.prototype.
const own = (object, key) => (object && Object.hasOwn(object, key) ? object[key] : undefined);
const writableKey = key => { if (typeof key !== 'string' || !key || key in Object.prototype) throw Object.assign(new Error('Invalid id'), { status: 400 }); return key; };
// Only what the app is shown is kept (see mapTransaction in app.js); Plaid's location, payment and counterparty
// details are dropped. The privacy policy lists these fields.
const storedFields = t => ({ transaction_id: t.transaction_id, account_id: t.account_id, merchant_name: t.merchant_name ?? null, name: t.name ?? null, amount: t.amount, iso_currency_code: t.iso_currency_code ?? undefined, unofficial_currency_code: t.unofficial_currency_code ?? undefined, date: t.date, authorized_date: t.authorized_date ?? null, pending: Boolean(t.pending), personal_finance_category: t.personal_finance_category?.primary ? { primary: t.personal_finance_category.primary } : null });
const newUser = () => ({ items: {}, transactions: {} });
const generationOf = (data, userId) => { const value = own(data.sessionGenerations, userId); return Number.isSafeInteger(value) && value >= 0 ? value : 0; };
const notFound = () => Object.assign(new Error('Bank connection not found'), { status: 404, code: 'CONNECTION_NOT_FOUND' });
const deletingError = () => Object.assign(new Error('Account is being deleted'), { status: 409 });
// Pending Apple revocations are matched by their encrypted record (random IV), never by user.
const sameRevocation = (a, b) => a?.token?.iv === b?.token?.iv && a?.token?.data === b?.token?.data;

export class FileStore {
  constructor(file, encryptionKey) { this.file = file; this.key = encryptionKey; this.queue = Promise.resolve(); this.writeError = null; }
  // Files from the old timestamp scheme still carry `revocations`: a user listed there starts at generation 1,
  // so sessions minted under that scheme (which carry no `gen`) stay ended. The field is dropped on the next write.
  async read() {
    let data; try { data = JSON.parse(await fs.readFile(this.file, 'utf8')); } catch (error) { if (error.code === 'ENOENT') data = { users: {} }; else throw error; }
    // Not what this service writes: nothing is made of it, so nothing is saved over it either.
    if (!data || typeof data !== 'object' || Array.isArray(data) || !data.users || typeof data.users !== 'object' || Array.isArray(data.users)) throw Object.assign(new Error('The data file has no users in it'), { code: 'no users in it' });
    if (!data.sessionGenerations || typeof data.sessionGenerations !== 'object') data.sessionGenerations = {};
    if (!Array.isArray(data.pendingAppleRevocations)) data.pendingAppleRevocations = [];
    if (data.revocations && typeof data.revocations === 'object') for (const userId of Object.keys(data.revocations)) if (!(userId in Object.prototype) && !Object.hasOwn(data.sessionGenerations, userId)) data.sessionGenerations[userId] = 1;
    delete data.revocations;
    // Data written before deletion markers and slimmed transactions: a bare `true` marker has no owner to clear it
    // (a retried deletion sets a fresh one), and older transactions still carry Plaid's full detail.
    for (const user of Object.values(data.users || {})) {
      if (user?.deleting === true) delete user.deleting;
      for (const [id, t] of Object.entries(user?.transactions || {})) if (t && ('location' in t || 'payment_meta' in t || 'counterparties' in t)) user.transactions[id] = { ...storedFields(t), margin_item_id: t.margin_item_id };
    }
    return data;
  }
  // Flushed to disk before it replaces the old file, so losing power can't leave an empty one in its place.
  // An unfinished copy is removed: it holds people's data, and nothing would delete it with their account.
  async write(data) {
    const temp = `${this.file}.${process.pid}.tmp`;
    try {
      await fs.mkdir(path.dirname(this.file), { recursive: true });
      const handle = await fs.open(temp, 'w', 0o600);
      try { await handle.writeFile(JSON.stringify(data, null, 2)); await handle.sync(); } finally { await handle.close(); }
      await fs.rename(temp, this.file);
      // The new name too, or a power cut could bring the old file back. Not every file system allows it.
      const folder = await fs.open(path.dirname(this.file)).catch(() => null);
      if (folder) try { await folder.sync(); } catch { /* the file itself is safe */ } finally { await folder.close().catch(() => {}); }
      this.writeError = null;
    } catch (error) { this.writeError = error; await fs.rm(temp, { force: true }).catch(() => {}); throw error; }
  }
  // Tokens are saved but none opens with this key: TOKEN_ENCRYPTION_KEY was changed. Nothing new may be saved under the
  // wrong one, or putting the right one back would lose that instead.
  wrongKey(data) {
    const opens = token => { try { decryptToken(token, this.key); return true; } catch { return false; } };
    const saved = Object.values(data.users || {}).flatMap(user => [...Object.values(user?.items || {}).map(item => item.token), user?.appleRefreshToken]).concat(data.pendingAppleRevocations.map(entry => entry.token)).filter(Boolean);
    return saved.length > 0 && !saved.some(opens);
  }
  seal(value, data) { if (this.wrongKey(data)) throw Object.assign(new Error('Bank connections are temporarily unavailable'), { status: 503 }); return encryptToken(value, this.key); }
  // What's wrong, or null. `fatal`: nothing works until someone fixes it. (Failed writes aren't: saved banks and sign-in still do.)
  async problem() {
    let data; try { data = await this.read(); } catch (error) { return { fatal: true, reason: `the data file could not be read (${error?.code || 'not valid JSON'})` }; }
    if (this.wrongKey(data)) return { fatal: true, reason: 'TOKEN_ENCRYPTION_KEY is not the key the saved bank connections and Apple tokens were encrypted with; put the old one back' };
    // There may be room again since the last write failed; nobody may be saving anything to find out.
    if (this.writeError) await this.update(() => {}).catch(() => {});
    return this.writeError ? { fatal: false, reason: `the data file could not be written (${this.writeError.code || 'unknown error'})` } : null;
  }
  async hasAppleTokens() { const data = await this.read(); return data.pendingAppleRevocations.length > 0 || Object.values(data.users || {}).some(user => user?.appleRefreshToken); }
  update(work) { const next = this.queue.then(async () => { const data = await this.read(); const result = await work(data); await this.write(data); return result; }); this.queue = next.catch(() => {}); return next; }
  // sessionGen is the `gen` of the session asking. Refused inside the serialized update once that session has
  // ended (401) or while the account is being deleted (409), so a link racing deletion is never stored.
  async saveItem(userId, item, sessionGen, { maxItems = Infinity } = {}) { return this.update(data => { if (!isCurrentSession(sessionGen, generationOf(data, userId))) throw sessionEnded(); if (own(data.users, userId)?.deleting) throw deletingError(); if (Object.keys(own(data.users, userId)?.items || {}).length >= maxItems && !own(own(data.users, userId)?.items, item.itemId)) throw Object.assign(new Error(`You can connect up to ${maxItems} banks. Disconnect one to add another.`), { status: 409 }); if (!own(data.users, userId)) data.users[writableKey(userId)] = newUser(); data.users[userId].items[writableKey(item.itemId)] = { institutionName: item.institutionName, cursor: null, accounts: item.accounts || [], token: this.seal(item.accessToken, data), linkedAt: new Date().toISOString() }; return data.users[userId].items[item.itemId]; }); }
  async getUser(userId) { const data = await this.read(); return own(data.users, userId) || { items: {}, transactions: {} }; }
  async getAccessToken(userId, itemId) { const user = await this.getUser(userId), item = own(user.items, itemId); if (!item) throw notFound();
    try { return decryptToken(item.token, this.key); }
    catch {
      if (this.wrongKey(await this.read())) throw Object.assign(new Error('Bank connections are temporarily unavailable'), { status: 503 });
      // The key is right for the others: this one was saved under an older key, and nothing can open it. Like a bank Plaid no
      // longer knows, it can only be disconnected and connected again.
      console.warn(`The token of bank connection ${itemId} can't be opened with TOKEN_ENCRYPTION_KEY; if it's still in the Plaid dashboard, remove it there`);
      throw Object.assign(new Error('Unreadable token'), { status: 409, plaid: true, code: 'INVALID_ACCESS_TOKEN' });
    }
  }
  async applySync(userId, itemId, result) {
    return this.update(data => {
      const user = own(data.users, userId), item = own(user?.items, itemId);
      if (!item) throw notFound();
      const transactions = () => Object.values(user.transactions).filter(t => t.margin_item_id === itemId);
      if ('startCursor' in result && (item.cursor ?? null) !== (result.startCursor ?? null)) {
        return { added: 0, modified: 0, removed: 0, hasMore: 'paginationStart' in item, accounts: item.accounts, transactions: transactions() };
      }

      if (result.restarted) {
        // Older stores only recorded the IDs written by the unfinished update.
        for (const id of item.paginationIds ?? []) delete user.transactions[id];
        for (const [id, original] of Object.entries(item.paginationOriginals ?? {})) {
          if (original === null) delete user.transactions[id];
          else user.transactions[id] = original;
        }
        delete item.paginationIds;
        delete item.paginationOriginals;
      }

      if (result.hasMore) {
        if (!('paginationStart' in item)) item.paginationStart = result.startCursor ?? null;
        // Save the first value touched across all chunks. A restart can undo a deletion
        // or modification as well as discard an addition.
        const originals = item.paginationOriginals ??= {};
        for (const change of [...result.added, ...result.modified, ...result.removed]) {
          const id = writableKey(change.transaction_id);
          if (!Object.hasOwn(originals, id) && !item.paginationIds?.includes(id)) originals[id] = own(user.transactions, id) ?? null;
        }
      } else {
        delete item.paginationStart;
        delete item.paginationIds;
        delete item.paginationOriginals;
      }
      for (const t of [...result.added, ...result.modified]) {
        user.transactions[writableKey(t.transaction_id)] = { ...storedFields(t), margin_item_id: itemId };
      }
      for (const t of result.removed) delete user.transactions[t.transaction_id];
      item.cursor = result.cursor;
      item.lastSyncedAt = new Date().toISOString();
      item.requiresAttention = false;
      if (result.completeAccounts) item.accounts = result.accounts;
      else if (result.accounts?.length) {
        const accounts = new Map(item.accounts.map(account => [account.id, account]));
        for (const account of result.accounts) accounts.set(account.id, account);
        item.accounts = [...accounts.values()];
      }
      return { added: result.added.length, modified: result.modified.length, removed: result.removed.length, hasMore: Boolean(result.hasMore), accounts: item.accounts, transactions: transactions() };
    });
  }
  async updateItem(userId, itemId, changes) { return this.update(data => { const item = own(own(data.users, userId)?.items, itemId); if (!item) return null; Object.assign(item, changes); return item; }); }
  // Step one of account deletion: from here on saveItem refuses, so no Item can appear behind the Plaid sweep.
  // Creates the record if needed, so even a user with no data is protected.
  async beginDeletion(userId, sessionGen) { return this.update(data => { if (!isCurrentSession(sessionGen, generationOf(data, userId))) throw sessionEnded(); if (!own(data.users, userId)) data.users[writableKey(userId)] = newUser(); const marker = crypto.randomUUID(); data.users[userId].deleting = marker; return marker; }); }
  // A deletion that stopped on an error and was abandoned must not leave the account refusing new links forever.
  // Only the deletion that set the marker may clear it, so one failed request can't unmark another still running.
  async cancelDeletion(userId, marker) { return this.update(data => { const user = own(data.users, userId); if (user && user.deleting === marker) delete user.deleting; return true; }); }
  // At start no deletion can be running, so any marker left is from one a restart cut off; it would refuse new links
  // forever. Also rewrites the file, so data saved by older versions is normalised on disk, not only in memory.
  // Copies an interrupted write left behind go too.
  async recoverAfterRestart() {
    const name = path.basename(this.file), folder = path.dirname(this.file);
    for (const entry of await fs.readdir(folder).catch(() => [])) if (entry.startsWith(`${name}.`) && /^\d+\.tmp$/.test(entry.slice(name.length + 1))) await fs.rm(path.join(folder, entry), { force: true }).catch(() => {});
    return this.update(data => { for (const user of Object.values(data.users)) delete user.deleting; });
  }
  // Final step of account deletion, atomic: refuses while Items remain (so one is never dropped without being
  // revoked at Plaid), otherwise deletes the user and ends every session together.
  async deleteUser(userId) { return this.update(data => { writableKey(userId); const user = own(data.users, userId); if (user && Object.keys(user.items).length) throw Object.assign(new Error('Account changed during deletion; try again'), { status: 409 }); if (user) delete data.users[userId]; data.sessionGenerations[userId] = generationOf(data, userId) + 1; return true; }); }
  // Generations live outside users so they outlive account deletion; they only ever move forward.
  async revokeSessions(userId) { return this.update(data => { writableKey(userId); data.sessionGenerations[userId] = generationOf(data, userId) + 1; return data.sessionGenerations[userId]; }); }
  async sessionGeneration(userId) { return generationOf(await this.read(), userId); }
  // A sign-in landing mid-deletion queues its token for revocation instead of attaching it to a doomed record.
  async saveAppleRefreshToken(userId, refreshToken, queuedAt = new Date().toISOString()) { return this.update(data => { const token = this.seal(refreshToken, data); if (own(data.users, userId)?.deleting) { data.pendingAppleRevocations.push({ token, queuedAt }); return false; } if (!own(data.users, userId)) data.users[writableKey(userId)] = newUser(); data.users[userId].appleRefreshToken = token; return true; }); }
  // Moves the user's encrypted Apple refresh token to the top-level retry queue (it outlives the user record).
  async queueAppleRevocation(userId, queuedAt) { return this.update(data => { const user = own(data.users, userId), token = own(user, 'appleRefreshToken'); if (!token) return false; data.pendingAppleRevocations.push({ token, queuedAt }); delete user.appleRefreshToken; return true; }); }
  // refreshToken is null when an entry can't be decrypted; it then stays queued until it expires.
  async pendingAppleRevocations() { return (await this.read()).pendingAppleRevocations.map(entry => { let refreshToken = null; try { refreshToken = decryptToken(entry.token, this.key); } catch { /* kept until it expires */ } return { ...entry, refreshToken }; }); }
  async dropPendingAppleRevocations(entries) { return this.update(data => { data.pendingAppleRevocations = data.pendingAppleRevocations.filter(entry => !entries.some(done => sameRevocation(entry, done))); return data.pendingAppleRevocations.length; }); }
  async getAppleRefreshToken(userId) { const record = own(own((await this.read()).users, userId), 'appleRefreshToken'); return record ? decryptToken(record, this.key) : null; }
  async removeItem(userId, itemId) { return this.update(data => { const user = own(data.users, userId); if (!own(user?.items, itemId)) return false; delete user.items[itemId]; for (const [id, transaction] of Object.entries(user.transactions)) if (transaction.margin_item_id === itemId) delete user.transactions[id]; return true; }); }
}
