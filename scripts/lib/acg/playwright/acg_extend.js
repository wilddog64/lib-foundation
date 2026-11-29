const { chromium } = require('playwright');
const fs = require('fs');
const os = require('os');
const path = require('path');

/**
 * scripts/playwright/acg_extend.js
 *
 * Static Playwright script to extend the ACG sandbox TTL by 4 hours.
 * Launches a persistent Chrome context — session persists across runs via auth dir.
 * Auth dir: PLAYWRIGHT_AUTH_DIR or ~/.local/share/k3d-manager/pw-profile
 *
 * Usage: node acg_extend.js <sandbox-url>
 */

const AUTH_DIR = process.env.PLAYWRIGHT_AUTH_DIR || path.join(os.homedir(), '.local', 'share', 'k3d-manager', 'pw-profile');

const CDP_HOST = process.env.PLAYWRIGHT_CDP_HOST || '127.0.0.1';
const CDP_PORT = process.env.PLAYWRIGHT_CDP_PORT || '9222';
const CDP_URL = `http://${CDP_HOST}:${CDP_PORT}`;

function _ghostRecoveryAllowed(env = process.env) {
  return env.K3DM_ACG_NO_GHOST_RECOVERY !== '1';
}

function _guiFallbackAllowed(env = process.env) {
  return env.K3DM_NONINTERACTIVE !== '1';
}

function _normalizeSandboxUrl(targetUrl) {
  if (targetUrl.includes('cloud-playground/cloud-sandboxes')) {
    return targetUrl.replace('cloud-playground/cloud-sandboxes', 'hands-on/playground/cloud-sandboxes');
  }
  return targetUrl;
}

function _isSandboxPageUrl(url) {
  try {
    return url.includes('cloud-sandboxes');
  } catch {
    return false;
  }
}

function _selectExtendPage(allPages) {
  return allPages.find(p => {
    try { return _isSandboxPageUrl(p.url()); } catch { return false; }
  }) || allPages.find(p => {
    try { return new URL(p.url()).hostname.endsWith('.pluralsight.com'); } catch { return false; }
  }) || allPages[0] || null;
}

function _isFirstRun() {
  try {
    return !fs.existsSync(AUTH_DIR) || fs.readdirSync(AUTH_DIR).length === 0;
  } catch {
    return true;
  }
}

async function _waitForVisibleExtendButton(page, selectors, timeoutMs, phaseLabel) {
  const deadline = Date.now() + timeoutMs;

  while (Date.now() <= deadline) {
    const remainingMs = Math.max(0, deadline - Date.now());
    if (remainingMs === 0 && timeoutMs > 0) {
      break;
    }

    for (const selector of selectors) {
      const btn = page.locator(selector).first();
      const visible = await btn.isVisible({ timeout: remainingMs }).catch(() => false);
      if (visible) {
        console.error(`INFO: Found extend button${phaseLabel ? ` (${phaseLabel})` : ''} with selector: ${selector}`);
        return btn;
      }
    }

    if (Date.now() < deadline) {
      await page.waitForTimeout(500);
    }
  }

  return null;
}

function _sanitizePhaseLabel(phaseLabel) {
  return phaseLabel
    ? phaseLabel.toLowerCase().replace(/[^a-z0-9]+/g, '_').replace(/^_+|_+$/g, '')
    : '';
}

async function _captureExtendFailure(page, phaseLabel) {
  const diagnosticsDir = path.join(os.homedir(), '.local', 'share', 'k3d-manager');
  const safePhaseLabel = _sanitizePhaseLabel(phaseLabel);
  const screenshotPath = path.join(
    diagnosticsDir,
    `acg-extend-failure-${Date.now()}${safePhaseLabel ? `-${safePhaseLabel}` : ''}.png`
  );

  try {
    await fs.promises.mkdir(diagnosticsDir, { recursive: true });
    await page.screenshot({ path: screenshotPath, fullPage: false, timeout: 10000 });
    console.error(`INFO: Saved extend failure screenshot to ${screenshotPath}`);
  } catch (err) {
    console.error(`WARN: Could not save extend failure screenshot: ${err.message}`);
  }
}

function _safeButtonLabels(labels) {
  const seen = new Set();
  const out = [];
  for (const raw of labels || []) {
    const label = String(raw || '').replace(/\s+/g, ' ').trim();
    if (!label) continue;
    if (/[A-Za-z0-9+/=]{16,}/.test(label)) continue;
    const clipped = label.length > 60 ? `${label.slice(0, 60)}…` : label;
    if (seen.has(clipped)) continue;
    seen.add(clipped);
    out.push(clipped);
    if (out.length >= 40) break;
  }
  return out;
}

