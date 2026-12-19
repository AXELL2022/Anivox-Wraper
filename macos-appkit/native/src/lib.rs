//! C ABI over `anivox-core` for the AppKit shell (declared in `anivox.h`).
//!
//! Strings cross the boundary as NUL-terminated UTF-8; every string returned
//! by this library is released with [`anivox_free`]. Calls returning `i32`
//! give 0 on success (`out` = JSON value) and 1 on failure (`out` = error
//! message). UI events arrive as JSON through the callback passed to
//! [`anivox_create`], possibly on a background thread.

use anivox_core::adblock;
use anivox_core::connection;
use anivox_core::player_settings::{load_player_settings, save_player_settings, PlayerSettings};
use anivox_core::session_page::{restore_guard_script, trusted_page};
use anivox_core::shikimori_overlay as shikimori;
use anivox_core::site_hosts;
use anivox_core::site_ipc::{EventSink, SiteHost, SiteIpc};
use anivox_core::site_load::{self, Phase};
use anivox_core::updater;
use serde_json::{json, Value};
use std::ffi::{c_char, c_void, CStr, CString};
use std::panic::{catch_unwind, AssertUnwindSafe};
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

const CURRENT_VERSION: &str = env!("CARGO_PKG_VERSION");
const USER_AGENT: &str = concat!("Anivox/", env!("CARGO_PKG_VERSION"));

pub type EventCallback = extern "C" fn(event_json: *const c_char, user: *mut c_void);
/// Download progress: bytes received and the total size (0 when unknown).
pub type ProgressCallback = extern "C" fn(received: u64, total: u64, user: *mut c_void);
/// A new version of the ad filter lists is ready under this key.
pub type ListsCallback = extern "C" fn(key: *const c_char, user: *mut c_void);

/// The shared site scripts in the order of the other native shells, without a
/// platform script: WKWebView needs neither the WebKitGTK nor the WebView2 fixes.
const SITE_SCRIPTS: [&str; 6] = [
    include_str!("../../../src-tauri/scripts/mpv-session.js"),
    include_str!("../../../src-tauri/scripts/inject-common.js"),
    include_str!("../../../src-tauri/scripts/player-fullscreen.js"),
    include_str!("../../../src-tauri/scripts/common-styles.js"),
    include_str!("../../../src-tauri/scripts/site-lifecycle.js"),
    include_str!("../../../src-tauri/scripts/segment-monitor.js"),
];
const IPC_SHIM: &str = include_str!("../../scripts/ipc-shim.js");

/// Where Homebrew (Apple Silicon and Intel) and the mpv.app bundle put `mpv`.
/// An app started from Finder gets only the system PATH.
const MPV_DIRS: [&str; 3] = [
    "/opt/homebrew/bin",
    "/usr/local/bin",
    "/Applications/mpv.app/Contents/MacOS",
];

pub struct Anivox {
    ipc: SiteIpc,
    /// Downloaded updates (`~/Library/Caches/com.yasin.anivox/updates`).
    updates_dir: PathBuf,
    update_cancel: AtomicBool,
    /// Latest filter lists with their key; converted to WebKit rules on request.
    lists: Arc<Mutex<Option<(String, Vec<String>)>>>,
    adblock_started: AtomicBool,
}

impl Anivox {
    fn settings_path(&self) -> PathBuf {
        self.ipc.host().config_dir().join("settings.json")
    }
}

/// Full document-start script for the site view: every part runs only in the
/// top document of a trusted site origin.
pub fn content_script(startup_url: &str) -> String {
    let origins = site_hosts::js_origins();
    let mut parts = vec![IPC_SHIM.replace("__ANIVOX_ORIGINS__", &origins)];
    if let Some(guard) = trusted_page(startup_url).and_then(|url| restore_guard_script(&url)) {
        parts.push(guard);
    }
    for script in SITE_SCRIPTS {
        parts.push(format!(
            "if (window.top === window && {origins}.includes(location.origin)) {{\n{script}\n}}"
        ));
    }
    parts.join("\n;\n")
}

