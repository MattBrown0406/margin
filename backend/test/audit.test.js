import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { FileStore } from '../src/store.js';
import { createApp } from '../src/app.js';
import { signToken } from '../src/auth.js';
import { PlaidClient } from '../src/plaid.js';

const jwtSecret = 'a'.repeat(40), encryptionKey = crypto.randomBytes(32).toString('hex');
const session = signToken({ sub: 'matt', exp: Math.floor(Date.now() / 1000) + 3600 }, jwtSecret);
const plaidError = (code, message = 'developer text') => Object.assign(new Error(message), { status: code === 'ITEM_LOGIN_REQUIRED' ? 409 : 502, code, plaid: true });

async function fixture(plaid) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'margin-audit-'));
  const store = new FileStore(path.join(dir, 'data.json'), encryptionKey);
  const server = createApp({ config: { jwtSecret, plaidEnv: 'sandbox' }, store, plaid });
  await new Promise(resolve => server.listen(0, resolve));
  const call = async (method, route, body) => { const r = await fetch(`http://127.0.0.1:${server.address().port}${route}`, { method, headers: { authorization: `Bearer ${session}` }, body: body && JSON.stringify(body) }); return { status: r.status, body: await r.json() }; };
  return { store, call, close: async () => { server.closeAllConnections(); await new Promise(resolve => server.close(resolve)); await fs.rm(dir, { recursive: true, force: true }); } };
}
const item = id => ({ itemId: id, accessToken: `token-${id}`, institutionName: 'Bank', accounts: [] });

test('a merchant name cut inside an emoji is still valid text', async () => {
  const f = await fixture({ syncAll: async () => ({ cursor: 'c1', added: [{ transaction_id: 't1', account_id: 'a1', name: 'x'.repeat(99) + '🍕 pizza', amount: 5, date: '2026-12-01' }], modified: [], removed: [], hasMore: false, restarted: false }), accounts: async () => ({ accounts: [] }) });
  try {
    await f.store.saveItem('matt', item('i1'), 0);
    const { status, body } = await f.call('POST', '/v1/plaid/sync', { itemId: 'i1' });
    assert.equal(status, 200);
    assert.ok(body.transactions[0].name.isWellFormed());
    assert.ok(body.transactions[0].name.startsWith('xxx'));
  } finally { await f.close(); }
});

test('a dead or logged-out bank connection says what to do', async () => {
  let code;
  const f = await fixture({ syncAll: async () => { throw plaidError(code); }, createLinkToken: async () => { throw plaidError(code); } });
  try {
    await f.store.saveItem('matt', item('i1'), 0);
    for (code of ['ITEM_NOT_FOUND', 'INVALID_ACCESS_TOKEN']) for (const route of ['/v1/plaid/sync', '/v1/plaid/link-token']) {
      const { status, body } = await f.call('POST', route, { itemId: 'i1' });
      assert.equal(status, 409); assert.match(body.error, /Disconnect it and connect again/); assert.equal(body.code, code);
    }
    code = 'ITEM_LOGIN_REQUIRED';
    const { status, body } = await f.call('POST', '/v1/plaid/sync', { itemId: 'i1' });
    assert.equal(status, 409); assert.match(body.error, /Reconnect/); assert.doesNotMatch(body.error, /developer/);
    code = 'INTERNAL_SERVER_ERROR';
    assert.equal((await f.call('POST', '/v1/plaid/sync', { itemId: 'i1' })).status, 502);
  } finally { await f.close(); }
});

test("Plaid's reason for refusing is logged by its code alone", async () => {
  const f = await fixture({ createLinkToken: async () => { throw Object.assign(plaidError('INVALID_API_KEYS'), { message: 'secret detail' }); } }), lines = [], original = console.warn;
  console.warn = line => lines.push(line);
  try {
    const { status, body } = await f.call('POST', '/v1/plaid/link-token', {});
    assert.equal(status, 502); assert.equal(body.code, 'INVALID_API_KEYS'); assert.doesNotMatch(JSON.stringify(body), /secret detail/);
    assert.deepEqual(lines, ['Plaid refused a request: INVALID_API_KEYS']);
  } finally { console.warn = original; await f.close(); }
});

