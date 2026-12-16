import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const read = path => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
const shim = read('macos-appkit/scripts/ipc-shim.js');

function page({ origin = 'https://anivox.fun', frame = false } = {}) {
  const sent = [];
  const window = {
    webkit: { messageHandlers: { anivox: { postMessage: async message => { sent.push(message); } } } },
  };
  window.top = frame ? {} : window;
  const context = { window, location: { origin, href: `${origin}/` } };
  vm.runInNewContext(shim, context);
  return { window, sent };
}

test('AppKit shim forwards commands with JSON arguments', async () => {
  const { window, sent } = page();
  await window.__TAURI__.core.invoke('set_discord_rpc', { presence: { details: 'A', endTimestamp: 1800000000 } });
  assert.equal(sent.length, 1);
  assert.equal(sent[0].cmd, 'set_discord_rpc');
  assert.deepEqual(JSON.parse(sent[0].args), { presence: { details: 'A', endTimestamp: 1800000000 } });
});

test('AppKit shim stays out of frames and other origins', () => {
  for (const options of [{ frame: true }, { origin: 'https://shikimori.io' }]) {
    assert.equal(page(options).window.__TAURI__, undefined);
  }
});

test('site script leaves navigation to the native toolbar', () => {
  const { window } = page();
  const added = [];
  const element = () => ({ setAttribute() {}, addEventListener() {}, appendChild() {} });
  const parent = { appendChild: el => added.push(el.id) };
  window.addEventListener = () => {};
  const document = {
    head: parent, body: parent, readyState: 'complete', title: 'Anivox', createElement: element,
    getElementById: () => null, querySelector: () => null, addEventListener() {},
  };
  vm.runInNewContext(read('src-tauri/scripts/inject-macos.js'), {
    window, document, location: { origin: 'https://anivox.fun', href: 'https://anivox.fun/' }, URL,
    MutationObserver: class { observe() {} }, setInterval() {}, setTimeout() {}, clearTimeout() {},
  });
  assert.deepEqual(added, ['anivox-common-styles']);
});

test('AppKit bridge exposes only Discord and popups get no bridge', () => {
  const bridge = read('macos-appkit/Sources/SiteBridge.swift');
  assert.match(read('macos-appkit/native/src/lib.rs'), /const COMMANDS: \[&str; 1\] = \["set_discord_rpc"\];/);
  assert.match(bridge, /message\.frameInfo\.isMainFrame/);
  assert.match(bridge, /isTrusted\(message\.frameInfo\.securityOrigin\)/);
  assert.match(read('macos-appkit/Sources/BrowserWindow.swift'),
    /configuration\.userContentController = WKUserContentController\(\)/);
});
