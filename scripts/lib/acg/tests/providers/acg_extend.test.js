const mockChromium = {
  connectOverCDP: jest.fn(),
  launchPersistentContext: jest.fn(),
};
jest.mock('playwright', () => ({ chromium: mockChromium }));
const fs = require('fs');

const {
  _ghostRecoveryAllowed,
  _guiFallbackAllowed,
  _findExtendButton,
  _isSandboxPageUrl,
  _normalizeSandboxUrl,
  _remainingMinsFromShutdown,
  _safeButtonLabels,
  _selectExtendPage,
  extendSandbox,
} = require('../../playwright/acg_extend');

describe('acg_extend unattended safety gates', () => {
  const originalEnv = { ...process.env };
  const originalArgv = process.argv;
  let errorSpy;

  beforeEach(() => {
    mockChromium.connectOverCDP.mockReset();
    mockChromium.launchPersistentContext.mockReset();
    errorSpy = jest.spyOn(console, 'error').mockImplementation(() => {});
    jest.spyOn(console, 'log').mockImplementation(() => {});
  });

  afterEach(() => {
    process.env = { ...originalEnv };
    process.argv = originalArgv;
    jest.restoreAllMocks();
  });

  test.each([
    ['1', false], ['0', true], ['', true], ['true', true], [undefined, true],
  ])('_ghostRecoveryAllowed(%s) is %s', (value, expected) => {
    expect(_ghostRecoveryAllowed(value === undefined ? {} : { K3DM_ACG_NO_GHOST_RECOVERY: value })).toBe(expected);
  });

  test.each([
    ['1', false], ['0', true], ['', true], ['true', true], [undefined, true],
  ])('_guiFallbackAllowed(%s) is %s', (value, expected) => {
    expect(_guiFallbackAllowed(value === undefined ? {} : { K3DM_NONINTERACTIVE: value })).toBe(expected);
  });

  function makeFlowPage({ shutdownText = '', visible = () => false } = {}) {
    const page = {
      url: () => 'https://app.pluralsight.com/hands-on/playground/cloud-sandboxes',
      locator: jest.fn((selector) => ({
        first: () => ({
          isVisible: async () => visible(selector),
          evaluate: jest.fn(async () => shutdownText),
          click: jest.fn(async () => {}),
          textContent: async () => 'unknown',
        }),
        count: async () => 0,
      })),
      getByText: () => ({ first: () => ({ isVisible: async () => false }) }),
      addLocatorHandler: async () => {},
      waitForFunction: async () => {},
      waitForTimeout: async () => {},
      keyboard: { press: async () => {} },
      goto: jest.fn(async () => {}),
      evaluate: jest.fn(async () => ({ labels: [], dialog: false })),
    };
    return page;
  }

  function criticalShutdownText() {
    const shutdown = new Date(Date.now() - 5 * 60 * 1000);
    const hours = shutdown.getHours();
    const displayHours = hours % 12 || 12;
    const minutes = String(shutdown.getMinutes()).padStart(2, '0');
    return `Auto Shutdown at ${displayHours}:${minutes} ${hours < 12 ? 'AM' : 'PM'}`;
  }

  async function runFlow(context, env) {
    delete process.env.K3DM_ACG_NO_GHOST_RECOVERY;
    delete process.env.K3DM_NONINTERACTIVE;
    Object.assign(process.env, env);
    process.argv = ['node', 'acg_extend.js', 'https://app.pluralsight.com/hands-on/playground/cloud-sandboxes'];
    const exit = jest.spyOn(process, 'exit').mockImplementation((code) => { throw new Error(`EXIT_${code}`); });
    mockChromium.connectOverCDP.mockResolvedValue({ contexts: () => context ? [context] : [], close: async () => {} });
    await expect(extendSandbox()).rejects.toThrow('EXIT_1');
    return exit;
  }

  test('refuses Ghost State recovery before any destructive click when opted out', async () => {
    const page = makeFlowPage({
      shutdownText: criticalShutdownText(),
      visible: selector => selector === 'text=/Auto Shutdown/i',
    });
    page.screenshot = jest.fn(async () => {});
    jest.spyOn(fs.promises, 'mkdir').mockResolvedValue(undefined);
    await runFlow({ pages: () => [page] }, { K3DM_ACG_NO_GHOST_RECOVERY: '1' });
    expect(errorSpy).toHaveBeenCalledWith(expect.stringContaining('ACG_EXTEND_NO_GHOST_RECOVERY'));
    expect(page.locator).not.toHaveBeenCalledWith('button:has-text("Delete Sandbox")');
    expect(page.evaluate).toHaveBeenCalled();
    expect(page.screenshot).toHaveBeenCalled();
  });

  test('fails closed without launching a GUI when noninteractive and CDP has no context', async () => {
    mockChromium.connectOverCDP.mockResolvedValue({ contexts: () => [], close: async () => {} });
    await runFlow(null, { K3DM_NONINTERACTIVE: '1' });
    expect(errorSpy).toHaveBeenCalledWith(expect.stringContaining('ACG_EXTEND_CDP_REQUIRED: no usable CDP browser context'));
    expect(mockChromium.launchPersistentContext).not.toHaveBeenCalled();
  });

  test('keeps GUI fallback enabled unless K3DM_NONINTERACTIVE is exactly 1', async () => {
    const page = makeFlowPage({ visible: selector => selector === 'text="Session extended"' });
    const context = { pages: () => [page], close: async () => {} };
    mockChromium.connectOverCDP.mockResolvedValue({ contexts: () => [], close: async () => {} });
    mockChromium.launchPersistentContext.mockResolvedValue(context);
    jest.spyOn(fs, 'existsSync').mockReturnValue(true);
    jest.spyOn(fs, 'readdirSync').mockReturnValue(['profile']);
    jest.spyOn(process, 'exit').mockImplementation((code) => { throw new Error(`UNEXPECTED_EXIT_${code}`); });
    process.env.K3DM_NONINTERACTIVE = '0';
    process.argv = ['node', 'acg_extend.js', 'https://app.pluralsight.com/hands-on/playground/cloud-sandboxes'];
    await extendSandbox();
    expect(mockChromium.launchPersistentContext).toHaveBeenCalledWith(expect.any(String), expect.objectContaining({ headless: false }));
  });

  test('keeps Ghost State recovery enabled when its flag is unset', async () => {
    const page = makeFlowPage({
      shutdownText: criticalShutdownText(),
      visible: selector => selector === 'text=/Auto Shutdown/i',
    });
    jest.spyOn(fs.promises, 'mkdir').mockResolvedValue(undefined);
    await runFlow({ pages: () => [page] }, {});
    expect(errorSpy).toHaveBeenCalledWith(expect.stringContaining('Attempting "Ghost State" recovery'));
    expect(page.locator).toHaveBeenCalledWith('button:has-text("Delete Sandbox")');
  });
});

