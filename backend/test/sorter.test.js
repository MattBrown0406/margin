import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import os from 'node:os';
import path from 'node:path';
import { once } from 'node:events';
import { createApp, SORT_DAILY_LIMIT } from '../src/app.js';
import { FileStore } from '../src/store.js';
import { signToken } from '../src/auth.js';
import { createAskLimiter } from '../src/assistant.js';
import { createSorter, readSortRequest, readSorted, sortContent, withoutNumbers, SORT_PROMPT, SORT_SCHEMA, MAX_SORT } from '../src/sorter.js';

const lists = { personalCategories: ['Groceries', 'Fuel', 'Personal'], businessCategories: ['Travel', 'Meals', 'Other business'], incomeTypes: ['Interventions', 'Travel reimbursement', 'Coaching', 'Consulting'] };
const bank = (id, amount, name, extra = {}) => ({ transaction_id: id, account_id: 'biz', merchant_name: null, name, amount, date: '2026-12-30', authorized_date: null, pending: false, personal_finance_category: { primary: 'INCOME' }, margin_item_id: 'item', ...extra });
const user = {
  items: { item: { institutionName: 'Bank of America', accounts: [{ id: 'biz', name: 'Smith LLC Checking', subtype: 'checking', type: 'depository', mask: '2136', currentBalance: 98765 }] } },
  transactions: { big: bank('big', -9500, 'WIRE IN JONES 00123456789'), shop: bank('shop', 41.2, 'SAFEWAY #1234', { account_id: 'home', merchant_name: 'Safeway' }), own: bank('own', 5000, 'TRANSFER TO CHK 2136') }
};
const ask = (...pairs) => ({ ...lists, transactions: pairs.map(([id, ledger]) => ({ id, ledger })) });
const reply = (results, extra = {}) => ({ stop_reason: 'end_turn', content: [{ type: 'thinking', thinking: '' }, { type: 'text', text: JSON.stringify({ results }) }], ...extra });

function fakeSdk(outcome) {
  class APIError extends Error {}
  class APIConnectionTimeoutError extends APIError {}
  class RateLimitError extends APIError {}
  class AuthenticationError extends APIError {}
  const sent = [], built = [];
  class Anthropic { constructor(options) { built.push(options); this.beta = { messages: { create: async params => { sent.push(params); return outcome(Anthropic); } } }; } }
  Object.assign(Anthropic, { APIError, APIConnectionTimeoutError, RateLimitError, AuthenticationError });
  return { sent, built, loadSdk: async () => ({ default: Anthropic }) };
}

test('a sort request is checked before anything is sent', () => {
  assert.ok(readSortRequest(ask(['big', 'business'])));
  assert.ok(readSortRequest({ ...ask(['big', 'business']), examples: [{ description: 'WIRE JONES', amount: 9000, type: 'Interventions' }] }));
  const many = n => ask(...Array.from({ length: n }, (_, i) => [`t${i}`, 'personal']));
  assert.ok(readSortRequest(many(MAX_SORT)));
  for (const bad of [null, {}, [], ask(), many(MAX_SORT + 1), ask(['big', 'both']), ask(['', 'personal']), ask(['x'.repeat(129), 'personal']), ask(['big', 'personal'], ['big', 'business']),
    { ...ask(['big', 'business']), incomeTypes: 'Coaching' }, { ...ask(['big', 'business']), personalCategories: [''] }, { ...ask(['big', 'business']), personalCategories: Array(101).fill('a') }, { ...ask(['big', 'business']), transactions: [null] },
    { ...ask(['big', 'business']), examples: [{ description: 'x', amount: 1, type: 'Lottery' }] }, { ...ask(['big', 'business']), examples: [{ description: 'x', amount: '1', type: 'Coaching' }] }, { ...ask(['big', 'business']), examples: [null] }]) assert.equal(readSortRequest(bad), null, JSON.stringify(bad)?.slice(0, 80));
});

