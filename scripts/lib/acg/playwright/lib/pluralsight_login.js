'use strict';

const fs = require('fs');
const path = require('path');

const SIGNIN_URL = 'https://app.pluralsight.com/id/signin';
const SANDBOX_URL = 'https://app.pluralsight.com/hands-on/playground/cloud-sandboxes';
// Pluralsight's identity form uses PascalCase attributes (name="Username", id="Username") on a
// type="text" input. CSS attribute VALUES are case-sensitive, so a lowercase [name="username"]
// arm matches nothing -- measured live: the old selector returned count=0 while the form was
// fully rendered and visible. Keep the " i" flag on every name/id arm.
const EMAIL_SELECTOR = 'input[type="email"], input[name="username" i], input[name="email" i], input[id="username" i], input[name="email-address" i], input[id="email-address" i], input[autocomplete="email" i]';
const PASSWORD_SELECTOR = 'input[type="password"]';
const SUBMIT_SELECTOR = 'button[type="submit"], button:has-text("Sign in"), input[type="submit"]';
const FIELD_TIMEOUT_MS = 15000;
const LOGGED_IN_SELECTORS = [
  '[data-testid="user-menu"]',
  '[aria-label="User menu"]',
  '[aria-label*="account" i]',
  'img[alt*="avatar" i]',
  '.psPrismAvatar .psPrismMonogram[aria-label]',
];

const SIGNED_OUT_SELECTORS = [
  'a[href*="/id/signin"]',
  'button:has-text("Sign in")',
  'a:has-text("Sign in")',
];
const MFA_SELECTORS = [
  'input[autocomplete="one-time-code"]',
  'text=/verification code/i',
  'text=/two-?factor/i',
  'text=/enter the code/i',
];

// The Pluralsight identity SPA drops Playwright's synthetic click (force:true skips
// actionability but still issues the click the SPA ignores, and does not waive the
// viewport requirement). Drive submit with a dispatched DOM MouseEvent instead.
// evaluate() would otherwise fall back to Playwright's 30s default budget while the rest of
// this module waits on FIELD_TIMEOUT_MS. Wait explicitly so a never-rendered submit button
// fails on this module's own budget.
async function _robustClick(locator, timeoutMs = FIELD_TIMEOUT_MS) {
  await locator.waitFor({ state: 'visible', timeout: timeoutMs });
  await locator.evaluate(el => {
    el.scrollIntoView({ block: 'center', inline: 'center' });
    el.dispatchEvent(new MouseEvent('click', { bubbles: true, cancelable: true, view: window }));
  });
}

async function anyVisible(page, selectors, timeoutMs) {
  const checks = selectors.map((selector) =>
    page.locator(selector).first().waitFor({ state: 'visible', timeout: timeoutMs }).then(() => true).catch(() => false),
  );
  if (checks.length === 0) {
    return false;
  }
  return new Promise((resolve) => {
    let pending = checks.length;
    for (const check of checks) {
      check.then((visible) => {
        if (visible) {
          resolve(true);
        } else if ((pending -= 1) === 0) {
          resolve(false);
        }
      });
    }
  });
}

async function _waitForEither(page, selectors, timeoutMs) {
  return new Promise(resolve => {
    let pending = selectors.length;
    selectors.forEach((selector, index) => {
      page.locator(selector).first().waitFor({ state: 'visible', timeout: timeoutMs })
        .then(() => resolve(index)).catch(() => {
          pending -= 1;
          if (pending === 0) resolve(-1);
        });
    });
  });
}

async function _submitForField(page, fieldSelector) {
  const field = page.locator(fieldSelector).first();
  const form = field.locator('xpath=ancestor::form').first();
  if (await form.count()) {
    const submit = form.locator('button[type="submit"], input[type="submit"], button:not([type])')
      .filter({ hasNotText: /a cloud guru|\bsso\b/i }).first();
    if (await submit.count()) {
      await _robustClick(submit);
      return;
    }
  }
  const submit = page.locator(SUBMIT_SELECTOR).filter({ hasNotText: /a cloud guru|\bsso\b/i }).first();
  await _robustClick(submit);
}

function urlLooksSignedOut(url) {
  return typeof url === 'string' && /^https:\/\/app\.pluralsight\.com\/id(\/|$|\?)/.test(url);
}