/// `PATH` with the usual `mpv` folders appended (each once).
fn path_with_mpv(current: &str) -> String {
    let mut parts: Vec<&str> = current.split(':').filter(|part| !part.is_empty()).collect();
    for dir in MPV_DIRS {
        if !parts.contains(&dir) {
            parts.push(dir);
        }
    }
    parts.join(":")
}

fn phase_name(phase: Phase) -> &'static str {
    match phase {
        Phase::Loading => "loading",
        Phase::Ready => "ready",
        Phase::Timeout => "timeout",
        Phase::Error => "error",
    }
}

fn is_site_url(url: &str) -> bool {
    url::Url::parse(url).is_ok_and(|url| {
        site_hosts::is_site_origin(&url) && url.username().is_empty() && url.password().is_none()
    })
}

fn read_str<'a>(value: *const c_char) -> Option<&'a str> {
    if value.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(value) }.to_str().ok()
}

fn into_raw(text: String) -> *mut c_char {
    CString::new(text.replace('\0', ""))
        .unwrap_or_default()
        .into_raw()
}

fn guarded(out: *mut *mut c_char, body: impl FnOnce() -> Result<Value, String>) -> i32 {
    let result = catch_unwind(AssertUnwindSafe(body))
        .unwrap_or_else(|_| Err("Внутренняя ошибка ядра Anivox".into()));
    let (code, text) = match result {
        Ok(value) => (0, value.to_string()),
        Err(err) => (1, err),
    };
    if !out.is_null() {
        unsafe { *out = into_raw(text) };
    }
    code
}

fn handle<'a>(anivox: *const Anivox) -> Result<&'a Anivox, String> {
    unsafe { anivox.as_ref() }.ok_or_else(|| "Ядро не создано".into())
}

fn with_load<T>(
    anivox: *const Anivox,
    body: impl FnOnce(&mut site_load::LoadInfo) -> T,
) -> Option<T> {
    let anivox = handle(anivox).ok()?;
    let load = anivox.ipc.host().site_load();
    let mut info = load.lock().unwrap_or_else(|err| err.into_inner());
    Some(body(&mut info))
}

fn parse_net(net_json: *const c_char) -> Result<Option<connection::NetResult>, String> {
    match read_str(net_json) {
        Some(text) if !text.is_empty() => serde_json::from_str(text)
            .map(Some)
            .map_err(|err| err.to_string()),
        _ => Ok(None),
    }
}

/// Creates the core. `data_dir` holds settings, history, logs and filter lists
/// (`~/Library/Application Support/com.yasin.anivox`, shared with the Tauri
/// build); `cache_dir` holds downloaded updates. Returns null on failure.
/// Call it on the main thread before any other thread starts: it extends `PATH`.
#[no_mangle]
pub extern "C" fn anivox_create(
    data_dir: *const c_char,
    cache_dir: *const c_char,
    callback: EventCallback,
    user: *mut c_void,
) -> *mut Anivox {
    let created = catch_unwind(|| {
        let data = PathBuf::from(read_str(data_dir)?);
        let cache = PathBuf::from(read_str(cache_dir)?);
        if cfg!(target_os = "macos") {
            let path = std::env::var("PATH").unwrap_or_default();
            std::env::set_var("PATH", path_with_mpv(&path));
        }
        let user = user as usize;
        let sink: EventSink = Arc::new(move |event| {
            let text = serde_json::to_string(&event)
                .ok()
                .and_then(|json| CString::new(json).ok());
            if let Some(text) = text {
                callback(text.as_ptr(), user as *mut c_void);
            }
        });
        let ipc = SiteIpc::new(SiteHost::new(sink, USER_AGENT, data.clone(), data)).ok()?;
        Some(Box::into_raw(Box::new(Anivox {
            ipc,
            updates_dir: cache.join("updates"),
            update_cancel: AtomicBool::new(false),
            lists: Arc::default(),
            adblock_started: AtomicBool::new(false),
        })))
    });
    created.ok().flatten().unwrap_or(std::ptr::null_mut())
}

#[no_mangle]
pub extern "C" fn anivox_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}

/// True only for an https site origin on the default port, without credentials.
#[no_mangle]
pub extern "C" fn anivox_is_site_url(url: *const c_char) -> bool {
    catch_unwind(|| read_str(url).is_some_and(is_site_url)).unwrap_or(false)
}