test('Claude sees what a transaction says, but no account numbers, names, balances or ids', () => {
  const { content, found } = sortContent(readSortRequest(ask(['big', 'business'], ['gone', 'business'], ['toString', 'business'], ['shop', 'personal'])), user);
  assert.deepEqual(found.map(f => f.id), ['big', 'shop']);
  assert.deepEqual(content.transactions, [
    { n: 1, description: 'WIRE IN JONES #', amount: 9500, direction: 'in', ledger: 'business', date: '2026-12-30', account: 'Bank of America checking', bankGuess: 'INCOME' },
    { n: 2, description: 'SAFEWAY ##', merchant: 'Safeway', amount: 41.2, direction: 'out', ledger: 'personal', date: '2026-12-30', account: undefined, bankGuess: 'INCOME' }]);
  assert.deepEqual(content.connectedAccounts, ['Bank of America checking']);
  assert.ok(!('examples' in content));
  assert.doesNotMatch(JSON.stringify(content), /2136|98765|Smith LLC|123456789|"big"|"shop"/);
  assert.equal(withoutNumbers('ZELLE 541-555-0100 7-ELEVEN  4111 1111 1111 1111'), 'ZELLE # 7-ELEVEN #');
  assert.equal(withoutNumbers('JOHN 503 555 1234 acct 123.456.789 7-11 12/31 3.99'), 'JOHN # acct # 7-11 12/31 3.99');
  assert.equal(withoutNumbers('503  555  1234 x 503 - 555 - 1234'), '# x #');
  for (const kept of ['PAYMENT 250.00', 'STUDIO 360 24TH ST', 'TARGET 123 12/31', 'DAYS INN 101 555 MAIN']) assert.equal(withoutNumbers(kept), kept);
  assert.equal(withoutNumbers(null), '');
});

test('only answers that fit the transaction and the person’s own lists are kept', () => {
  const request = readSortRequest(ask(['big', 'business'], ['shop', 'personal'], ['own', 'business'])), { found } = sortContent(request, user);
  const read = results => readSorted(results, { found, request });
  assert.deepEqual(read([{ n: 1, kind: 'income', category: 'interventions ', sure: true }, { n: 2, kind: 'expense', category: 'Groceries', sure: false }, { n: 3, kind: 'transfer', category: 'Travel', sure: true }]), [
    { id: 'big', ledger: 'business', kind: 'income', category: 'Interventions', sure: true }, { id: 'shop', ledger: 'personal', kind: 'expense', category: 'Groceries', sure: false }, { id: 'own', ledger: 'business', kind: 'transfer', category: null, sure: true }]);
  for (const bad of [{ n: 1, kind: 'income', category: 'Groceries' }, { n: 1, kind: 'pay', category: null }, { n: 1, kind: 'expense', category: 'Travel' }, { n: 2, kind: 'expense', category: 'Travel' }, { n: 2, kind: 'income', category: 'Coaching' }, { n: 2, kind: 'expense', category: null }, { n: 0, kind: 'transfer' }, { n: 9, kind: 'transfer' }, { n: '1', kind: 'transfer' }, null]) assert.deepEqual(read([bad]), [], JSON.stringify(bad));
  assert.equal(read([{ n: 1, kind: 'transfer', category: null, sure: true }, { n: 1, kind: 'income', category: 'Coaching', sure: true }]).length, 1, 'the first answer for a transaction wins');
  assert.deepEqual(read('nonsense'), []);
});

test('the sorter sends the documented request and reads only a finished reply', async () => {
  assert.equal(createSorter({ anthropicApiKey: '' }), null);
  let outcome = () => reply([{ n: 1, kind: 'income', category: 'Interventions', sure: true }]);
  const sdk = fakeSdk(A => outcome(A)), sorter = createSorter({ anthropicApiKey: 'sk-test', anthropicModel: 'claude-sonnet-5-5' }, sdk), request = readSortRequest(ask(['big', 'business']));
  assert.deepEqual(await sorter.sort(request, user), [{ id: 'big', ledger: 'business', kind: 'income', category: 'Interventions', sure: true }]);
  const { messages, ...rest } = sdk.sent[0];
  assert.deepEqual(rest, { model: 'claude-sonnet-5-5', max_tokens: 8000, betas: ['server-side-fallback-2026-07-01'], fallbacks: 'default', output_config: { effort: 'low', format: { type: 'json_schema', schema: SORT_SCHEMA } }, system: SORT_PROMPT });
  assert.equal(JSON.parse(messages[0].content).transactions.length, 1);
  assert.deepEqual(sdk.built, [{ apiKey: 'sk-test', maxRetries: 0, timeout: 50_000 }]);
  assert.deepEqual(await sorter.sort(readSortRequest(ask(['gone', 'business'])), user), []);
  assert.equal(sdk.sent.length, 1, 'nothing known to sort: nothing sent, nothing spent');
  for (const stop_reason of ['max_tokens', 'refusal', 'schema_enforcement_failed']) { outcome = () => reply([], { stop_reason }); await assert.rejects(sorter.sort(request, user), { status: 502, billed: true }); }
  outcome = () => ({ stop_reason: 'end_turn', content: [] }); await assert.rejects(sorter.sort(request, user), { status: 502, billed: true });
  for (const [name, status, billed] of [['RateLimitError', 429], ['AuthenticationError', 503], ['APIError', 502], ['APIConnectionTimeoutError', 502, true]]) {
    outcome = A => { throw new A[name]('upstream detail'); };
    await assert.rejects(sorter.sort(request, user), error => error.status === status && error.billed === billed && error.expose && !/upstream|Ask Stabilis/.test(error.message));
  }
  outcome = () => { throw new TypeError('bug'); }; await assert.rejects(sorter.sort(request, user), TypeError);
});