async function pageLooksSignedOut(page, timeoutMs = 1500) {
  if (urlLooksSignedOut(page.url())) {
    return true;
  }
  return anyVisible(page, SIGNED_OUT_SELECTORS, timeoutMs);
}

async function pageLooksLoggedIn(page, options) {
  const { attempts = 1, perSelectorTimeoutMs = 1500, settleMs = 1000 } = options || {};
  for (let i = 0; i < attempts; i += 1) {
    if (await pageLooksSignedOut(page, perSelectorTimeoutMs)) {
      return false;
    }
    if (await anyVisible(page, LOGGED_IN_SELECTORS, perSelectorTimeoutMs)) {
      return true;
    }
    if (i < attempts - 1) {
      await page.waitForLoadState('networkidle', { timeout: 5000 }).catch(() => {});
      await page.waitForTimeout(settleMs);
    }
  }
  return false;
}

async function fillIfVisible(page, selector, value, timeoutMs) {
  const field = page.locator(selector).first();
  try {
    await field.waitFor({ state: 'visible', timeout: timeoutMs });
  } catch {
    return false;
  }
  const fieldName = selector === PASSWORD_SELECTOR ? 'password' : selector === EMAIL_SELECTOR ? 'email' : 'field';
  try {
    await field.fill('');
    await field.fill(value);
  } catch {
    throw new Error(`fill_failed: ${fieldName}`);
  }
  return true;
}