/// True for a page that may be remembered and opened at the next launch.
#[no_mangle]
pub extern "C" fn anivox_is_restorable_page(url: *const c_char) -> bool {
    catch_unwind(|| read_str(url).and_then(trusted_page).is_some()).unwrap_or(false)
}

/// Document-start script for the site view; `startup_url` decides whether the
/// restored page starts paused.
#[no_mangle]
pub extern "C" fn anivox_content_script(startup_url: *const c_char) -> *mut c_char {
    catch_unwind(|| content_script(read_str(startup_url).unwrap_or("")))
        .map_or(std::ptr::null_mut(), into_raw)
}

/// Runs a site command (`set_discord_rpc`, `open_in_mpv`, ...). Blocking: call
/// it off the main thread. The shell checks the sender frame and origin first.
#[no_mangle]
pub extern "C" fn anivox_invoke(
    anivox: *const Anivox,
    command: *const c_char,
    args_json: *const c_char,
    out: *mut *mut c_char,
) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let command = read_str(command).ok_or("Нет команды")?;
        let args = match read_str(args_json) {
            Some(text) if !text.is_empty() => {
                serde_json::from_str(text).map_err(|err| err.to_string())?
            }
            _ => Value::Object(Default::default()),
        };
        anivox.ipc.handle(command, args)
    })
}

/// The page shown in the site view (null when unknown).
#[no_mangle]
pub extern "C" fn anivox_set_page(anivox: *const Anivox, uri: *const c_char) {
    if let Ok(anivox) = handle(anivox) {
        anivox.ipc.host().set_page(read_str(uri).map(str::to_owned));
    }
}

/// A new navigation of the site view: starts a load attempt, returns its generation.
#[no_mangle]
pub extern "C" fn anivox_load_begin(anivox: *const Anivox) -> u64 {
    with_load(anivox, |info| info.begin()).unwrap_or(0)
}

/// The site app mounted for `generation` (a `siteReady` event); true when the state changed.
#[no_mangle]
pub extern "C" fn anivox_load_finish(anivox: *const Anivox, generation: u64) -> bool {
    with_load(anivox, |info| info.finish(generation)).unwrap_or(false)
}

/// A foreign document (a sign-in page) finished loading: the current attempt ends.
#[no_mangle]
pub extern "C" fn anivox_load_finish_external(anivox: *const Anivox, uri: *const c_char) -> bool {
    if !read_str(uri).is_some_and(site_load::is_external_document) {
        return false;
    }
    with_load(anivox, |info| {
        let generation = info.generation;
        info.finish(generation)
    })
    .unwrap_or(false)
}

/// The 25 s watchdog of `generation` fired; true when the attempt is still loading.
#[no_mangle]
pub extern "C" fn anivox_load_timeout(anivox: *const Anivox, generation: u64) -> bool {
    with_load(anivox, |info| info.timeout(generation)).unwrap_or(false)
}

#[no_mangle]
pub extern "C" fn anivox_load_fail(anivox: *const Anivox, detail: *const c_char) {
    let detail = read_str(detail).unwrap_or("").to_owned();
    with_load(anivox, |info| info.fail(detail));
}

/// `{phase: "loading" | "ready" | "timeout" | "error", detail, generation}`.
#[no_mangle]
pub extern "C" fn anivox_load_state(anivox: *const Anivox, out: *mut *mut c_char) -> i32 {
    guarded(out, || {
        with_load(anivox, |info| {
            json!({
                "phase": phase_name(info.phase),
                "detail": info.detail,
                "generation": info.generation,
            })
        })
        .ok_or_else(|| "Ядро не создано".into())
    })
}

/// Player settings (`settings.json`, shared with the other builds). For the
/// native settings popover only: site pages have no command for this.
#[no_mangle]
pub extern "C" fn anivox_settings_load(anivox: *const Anivox, out: *mut *mut c_char) -> i32 {
    guarded(out, || {
        let settings = load_player_settings(&handle(anivox)?.settings_path())?;
        serde_json::to_value(settings).map_err(|err| err.to_string())
    })
}