async function fixture(options) {
  const dir = await fs.mkdtemp(path.join(os.tmpdir(), 'margin-sort-')), file = path.join(dir, 'data.json'), jwtSecret = 's'.repeat(40);
  await fs.writeFile(file, JSON.stringify({ users: { matt: user } }));
  const server = createApp({ config: { plaidEnv: 'sandbox', jwtSecret }, plaid: {}, store: new FileStore(file, 'a'.repeat(64)), ...options });
  server.listen(0); await once(server, 'listening');
  const token = sub => signToken({ sub, gen: 0, iat: Math.floor(Date.now() / 1000), exp: Math.floor(Date.now() / 1000) + 300 }, jwtSecret);
  const post = async (payload, sub = 'matt') => { const r = await fetch(`http://127.0.0.1:${server.address().port}/v1/sort`, { method: 'POST', headers: sub ? { authorization: `Bearer ${token(sub)}` } : {}, body: JSON.stringify(payload) }); return { status: r.status, data: await r.json() }; };
  return { post, close: async () => { server.close(); await once(server, 'close'); await fs.rm(dir, { recursive: true, force: true }); } };
}

test('/v1/sort needs a session, a configured sorter and a valid request, and only reaches that person’s transactions', async () => {
  let f = await fixture({});
  try { assert.equal((await f.post(ask(['big', 'business']))).status, 503); } finally { await f.close(); }
  const sdk = fakeSdk(() => reply([{ n: 1, kind: 'income', category: 'Coaching', sure: false }]));
  f = await fixture({ sorter: createSorter({ anthropicApiKey: 'sk-test' }, sdk) });
  try {
    assert.equal((await f.post(ask(['big', 'business']), null)).status, 401);
    assert.equal((await f.post({ transactions: [] })).status, 400);
    assert.deepEqual(await f.post(ask(['big', 'business']), 'ana'), { status: 200, data: { sorted: [] } });
    assert.equal(sdk.sent.length, 0);
    assert.deepEqual(await f.post(ask(['big', 'business'])), { status: 200, data: { sorted: [{ id: 'big', ledger: 'business', kind: 'income', category: 'Coaching', sure: false }] } });
  } finally { await f.close(); }
});

test('sorting has a daily limit, shares the daily cap, and hands back what cost nothing', async () => {
  let failure = null;
  const sorter = { async sort() { if (failure) throw Object.assign(new Error('no'), failure); return []; } };
  const askGlobalLimiter = createAskLimiter({ limit: SORT_DAILY_LIMIT + 1 }), f = await fixture({ sorter, askGlobalLimiter }), go = sub => f.post(ask(['big', 'business']), sub);
  try {
    failure = { status: 502, expose: true }; for (let i = 0; i < 3; i++) assert.equal((await go()).status, 502);
    failure = { status: 502, expose: true, billed: true }; assert.equal((await go()).status, 502);
    failure = null; for (let i = 1; i < SORT_DAILY_LIMIT; i++) assert.equal((await go()).status, 200);
    assert.match((await go()).data.error, /Daily sorting limit/);
    assert.equal((await go('ana')).status, 200);
    assert.match((await go('ana')).data.error, /at capacity/);
  } finally { await f.close(); }
});
