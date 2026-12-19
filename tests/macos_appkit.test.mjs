import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import vm from 'node:vm';

const read = path => readFileSync(new URL(`../${path}`, import.meta.url), 'utf8');
const origins = '["https://anivox.fun","https://anivox.me"]';
const shim = read('macos-appkit/scripts/ipc-shim.js').replaceAll('__ANIVOX_ORIGINS__', origins);
const core = read('macos-appkit/native/src/lib.rs');
const swift = name => read(`macos-appkit/Sources/${name}.swift`);

function page({ origin = 'https://anivox.fun', frame = false, reply = 'null' } = {}) {
  const sent = [];
  const window = {
    webkit: { messageHandlers: { anivox: { postMessage: async message => { sent.push(message); return reply; } } } },
  };
  window.top = frame ? {} : window;
  vm.runInNewContext(shim, { window, location: { origin, href: `${origin}/` } });
  return { window, sent };
}

test('AppKit shim forwards commands with JSON arguments and parses the reply', async () => {
  const { window, sent } = page({ reply: '{"position":12.5}' });
  const result = await window.__TAURI__.core.invoke('get_playback_resume', { key: 'a:1:2' });
  assert.equal(JSON.stringify(result), '{"position":12.5}');
  assert.equal(sent[0].cmd, 'get_playback_resume');
  assert.deepEqual(JSON.parse(sent[0].args), { key: 'a:1:2' });
  assert.equal(await page({ reply: null }).window.__TAURI__.core.invoke('report_player_status'), undefined);
});

test('AppKit shim works on the mirror and stays out of frames and other origins', () => {
  assert.ok(page({ origin: 'https://anivox.me' }).window.__TAURI__);
  for (const options of [{ frame: true }, { origin: 'https://shikimori.io' }]) {
    assert.equal(page(options).window.__TAURI__, undefined);
  }
});

test('AppKit core injects the shared site scripts without a platform script', () => {
  for (const script of ['mpv-session', 'inject-common', 'player-fullscreen', 'common-styles', 'site-lifecycle', 'segment-monitor']) {
    assert.match(core, new RegExp(`scripts/${script}\\.js`));
  }
  assert.doesNotMatch(core, /inject-(macos|linux|windows)\.js/);
  assert.match(core, /IPC_SHIM\.replace\("__ANIVOX_ORIGINS__"/);
});

test('AppKit bridge answers only the top document of the site', () => {
  const bridge = swift('SiteBridge');
  assert.match(bridge, /message\.frameInfo\.isMainFrame/);
  assert.match(bridge, /anivox_is_site_url\(originString\(message\.frameInfo\.securityOrigin\)\)/);
  assert.match(bridge, /anivox_invoke\(/);
  // Settings, history and the MPV path stay in the native settings popover.
  for (const name of ['SiteBridge', 'BrowserWindow']) {
    assert.doesNotMatch(swift(name), /anivox_(settings_save|clear_history)/);
  }
  assert.match(swift('SettingsPanel'), /anivox_clear_history/);
});

test('popups and the Shikimori overlay get no Anivox bridge', () => {
  assert.match(swift('Popups'), /configuration\.userContentController = WKUserContentController\(\)/);
  const overlay = swift('ShikimoriOverlay');
  assert.match(overlay, /let content = WKUserContentController\(\)/);
  assert.doesNotMatch(overlay, /SiteBridge|name: "anivox"|anivox_invoke/);
  // Only https://shikimori.io itself may close the overlay.
  assert.match(overlay, /message\.frameInfo\.isMainFrame/);
  assert.match(overlay, /anivox_is_shikimori_url\(originString\(message\.frameInfo\.securityOrigin\)/);
});

test('macOS updates use an AppKit key of their own', () => {
  const key = 'darwin-universal-appkit';
  assert.match(read('src-tauri/anivox-core/src/updater.rs'), new RegExp(`MACOS_APPKIT_KEY: &str = "${key}"`));
  assert.match(read('scripts/generate-updater-manifest.mjs'), new RegExp(`platforms\\['${key}'\\]`));
  assert.match(read('macos-appkit/build.sh'), /Anivox_\$\{version\}_\$\{flavor\}\.app\.tar\.gz/);
  const release = read('.github/workflows/release.yml');
  assert.match(release, /ARCHS="arm64 x86_64" bash macos-appkit\/build\.sh/);
  assert.match(release, /needs: macos/);
  assert.match(release, /\*_universal\.app\.tar\.gz/);
  // The verified archive replaces the running bundle only after the core's signature check.
  const updater = swift('Updater');
  assert.match(updater, /anivox_update_download\(/);
  assert.match(updater, /CFBundleIdentifier/);
});