/// Saves player settings atomically; the MPV path must be an existing absolute file.
#[no_mangle]
pub extern "C" fn anivox_settings_save(
    anivox: *const Anivox,
    settings_json: *const c_char,
    out: *mut *mut c_char,
) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let settings: PlayerSettings =
            serde_json::from_str(read_str(settings_json).ok_or("Нет настроек")?)
                .map_err(|err| err.to_string())?;
        save_player_settings(&anivox.settings_path(), &settings)?;
        Ok(Value::Null)
    })
}

/// Deletes saved playback positions (native settings popover only).
#[no_mangle]
pub extern "C" fn anivox_clear_history(anivox: *const Anivox, out: *mut *mut c_char) -> i32 {
    guarded(out, || {
        handle(anivox)?.ipc.clear_playback_history()?;
        Ok(Value::Null)
    })
}

/// Shikimori overlay start page: the same title as the site page, or the home page.
#[no_mangle]
pub extern "C" fn anivox_shikimori_start_url(content_uri: *const c_char) -> *mut c_char {
    catch_unwind(|| shikimori::start_url(read_str(content_uri)))
        .map_or(std::ptr::null_mut(), into_raw)
}

/// True for `https://shikimori.io` pages, the only ones that may close the overlay.
#[no_mangle]
pub extern "C" fn anivox_is_shikimori_url(uri: *const c_char) -> bool {
    catch_unwind(|| read_str(uri).is_some_and(shikimori::is_shikimori)).unwrap_or(false)
}

/// While the overlay shows `page_uri`, Discord shows only the kind of Shikimori
/// page; null restores the embedded player's status. Blocking (Discord IPC).
#[no_mangle]
pub extern "C" fn anivox_shikimori_activity(
    anivox: *const Anivox,
    page_uri: *const c_char,
    out: *mut *mut c_char,
) -> i32 {
    guarded(out, || {
        let activity = read_str(page_uri).map(shikimori::page_activity);
        handle(anivox)?.ipc.set_shikimori_activity(activity)?;
        Ok(Value::Null)
    })
}

/// Connection panel state from the last internet measurement (`net_json`, null
/// when none), whether a measurement runs, and fresh segment statistics.
#[no_mangle]
pub extern "C" fn anivox_connection_view(
    anivox: *const Anivox,
    net_json: *const c_char,
    measuring: bool,
    out: *mut *mut c_char,
) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let net = parse_net(net_json)?;
        let seg = connection::fresh(anivox.ipc.segment_stats(), connection::now_ms());
        serde_json::to_value(connection::assess(net, measuring, seg.as_ref()))
            .map_err(|err| err.to_string())
    })
}

/// Downloads a test file for up to six seconds: `{ok, mbps}`. Blocking.
#[no_mangle]
pub extern "C" fn anivox_measure_internet(anivox: *const Anivox, out: *mut *mut c_char) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let result = anivox
            .ipc
            .block_on(connection::measure_internet(USER_AGENT));
        serde_json::to_value(result).map_err(|err| err.to_string())
    })
}

/// Reads `latest.json`: `{update: {version, notes, platforms} | null, installable,
/// current, releasePage}`. Blocking.
#[no_mangle]
pub extern "C" fn anivox_update_check(anivox: *const Anivox, out: *mut *mut c_char) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let update = anivox.ipc.block_on(updater::check(CURRENT_VERSION))?;
        let installable = update
            .as_ref()
            .is_some_and(|update| update.installable().is_some());
        Ok(json!({
            "update": update,
            "installable": installable,
            "current": CURRENT_VERSION,
            "releasePage": updater::RELEASE_PAGE,
        }))
    })
}