async function _loginDiagnostic(page, reason, step, screenshotAllowed, username) {
  let screenshot = '';
  if (screenshotAllowed) {
    try {
      const stateHome = process.env.XDG_STATE_HOME && path.isAbsolute(process.env.XDG_STATE_HOME)
        ? process.env.XDG_STATE_HOME
        : path.join(require('os').homedir(), '.local', 'state');
      const dir = path.join(stateHome, 'k3d-manager', 'acg-diag');
      try {
        const existing = fs.lstatSync(dir);
        if (existing.isSymbolicLink() || !existing.isDirectory()) throw new Error('invalid diagnostic directory');
      } catch (err) {
        if (err.code !== 'ENOENT') throw err;
      }
      fs.mkdirSync(dir, { recursive: true, mode: 0o700 });
      const directoryStat = fs.lstatSync(dir);
      if (directoryStat.isSymbolicLink() || !directoryStat.isDirectory()) throw new Error('invalid diagnostic directory');
      fs.chmodSync(dir, 0o700);
      const stamp = new Date().toISOString().replace(/[-:]/g, '').replace(/\.\d{3}/, '');
      let file = path.join(dir, `login-${stamp}.png`);
      let suffix = 0;
      while (fs.existsSync(file)) {
        suffix += 1;
        file = path.join(dir, `login-${stamp}-${suffix}.png`);
      }
      const image = await page.screenshot();
      fs.writeFileSync(file, image, { mode: 0o600, flag: 'wx' });
      screenshot = ` screenshot=${file}`;
      try { fs.chmodSync(file, 0o600); } catch { /* The file was created with mode 0600. */ }
      try {
        const old = fs.readdirSync(dir).filter(name => /^login-.*\.png$/.test(name) && path.join(dir, name) !== file)
          .map(name => ({ name, time: fs.statSync(path.join(dir, name)).mtimeMs }))
          .sort((a, b) => b.time - a.time);
        old.slice(4).forEach(item => fs.unlinkSync(path.join(dir, item.name)));
      } catch {
        // Retention is best effort; the screenshot has already been written and reported.
      }
    } catch {
      if (!screenshot) screenshot = ' screenshot=failed';
    }
  }

  const safeUrl = (() => {
    try {
      const parsed = new URL(page.url());
      return `${parsed.origin}${parsed.pathname}`;
    } catch {
      return 'unknown';
    }
  })();
  let title = '';
  try {
    title = (await page.title()).replace(/[\x00-\x1f\x7f]/g, '');
    if (username) title = title.split(username).join('[redacted]');
    title = title.replace(/"/g, '').slice(0, 80);
  } catch { title = 'unavailable'; }
  const count = async selector => {
    try { return await page.locator(selector).count(); } catch { return 0; }
  };
  const [emailMatches, passwordMatches, challengeFrames, loggedIn, signedOut] = await Promise.all([
    count(EMAIL_SELECTOR), count(PASSWORD_SELECTOR), count('iframe[src*="challenges.cloudflare.com"]'),
    anyVisible(page, LOGGED_IN_SELECTORS, 1000).catch(() => false),
    pageLooksSignedOut(page, 1000).catch(() => false),
  ]);
  const challenge = /just a moment|attention required/i.test(title) || challengeFrames > 0;
  console.error(`ACG_LOGIN_DIAG: reason=${reason} step=${step} url=${safeUrl} title="${title}" challenge=${challenge ? 'yes' : 'no'} email_matches=${emailMatches} password_matches=${passwordMatches} signed_out=${signedOut ? 'yes' : 'no'} logged_in=${loggedIn ? 'yes' : 'no'}${screenshot}`);
}

async function loginWithPage(page, username, password) {
  if (!username || !password) {
    return { ok: false, reason: 'no_creds' };
  }

  await page.goto(SIGNIN_URL, { waitUntil: 'domcontentloaded', timeout: 30000 }).catch(() => {});

  if (!urlLooksSignedOut(page.url()) && await pageLooksLoggedIn(page)) {
    return { ok: true, reason: 'already_logged_in' };
  }

  const firstField = await _waitForEither(page, [EMAIL_SELECTOR, PASSWORD_SELECTOR], FIELD_TIMEOUT_MS);
  if (firstField < 0) {
    console.error('ACG_LOGIN_FIELDS_MISSING: email=missing password=missing');
    await _loginDiagnostic(page, 'login_form_unavailable', 'email', true, username);
    return { ok: false, reason: 'login_form_unavailable' };
  }

  let passwordFilled = false;
  if (firstField === 0) {
    const emailFilled = await fillIfVisible(page, EMAIL_SELECTOR, username, FIELD_TIMEOUT_MS);
    if (emailFilled) {
      passwordFilled = await fillIfVisible(page, PASSWORD_SELECTOR, password, 1500);
      if (!passwordFilled) {
        await _submitForField(page, EMAIL_SELECTOR);
        passwordFilled = await fillIfVisible(page, PASSWORD_SELECTOR, password, FIELD_TIMEOUT_MS);
        if (!passwordFilled) {
          console.error('ACG_LOGIN_FIELDS_MISSING: email=filled password=missing');
          await _loginDiagnostic(page, 'password_step_unavailable', 'password', false, username);
          return { ok: false, reason: 'password_step_unavailable' };
        }
      }
    }
  } else {
    passwordFilled = await fillIfVisible(page, PASSWORD_SELECTOR, password, FIELD_TIMEOUT_MS);
  }

  if (!passwordFilled) {
    console.error('ACG_LOGIN_FIELDS_MISSING: email=missing password=missing');
    await _loginDiagnostic(page, 'login_form_unavailable', firstField === 0 ? 'email' : 'password', true, username);
    return { ok: false, reason: 'login_form_unavailable' };
  }

  await _submitForField(page, PASSWORD_SELECTOR);
  const postSubmit = await Promise.race([
    page.waitForURL(url => !urlLooksSignedOut(url.toString()), { timeout: FIELD_TIMEOUT_MS }).then(() => 'navigated').catch(() => 'url_timeout'),
    anyVisible(page, MFA_SELECTORS, FIELD_TIMEOUT_MS).then(visible => visible ? 'mfa' : 'no_mfa'),
  ]);

  if (postSubmit === 'mfa' || (urlLooksSignedOut(page.url()) && await anyVisible(page, MFA_SELECTORS, 3000))) {
    return { ok: false, reason: 'mfa_required' };
  }

  await page.goto(SANDBOX_URL, { waitUntil: 'domcontentloaded', timeout: 30000 }).catch(() => {});
  await page.waitForTimeout(2000);

  if (!urlLooksSignedOut(page.url()) && await pageLooksLoggedIn(page)) {
    return { ok: true, reason: 'authenticated' };
  }

  await _loginDiagnostic(page, 'login_failed', 'submitted', false, username);
  return { ok: false, reason: 'login_failed' };
}

module.exports = {
  EMAIL_SELECTOR,
  LOGGED_IN_SELECTORS,
  MFA_SELECTORS,
  _robustClick,
  PASSWORD_SELECTOR,
  SANDBOX_URL,
  SIGNED_OUT_SELECTORS,
  SIGNIN_URL,
  SUBMIT_SELECTOR,
  anyVisible,
  loginWithPage,
  pageLooksLoggedIn,
  pageLooksSignedOut,
  urlLooksSignedOut,
};
