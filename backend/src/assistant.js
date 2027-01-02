// "Ask Stabilis": explains an affordability verdict the phone already computed, using Claude.
// The SDK is loaded lazily so tests and the bank routes run without it installed.
export const httpError = (status, message, extra = {}) => Object.assign(new Error(message), { status, expose: true, ...extra });
// A completed response is billed even when it carries no usable text, so its quota is never handed back.
const billedFailure = () => httpError(502, 'Ask Stabilis could not answer right now', { billed: true });
const DAY_MS = 24 * 60 * 60 * 1000;
export const MAX_TOKENS = 3000;
// Give up before the app does (it waits 60 s) so the person sees an error rather than a reply arriving after the phone
// stopped waiting. A timed-out request counts against the daily limit, since Anthropic may still bill it.
export const ASK_TIMEOUT_MS = 50_000;
const CONTEXT_MAX_DEPTH = 6, CONTEXT_MAX_ENTRIES = 400;

export const SYSTEM_PROMPT = `You are the budgeting assistant in Stabilis, a budgeting app. The person you help is self-employed: their income arrives per job rather than as a salary. "Gross" is what a job paid into their business account; "Net" is what they then transferred to their personal account to live on.

You receive a budget snapshot (JSON computed on their phone) and one question, usually "can I afford this?".
- Answer in 120 words or fewer, in plain, warm, shame-free language. No lectures.
- Ground every figure you mention in the snapshot. Never invent, estimate, or extrapolate numbers that are not there; if something you need is missing, say so.
- Only money that has already been received counts. Pay that is booked, scheduled or expected is not money they have: never say they can afford something because of it, and never add it to what they have. You may mention it separately, as "if it pays".
- The snapshot's "verdict" was computed by the app. Explain why it came out that way; never contradict its math.
- When "incomeCounted" is "receivedOnly", every figure except "bookedNotReceived" and "fitsIfBookedPays" is received money or the plan.
- "wentPastPlan" is money that has already gone past this month's plan (a bill higher than its line, next month's bill paid early, extra saved). It is not pay to wait for; only "planStillWaitingForPay" is.
- Without "incomeCounted", the snapshot is from an older app version: in "forecast", "expectedNet" has not been received, yet "gap", "runningTotal" and possibly the verdict include it. If the answer relies on it, say plainly that it depends on pay that hasn't arrived and suggest waiting until it does.
- End with one concrete plan: which flexible categories to trim and by how much, how much to set aside as pay arrives, or what to wait for.
- The Peace Number is their protected reserve. Never suggest dipping into it for a want.
- You do not give tax or investment advice; if asked, say briefly that it's outside what you can help with.`;

// Pure handling of a Messages API response: refusal first, then the joined text. A response cut off at
// max_tokens still returns whatever text it produced; with none (all spent thinking) it is a 502.
export function readAnswer(response) {
  if (response?.stop_reason === 'refusal') throw httpError(422, "Stabilis can't help with that question.");
  const text = (Array.isArray(response?.content) ? response.content : []).filter(block => block?.type === 'text' && typeof block.text === 'string').map(block => block.text).join('').trim();
  if (response?.stop_reason === 'max_tokens') { if (text) return text; throw billedFailure(); }
  if (!text) throw billedFailure();
  return text;
}

// Structural check run before the snapshot is ever serialized: a plain object, at most 6 levels deep and
// 400 keys/array items in total, no cycles. Bails out early, so hostile nesting never reaches JSON.stringify.
export function isAskContext(context) {
  const isPlain = value => Boolean(value) && typeof value === 'object' && !Array.isArray(value) && [Object.prototype, null].includes(Object.getPrototypeOf(value));
  if (!isPlain(context)) return false;
  let entries = 0;
  const ancestors = new Set();
  const walk = (value, depth) => {
    if (value === null || typeof value !== 'object') return true;
    if (depth > CONTEXT_MAX_DEPTH || ancestors.has(value) || (!Array.isArray(value) && !isPlain(value))) return false;
    const children = Array.isArray(value) ? value : Object.values(value);
    entries += children.length;
    if (entries > CONTEXT_MAX_ENTRIES) return false;
    ancestors.add(value);
    const ok = children.every(child => walk(child, depth + 1));
    ancestors.delete(value);
    return ok;
  };
  return walk(context, 1);
}