async function _logVisibleButtonLabels(page) {
  const state = await page.evaluate(() => {
    const visible = (el) => {
      const r = el.getBoundingClientRect();
      return r.width > 0 && r.height > 0;
    };
    const labels = Array.from(document.querySelectorAll('button, [role="button"]'))
      .filter(visible)
      .map(el => el.innerText || el.getAttribute('aria-label') || '');
    const dialog = Array.from(document.querySelectorAll('[role="dialog"], [role="alertdialog"]'))
      .some(visible);
    return { labels, dialog };
  }).catch(() => ({ labels: [], dialog: false }));
  console.error(`INFO: Dialog open at failure: ${state.dialog ? 'yes' : 'no'}`);
  console.error(`INFO: Visible buttons at failure: ${JSON.stringify(_safeButtonLabels(state.labels))}`);
}

// The page shows the shutdown time of day without a date. A sandbox never has more than 6 hours
// left, so resolve the time to the instant within 6 hours of now: a time just past midnight is
// tomorrow, and a time more than 6 hours ahead is yesterday's shutdown (already expired).
function _remainingMinsFromShutdown(hours, mins, now) {
  const windowMs = 6 * 60 * 60 * 1000;
  const dayMs = 24 * 60 * 60 * 1000;
  const shutdownTime = new Date(now.getTime());
  shutdownTime.setHours(hours, mins, 0, 0);
  let deltaMs = shutdownTime.getTime() - now.getTime();
  if (deltaMs < 0 && deltaMs + dayMs < windowMs) {
    deltaMs += dayMs;
  } else if (deltaMs > windowMs) {
    deltaMs -= dayMs;
  }
  return Math.floor(deltaMs / 60000);
}

async function _findExtendButton(page, selectors, targetUrl, waitMs = 15000) {
  const onPage = await _waitForVisibleExtendButton(page, selectors, waitMs, 'on sandbox page');
  if (onPage) return onPage;
  console.error('INFO: Extend button not visible — reloading the sandbox page and retrying...');
  await page.goto(targetUrl, { waitUntil: 'domcontentloaded', timeout: 30000 }).catch(
    (e) => console.error(`WARN: Reload failed: ${e.message}`)
  );
  await page.waitForFunction(
    () => !document.querySelector('[aria-busy="true"]'),
    { timeout: 30000 }
  ).catch(() => console.error('WARN: Skeleton loaders did not clear after reload — proceeding'));
  return _waitForVisibleExtendButton(page, selectors, waitMs, 'after reload');
}