/// Checks the manifest again and, if it still announces `reviewed_json` (the
/// `update` the user read), downloads the app archive and verifies its
/// signature. Result: `{path}` for a verified archive, or `{changed: update |
/// null, installable}` when the release must be reviewed again. Blocking;
/// cancel with [`anivox_update_cancel`].
#[no_mangle]
pub extern "C" fn anivox_update_download(
    anivox: *const Anivox,
    reviewed_json: *const c_char,
    progress: ProgressCallback,
    user: *mut c_void,
    out: *mut *mut c_char,
) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let reviewed: updater::UpdateInfo =
            serde_json::from_str(read_str(reviewed_json).unwrap_or(""))
                .map_err(|_| "Нет просмотренного обновления".to_owned())?;
        anivox.update_cancel.store(false, Ordering::Relaxed);
        let mut last: Option<Instant> = None;
        let report = |received: u64, total: Option<u64>| {
            let done = total == Some(received);
            if done || last.is_none_or(|at| at.elapsed() >= Duration::from_millis(100)) {
                last = Some(Instant::now());
                progress(received, total.unwrap_or(0), user);
            }
        };
        let outcome = anivox.ipc.block_on(updater::download_reviewed(
            &reviewed,
            CURRENT_VERSION,
            &anivox.updates_dir,
            report,
            &anivox.update_cancel,
        ))?;
        Ok(match outcome {
            updater::Download::Ready(path) => json!({ "path": path }),
            updater::Download::Changed(update) => json!({
                "installable": update.as_ref().is_some_and(|update| update.installable().is_some()),
                "changed": update,
            }),
        })
    })
}

#[no_mangle]
pub extern "C" fn anivox_update_cancel(anivox: *const Anivox) {
    if let Ok(anivox) = handle(anivox) {
        anivox.update_cancel.store(true, Ordering::Relaxed);
    }
}

/// Loads the cached ad filter lists and refreshes them once a day on a
/// background thread; `ready` gets the key of each list version (first the
/// cache, then a refreshed list). Later calls do nothing.
#[no_mangle]
pub extern "C" fn anivox_adblock_start(
    anivox: *const Anivox,
    ready: ListsCallback,
    user: *mut c_void,
) {
    let Ok(anivox) = handle(anivox) else {
        return;
    };
    if anivox.adblock_started.swap(true, Ordering::Relaxed) {
        return;
    }
    let slot = anivox.lists.clone();
    let dir = adblock::cache_dir(anivox.ipc.host().data_dir());
    let user = user as usize;
    let _ = std::thread::Builder::new()
        .name("adblock".into())
        .spawn(move || {
            let _ = catch_unwind(AssertUnwindSafe(|| {
                adblock::load_and_refresh(&dir, USER_AGENT, |lists| {
                    let key = adblock::lists_key(&lists);
                    if let Ok(mut slot) = slot.lock() {
                        *slot = Some((key.clone(), lists));
                    }
                    if let Ok(key) = CString::new(key) {
                        ready(key.as_ptr(), user as *mut c_void);
                    }
                })
            }));
        });
}

