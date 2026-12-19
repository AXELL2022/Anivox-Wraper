// C ABI of macos-appkit/native (anivox-appkit-ffi). Strings are NUL-terminated UTF-8; every
// string returned by the library is released with anivox_free. Calls returning int32_t give 0
// on success (`out` = JSON value) and 1 on failure (`out` = error message).
#pragma once
#include <stdbool.h>
#include <stdint.h>

typedef struct Anivox Anivox;

/// A UI event as JSON (`{"type": "status" | "fullscreen" | "siteReady", ...}`), possibly on a
/// background thread.
typedef void (*anivox_event_cb)(const char *event_json, void *user);
/// Update download progress: bytes received and the total size (0 when unknown).
typedef void (*anivox_progress_cb)(uint64_t received, uint64_t total, void *user);
/// A new version of the ad filter lists is ready under `key`.
typedef void (*anivox_lists_cb)(const char *key, void *user);

/// Creates the core once per process, on the main thread before other threads start (it adds
/// the usual mpv folders to PATH). `data_dir` is the shared settings and data folder,
/// `cache_dir` holds downloaded updates. NULL on failure.
Anivox *anivox_create(const char *data_dir, const char *cache_dir, anivox_event_cb callback,
                      void *user);
void anivox_free(char *text);

/// True only for an https site origin (anivox.fun, anivox.me) on the default port.
bool anivox_is_site_url(const char *url);
/// True for a page that may be remembered and opened at the next launch
/// (never sign-in pages or addresses with tokens).
bool anivox_is_restorable_page(const char *url);
/// Document-start script for the site view: the IPC shim, the playback guard of a restored
/// page and the shared site scripts.
char *anivox_content_script(const char *startup_url);

/// Runs a site command with JSON arguments. Blocking (MPV, Discord, Shikimori): call it off
/// the main thread. The caller checks the sender frame and origin.
int32_t anivox_invoke(const Anivox *anivox, const char *command, const char *args_json,
                      char **out);
/// The page shown in the site view.
void anivox_set_page(const Anivox *anivox, const char *uri);

/// Load attempts behind the recovery screen.
uint64_t anivox_load_begin(const Anivox *anivox);
bool anivox_load_finish(const Anivox *anivox, uint64_t generation);
bool anivox_load_finish_external(const Anivox *anivox, const char *uri);
bool anivox_load_timeout(const Anivox *anivox, uint64_t generation);
void anivox_load_fail(const Anivox *anivox, const char *detail);
/// `{phase: "loading" | "ready" | "timeout" | "error", detail, generation}`.
int32_t anivox_load_state(const Anivox *anivox, char **out);

/// Player settings `{mpvPath, mirrorEmbedded, blockAds}`; native settings only, never site IPC.
int32_t anivox_settings_load(const Anivox *anivox, char **out);
int32_t anivox_settings_save(const Anivox *anivox, const char *settings_json, char **out);
int32_t anivox_clear_history(const Anivox *anivox, char **out);

/// Shikimori overlay: start page for the site page, who may close it, Discord page kind
/// (NULL `page_uri` restores the player status; blocking).
char *anivox_shikimori_start_url(const char *content_uri);
bool anivox_is_shikimori_url(const char *uri);
int32_t anivox_shikimori_activity(const Anivox *anivox, const char *page_uri, char **out);

/// Connection panel view from the last measurement (`net_json` NULL when none); the
/// measurement itself is blocking.
int32_t anivox_connection_view(const Anivox *anivox, const char *net_json, bool measuring,
                               char **out);
int32_t anivox_measure_internet(const Anivox *anivox, char **out);

/// Updates: check, then download the reviewed release (signature verified); both blocking.
int32_t anivox_update_check(const Anivox *anivox, char **out);
int32_t anivox_update_download(const Anivox *anivox, const char *reviewed_json,
                               anivox_progress_cb progress, void *user, char **out);
void anivox_update_cancel(const Anivox *anivox);

/// Ad blocking: filter list versions arrive through `ready`; `anivox_adblock_rules` converts
/// one into WebKit content blocker JSON (a JSON string; slow, off the main thread).
void anivox_adblock_start(const Anivox *anivox, anivox_lists_cb ready, void *user);
int32_t anivox_adblock_rules(const Anivox *anivox, const char *key, char **out);
