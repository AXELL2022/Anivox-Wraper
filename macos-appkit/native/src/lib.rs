//! C ABI over `anivox-core` for the AppKit shell (declared in `anivox.h`).

use anivox_core::session_page::{restore_guard_script, trusted_page};
use anivox_core::site_hosts;
use anivox_core::site_ipc::{SiteHost, SiteIpc};
use std::ffi::{c_char, CStr, CString};
use std::panic::catch_unwind;
use std::path::PathBuf;
use std::sync::{Arc, OnceLock};

const USER_AGENT: &str = concat!("Anivox/", env!("CARGO_PKG_VERSION"));

/// Site commands this shell supports; the shared dispatcher knows more (MPV, ...).
const COMMANDS: [&str; 1] = ["set_discord_rpc"];

static IPC: OnceLock<SiteIpc> = OnceLock::new();

fn invoke(command: &str, args_json: &str) -> Result<(), String> {
    if !COMMANDS.contains(&command) {
        return Err(format!("Неизвестная команда: {command}"));
    }
    let args = serde_json::from_str(args_json).map_err(|err| err.to_string())?;
    let ipc = IPC.get().ok_or("Ядро не создано")?;
    ipc.handle(command, args).map(|_| ())
}

fn into_raw(text: String) -> *mut c_char {
    CString::new(text.replace('\0', ""))
        .unwrap_or_default()
        .into_raw()
}

fn is_site_url(url: &str) -> bool {
    url::Url::parse(url).is_ok_and(|url| {
        site_hosts::is_site_origin(&url) && url.username().is_empty() && url.password().is_none()
    })
}

/// # Safety
/// `value` must be null or a valid NUL-terminated string that outlives the result.
unsafe fn read_str<'a>(value: *const c_char) -> Option<&'a str> {
    if value.is_null() {
        return None;
    }
    unsafe { CStr::from_ptr(value) }.to_str().ok()
}

/// # Safety
/// `url` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn anivox_is_site_url(url: *const c_char) -> bool {
    let url = unsafe { read_str(url) };
    catch_unwind(|| url.is_some_and(is_site_url)).unwrap_or(false)
}

/// # Safety
/// `data_dir` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn anivox_init(data_dir: *const c_char) -> bool {
    let dir = unsafe { read_str(data_dir) };
    catch_unwind(|| {
        let Some(dir) = dir.map(PathBuf::from) else {
            return false;
        };
        // No supported command sends UI events yet.
        let host = SiteHost::new(Arc::new(|_| {}), USER_AGENT, dir.clone(), dir);
        SiteIpc::new(host).is_ok_and(|ipc| IPC.set(ipc).is_ok())
    })
    .unwrap_or(false)
}

/// # Safety
/// Both arguments must be null or valid NUL-terminated strings.
#[no_mangle]
pub unsafe extern "C" fn anivox_invoke(
    command: *const c_char,
    args_json: *const c_char,
) -> *mut c_char {
    let (command, args) = unsafe { (read_str(command), read_str(args_json)) };
    let result =
        catch_unwind(|| invoke(command.ok_or("Нет команды")?, args.ok_or("Нет аргументов")?))
            .unwrap_or_else(|_| Err("Внутренняя ошибка ядра Anivox".into()));
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(err) => into_raw(err),
    }
}

/// # Safety
/// `url` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn anivox_is_restorable_page(url: *const c_char) -> bool {
    let url = unsafe { read_str(url) };
    catch_unwind(|| url.and_then(trusted_page).is_some()).unwrap_or(false)
}

/// # Safety
/// `url` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn anivox_restore_guard(url: *const c_char) -> *mut c_char {
    let url = unsafe { read_str(url) };
    catch_unwind(|| {
        url.and_then(trusted_page)
            .and_then(|url| restore_guard_script(&url))
    })
    .ok()
    .flatten()
    .map_or(std::ptr::null_mut(), into_raw)
}

/// # Safety
/// `text` must be null or a string returned by this library, freed only once.
#[no_mangle]
pub unsafe extern "C" fn anivox_free(text: *mut c_char) {
    if !text.is_null() {
        drop(unsafe { CString::from_raw(text) });
    }
}

#[cfg(test)]
mod tests {
    use super::*;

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
        assert!(!unsafe { anivox_is_site_url(std::ptr::null()) });
    }

    fn error_of(command: Option<&CStr>, args: Option<&CStr>) -> String {
        let raw = |text: Option<&CStr>| text.map_or(std::ptr::null(), CStr::as_ptr);
        let error = unsafe { anivox_invoke(raw(command), raw(args)) };
        assert!(!error.is_null());
        let text = unsafe { CStr::from_ptr(error) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { anivox_free(error) };
        text
    }

    // Discord itself is not exercised: a test must not change the user's status.
    #[test]
    fn invalid_and_unsupported_commands_return_an_error() {
        let dir = std::env::temp_dir().join("anivox-appkit-test");
        let dir = CString::new(dir.to_str().unwrap()).unwrap();
        assert!(!unsafe { anivox_init(std::ptr::null()) });
        assert!(unsafe { anivox_init(dir.as_ptr()) });
        assert!(
            !unsafe { anivox_init(dir.as_ptr()) },
            "the core is created once"
        );

        let rpc = Some(c"set_discord_rpc");
        error_of(None, None);
        error_of(rpc, None);
        error_of(rpc, Some(c"not json"));
        error_of(rpc, Some(c"{}"));
        error_of(rpc, Some(c"{\"presence\":5}"));
        let error = error_of(Some(c"open_in_mpv"), Some(c"{}"));
        assert!(error.contains("open_in_mpv"), "{error}");
    }

    #[test]
    fn restored_pages_get_a_guard_and_sign_in_pages_are_not_remembered() {
        let title = c"https://anivox.fun/anime/42-x?episode=3".as_ptr();
        assert!(unsafe { anivox_is_restorable_page(title) });
        let guard = unsafe { anivox_restore_guard(title) };
        assert!(!guard.is_null());
        unsafe { anivox_free(guard) };

        let home = c"https://anivox.fun/".as_ptr();
        assert!(unsafe { anivox_is_restorable_page(home) });
        assert!(unsafe { anivox_restore_guard(home) }.is_null());

        for bad in [
            c"https://anivox.fun/login".as_ptr(),
            c"https://anivox.fun/?auth_token=x".as_ptr(),
            c"https://shikimori.io/".as_ptr(),
            std::ptr::null(),
        ] {
            assert!(!unsafe { anivox_is_restorable_page(bad) });
            assert!(unsafe { anivox_restore_guard(bad) }.is_null());
        }
    }
}
