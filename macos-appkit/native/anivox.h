// C ABI of macos-appkit/native (anivox-appkit-ffi). Strings are NUL-terminated UTF-8.
#pragma once
#include <stdbool.h>

/// True only for an https site origin (anivox.fun, anivox.me) on the default port.
bool anivox_is_site_url(const char *url);

/// Site command `set_discord_rpc`, arguments as JSON. Blocking (local socket): call it
/// off the main thread. Returns NULL on success, otherwise an error for `anivox_free`.
char *anivox_set_discord_rpc(const char *args_json);

void anivox_free(char *text);
