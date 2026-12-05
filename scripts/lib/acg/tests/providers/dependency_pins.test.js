const fs = require('fs');
const path = require('path');

const pkg = JSON.parse(
  fs.readFileSync(path.resolve(__dirname, '..', '..', 'package.json'), 'utf8')
);
const lock = JSON.parse(
  fs.readFileSync(path.resolve(__dirname, '..', '..', 'package-lock.json'), 'utf8')
);

test('overrides cross-spawn to the patched ^7.1.1 range', () => {
  expect(pkg.name).toBe('lib-foundation-acg');
  expect(lock.name).toBe('lib-foundation-acg');
  expect(pkg.overrides?.['cross-spawn']).toBe('^7.1.1');
});

test('every resolved cross-spawn entry is a patched version (>= 7.1.1) matching its package metadata', () => {
  expect(pkg.name).toBe('lib-foundation-acg');
  expect(lock.name).toBe('lib-foundation-acg');

  const entries = Object.entries(lock.packages).filter(([key]) =>
    /(^|\/)node_modules\/cross-spawn$/.test(key)
  );
  expect(entries.length).toBeGreaterThanOrEqual(1);

  entries.forEach(([, entry]) => {
    const { version, resolved, integrity } = entry;
    expect(/^\d+\.\d+\.\d+$/.test(version)).toBe(true);

    const versionParts = version.split('.').map(Number);
    const minimumVersion = [7, 1, 1];
    let comparison = 0;
    for (let index = 0; index < minimumVersion.length; index += 1) {
      if (versionParts[index] !== minimumVersion[index]) {
        comparison = versionParts[index] > minimumVersion[index] ? 1 : -1;
        break;
      }
    }
    expect(comparison).toBeGreaterThanOrEqual(0);
    expect(resolved).toBe(
      `https://registry.npmjs.org/cross-spawn/-/cross-spawn-${version}.tgz`
    );
    expect(/^sha512-[A-Za-z0-9+/]{86}==$/.test(integrity)).toBe(true);
  });
});

test('does not override glob at any override level', () => {
  expect(pkg.name).toBe('lib-foundation-acg');
  expect(lock.name).toBe('lib-foundation-acg');

  const globOverrideKeys = [];
  const collectGlobOverrideKeys = (overrides) => {
    Object.entries(overrides).forEach(([key, value]) => {
      if (key === 'glob' || key.startsWith('glob@')) {
        globOverrideKeys.push(key);
      }
      if (value && typeof value === 'object' && !Array.isArray(value)) {
        collectGlobOverrideKeys(value);
      }
    });
  };

  collectGlobOverrideKeys(pkg.overrides ?? {});
  expect(globOverrideKeys).toEqual([]);
});
