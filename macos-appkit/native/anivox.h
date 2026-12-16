// C ABI of macos-appkit/native (anivox-appkit-ffi). Strings are NUL-terminated UTF-8.
#pragma once
#include <stdbool.h>

/// True only for an https site origin (anivox.fun, anivox.me) on the default port.
bool anivox_is_site_url(const char *url);

/// Creates the core once per process. `data_dir` is the shared settings and data folder.
bool anivox_init(const char *data_dir);

/// Runs a site command with JSON arguments (only `set_discord_rpc` so far). Blocking
/// (local socket, Shikimori request): call it off the main thread. The caller checks the
/// sender origin. Returns NULL on success, otherwise an error for `anivox_free`.
char *anivox_invoke(const char *command, const char *args_json);

/// True for a page that may be remembered and opened at the next launch
/// (never sign-in pages or addresses with tokens).
bool anivox_is_restorable_page(const char *url);

/// Script that keeps a restored page paused until a click or key press, for
/// `anivox_free`; NULL when the page needs none.
char *anivox_restore_guard(const char *url);

void anivox_free(char *text);
