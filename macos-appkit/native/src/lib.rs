//! C ABI over `anivox-core` for the AppKit shell (declared in `anivox.h`).

use anivox_core::discord_presence::{update_discord_presence, DiscordPresence};
use anivox_core::site_hosts;
use discord_rich_presence::DiscordIpcClient;
use std::ffi::{c_char, CStr, CString};
use std::panic::catch_unwind;
use std::sync::Mutex;

/// Discord connection; a failed send drops it and the next heartbeat reconnects.
static DISCORD: Mutex<Option<DiscordIpcClient>> = Mutex::new(None);

#[derive(serde::Deserialize)]
struct DiscordArgs {
    presence: DiscordPresence,
}

fn parse_presence(args_json: &str) -> Result<DiscordPresence, String> {
    let args: DiscordArgs = serde_json::from_str(args_json).map_err(|err| err.to_string())?;
    let mut presence = args.presence;
    presence.truncate_texts();
    Ok(presence)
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
/// `args_json` must be null or a valid NUL-terminated string.
#[no_mangle]
pub unsafe extern "C" fn anivox_set_discord_rpc(args_json: *const c_char) -> *mut c_char {
    let args = unsafe { read_str(args_json) };
    let result = catch_unwind(|| {
        let presence = parse_presence(args.ok_or("Нет аргументов")?)?;
        let mut client = DISCORD.lock().unwrap_or_else(|err| err.into_inner());
        update_discord_presence(&mut client, &presence)
    })
    .unwrap_or_else(|_| Err("Внутренняя ошибка ядра Anivox".into()));
    match result {
        Ok(()) => std::ptr::null_mut(),
        Err(err) => CString::new(err.replace('\0', ""))
            .unwrap_or_default()
            .into_raw(),
    }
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

    #[test]
    fn presence_matches_the_site_script_payload_and_is_truncated() {
        let args = serde_json::json!({ "presence": {
            "details": "я".repeat(200), "stateText": "Серия 1", "posterUrl": null,
            "animeUrl": "https://anivox.fun/anime/1", "shikimoriUrl": null,
            "endTimestamp": 1_800_000_000_i64,
        }});
        let presence = parse_presence(&args.to_string()).unwrap();
        assert_eq!(presence.details.chars().count(), 128);
        assert_eq!(presence.state_text, "Серия 1");
        assert_eq!(presence.end_timestamp, Some(1_800_000_000));
    }

    #[test]
    fn invalid_arguments_return_an_error_string() {
        for args in [std::ptr::null(), c"{}".as_ptr(), c"not json".as_ptr()] {
            let error = unsafe { anivox_set_discord_rpc(args) };
            assert!(!error.is_null());
            unsafe { anivox_free(error) };
        }
    }
}