function makePage(url) {
  return { url: jest.fn(() => url) };
}

describe('acg_extend sandbox-page routing', () => {
  test('normalizes legacy cloud-playground sandbox URLs to hands-on path', () => {
    expect(
      _normalizeSandboxUrl('https://app.pluralsight.com/cloud-playground/cloud-sandboxes')
    ).toBe('https://app.pluralsight.com/hands-on/playground/cloud-sandboxes');
  });

  test('treats s2 404 tab as not being on the sandbox page', () => {
    expect(_isSandboxPageUrl('https://s2.pluralsight.com/404.html')).toBe(false);
    expect(_isSandboxPageUrl('https://app.pluralsight.com/hands-on/playground/cloud-sandboxes')).toBe(true);
  });

  test('does not treat generic playground pages as sandbox pages', () => {
    expect(_isSandboxPageUrl('https://app.pluralsight.com/cloud-playground')).toBe(false);
    expect(_isSandboxPageUrl('https://app.pluralsight.com/hands-on/playground')).toBe(false);
    expect(
      _isSandboxPageUrl('https://app.pluralsight.com/hands-on/playground/cloud-sandboxes/abc123')
    ).toBe(true);
  });

  test('prefers an actual sandbox tab over a generic pluralsight tab', () => {
    const page404 = makePage('https://s2.pluralsight.com/404.html');
    const sandboxPage = makePage('https://app.pluralsight.com/hands-on/playground/cloud-sandboxes');

    expect(_selectExtendPage([page404, sandboxPage])).toBe(sandboxPage);
  });
});