async function extendSandbox() {
  const checkMode = process.argv[3] === '--check';

  let targetUrl = process.argv[2];
  if (!targetUrl) {
    console.error('ERROR: No sandbox URL provided');
    process.exit(1);
  }
  targetUrl = _normalizeSandboxUrl(targetUrl);

  let browserContext;
  let _cdpBrowser = null;
  try {
    // Try to connect via CDP first to catch already-open modals
    try {
      _cdpBrowser = await chromium.connectOverCDP(CDP_URL);
      const _cdpContexts = _cdpBrowser.contexts();
      if (_cdpContexts.length > 0) {
        browserContext = _cdpContexts[0];
        console.error('INFO: Connected via CDP to existing browser session.');
      }
    } catch (e) {
      // CDP failed, fall back to persistent context
      _cdpBrowser = null;
    }

    if (!browserContext) {
      if (!_guiFallbackAllowed()) {
        console.error(`ACG_EXTEND_CDP_REQUIRED: CDP browser not reachable at ${CDP_URL}; not launching a visible browser (unattended run)`);
        process.exit(1);
      }
      if (_isFirstRun()) {
        console.error(`ERROR: Auth dir is empty (${AUTH_DIR}).`);
        console.error('ERROR: Run acg_get_credentials <sandbox-url> first to bootstrap the Pluralsight session.');
        process.exit(1);
      }
      browserContext = await chromium.launchPersistentContext(AUTH_DIR, {
        headless: false,
        channel: 'chrome',
        args: ['--password-store=basic'],
      });
    }

    const allPages = browserContext.pages();
    let page = _selectExtendPage(allPages);
    if (!page) {
      throw new Error('No page found in the browser context');
    }

    const currentUrl = page.url();
    const isOnSandboxPage = _isSandboxPageUrl(currentUrl);
    if (!isOnSandboxPage) {
      console.error(`INFO: Current tab is not on the sandbox page (${currentUrl}) — navigating to ${targetUrl}...`);
      await page.goto(targetUrl, { waitUntil: 'domcontentloaded', timeout: 60000 });
      const postNavUrl = page.url();
      if (postNavUrl.includes('/id') || postNavUrl.includes('sign-in') || postNavUrl.includes('login')) {
        throw new Error(`Pluralsight session expired — redirected to ${postNavUrl}. Re-login in Chrome and retry.`);
      }
    } else {
      console.error(`INFO: Already on sandbox page: ${currentUrl}`);
    }

    // If "Session extended" toast is already visible, extension already succeeded — return so finally runs.
    if (await page.locator('text="Session extended"').first().isVisible({ timeout: 2000 }).catch(() => false)) {
      console.error('INFO: "Session extended" toast already visible — extension already succeeded. Exiting.');
      return;
    }
    // Auto-dismiss "Session extended" toast whenever it blocks an action — fires on-demand, not a poll loop.
    await page.addLocatorHandler(
      page.getByText('Your sandbox has been extended.').first(),
      async () => {
        await page.keyboard.press('Escape').catch(() => {});
        await page.waitForTimeout(300);
      }
    );

    // Wait for skeleton loaders to clear
    await page.waitForFunction(
      () => !document.querySelector('[aria-busy="true"]'),
      { timeout: 30000 }
    ).catch(() => console.error('WARN: Skeleton loaders did not clear within 30s — proceeding anyway'));

    // 1. "Button First" check — if the modal is already open, just click it and finish.
    const extendSelectors = [
      '[data-testid="extend-sandbox-modal"] button:has-text("Extend")',
      '[role="alertdialog"] button:has-text("Extend")',
      '[role="dialog"] button:has-text("Extend")',
      '[data-heap-id="Hands-on Playground - Click - AWS Sandbox - Extend Sandbox"]',
      '[data-heap-id*="Extend Sandbox"]',
      '[data-heap-id*="Extend Session"]',
      'button:has-text("Extend Session")',
      'button:has-text("Extend Sandbox")',
      '[id="extend-sandbox"] button',
      'a:has-text("Extend Session")',
      '[role="button"]:has-text("Extend Session")',
      'button:has-text("Extend")',
      'button:has-text("+4")',
      'button:has-text("Add 4")',
      'button:has-text("Renew")',
      '[data-testid*="extend"]',
      '[aria-label*="extend" i]',
    ];

    let clicked = false;
    const immediateBtn = checkMode ? null : await _waitForVisibleExtendButton(page, extendSelectors, 0, 'immediately');
    if (immediateBtn) {
      await immediateBtn.click({ force: true });
      clicked = true;
    }

    if (clicked) {
      console.log('Extend action complete (Immediate).');
      // Wait for the extend API response before checking — the toast is posted asynchronously.
      await page.waitForTimeout(2000);
      // Dismiss the "Session extended" toast — anchor on the leaf body text then walk up
      // to the closest ancestor that owns a button (the toast card, not the whole page).
      const _toastBody = page.getByText('Your sandbox has been extended.');
      if (await _toastBody.isVisible({ timeout: 15000 }).catch(() => false)) {
        console.error('INFO: Dismissing "Session extended" toast...');
        await page.keyboard.press('Escape').catch(() => {});
        await page.waitForTimeout(300);
      }
      return;
    }

    // 2. Try to parse TTL and exit gracefully if > 1 hour remains
    // Use a broader text-based locator for the shutdown title
    const shutdownTitleLoc = page.locator('text=/Auto Shutdown/i').first();
    let remainingMins = null;

    if (await shutdownTitleLoc.isVisible({ timeout: 10000 }).catch(() => false)) {
      // Get text from parent to ensure we capture the time (which might be in a sibling <p>)
      const shutdownText = await shutdownTitleLoc.evaluate(el => el.parentElement.innerText).catch(() => '');
      const match = shutdownText.match(/at\s+(\d{1,2}:\d{2}(?:\s*)(?:AM|PM|am|pm))/i);
      if (match) {
        const timeStr = match[1].replace(/\s+/g, '');
        const now = new Date();
        const shutdownMatch = timeStr.match(/(\d+):(\d+)(AM|PM|am|pm)/i);
        if (shutdownMatch) {
          let hours = parseInt(shutdownMatch[1], 10);
          const mins = parseInt(shutdownMatch[2], 10);
          const ampm = shutdownMatch[3].toUpperCase();
          if (ampm === 'PM' && hours < 12) hours += 12;
          if (ampm === 'AM' && hours === 12) hours = 0;
          
          remainingMins = _remainingMinsFromShutdown(hours, mins, now);
          
          console.error(`INFO: Calculated remaining TTL: ~${remainingMins} minutes`);
          if (checkMode) {
            console.log(`REMAINING_MINS:${remainingMins}`);
            process.exit(0);
          }
          if (remainingMins > 65) {
            console.log(`INFO: Extension window not open yet (${remainingMins}m remaining). Skipping extension.`);
            process.exit(0);
          } else {
            console.error(`INFO: Within 1h extension window (${remainingMins}m remaining). Proceeding to extend...`);
          }
        }
      }
    } else {
      console.error(`WARN: Auto Shutdown text not found. Proceeding anyway.`);
    }
    if (checkMode) {
      console.log(`REMAINING_MINS:${remainingMins !== null ? remainingMins : -1}`);
      process.exit(0);
    }

    // 2b. Wait for the button where it appears (listing card or "Extend Your Session" dialog),
    // reloading once — the 0 ms immediate check above is a single snapshot.
    if (!clicked && !(remainingMins !== null && remainingMins <= 0)) {
      const _waitedBtn = await _findExtendButton(page, extendSelectors, targetUrl);
      if (_waitedBtn) {
        await _waitedBtn.click({ force: true });
        clicked = true;
      }
    }

    // 3. Reveal the panel/modal if still not clicked
    // isPanelOpen: "Auto Shutdown" text appears on the listing-page card — not a reliable signal
    // that the extend panel is open. If step 1 found no extend button, the panel is NOT open.
    const isPanelOpen = clicked;

    // Skip "Open Sandbox" when sandbox is already expired — clicking it navigates Playwright
    // away from the listing page where "Delete Sandbox" lives, causing Ghost State to fail.
    const _isSandboxExpired = remainingMins !== null && remainingMins <= 0;
    if (!isPanelOpen && !_isSandboxExpired) {
      // Click "Open Sandbox" on the card with the "Auto Shutdown" banner (the running sandbox),
      // not .first() which always picks the first card (AWS) regardless of provider.
      const _allOpenBtns = page.locator('button:has-text("Open Sandbox")');
      const _btnCount = await _allOpenBtns.count();
      let _openBtn = null;
      for (let _i = 0; _i < _btnCount; _i++) {
        const _hasShutdown = await _allOpenBtns.nth(_i).evaluate(el => {
          let node = el.parentElement;
          for (let _j = 0; _j < 6; _j++) {
            if (!node) break;
            if (/auto\s*shutdown/i.test(node.innerText || '')) return true;
            node = node.parentElement;
          }
          return false;
        }).catch(() => false);
        if (_hasShutdown) { _openBtn = _allOpenBtns.nth(_i); break; }
      }
      if (!_openBtn) {
        _openBtn = page.locator('button:has-text("Open Sandbox"), button:has-text("Start Sandbox"), button:has-text("Resume")').first();
      }
      if (await _openBtn.isVisible({ timeout: 5000 }).catch(() => false)) {
        console.error('INFO: Clicking Open Sandbox to reveal extend panel...');
        await _openBtn.click({ force: true });
        const _openPanelBtn = await _waitForVisibleExtendButton(page, extendSelectors, 15000, 'after Open Sandbox');
        if (_openPanelBtn) {
          await _openPanelBtn.click({ force: true });
          clicked = true;
        }
      }
    }

    // 5. "Ghost State" Recovery: If still not clicked and TTL is confirmed critical, Delete and Restart
    // Only trigger when remainingMins is definitively known to be critical — never on null (TTL parse
    // failure alone is not a strong enough signal to perform a destructive delete/restart action)
    if (!clicked && remainingMins !== null && remainingMins < 15) {
      if (!_ghostRecoveryAllowed()) {
        console.error(`ACG_EXTEND_NO_GHOST_RECOVERY: extend button missing with ${remainingMins} min left; not deleting the sandbox (unattended run)`);
        process.exit(1);
      }
      console.error('INFO: Extend button missing in critical window. Attempting "Ghost State" recovery (Delete/Restart)...');

      // Re-navigate to listing page — Open Sandbox or other interactions may have navigated away.
      await page.goto(targetUrl, { waitUntil: 'domcontentloaded', timeout: 30000 }).catch(
        (e) => console.error(`WARN: Ghost State re-navigation failed: ${e.message}`)
      );

      // Wait for SPA to render sandbox cards after navigation (domcontentloaded fires before React renders)
      await page.waitForFunction(
        () => !document.querySelector('[aria-busy="true"]'),
        { timeout: 30000 }
      ).catch(() => console.error('WARN: Skeleton loaders did not clear after Ghost State re-navigation — proceeding'));

      const deleteBtn = page.locator('button:has-text("Delete Sandbox")').first();
      if (await deleteBtn.isVisible({ timeout: 30000 }).catch(() => false)) {
        console.error('INFO: Clicking Delete Sandbox...');
        await deleteBtn.click({ force: true });
        
        const confirmBtn = page.locator('div[role="dialog"] button:has-text("Delete"), button:has-text("Confirm"), button:has-text("Yes, delete")').first();
        if (await confirmBtn.isVisible({ timeout: 5000 }).catch(() => false)) {
          await confirmBtn.click({ force: true });
          console.error('INFO: Deletion confirmed. Waiting for Start button...');
          await page.waitForTimeout(5000);
          
          const startBtn = page.locator('button:has-text("Start Sandbox")').first();
          if (await startBtn.isVisible({ timeout: 30000 }).catch(() => false)) {
            console.error('INFO: Clicking Start Sandbox...');
            await startBtn.click({ force: true });
            
            // Pluralsight should now show the "Extend Your Session" modal
            console.error('INFO: Waiting for Extension Modal...');
            const _recoveryBtn = await _waitForVisibleExtendButton(page, extendSelectors, 20000, 'after recovery');
            if (_recoveryBtn) {
              await _recoveryBtn.click({ force: true });
              clicked = true;
            }
          }
        }
      }
    }

    if (!clicked) {
      await _logVisibleButtonLabels(page);
      await _captureExtendFailure(page, 'missing-extend-button');
      throw new Error('Extend button not found or not visible after multiple attempts (including recovery)');
    }


    // Wait for confirmation toast or updated TTL text
    const confirmationSelectors = [
      'text=/extended/i',
      'text=/renewed/i',
      '[role="status"]:has-text("extended")',
      '[data-testid*="toast"]:has-text("Extend")',
    ];

    let confirmed = false;
    for (const selector of confirmationSelectors) {
      const locator = page.locator(selector).first();
      confirmed = await locator.isVisible({ timeout: 10000 }).catch(() => false);
      if (confirmed) {
        console.error(`INFO: Extension confirmed via selector: ${selector}`);
        break;
      }
    }

    if (!confirmed) {
      console.error('WARN: Could not confirm extension via toast/TTL text — proceeding anyway');
    }

    const expiryText = await page.locator('text=/expires/i').first().textContent().catch(() => 'unknown');
    console.log(`Extend action complete. Current expiry text: ${expiryText}`);
    await page.waitForTimeout(2000);
    // Dismiss "Session extended" toast — same anchor-on-leaf approach as immediate path.
    const _toastBody = page.getByText('Your sandbox has been extended.');
    if (await _toastBody.isVisible({ timeout: 10000 }).catch(() => false)) {
      console.error('INFO: Dismissing "Session extended" toast...');
      await page.keyboard.press('Escape').catch(() => {});
      await page.waitForTimeout(300);
    }
  } catch (error) {
    console.error(`ERROR: ${error.message}`);
    process.exit(1);
  } finally {
    if (_cdpBrowser) {
      // close() on a connectOverCDP browser disconnects Playwright without closing Chrome
      await _cdpBrowser.close().catch(() => {});
    } else if (browserContext) {
      await browserContext.close().catch(() => {});
    }
  }
}

if (require.main === module) {
  const OVERALL_TIMEOUT_MS = 240000;
  Promise.race([
    extendSandbox(),
    new Promise((_, reject) =>
      setTimeout(() => reject(new Error(`Script timed out after ${OVERALL_TIMEOUT_MS / 1000}s`)), OVERALL_TIMEOUT_MS)
    )
  ]).catch(err => {
    console.error(`ERROR: ${err.message}`);
    process.exit(1);
  });
}

module.exports = {
  _ghostRecoveryAllowed,
  _guiFallbackAllowed,
  _findExtendButton,
  _isSandboxPageUrl,
  _normalizeSandboxUrl,
  _remainingMinsFromShutdown,
  _safeButtonLabels,
  _selectExtendPage,
  extendSandbox,
};
