// A web page in Solanum's window, for the Web Pages extension: a small C interface over WebView2 (Edge's runtime), whose
// COM interfaces Swift can't use directly. The page is a child window of Solanum's, placed over the page's area.
// Everything here runs on the window's thread, and every callback comes on it too, from its message loop.
#pragma once

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct SolWebView SolWebView;

enum {
    SOL_WEB_DOWNLOAD_STARTED = 0,
    SOL_WEB_DOWNLOAD_DONE = 1,
    SOL_WEB_DOWNLOAD_FAILED = 2,
};

enum {
    SOL_WEB_KEY_CTRL = 1,
    SOL_WEB_KEY_SHIFT = 2,
    SOL_WEB_KEY_ALT = 4,
};

/// What the page tells Swift. Strings are UTF-16 with their length, valid only during the call. None comes after
/// `sol_webview_destroy`.
typedef struct {
    void *context;
    /// The page is ready (`hr` 0), or couldn't be made (`hr` negative: the runtime missing, among others).
    void (*ready)(void *context, int32_t hr);
    /// A page is about to load (a link followed, a redirect, a form sent): 1 lets it, 0 stops it.
    int32_t (*starting)(void *context, const uint16_t *url, int32_t length);
    /// A page finished loading: `ok`, or `webError` (COREWEBVIEW2_WEB_ERROR_STATUS: 0 unknown, 1 to 5 the
    /// certificate, 6 to 13 the server couldn't be reached, the connection broke or the host isn't known, 14 stopped).
    void (*finished)(void *context, int32_t ok, int32_t webError);
    /// The title, the address, or whether there's a page to go back or forward to, changed: ask again.
    void (*changed)(void *context);
    /// The server's certificate isn't trusted: the address asked for, and the certificate's DER bytes (Swift takes
    /// their SHA-256). 1 accepts it (for that host and certificate, until Solanum quits), 0 refuses it.
    int32_t (*certificate)(void *context, const uint16_t *url, int32_t length, const uint8_t *der, int32_t derLength);
    /// A download is starting, with the file name the site suggests: the whole path to save it at goes into `path`
    /// (not NUL-terminated); returns its length, or 0 to let WebView2 choose.
    int32_t (*saveAs)(void *context, const uint16_t *name, int32_t length, uint16_t *path, int32_t capacity);
    /// A download: where it's being saved (SOL_WEB_DOWNLOAD_STARTED), then that it's saved or failed.
    void (*download)(void *context, const uint16_t *path, int32_t length, int32_t state);
    /// A key with Ctrl or Alt pressed in the page, before the page sees it: 1 if Solanum took it.
    int32_t (*key)(void *context, uint32_t virtualKey, int32_t modifiers);
    /// The page took the keyboard (it was clicked).
    void (*focused)(void *context);
    /// What `sol_webview_capture` saved: 0, or why not.
    void (*captured)(void *context, int32_t hr);
    /// A DevTools protocol call's answer (`sol_webview_devtools`): the id it was given, 0 or why it failed, and its
    /// result (or the protocol's error) as JSON.
    void (*devtools)(void *context, int32_t id, int32_t hr, const uint16_t *json, int32_t length);
    /// A DevTools protocol event listened for (`sol_webview_listen`): its name and its parameters as JSON.
    void (*event)(void *context, const uint16_t *name, int32_t nameLength, const uint16_t *json, int32_t length);
} SolWebViewCallbacks;

/// The runtime's version (NUL-terminated, into `buffer`), or 0 when WebView2's runtime isn't installed.
int32_t sol_webview_runtime_version(uint16_t *buffer, int32_t capacity);

/// Starts making a page in `parent` (an HWND), hidden; `ready` says when it's made. `userData` (NUL-terminated UTF-16)
/// is the folder WebView2 keeps its data in, and `profile` (NUL-terminated, or null) the name of a profile of the page's
/// own in it: its cookies, cache, connections and accepted certificates kept apart from every other profile's. Its disk
/// cache is cleared before the first page loads. `inPrivate`: the profile is kept in memory only, and forgotten once its
/// last page closes (an agent's pages). Null, with `hr` set, if it couldn't even start.
SolWebView *sol_webview_create(void *parent, const uint16_t *userData, const uint16_t *profile, int32_t inPrivate, SolWebViewCallbacks callbacks,
                               int32_t *hr);
void sol_webview_destroy(SolWebView *view);

/// NUL-terminated UTF-16.
void sol_webview_navigate(SolWebView *view, const uint16_t *url);
/// Where the page goes in the parent's client area, in pixels.
void sol_webview_resize(SolWebView *view, int32_t x, int32_t y, int32_t width, int32_t height);
void sol_webview_show(SolWebView *view, int32_t shown);
/// Holes in the page where the parent draws something over it (a card): `count` of them, each five floats in the
/// parent's client pixels (x, y, width, height, corner radius). The parent's own drawing shows there; the page keeps
/// its size. Zero takes them away.
void sol_webview_cut(SolWebView *view, const float *rects, int32_t count);
/// The page's own child window (an HWND), for tests.
void *sol_webview_host(SolWebView *view);
void sol_webview_back(SolWebView *view);
void sol_webview_forward(SolWebView *view);
void sol_webview_reload(SolWebView *view);
void sol_webview_stop(SolWebView *view);
/// Gives the page the keyboard.
void sol_webview_focus(SolWebView *view);
int32_t sol_webview_can_go_back(SolWebView *view);
int32_t sol_webview_can_go_forward(SolWebView *view);
/// The title and address, copied into `buffer` (not NUL-terminated); their length, or what it would need.
int32_t sol_webview_title(SolWebView *view, uint16_t *buffer, int32_t capacity);
int32_t sol_webview_url(SolWebView *view, uint16_t *buffer, int32_t capacity);
/// Saves what the page shows as a PNG at `path` (NUL-terminated UTF-16); `captured` says when.
void sol_webview_capture(SolWebView *view, const uint16_t *path);

/// Calls a DevTools protocol method (`method`, its parameters `params` as a JSON object; both NUL-terminated);
/// `devtools` gets the answer with `id`. Before the page is made it fails at once.
void sol_webview_devtools(SolWebView *view, const uint16_t *method, const uint16_t *params, int32_t id);
/// Starts (`on`) or stops telling `event` (a DevTools protocol event's name, NUL-terminated) through `event`. Its
/// domain must be enabled for it to come (Network.enable for Network.*).
void sol_webview_listen(SolWebView *view, const uint16_t *event, int32_t on);
/// While on, the page can't take the keyboard by itself: only when the user clicks into it, or Solanum gives it the
/// keyboard (`sol_webview_focus`). Taken any other way, the keyboard goes straight back to the parent window.
void sol_webview_guard_focus(SolWebView *view, int32_t on);

#ifdef __cplusplus
}
#endif
