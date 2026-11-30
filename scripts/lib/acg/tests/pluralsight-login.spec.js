const { test, expect } = require('@playwright/test');
const fs = require('fs');
const os = require('os');
const path = require('path');
const { loginWithPage } = require('../playwright/lib/pluralsight_login');

const APP = 'https://app.pluralsight.com';
const FIXTURES = path.join(__dirname, 'fixtures');
let originalXdgStateHome;
let scratchStateHome;
let records;
let authenticated;
let currentFixture;

async function installFixture(page, fixture) {
  records = [];
  authenticated = false;
  currentFixture = fixture;
  await page.exposeBinding('nodeRecord', (_, ...entry) => {
    records.push(entry);
    if (entry[0] === 'submit' && entry[1] !== 'email') authenticated = true;
  });
}

test.beforeEach(async ({ page }) => {
  test.setTimeout(60000);
  currentFixture = undefined;
  originalXdgStateHome = process.env.XDG_STATE_HOME;
  scratchStateHome = fs.mkdtempSync(path.join(os.tmpdir(), 'acg-login-e2e-'));
  if (!scratchStateHome.startsWith(os.tmpdir())) throw new Error('diagnostic state dir is outside os.tmpdir()');
  process.env.XDG_STATE_HOME = scratchStateHome;
  await page.route('**/*', async route => {
    const url = new URL(route.request().url());
    if (!currentFixture || url.origin !== APP) return route.abort();
    if (url.pathname === '/hands-on/playground/cloud-sandboxes' && authenticated) {
      return route.fulfill({ status: 200, contentType: 'text/html', body: '<div data-testid="user-menu">Signed in</div>' });
    }
    const requested = url.pathname === '/id/signin' || url.pathname === '/id' || url.pathname === '/library/';
    if (!requested) return route.abort();
    return route.fulfill({ status: 200, contentType: 'text/html', body: fs.readFileSync(path.join(FIXTURES, currentFixture), 'utf8') });
  });
});

test.afterEach(async () => {
  if (originalXdgStateHome === undefined) delete process.env.XDG_STATE_HOME;
  else process.env.XDG_STATE_HOME = originalXdgStateHome;
  if (scratchStateHome) fs.rmSync(scratchStateHome, { recursive: true, force: true });
  scratchStateHome = undefined;
  currentFixture = undefined;
});

test('two-step sign-in submits each form and authenticates', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-two-step.html');
  await page.addInitScript(() => { window.fixtureMode = 'two-step'; });
  await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: true, reason: 'authenticated' });
  expect(records.filter(entry => entry[0] === 'submit').map(entry => entry[1])).toEqual(['email', 'password']);
  expect(records.some(entry => entry[0] === 'banner' || entry[0] === 'sso')).toBe(false);
});

test('two-step sign-in accepts an untyped submit button', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-two-step.html');
  await page.addInitScript(() => { window.fixtureMode = 'untyped-submit'; });
  await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: true, reason: 'authenticated' });
  expect(records.filter(entry => entry[0] === 'submit').map(entry => entry[1])).toEqual(['email', 'password']);
});

test('one-step sign-in uses its form submit despite the earlier banner', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-one-step.html');
  await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: true, reason: 'authenticated' });
  expect(records.filter(entry => entry[0] === 'submit')).toEqual([['submit', 'one-step']]);
  expect(records.some(entry => entry[0] === 'banner' || entry[0] === 'sso')).toBe(false);
});

test('missing second step reports password_step_unavailable without screenshot', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-two-step.html');
  await page.addInitScript(() => { window.fixtureMode = 'missing-password'; });
  const errors = [];
  const originalError = console.error;
  console.error = (...args) => errors.push(args.join(' '));
  try {
    await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: false, reason: 'password_step_unavailable' });
  } finally { console.error = originalError; }
  expect(errors.some(line => line.includes('ACG_LOGIN_FIELDS_MISSING: email=filled password=missing'))).toBe(true);
  const diag = errors.filter(line => line.startsWith('ACG_LOGIN_DIAG:'));
  expect(diag).toHaveLength(1);
  expect(diag[0]).toContain('reason=password_step_unavailable step=password');
  expect(diag[0]).not.toContain('screenshot=');
});

test('MFA after password submit remains refused', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-two-step.html');
  await page.addInitScript(() => { window.fixtureMode = 'mfa'; });
  await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: false, reason: 'mfa_required' });
});

test('formless sign-in filters banner and SSO from its submit fallback', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-formless.html');
  await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: true, reason: 'authenticated' });
  expect(records.filter(entry => entry[0] === 'submit')).toEqual([['submit', 'formless']]);
  expect(records.some(entry => entry[0] === 'banner' || entry[0] === 'sso')).toBe(false);
});

test('password-only start submits screen two directly', async ({ page }) => {
  await installFixture(page, 'pluralsight-signin-two-step.html');
  await page.addInitScript(() => { window.fixtureMode = 'password-only'; });
  await expect(loginWithPage(page, 'probe@example.com', 'fixture-password')).resolves.toEqual({ ok: true, reason: 'authenticated' });
  expect(records.filter(entry => entry[0] === 'submit').map(entry => entry[1])).toEqual(['password']);
});