test('a bank with its own sign-in knows where to send people back, for a new connection and a repair', async () => {
  const sent = [], client = new PlaidClient({ plaidEnv: 'sandbox', plaidClientId: 'c', plaidSecret: 's', plaidRedirectUri: 'https://stabilisapp.com/plaid' },
    async (url, { body }) => { sent.push(JSON.parse(body)); return { ok: true, json: async () => ({ link_token: 'l' }) }; });
  await client.createLinkToken('matt'); await client.createLinkToken('matt', 'token-i1');
  assert.deepEqual(sent.map(body => body.redirect_uri), ['https://stabilisapp.com/plaid', 'https://stabilisapp.com/plaid']);
});

// Four files have to agree, or the bank's sign-in ends in the browser instead of the app.
test('the way back from a bank is the same on the service, the website and in the app', async () => {
  const read = name => fs.readFile(new URL(`../../${name}`, import.meta.url), 'utf8');
  const address = new URL(/key: PLAID_REDIRECT_URI\s+value: (\S+)/.exec(await read('render.yaml'))[1]);
  assert.equal(address.protocol, 'https:'); assert.equal(address.search + address.hash, '');
  assert.match(await read('ios/Margin/Margin.entitlements'), new RegExp(`<string>applinks:${address.hostname.replaceAll('.', '\\.')}</string>`));
  const [{ appIDs, components }] = JSON.parse(await read('site/public/.well-known/apple-app-site-association')).applinks.details;
  const project = await read('project.yml'), value = name => new RegExp(`${name}: (\\S+)`).exec(project)[1];
  assert.deepEqual(appIDs, [`${value('DEVELOPMENT_TEAM')}.${value('PRODUCT_BUNDLE_IDENTIFIER')}`]);
  assert.ok(components.some(component => component['/'] === address.pathname));
  await read(`site/public${address.pathname}.html`);
});

test('account deletion finishes when a bank is disconnected at the same moment', async () => {
  const f = await fixture({ remove: async token => { if (token === 'token-i1') await f.store.removeItem('matt', 'i2'); } });
  try {
    await f.store.saveItem('matt', item('i1'), 0); await f.store.saveItem('matt', item('i2'), 0);
    assert.deepEqual(await f.call('DELETE', '/v1/account'), { status: 200, body: { deleted: true } });
  } finally { await f.close(); }
});

test('a deletion cut off by a restart no longer blocks linking a bank', async () => {
  const f = await fixture({});
  try {
    await f.store.beginDeletion('matt', 0);
    await assert.rejects(f.store.saveItem('matt', item('i1'), 0), { status: 409 });
    await f.store.recoverAfterRestart();
    await f.store.saveItem('matt', item('i1'), 0);
  } finally { await f.close(); }
});

for (const hungUp of [false, true]) test(`a deploy lets a request in progress finish before the service stops${hungUp ? ', even if the phone hung up' : ''}`, async () => {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'margin-term-')), port = 20000 + crypto.randomInt(20000);
  // Plaid is a stub: the exchange takes long enough for the stop signal to arrive in the middle of it.
  await fs.writeFile(path.join(dir, 'stub.mjs'), `globalThis.fetch = async url => { const p = new URL(url).pathname; if (p.includes('exchange')) { process.stdout.write('EXCHANGING\\n'); await new Promise(r => setTimeout(r, 400)); } return new Response(JSON.stringify(p.includes('exchange') ? { item_id: 'i1', access_token: 't' } : { accounts: [] })); };`);
  const child = spawn(process.execPath, ['--import', path.join(dir, 'stub.mjs'), new URL('../src/server.js', import.meta.url).pathname], { env: { PATH: process.env.PATH, PORT: String(port), DATA_FILE: path.join(dir, 'data.json'), TOKEN_ENCRYPTION_KEY: encryptionKey, MARGIN_JWT_SECRET: jwtSecret, PLAID_CLIENT_ID: 'x', PLAID_SECRET: 'y' } });
  const saw = text => new Promise(resolve => child.stdout.on('data', chunk => { if (String(chunk).includes(text)) resolve(); }));
  const exited = new Promise(resolve => child.on('exit', (code, signal) => resolve({ code, signal })));
  try {
    await saw('listening');
    const exchanging = saw('EXCHANGING');
    const phone = new AbortController();
    const reply = fetch(`http://127.0.0.1:${port}/v1/plaid/exchange`, { method: 'POST', headers: { authorization: `Bearer ${session}` }, body: JSON.stringify({ publicToken: 'p' }), signal: phone.signal }).then(r => r.status, () => 'dropped');
    await exchanging; const stopped = Date.now();
    if (hungUp) { phone.abort(); await new Promise(resolve => setTimeout(resolve, 50)); }
    child.kill('SIGTERM');
    assert.equal(await reply, hungUp ? 'dropped' : 201);
    assert.deepEqual(await exited, { code: 0, signal: null });
    assert.ok(Date.now() - stopped < 10_000);
    assert.deepEqual(Object.keys((await new FileStore(path.join(dir, 'data.json'), encryptionKey).getUser('matt')).items), ['i1']);
  } finally { child.kill('SIGKILL'); await fs.rm(dir, { recursive: true, force: true }); }
});