// Maps SDK errors (most specific first) to the statuses the app returns; anything else is rethrown untouched.
export function mapSdkError(error, Anthropic) {
  // Why, by its status and type alone: the person only sees that it didn't work.
  if (error instanceof Anthropic.APIError) { const type = error.error?.error?.type ?? error.type; console.warn(`Anthropic refused a request: ${error.status ?? 'no reply'}${typeof type === 'string' && /^[a-z_]{1,40}$/.test(type) ? ` ${type}` : ''}`); }
  if (error instanceof Anthropic.RateLimitError) return httpError(429, 'Assistant is busy, try again shortly');
  if (error instanceof Anthropic.AuthenticationError) return httpError(503, "Ask Stabilis isn't configured");
  if (Anthropic.APIConnectionTimeoutError && error instanceof Anthropic.APIConnectionTimeoutError) return billedFailure();
  if (error instanceof Anthropic.APIError) return httpError(502, 'Ask Stabilis could not answer right now');
  return error;
}

export const userContent = (question, context) => `Budget snapshot (JSON, computed on the user's phone):\n${JSON.stringify(context)}\n\nQuestion: ${question}`;

// Loads the SDK on the first use and keeps the client.
export function sdkClient(config, { timeout, loadSdk = () => import('@anthropic-ai/sdk') }) {
  let sdk;
  return async function client() {
    if (sdk) return sdk;
    let Anthropic;
    try { ({ default: Anthropic } = await loadSdk()); } catch (error) { console.error('Ask Stabilis: @anthropic-ai/sdk could not be loaded; run npm install in backend/', error.message); throw httpError(503, "Ask Stabilis isn't configured"); }
    sdk = { Anthropic, client: new Anthropic({ apiKey: config.anthropicApiKey, maxRetries: 0, timeout }) };
    return sdk;
  };
}

export function createAssistant(config, { loadSdk } = {}) {
  if (!config.anthropicApiKey) return null;
  const client = sdkClient(config, { timeout: ASK_TIMEOUT_MS, loadSdk });
  return {
    async answer({ question, context }) {
      const { Anthropic, client: anthropic } = await client();
      let response;
      try {
        response = await anthropic.beta.messages.create({
          model: config.anthropicModel || 'claude-sonnet-5-5',
          max_tokens: MAX_TOKENS, // caps the cost of a single question (thinking included)
          betas: ['server-side-fallback-2026-07-01'],
          fallbacks: 'default', // server-side safety fallback
          output_config: { effort: 'low' },
          system: SYSTEM_PROMPT,
          messages: [{ role: 'user', content: userContent(question, context) }],
        });
      } catch (error) { throw mapSdkError(error, Anthropic); }
      return readAnswer(response);
    }
  };
}

// Rolling-window limiter keyed by user (or one shared key for the global cap); `now` is injectable so
// tests can move the clock. release() hands back the most recent take (a later check rejected, or the
// question failed). Keys whose window has emptied are pruned, at most once an hour, so idle users don't pile up.
export function createAskLimiter({ limit = 30, windowMs = DAY_MS, now = () => Date.now() } = {}) {
  const hits = new Map();
  let prunedAt = -Infinity;
  return {
    take(key) {
      const t = now();
      if (t - prunedAt >= windowMs / 24) { prunedAt = t; for (const [k, list] of hits) if (!list.some(at => t - at < windowMs)) hits.delete(k); }
      const recent = (hits.get(key) || []).filter(at => t - at < windowMs);
      if (recent.length >= limit) { hits.set(key, recent); return false; }
      recent.push(t); hits.set(key, recent); return true;
    },
    release(key) { const list = hits.get(key); list?.pop(); if (list && !list.length) hits.delete(key); },
    get size() { return hits.size; }
  };
}