describe('acg_extend button wait', () => {
  let errorSpy;

  beforeEach(() => {
    errorSpy = jest.spyOn(console, 'error').mockImplementation(() => {});
  });

  afterEach(() => {
    errorSpy.mockRestore();
  });

  function makeButtonPage(isVisible) {
    const state = { reloaded: false };
    const page = {
      locator: jest.fn((selector) => ({
        first: () => ({
          isVisible: async () => isVisible(selector, state),
          click: jest.fn(async () => {}),
        }),
      })),
      waitForTimeout: async () => {},
      waitForFunction: async () => {},
      goto: jest.fn(async () => {
        state.reloaded = true;
      }),
    };
    return { page, state };
  }

  test('finds a button that renders after the first poll without reloading', async () => {
    let calls = 0;
    const { page } = makeButtonPage((selector) => {
      calls += 1;
      return selector === 'button:has-text("Extend")' && calls >= 3;
    });

    const result = await _findExtendButton(page, ['button:has-text("Extend")'], 'https://example.test', 50);

    expect(result).not.toBeNull();
    expect(page.goto).not.toHaveBeenCalled();
  });

  test('reloads once when the button never appears on the first page', async () => {
    const { page } = makeButtonPage((selector, state) => (
      selector === 'button:has-text("Extend")' && state.reloaded
    ));

    const result = await _findExtendButton(page, ['button:has-text("Extend")'], 'https://example.test/sandbox', 50);

    expect(result).not.toBeNull();
    expect(page.goto).toHaveBeenCalledTimes(1);
    expect(page.goto).toHaveBeenCalledWith('https://example.test/sandbox', {
      waitUntil: 'domcontentloaded',
      timeout: 30000,
    });
  });

  test('returns null when the button never appears', async () => {
    const { page } = makeButtonPage(() => false);

    const result = await _findExtendButton(page, ['button:has-text("Extend")'], 'https://example.test/sandbox', 50);

    expect(result).toBeNull();
    expect(page.goto).toHaveBeenCalledTimes(1);
  });

  test('drops credential-shaped button labels', () => {
    expect(_safeButtonLabels([
      'Open Sandbox',
      '  Extend\n Sandbox ',
      'AKIAABCDEFGHIJKLMNOP',
      'x'.repeat(80),
      'Open Sandbox',
      '',
    ])).toEqual(['Open Sandbox', 'Extend Sandbox']);
  });
});

describe('acg_extend remaining TTL from the shutdown time of day', () => {
  const at = (h, m) => new Date(2026, 9, 6, h, m, 0, 0);

  test('reads a shutdown later today as the time left', () => {
    expect(_remainingMinsFromShutdown(23, 24, at(21, 42))).toBe(102);
  });

  test('reads a shutdown just past midnight as tomorrow', () => {
    expect(_remainingMinsFromShutdown(0, 30, at(23, 59))).toBe(31);
  });

  test('reads a shutdown earlier today as expired', () => {
    expect(_remainingMinsFromShutdown(14, 2, at(16, 0))).toBe(-118);
  });

  test('reads yesterday evening shutdown seen after midnight as expired, not ~22h left', () => {
    expect(_remainingMinsFromShutdown(23, 24, at(1, 12))).toBe(-108);
  });

  test('keeps a shutdown up to 6 hours ahead as the time left', () => {
    expect(_remainingMinsFromShutdown(4, 0, at(22, 30))).toBe(330);
    expect(_remainingMinsFromShutdown(19, 0, at(13, 0))).toBe(360);
  });
});