test('an ended session says when there are no banks left to sign in for', async () => {
  const f = await fixture({ remove: async () => {} });
  try {
    await f.store.saveItem('matt', item('i1'), 0); await f.store.revokeSessions('matt');
    assert.deepEqual(await f.call('GET', '/v1/plaid/accounts'), { status: 401, body: { error: 'Your session has ended. Sign in again.' } });
    await f.store.removeItem('matt', 'i1');
    assert.equal((await f.call('GET', '/v1/plaid/accounts')).body.code, 'NO_CONNECTIONS');
  } finally { await f.close(); }
});

test('asking for fresh balances asks the bank, and says when one could not be reached', async () => {
  let balance = 5000, failing;
  const f = await fixture({ accounts: async token => { if (token === failing) throw plaidError('ITEM_LOGIN_REQUIRED'); return { accounts: [{ account_id: `a-${token}`, name: 'Checking', type: 'depository', balances: { current: balance } }] }; } });
  try {
    await f.store.saveItem('matt', item('i1'), 0); await f.store.saveItem('matt', item('i2'), 0);
    const load = async query => (await f.call('GET', `/v1/plaid/accounts${query}`)).body.connections.map(c => [c.accounts[0]?.currentBalance, c.balancesStale, c.requiresAttention]);
    assert.deepEqual(await load('?refresh=1'), [[5000, false, false], [5000, false, false]]);
    balance = 2000; failing = 'token-i2';
    assert.deepEqual(await load(''), [[5000, undefined, false], [5000, undefined, false]]);
    assert.deepEqual(await load('?refresh=1'), [[2000, false, false], [5000, true, true]]);
    failing = undefined;     // signed in again: the bank answering is proof enough, or the app would never sync it by itself again
    assert.deepEqual(await load('?refresh=1'), [[2000, false, false], [2000, false, false]]);
  } finally { await f.close(); }
});

test('a sync flags a bank whose saved token was made with an older key', async () => {
  const f = await fixture({ syncAll: async () => { throw new Error('not reached'); } });
  try {
    await f.store.saveItem('matt', item('i1'), 0);
    f.store.getAccessToken = async () => { throw plaidError('INVALID_ACCESS_TOKEN'); };
    assert.equal((await f.call('POST', '/v1/plaid/sync', { itemId: 'i1' })).status, 409);
    assert.equal((await f.call('GET', '/v1/plaid/accounts')).body.connections[0].requiresAttention, true);
  } finally { await f.close(); }
});

test('an account deletion that fails while queueing the Apple revocation can be abandoned', async () => {
  const f = await fixture({});
  try {
    await f.store.saveItem('matt', item('i1'), 0); await f.store.removeItem('matt', 'i1');
    f.store.getAppleRefreshToken = async () => 'refresh';
    f.store.queueAppleRevocation = async () => { throw new Error('disk full'); };
    assert.equal((await f.call('DELETE', '/v1/account')).status, 500);
    await f.store.saveItem('matt', item('i2'), 0);
  } finally { await f.close(); }
});
