import { loadConfig } from './config.js';
import { FileStore } from './store.js';
import { PlaidClient } from './plaid.js';
import { createApp, retryPendingAppleRevocations } from './app.js';
import { AppleIdentityVerifier, AppleTokenClient } from './apple.js';
import { createAssistant } from './assistant.js';
import { createSorter } from './sorter.js';

const config = loadConfig();
if (config.appleCredentialsProblem) console.error(`Sign in with Apple tokens will NOT be revoked when an account is deleted: ${config.appleCredentialsProblem}`);
const store = new FileStore(config.dataFile, config.encryptionKey);
await store.recoverAfterRestart().catch(error => console.warn(`Data file could not be normalised: ${error?.message || 'unknown error'}`));
const problem = await store.problem();
if (problem) console.error(`NOT HEALTHY: ${problem.reason}`);
const plaid = new PlaidClient(config);
const apple = new AppleIdentityVerifier({ bundleId: config.appleBundleId });
const appleTokens = new AppleTokenClient({ bundleId: config.appleBundleId, teamId: config.appleTeamId, keyId: config.appleKeyId, privateKey: config.applePrivateKey });
const assistant = createAssistant(config), sorter = createSorter(config);
const server = createApp({ config, store, plaid, apple, appleTokens: appleTokens.configured ? appleTokens : null, assistant, sorter });
// Render's proxy keeps connections open longer than Node's 5 s default; a shorter server timeout causes stray 502s.
server.keepAliveTimeout = 120_000;
server.headersTimeout = 121_000;
server.listen(config.port, () => console.log(`Stabilis bank service listening on :${config.port} (${config.plaidEnv})`));
// Render stops the old instance with SIGTERM on every deploy. Finish requests in progress first: one linking a bank
// may already have created a billed Plaid Item whose access token isn't saved yet.
process.once('SIGTERM', () => {
  server.close(() => server.finishRunning().then(() => store.queue).then(() => process.exit(0)));
  // A connection that just finished its request is kept open for the next one, which would hold up the stop.
  setInterval(() => server.closeIdleConnections(), 100);
});
// Apple revocations that failed during account deletion are retried at start and then hourly, and given up after 30 days.
{
  const retry = () => retryPendingAppleRevocations({ store, appleTokens: appleTokens.configured ? appleTokens : null }).catch(error => console.warn(`Pending Apple revocations could not be retried: ${error?.message || 'unknown error'}`));
  retry();
  setInterval(retry, 60 * 60 * 1000).unref();
}