/// Content blocker rules (WebKit JSON, as a JSON string) for the list version
/// `key`, for `WKContentRuleListStore`. Takes a few seconds: call it off the
/// main thread, and only when no list compiled under `key` is stored yet.
#[no_mangle]
pub extern "C" fn anivox_adblock_rules(
    anivox: *const Anivox,
    key: *const c_char,
    out: *mut *mut c_char,
) -> i32 {
    guarded(out, || {
        let anivox = handle(anivox)?;
        let key = read_str(key).ok_or("Нет ключа фильтров")?;
        let lists = match anivox.lists.lock().map_err(|err| err.to_string())?.as_ref() {
            Some((current, lists)) if current == key => lists.clone(),
            _ => return Err("Фильтры уже обновились".into()),
        };
        adblock::content_blocker_json(&lists).map(Value::from)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    extern "C" fn ignore(_: *const c_char, _: *mut c_void) {}

    struct Core {
        anivox: *mut Anivox,
        _dir: tempfile::TempDir,
    }

    fn core() -> Core {
        let dir = tempfile::tempdir().unwrap();
        let data = CString::new(dir.path().join("d").to_str().unwrap()).unwrap();
        let cache = CString::new(dir.path().join("c").to_str().unwrap()).unwrap();
        let anivox = anivox_create(data.as_ptr(), cache.as_ptr(), ignore, std::ptr::null_mut());
        assert!(!anivox.is_null());
        Core { anivox, _dir: dir }
    }

    fn text(out: *mut c_char) -> String {
        let value = unsafe { CStr::from_ptr(out) }.to_str().unwrap().to_owned();
        anivox_free(out);
        value
    }

    #[test]
    fn only_https_site_origins_are_trusted() {
        for ok in [
            "https://anivox.fun",
            "https://anivox.fun:443/x",
            "https://anivox.me/",
        ] {
            assert!(is_site_url(ok), "{ok}");
        }
        for bad in [
            "http://anivox.fun/",
            "https://anivox.fun:444/",
            "https://anivox.fun.evil.example/",
            "https://sub.anivox.fun/",
            "https://user:secret@anivox.fun/",
            "https://shikimori.io/",
            "file:///index.html",
            "",
        ] {
            assert!(!is_site_url(bad), "{bad}");
        }
        assert!(!anivox_is_site_url(std::ptr::null()));
    }

    // Discord itself is not exercised: a test must not change the user's status.
    #[test]
    fn site_commands_round_trip_through_the_c_abi() {
        let core = core();
        let mut out = std::ptr::null_mut();
        assert_eq!(
            anivox_invoke(
                core.anivox,
                c"get_mpv_state".as_ptr(),
                std::ptr::null(),
                &mut out
            ),
            0
        );
        assert_eq!(text(out), "null");
        for (command, args) in [
            (c"nope", c"{}"),
            (c"set_discord_rpc", c"not json"),
            (c"set_discord_rpc", c"{\"presence\":5}"),
        ] {
            assert_eq!(
                anivox_invoke(core.anivox, command.as_ptr(), args.as_ptr(), &mut out),
                1
            );
            anivox_free(out);
        }
        assert_eq!(
            anivox_invoke(
                std::ptr::null(),
                c"get_mpv_state".as_ptr(),
                std::ptr::null(),
                &mut out
            ),
            1
        );
        assert_eq!(text(out), "Ядро не создано");
    }

    #[test]
    fn every_site_script_is_origin_guarded() {
        let script = content_script("https://anivox.fun/anime/1-x?episode=2");
        assert!(script.starts_with("// Exposes"));
        assert!(script.contains("__anivoxRestoreToken"));
        assert!(!script.contains("__ANIVOX_ORIGINS__"));
        assert_eq!(
            script.matches("includes(location.origin)) {").count(),
            SITE_SCRIPTS.len()
        );
        for page in ["https://anivox.fun/", "https://anivox.fun/login", ""] {
            assert!(
                !content_script(page).contains("__anivoxRestoreToken"),
                "{page}"
            );
        }
    }

    #[test]
    fn sign_in_pages_are_not_remembered() {
        assert!(anivox_is_restorable_page(
            c"https://anivox.fun/anime/42-x".as_ptr()
        ));
        for bad in [
            c"https://anivox.fun/login".as_ptr(),
            c"https://anivox.fun/?auth_token=x".as_ptr(),
            c"https://shikimori.io/".as_ptr(),
            std::ptr::null(),
        ] {
            assert!(!anivox_is_restorable_page(bad));
        }
    }

    #[test]
    fn mpv_folders_are_appended_once() {
        assert_eq!(
            path_with_mpv("/usr/bin:/bin:/usr/local/bin"),
            "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin:/Applications/mpv.app/Contents/MacOS"
        );
        assert_eq!(path_with_mpv(""), MPV_DIRS.join(":"));
    }

    #[test]
    fn load_attempts_finish_only_for_the_current_generation() {
        let core = core();
        let state = |anivox| {
            let mut out = std::ptr::null_mut();
            assert_eq!(anivox_load_state(anivox, &mut out), 0);
            serde_json::from_str::<Value>(&text(out)).unwrap()
        };
        let first = anivox_load_begin(core.anivox);
        let second = anivox_load_begin(core.anivox);
        assert_eq!(state(core.anivox)["phase"], "loading");
        assert!(!anivox_load_timeout(core.anivox, first));
        assert!(!anivox_load_finish(core.anivox, first));
        assert!(anivox_load_timeout(core.anivox, second));
        assert_eq!(state(core.anivox)["phase"], "timeout");
        assert!(anivox_load_finish(core.anivox, second));
        assert_eq!(state(core.anivox)["phase"], "ready");

        anivox_load_begin(core.anivox);
        assert!(!anivox_load_finish_external(
            core.anivox,
            c"https://anivox.fun/".as_ptr()
        ));
        anivox_load_fail(core.anivox, c"нет сети".as_ptr());
        let failed = state(core.anivox);
        assert_eq!(failed["phase"], "error");
        assert_eq!(failed["detail"], "нет сети");
    }

    #[test]
    fn settings_round_trip_and_path_validation() {
        let core = core();
        let mut out = std::ptr::null_mut();
        assert_eq!(anivox_settings_load(core.anivox, &mut out), 0);
        assert_eq!(
            text(out),
            r#"{"blockAds":true,"mirrorEmbedded":false,"mpvPath":null}"#
        );
        let missing = c"{\"mpvPath\":\"/nope/mpv\"}";
        assert_eq!(
            anivox_settings_save(core.anivox, missing.as_ptr(), &mut out),
            1
        );
        assert!(text(out).contains("MPV"));
        let ok = c"{\"mpvPath\":\" \",\"mirrorEmbedded\":true,\"blockAds\":false}";
        assert_eq!(anivox_settings_save(core.anivox, ok.as_ptr(), &mut out), 0);
        anivox_free(out);
        assert_eq!(anivox_settings_load(core.anivox, &mut out), 0);
        assert_eq!(
            text(out),
            r#"{"blockAds":false,"mirrorEmbedded":true,"mpvPath":null}"#
        );
        assert_eq!(anivox_clear_history(core.anivox, &mut out), 0);
        anivox_free(out);
    }

    #[test]
    fn shikimori_overlay_rules() {
        let start = anivox_shikimori_start_url(c"https://anivox.fun/anime/42-x".as_ptr());
        assert_eq!(text(start), "https://shikimori.io/animes/z42");
        assert!(anivox_is_shikimori_url(
            c"https://shikimori.io/animes".as_ptr()
        ));
        assert!(!anivox_is_shikimori_url(
            c"https://shikimori.io.evil.test/".as_ptr()
        ));
        assert!(!anivox_is_shikimori_url(std::ptr::null()));
    }

    #[test]
    fn connection_view_without_measurements_is_pending() {
        let core = core();
        let mut out = std::ptr::null_mut();
        assert_eq!(
            anivox_connection_view(core.anivox, std::ptr::null(), true, &mut out),
            0
        );
        let view: Value = serde_json::from_str(&text(out)).unwrap();
        assert!(view["verdict"]["title"].is_string());
        let bad = c"not json";
        assert_eq!(
            anivox_connection_view(core.anivox, bad.as_ptr(), false, &mut out),
            1
        );
        anivox_free(out);
    }

    static READY: Mutex<Option<String>> = Mutex::new(None);

    extern "C" fn lists_ready(key: *const c_char, _: *mut c_void) {
        *READY.lock().unwrap() = read_str(key).map(str::to_owned);
    }

    #[test]
    fn cached_filter_lists_become_webkit_rules() {
        let core = core();
        let data = core._dir.path().join("d");
        let cache = adblock::cache_dir(&data);
        std::fs::create_dir_all(&cache).unwrap();
        let list = "[Adblock Plus 2.0]\n! Title: test\n||ads.example^\n";
        std::fs::write(cache.join(adblock::LISTS[0].file), list).unwrap();
        anivox_adblock_start(core.anivox, lists_ready, std::ptr::null_mut());
        let started = Instant::now();
        let key = loop {
            if let Some(key) = READY.lock().unwrap().clone() {
                break key;
            }
            assert!(started.elapsed() < Duration::from_secs(10));
            std::thread::sleep(Duration::from_millis(10));
        };
        assert_eq!(key, adblock::lists_key(&[list.to_owned()]));
        let key = CString::new(key).unwrap();
        let mut out = std::ptr::null_mut();
        assert_eq!(anivox_adblock_rules(core.anivox, key.as_ptr(), &mut out), 0);
        let rules: String = serde_json::from_str(&text(out)).unwrap();
        assert!(rules.contains("ads"), "{rules}");
        assert_eq!(
            anivox_adblock_rules(core.anivox, c"anivox-adblock-old".as_ptr(), &mut out),
            1
        );
        anivox_free(out);
    }
}
