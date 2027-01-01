// Builds stabilisapp.com: wraps each page in pages/ with the shared header and footer and writes it to public/.
// The privacy policy is the bank service's own text (backend/src/privacy.js), so the two can't drift apart.
// Run `node site/build.mjs` after changing a page or the policy, then deploy the site folder.
import { readFile, writeFile } from 'node:fs/promises';
import { PRIVACY_UPDATED, privacyPolicyHtml } from '../backend/src/privacy.js';

const here = name => new URL(name, import.meta.url);
const ORIGIN = 'https://stabilisapp.com', EMAIL = 'matt@freedominterventions.com';
const SITE_PRIVACY_UPDATED = 'December 31, 2026'; // when the website section below last changed
const mail = `<a href="mailto:${EMAIL}?subject=Stabilis">${EMAIL}</a>`;

const replaceOnce = (text, from, to) => {
  if (text.split(from).length !== 2) throw new Error(`The privacy policy no longer has exactly one “${from}”; update site/build.mjs`);
  return text.replace(from, () => to);
};
function privacyBody() {
  let body = /<body>([\s\S]*)<\/body>/.exec(privacyPolicyHtml({ appleRevocation: true }))[1];
  const latest = Date.parse(PRIVACY_UPDATED) > Date.parse(SITE_PRIVACY_UPDATED) ? PRIVACY_UPDATED : SITE_PRIVACY_UPDATED;
  body = replaceOnce(body, `Last updated ${PRIVACY_UPDATED}.`, `Last updated ${latest}.`);
  body = replaceOnce(body, '<h2>Children</h2>', `<h2>This website and email</h2>
<p>stabilisapp.com has no accounts, no cookies and no analytics. Its host, Vercel, records standard request logs (such as IP address, time and the page requested) to keep the site running and secure. If you email us, we receive your address and what you write, and use them only to answer you.</p>

<h2>Children</h2>`);
  return replaceOnce(body, 'Questions: use the support link on the Stabilis App Store page.', `Stabilis is made by Matt Brown. Questions: ${mail}.`);
}

const pages = [
  { file: 'index', path: '/', title: 'Stabilis: know what you can safely spend today', description: 'Stabilis is a budgeting app for people who are paid by the job. It counts only the money you have actually received.', home: true },
  { file: 'privacy', path: '/privacy', title: 'Privacy Policy | Stabilis', description: 'What Stabilis collects, where it goes, and how to delete it.', body: privacyBody },
  { file: 'terms', path: '/terms', title: 'Terms of Use | Stabilis', description: 'The terms for using the Stabilis app and website.' },
  { file: 'support', path: '/support', title: 'Support | Stabilis', description: 'Answers to common questions about Stabilis, and how to reach us.' },
  // Where a bank sends people back after its own sign-in. Normally this opens the app instead of showing (see .well-known).
  { file: 'plaid', path: null, title: 'Go back to Stabilis', description: 'Open the Stabilis app to finish connecting your bank.' },
  { file: '404', path: null, title: 'Page not found | Stabilis', description: 'This page does not exist.' },
];
const link = (page, path, label) => `<a href="${path}"${page.path === path ? ' aria-current="page"' : ''}>${label}</a>`;

for (const page of pages) {
  const body = page.body ? page.body() : (await readFile(here(`pages/${page.file}.html`), 'utf8')).replaceAll('{{mail}}', mail);
  const main = page.home ? body : `<article class="doc">\n${body.trim()}\n</article>`;
  await writeFile(here(`public/${page.file}.html`), `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width, initial-scale=1">
<title>${page.title}</title>
<meta name="description" content="${page.description}">
${page.path ? `<link rel="canonical" href="${ORIGIN}${page.path}">
<meta property="og:type" content="website">
<meta property="og:site_name" content="Stabilis">
<meta property="og:title" content="${page.title}">
<meta property="og:description" content="${page.description}">
<meta property="og:url" content="${ORIGIN}${page.path}">
<meta property="og:image" content="${ORIGIN}/img/share.jpg">
<meta name="twitter:card" content="summary_large_image">` : '<meta name="robots" content="noindex">'}
<meta name="theme-color" content="#141f24">
<link rel="icon" href="/img/icon-64.png" type="image/png">
<link rel="apple-touch-icon" href="/img/icon-180.png">
<link rel="stylesheet" href="/site.css">
</head>
<body>
<a class="skip" href="#main">Skip to content</a>
<header class="top">
<div class="wrap">
<a class="brand" href="/"><img src="/img/coin-96.png" alt="" width="36" height="36"><span>Stabilis</span></a>
<nav aria-label="Main">${link(page, '/support', 'Support')}${link(page, '/privacy', 'Privacy')}</nav>
</div>
</header>
<main id="main">
${main}
</main>
<footer>
<div class="wrap">
<p>Stabilis is made by Matt Brown. <a href="mailto:${EMAIL}?subject=Stabilis">Email us</a></p>
<nav aria-label="Footer">${link(page, '/', 'Home')}${link(page, '/support', 'Support')}${link(page, '/privacy', 'Privacy')}${link(page, '/terms', 'Terms')}</nav>
<p class="small">iPhone, iPad, iCloud and App Store are trademarks of Apple Inc. Plaid is a trademark of Plaid Inc.</p>
</div>
</footer>
</body>
</html>
`);
}
console.log(`Built ${pages.length} pages`);
