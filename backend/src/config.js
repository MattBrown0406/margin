import crypto from 'node:crypto';

export const MAX_SESSION_TTL_DAYS = 90;

// A .p8 key as it survives being pasted into a dashboard: quoted, with `\n` for line breaks, with its line breaks turned
// into spaces or lost, without all of its BEGIN/END lines, or with its variable's name in front. Rebuilt as proper PEM;
// '' when there is no key in it.
export function normalizePem(value) {
  const base64 = String(value || '').replace(/^\s*["'“”]?APPLE_PRIVATE_KEY\s*=/, '').replace(/\\+[rn]/g, '').replace(/-*\s*(BEGIN|END)\s*(EC\s*)?PRIVATE\s*KEY\s*-*/g, '').replace(/[^A-Za-z0-9+/=]/g, '');
  const label = /BEGIN\s*EC\s*PRIVATE/.test(String(value || '')) ? 'EC PRIVATE KEY' : 'PRIVATE KEY';     // converted from Apple's file, which has the plain one
  return base64 ? `-----BEGIN ${label}-----\n${base64.match(/.{1,64}/g).join('\n')}\n-----END ${label}-----\n` : '';
}

// Apple's ids are 10 capital letters and digits. Quotes, or the whole name of the key's file, may have come along.
const appleId = value => String(value || '').replace(/["'“”\s]/g, '').replace(/^AuthKey_/i, '').replace(/\.p8$/i, '').toUpperCase();

// Why the Sign in with Apple REST credentials can't be used, or null when they can (or none are set).
function appleCredentialsProblem({ appleTeamId, appleKeyId, applePrivateKey }) {
  const credentials = [appleTeamId, appleKeyId, applePrivateKey];
  if (!credentials.some(Boolean)) return null;
  if (!credentials.every(Boolean)) return 'APPLE_TEAM_ID, APPLE_KEY_ID and APPLE_PRIVATE_KEY must be set together';
  for (const [name, value] of [['APPLE_TEAM_ID', appleTeamId], ['APPLE_KEY_ID', appleKeyId]]) if (!/^[A-Z0-9]{10}$/.test(value)) return `${name} must be the 10-character id Apple shows`;
  let key; try { key = crypto.createPrivateKey(applePrivateKey); } catch { return 'APPLE_PRIVATE_KEY must be the .p8 PEM private key'; }
  // Apple's client secret is ES256: anything but a P-256 EC key would only fail later, at the first exchange.
  if (key.asymmetricKeyType !== 'ec' || key.asymmetricKeyDetails?.namedCurve !== 'prime256v1') return 'APPLE_PRIVATE_KEY must be a P-256 (ES256) .p8 key';
  return null;
}

export function loadConfig(environment = process.env) {
  // A space or line break copied along with a value would otherwise make a correct key look wrong.
  const env = Object.fromEntries(Object.entries(environment).map(([name, value]) => [name, typeof value === 'string' ? value.trim() : value]));
  const production = env.NODE_ENV === 'production';
  const config = {
    port: Number(env.PORT || 8787),
    nodeEnv: env.NODE_ENV || 'development',
    plaidEnv: env.PLAID_ENV || 'sandbox',
    plaidClientId: env.PLAID_CLIENT_ID || '',
    plaidSecret: env.PLAID_SECRET || '',
    plaidRedirectUri: env.PLAID_REDIRECT_URI || '',
    jwtSecret: env.MARGIN_JWT_SECRET || '',
    jwtIssuer: env.MARGIN_JWT_ISSUER || '',
    jwtAudience: env.MARGIN_JWT_AUDIENCE || '',
    encryptionKey: env.TOKEN_ENCRYPTION_KEY || '',
    dataFile: env.DATA_FILE || './data/margin-bank-data.json',
    appleBundleId: env.APPLE_BUNDLE_ID || '',
    // Sign in with Apple REST credentials (optional): enable token revocation on account deletion.
    appleTeamId: appleId(env.APPLE_TEAM_ID),
    appleKeyId: appleId(env.APPLE_KEY_ID),
    applePrivateKey: normalizePem(env.APPLE_PRIVATE_KEY),
    sessionTtlDays: env.MARGIN_SESSION_TTL_DAYS ? Number(env.MARGIN_SESSION_TTL_DAYS) : 30,
    anthropicApiKey: env.ANTHROPIC_API_KEY || '',
    anthropicModel: env.ANTHROPIC_MODEL || 'claude-sonnet-5-5',
    askDailyGlobalLimit: env.ASK_DAILY_GLOBAL_LIMIT ? Number(env.ASK_DAILY_GLOBAL_LIMIT) : 2000
  };
  if (!['sandbox', 'production'].includes(config.plaidEnv)) throw new Error('PLAID_ENV must be sandbox or production (Plaid retired its development environment)');
  if (!Number.isInteger(config.sessionTtlDays) || config.sessionTtlDays < 1 || config.sessionTtlDays > MAX_SESSION_TTL_DAYS) throw new Error(`MARGIN_SESSION_TTL_DAYS must be a whole number of days from 1 to ${MAX_SESSION_TTL_DAYS}`);
  if (!Number.isInteger(config.askDailyGlobalLimit) || config.askDailyGlobalLimit < 1) throw new Error('ASK_DAILY_GLOBAL_LIMIT must be a positive whole number');
  // These only add revoking the Apple sign-in on account deletion. A mistake in them turns that off and says so (the log
  // and /health) instead of stopping the service: a service that can't start leaves the previous version running, unseen.
  config.appleCredentialsProblem = appleCredentialsProblem(config);
  if (config.appleCredentialsProblem) Object.assign(config, { appleTeamId: '', appleKeyId: '', applePrivateKey: '' });
  if (production) {
    if (config.jwtSecret.length < 32) throw new Error('MARGIN_JWT_SECRET must be at least 32 characters in production');
    if (!config.jwtIssuer || !config.jwtAudience) throw new Error('MARGIN_JWT_ISSUER and MARGIN_JWT_AUDIENCE are required in production');
    if (!config.plaidClientId || !config.plaidSecret) throw new Error('Plaid credentials are required in production');
    if (!config.appleBundleId) throw new Error('APPLE_BUNDLE_ID is required in production');
  }
  // Checked in every environment: without it the first link would exchange (and spend) the
  // public token, then fail to store the access token.
  if (!/^[a-f0-9]{64}$/i.test(config.encryptionKey)) throw new Error('TOKEN_ENCRYPTION_KEY must be 32 bytes encoded as 64 hex characters');
  return config;
}
