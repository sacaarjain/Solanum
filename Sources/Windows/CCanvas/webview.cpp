// WebView2 for the Web Pages extension (see webview.h). Built from the WebView2 SDK's headers and its static loader,
// which build.ps1 fetches; the runtime itself is Edge's, already on Windows 10 and 11.

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <objbase.h>
#include <shlwapi.h>
#include <wincrypt.h>

#include <functional>
#include <map>
#include <memory>
#include <string>
#include <vector>

#include "WebView2.h"
#include "webview.h"

namespace {

// One COM handler from a lambda: what WRL's Callback does, without WRL.
template <typename Interface, typename... Args>
class Handler final : public Interface {
public:
    explicit Handler(std::function<HRESULT(Args...)> run) : run_(std::move(run)) {}

    HRESULT STDMETHODCALLTYPE QueryInterface(REFIID riid, void **out) override {
        if (!out) return E_POINTER;
        if (riid == __uuidof(IUnknown) || riid == __uuidof(Interface)) {
            *out = static_cast<Interface *>(this);
            AddRef();
            return S_OK;
        }
        *out = nullptr;
        return E_NOINTERFACE;
    }
    ULONG STDMETHODCALLTYPE AddRef() override { return InterlockedIncrement(&refs_); }
    ULONG STDMETHODCALLTYPE Release() override {
        ULONG left = InterlockedDecrement(&refs_);
        if (left == 0) delete this;
        return left;
    }
    HRESULT STDMETHODCALLTYPE Invoke(Args... args) override { return run_ ? run_(args...) : S_OK; }

private:
    std::function<HRESULT(Args...)> run_;
    LONG refs_ = 1;
};

// Holds a COM pointer and releases it.
template <typename T>
struct Ref {
    T *p = nullptr;
    Ref() = default;
    Ref(const Ref &) = delete;
    Ref &operator=(const Ref &) = delete;
    ~Ref() { reset(); }
    void reset(T *value = nullptr) {
        if (p) p->Release();
        p = value;
    }
    T **out() {
        reset();
        return &p;
    }
    T *operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
};

// A string WebView2 allocated, freed after.
struct CoString {
    LPWSTR p = nullptr;
    ~CoString() { if (p) CoTaskMemFree(p); }
    std::wstring str() const { return p ? std::wstring(p) : std::wstring(); }
};

// The certificate's DER bytes, which its PEM wraps in base64.
std::string derBytes(ICoreWebView2Certificate *certificate) {
    CoString pem;
    if (!certificate || FAILED(certificate->ToPemEncoding(&pem.p)) || !pem.p) return "";
    DWORD size = 0;
    if (!CryptStringToBinaryW(pem.p, 0, CRYPT_STRING_BASE64HEADER, nullptr, &size, nullptr, nullptr) || size == 0) return "";
    std::string der(size, '\0');
    if (!CryptStringToBinaryW(pem.p, 0, CRYPT_STRING_BASE64HEADER, reinterpret_cast<BYTE *>(der.data()), &size, nullptr, nullptr)) return "";
    der.resize(size);
    return der;
}

int32_t copyOut(const std::wstring &s, uint16_t *buffer, int32_t capacity) {
    int32_t n = static_cast<int32_t>(s.size());
    if (buffer) {
        for (int32_t i = 0; i < n && i < capacity; i++) buffer[i] = static_cast<uint16_t>(s[i]);
    }
    return n;
}

}  // namespace

// What a page holds. Handlers keep it alive through a shared pointer and check `closed`, so nothing reaches Swift after
// `sol_webview_destroy`, even from a creation still under way.
struct SolWebViewState {
    SolWebViewCallbacks callbacks{};
    HWND parent = nullptr;
    /// The page's own child window in the parent, which WebView2's page is in: placed where the page goes, and with
    /// holes cut in it (its window region) where the parent draws a card over the page.
    HWND host = nullptr;
    /// The holes, in the parent's pixels: x, y, width, height and corner radius each.
    std::vector<float> cuts;
    bool closed = false;
    bool shown = false;
    /// The disk cache is being cleared before the first page: a page asked for waits in `pendingURL`.
    bool clearing = false;
    std::wstring profile;
    /// The profile is kept in memory only (an agent's pages), forgotten once its last page closes.
    bool inPrivate = false;
    /// The page can't take the keyboard by itself (`sol_webview_guard_focus`), and when Solanum last gave it the keyboard.
    bool guardFocus = false;
    ULONGLONG focusAskedAt = 0;
    /// The DevTools protocol events told to Swift, by name.
    struct Listener {
        ICoreWebView2DevToolsProtocolEventReceiver *receiver = nullptr;
        EventRegistrationToken token{};
    };
    std::map<std::wstring, Listener> listeners;
    RECT bounds{0, 0, 0, 0};
    std::wstring pendingURL;
    Ref<ICoreWebView2Environment> environment;
    Ref<ICoreWebView2Controller> controller;
    Ref<ICoreWebView2> webview;
};

struct SolWebView {
    std::shared_ptr<SolWebViewState> state;
};

using State = std::shared_ptr<SolWebViewState>;

/// Whether the keyboard going to the page is the user's doing: a mouse button is down (they clicked into it), or Solanum
/// gave it the keyboard a moment ago.
static bool userGaveFocus(const State &s) {
    if (GetTickCount64() - s->focusAskedAt < 1500) return true;
    return ((GetAsyncKeyState(VK_LBUTTON) | GetAsyncKeyState(VK_RBUTTON) | GetAsyncKeyState(VK_MBUTTON)) & 0x8000) != 0;
}

/// The host's region: all of it, but for the holes (in its own pixels); none at all when there are none.
static void applyCuts(const State &s) {
    if (!s->host) return;
    int w = s->bounds.right - s->bounds.left, h = s->bounds.bottom - s->bounds.top;
    HRGN region = nullptr;
    for (size_t i = 0; i + 4 < s->cuts.size(); i += 5) {
        int x = static_cast<int>(s->cuts[i]) - s->bounds.left, y = static_cast<int>(s->cuts[i + 1]) - s->bounds.top;
        int cw = static_cast<int>(s->cuts[i + 2] + 0.99f), ch = static_cast<int>(s->cuts[i + 3] + 0.99f), r = static_cast<int>(s->cuts[i + 4] * 2);
        if (x >= w || y >= h || x + cw <= 0 || y + ch <= 0) continue;
        if (!region) region = CreateRectRgn(0, 0, w, h);
        HRGN hole = r > 1 ? CreateRoundRectRgn(x, y, x + cw + 1, y + ch + 1, r, r) : CreateRectRgn(x, y, x + cw, y + ch);
        CombineRgn(region, region, hole, RGN_DIFF);
        DeleteObject(hole);
    }
    // The system owns the region from here.
    SetWindowRgn(s->host, region, TRUE);
}

static HWND makeHost(HWND parent) {
    static ATOM made = 0;
    HINSTANCE instance = GetModuleHandleW(nullptr);
    if (!made) {
        WNDCLASSW c{};
        c.lpfnWndProc = DefWindowProcW;
        c.hInstance = instance;
        c.lpszClassName = L"SolanumWebPage";
        made = RegisterClassW(&c);
    }
    return CreateWindowExW(0, L"SolanumWebPage", L"", WS_CHILD | WS_CLIPCHILDREN | WS_CLIPSIBLINGS, 0, 0, 0, 0, parent, nullptr, instance, nullptr);
}

static RECT local(const RECT &r) { return RECT{0, 0, r.right - r.left, r.bottom - r.top}; }

static void stopListening(const State &s) {
    for (auto &entry : s->listeners) {
        if (entry.second.receiver) {
            entry.second.receiver->remove_DevToolsProtocolEventReceived(entry.second.token);
            entry.second.receiver->Release();
        }
    }
    s->listeners.clear();
}

static void attach(const State &s, ICoreWebView2Controller *controller) {
    s->controller.reset(controller);
    controller->AddRef();
    controller->get_CoreWebView2(s->webview.out());
    if (!s->webview) return;
    controller->put_Bounds(local(s->bounds));
    controller->put_IsVisible(s->shown ? TRUE : FALSE);

    Ref<ICoreWebView2Settings> settings;
    if (SUCCEEDED(s->webview->get_Settings(settings.out())) && settings) {
        settings->put_IsStatusBarEnabled(TRUE);
        settings->put_AreDevToolsEnabled(TRUE);
        settings->put_IsZoomControlEnabled(TRUE);
    }

    EventRegistrationToken token;
    std::weak_ptr<SolWebViewState> weak = s;
    auto live = [weak]() -> State {
        State s = weak.lock();
        return s && !s->closed ? s : nullptr;
    };

    auto starting = new Handler<ICoreWebView2NavigationStartingEventHandler, ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *>(
        [live](ICoreWebView2 *, ICoreWebView2NavigationStartingEventArgs *args) -> HRESULT {
            State s = live();
            if (!s || !s->callbacks.starting) return S_OK;
            CoString uri;
            args->get_Uri(&uri.p);
            std::wstring u = uri.str();
            if (!s->callbacks.starting(s->callbacks.context, reinterpret_cast<const uint16_t *>(u.c_str()), static_cast<int32_t>(u.size())))
                args->put_Cancel(TRUE);
            return S_OK;
        });
    s->webview->add_NavigationStarting(starting, &token);
    starting->Release();

    auto finished = new Handler<ICoreWebView2NavigationCompletedEventHandler, ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *>(
        [live](ICoreWebView2 *, ICoreWebView2NavigationCompletedEventArgs *args) -> HRESULT {
            State s = live();
            if (!s) return S_OK;
            BOOL ok = FALSE;
            COREWEBVIEW2_WEB_ERROR_STATUS status = COREWEBVIEW2_WEB_ERROR_STATUS_UNKNOWN;
            args->get_IsSuccess(&ok);
            args->get_WebErrorStatus(&status);
            if (s->callbacks.finished) s->callbacks.finished(s->callbacks.context, ok ? 1 : 0, static_cast<int32_t>(status));
            if (State again = live(); again && again->callbacks.changed) again->callbacks.changed(again->callbacks.context);
            return S_OK;
        });
    s->webview->add_NavigationCompleted(finished, &token);
    finished->Release();

    auto changed = [live]() {
        State s = live();
        if (s && s->callbacks.changed) s->callbacks.changed(s->callbacks.context);
    };
    auto source = new Handler<ICoreWebView2SourceChangedEventHandler, ICoreWebView2 *, ICoreWebView2SourceChangedEventArgs *>(
        [changed](ICoreWebView2 *, ICoreWebView2SourceChangedEventArgs *) -> HRESULT { changed(); return S_OK; });
    s->webview->add_SourceChanged(source, &token);
    source->Release();
    auto title = new Handler<ICoreWebView2DocumentTitleChangedEventHandler, ICoreWebView2 *, IUnknown *>(
        [changed](ICoreWebView2 *, IUnknown *) -> HRESULT { changed(); return S_OK; });
    s->webview->add_DocumentTitleChanged(title, &token);
    title->Release();
    auto history = new Handler<ICoreWebView2HistoryChangedEventHandler, ICoreWebView2 *, IUnknown *>(
        [changed](ICoreWebView2 *, IUnknown *) -> HRESULT { changed(); return S_OK; });
    s->webview->add_HistoryChanged(history, &token);
    history->Release();

    // A link that opens a new window (target=_blank, window.open) opens here instead: the page is one view.
    auto newWindow = new Handler<ICoreWebView2NewWindowRequestedEventHandler, ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *>(
        [live](ICoreWebView2 *, ICoreWebView2NewWindowRequestedEventArgs *args) -> HRESULT {
            State s = live();
            if (!s || !s->webview) return S_OK;
            CoString uri;
            args->get_Uri(&uri.p);
            args->put_Handled(TRUE);
            if (uri.p) s->webview->Navigate(uri.p);
            return S_OK;
        });
    s->webview->add_NewWindowRequested(newWindow, &token);
    newWindow->Release();

    // Downloads go to the Downloads folder under a name of their own, without Edge's downloads flyout.
    Ref<ICoreWebView2_4> webview4;
    if (SUCCEEDED(s->webview->QueryInterface(__uuidof(ICoreWebView2_4), reinterpret_cast<void **>(webview4.out()))) && webview4) {
        auto download = new Handler<ICoreWebView2DownloadStartingEventHandler, ICoreWebView2 *, ICoreWebView2DownloadStartingEventArgs *>(
            [live](ICoreWebView2 *, ICoreWebView2DownloadStartingEventArgs *args) -> HRESULT {
                State s = live();
                if (!s) return S_OK;
                CoString suggested;
                args->get_ResultFilePath(&suggested.p);
                std::wstring name = suggested.str();
                size_t slash = name.find_last_of(L"\\/");
                if (slash != std::wstring::npos) name = name.substr(slash + 1);
                std::wstring path;
                if (s->callbacks.saveAs) {
                    uint16_t buffer[1024];
                    int32_t n = s->callbacks.saveAs(s->callbacks.context, reinterpret_cast<const uint16_t *>(name.c_str()),
                                                    static_cast<int32_t>(name.size()), buffer, 1024);
                    if (n > 0 && n <= 1024) path.assign(reinterpret_cast<const wchar_t *>(buffer), n);
                }
                if (path.empty()) {
                    path = suggested.str();
                    if (path.empty()) return S_OK;
                } else {
                    size_t cut = path.find_last_of(L"\\");
                    if (cut != std::wstring::npos) CreateDirectoryW(path.substr(0, cut).c_str(), nullptr);
                }
                args->put_ResultFilePath(path.c_str());
                args->put_Handled(TRUE);
                if (s->callbacks.download)
                    s->callbacks.download(s->callbacks.context, reinterpret_cast<const uint16_t *>(path.c_str()), static_cast<int32_t>(path.size()),
                                          SOL_WEB_DOWNLOAD_STARTED);
                Ref<ICoreWebView2DownloadOperation> operation;
                if (SUCCEEDED(args->get_DownloadOperation(operation.out())) && operation) {
                    std::weak_ptr<SolWebViewState> weak = s;
                    auto stateChanged = new Handler<ICoreWebView2StateChangedEventHandler, ICoreWebView2DownloadOperation *, IUnknown *>(
                        [weak, path](ICoreWebView2DownloadOperation *op, IUnknown *) -> HRESULT {
                            State s = weak.lock();
                            if (!s || s->closed || !s->callbacks.download) return S_OK;
                            COREWEBVIEW2_DOWNLOAD_STATE state = COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS;
                            op->get_State(&state);
                            if (state == COREWEBVIEW2_DOWNLOAD_STATE_IN_PROGRESS) return S_OK;
                            CoString saved;
                            op->get_ResultFilePath(&saved.p);
                            std::wstring where = saved.p ? saved.str() : path;
                            s->callbacks.download(s->callbacks.context, reinterpret_cast<const uint16_t *>(where.c_str()), static_cast<int32_t>(where.size()),
                                                  state == COREWEBVIEW2_DOWNLOAD_STATE_COMPLETED ? SOL_WEB_DOWNLOAD_DONE : SOL_WEB_DOWNLOAD_FAILED);
                            return S_OK;
                        });
                    EventRegistrationToken t;
                    operation->add_StateChanged(stateChanged, &t);
                    stateChanged->Release();
                }
                return S_OK;
            });
        webview4->add_DownloadStarting(download, &token);
        download->Release();
    }

    // An untrusted certificate is refused unless Swift says the site has pinned exactly this one. Accepting it holds
    // for its host and that certificate only, until Solanum quits; another certificate there asks again.
    Ref<ICoreWebView2_14> webview14;
    if (SUCCEEDED(s->webview->QueryInterface(__uuidof(ICoreWebView2_14), reinterpret_cast<void **>(webview14.out()))) && webview14) {
        auto certificate = new Handler<ICoreWebView2ServerCertificateErrorDetectedEventHandler, ICoreWebView2 *,
                                       ICoreWebView2ServerCertificateErrorDetectedEventArgs *>(
            [live](ICoreWebView2 *, ICoreWebView2ServerCertificateErrorDetectedEventArgs *args) -> HRESULT {
                State s = live();
                COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION action = COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_CANCEL;
                if (s && s->callbacks.certificate) {
                    CoString uri;
                    args->get_RequestUri(&uri.p);
                    std::wstring u = uri.str();
                    Ref<ICoreWebView2Certificate> cert;
                    args->get_ServerCertificate(cert.out());
                    std::string der = derBytes(cert.p);
                    if (!der.empty() &&
                        s->callbacks.certificate(s->callbacks.context, reinterpret_cast<const uint16_t *>(u.c_str()), static_cast<int32_t>(u.size()),
                                                 reinterpret_cast<const uint8_t *>(der.data()), static_cast<int32_t>(der.size())))
                        action = COREWEBVIEW2_SERVER_CERTIFICATE_ERROR_ACTION_ALWAYS_ALLOW;
                }
                args->put_Action(action);
                return S_OK;
            });
        webview14->add_ServerCertificateErrorDetected(certificate, &token);
        certificate->Release();
    }

    // Solanum's shortcuts (Ctrl+Shift+P, Ctrl+Tab, ...) still work while the page has the keyboard.
    auto key = new Handler<ICoreWebView2AcceleratorKeyPressedEventHandler, ICoreWebView2Controller *, ICoreWebView2AcceleratorKeyPressedEventArgs *>(
        [live](ICoreWebView2Controller *, ICoreWebView2AcceleratorKeyPressedEventArgs *args) -> HRESULT {
            State s = live();
            if (!s || !s->callbacks.key) return S_OK;
            COREWEBVIEW2_KEY_EVENT_KIND kind = COREWEBVIEW2_KEY_EVENT_KIND_KEY_UP;
            args->get_KeyEventKind(&kind);
            if (kind != COREWEBVIEW2_KEY_EVENT_KIND_KEY_DOWN && kind != COREWEBVIEW2_KEY_EVENT_KIND_SYSTEM_KEY_DOWN) return S_OK;
            UINT vk = 0;
            args->get_VirtualKey(&vk);
            int32_t mods = 0;
            if (GetKeyState(VK_CONTROL) < 0) mods |= SOL_WEB_KEY_CTRL;
            if (GetKeyState(VK_SHIFT) < 0) mods |= SOL_WEB_KEY_SHIFT;
            if (GetKeyState(VK_MENU) < 0) mods |= SOL_WEB_KEY_ALT;
            if (!(mods & (SOL_WEB_KEY_CTRL | SOL_WEB_KEY_ALT))) return S_OK;
            if (s->callbacks.key(s->callbacks.context, vk, mods)) args->put_Handled(TRUE);
            return S_OK;
        });
    controller->add_AcceleratorKeyPressed(key, &token);
    key->Release();

    auto focus = new Handler<ICoreWebView2FocusChangedEventHandler, ICoreWebView2Controller *, IUnknown *>(
        [live](ICoreWebView2Controller *, IUnknown *) -> HRESULT {
            State s = live();
            if (!s) return S_OK;
            // A page an agent drives never takes the keyboard from the user's terminal by itself (its script focusing,
            // input sent to it): unless they clicked into it, it goes straight back.
            if (s->guardFocus && !userGaveFocus(s)) {
                if (s->parent) SetFocus(s->parent);
                return S_OK;
            }
            if (s->callbacks.focused) s->callbacks.focused(s->callbacks.context);
            return S_OK;
        });
    controller->add_GotFocus(focus, &token);
    focus->Release();

    // The first page comes from the server, never from a copy cached on an earlier run: that copy would show without
    // the server's certificate being checked again.
    Ref<ICoreWebView2_13> webview13;
    Ref<ICoreWebView2Profile> profile;
    Ref<ICoreWebView2Profile2> profile2;
    if (SUCCEEDED(s->webview->QueryInterface(__uuidof(ICoreWebView2_13), reinterpret_cast<void **>(webview13.out()))) && webview13 &&
        SUCCEEDED(webview13->get_Profile(profile.out())) && profile &&
        SUCCEEDED(profile->QueryInterface(__uuidof(ICoreWebView2Profile2), reinterpret_cast<void **>(profile2.out()))) && profile2) {
        auto cleared = new Handler<ICoreWebView2ClearBrowsingDataCompletedHandler, HRESULT>([weak](HRESULT) -> HRESULT {
            State s = weak.lock();
            if (!s || s->closed) return S_OK;
            s->clearing = false;
            if (s->webview && !s->pendingURL.empty()) {
                s->webview->Navigate(s->pendingURL.c_str());
                s->pendingURL.clear();
            }
            return S_OK;
        });
        s->clearing = true;
        if (FAILED(profile2->ClearBrowsingData(COREWEBVIEW2_BROWSING_DATA_KINDS_DISK_CACHE, cleared))) s->clearing = false;
        cleared->Release();
    }
    if (!s->clearing && !s->pendingURL.empty()) {
        s->webview->Navigate(s->pendingURL.c_str());
        s->pendingURL.clear();
    }
}

extern "C" {

int32_t sol_webview_runtime_version(uint16_t *buffer, int32_t capacity) {
    LPWSTR version = nullptr;
    HRESULT hr = GetAvailableCoreWebView2BrowserVersionString(nullptr, &version);
    if (FAILED(hr) || !version) {
        if (version) CoTaskMemFree(version);
        return 0;
    }
    std::wstring v = version;
    CoTaskMemFree(version);
    int32_t n = copyOut(v, buffer, capacity > 0 ? capacity - 1 : 0);
    if (buffer && capacity > 0) buffer[n < capacity ? n : capacity - 1] = 0;
    return n > 0 ? n : 1;
}

SolWebView *sol_webview_create(void *parent, const uint16_t *userData, const uint16_t *profile, int32_t inPrivate, SolWebViewCallbacks callbacks,
                               int32_t *result) {
    auto view = new SolWebView{std::make_shared<SolWebViewState>()};
    State s = view->state;
    s->callbacks = callbacks;
    s->inPrivate = inPrivate != 0;
    s->parent = static_cast<HWND>(parent);
    if (profile) s->profile = reinterpret_cast<const wchar_t *>(profile);
    // The window's own drawing stays out from under the page.
    LONG_PTR style = GetWindowLongPtrW(s->parent, GWL_STYLE);
    if (!(style & WS_CLIPCHILDREN)) SetWindowLongPtrW(s->parent, GWL_STYLE, style | WS_CLIPCHILDREN);
    s->host = makeHost(s->parent);
    CoInitializeEx(nullptr, COINIT_APARTMENTTHREADED);

    std::weak_ptr<SolWebViewState> weak = s;
    auto fail = [weak](HRESULT hr) {
        State s = weak.lock();
        if (s && !s->closed && s->callbacks.ready) s->callbacks.ready(s->callbacks.context, static_cast<int32_t>(hr < 0 ? hr : E_FAIL));
    };
    auto environmentMade = new Handler<ICoreWebView2CreateCoreWebView2EnvironmentCompletedHandler, HRESULT, ICoreWebView2Environment *>(
        [weak, fail](HRESULT hr, ICoreWebView2Environment *environment) -> HRESULT {
            State s = weak.lock();
            if (!s || s->closed) return S_OK;
            if (FAILED(hr) || !environment) { fail(hr); return S_OK; }
            s->environment.reset(environment);
            environment->AddRef();
            auto controllerMade = new Handler<ICoreWebView2CreateCoreWebView2ControllerCompletedHandler, HRESULT, ICoreWebView2Controller *>(
                [weak, fail](HRESULT hr, ICoreWebView2Controller *controller) -> HRESULT {
                    // Closed before it was made: it goes at once, rather than being left in the window.
                    State s = weak.lock();
                    if (!s || s->closed) {
                        if (controller) controller->Close();
                        return S_OK;
                    }
                    if (FAILED(hr) || !controller) { fail(hr); return S_OK; }
                    attach(s, controller);
                    if (!s->webview) { fail(E_NOINTERFACE); return S_OK; }
                    if (s->callbacks.ready) s->callbacks.ready(s->callbacks.context, 0);
                    return S_OK;
                });
            // A profile of its own (cookies, cache, connections, certificates accepted), when the runtime has profiles.
            HRESULT made = E_NOINTERFACE;
            Ref<ICoreWebView2Environment10> environment10;
            Ref<ICoreWebView2ControllerOptions> options;
            if (!s->profile.empty() &&
                SUCCEEDED(environment->QueryInterface(__uuidof(ICoreWebView2Environment10), reinterpret_cast<void **>(environment10.out()))) && environment10 &&
                SUCCEEDED(environment10->CreateCoreWebView2ControllerOptions(options.out())) && options &&
                SUCCEEDED(options->put_ProfileName(s->profile.c_str())) &&
                SUCCEEDED(options->put_IsInPrivateModeEnabled(s->inPrivate ? TRUE : FALSE))) {
                made = environment10->CreateCoreWebView2ControllerWithOptions(s->host ? s->host : s->parent, options.p, controllerMade);
            }
            if (FAILED(made)) made = environment->CreateCoreWebView2Controller(s->host ? s->host : s->parent, controllerMade);
            controllerMade->Release();
            if (FAILED(made)) fail(made);
            return S_OK;
        });
    HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(nullptr, reinterpret_cast<const wchar_t *>(userData), nullptr, environmentMade);
    environmentMade->Release();
    if (result) *result = static_cast<int32_t>(hr);
    if (FAILED(hr)) {
        s->closed = true;
        if (s->host) DestroyWindow(s->host);
        s->host = nullptr;
        delete view;
        return nullptr;
    }
    return view;
}

void sol_webview_destroy(SolWebView *view) {
    if (!view) return;
    State s = view->state;
    s->closed = true;
    stopListening(s);
    if (s->controller) s->controller->Close();
    s->webview.reset();
    s->controller.reset();
    s->environment.reset();
    if (s->host) DestroyWindow(s->host);
    s->host = nullptr;
    delete view;
}

void sol_webview_navigate(SolWebView *view, const uint16_t *url) {
    if (!view || !url) return;
    State s = view->state;
    std::wstring u = reinterpret_cast<const wchar_t *>(url);
    if (!s->webview || s->clearing) s->pendingURL = u;
    else s->webview->Navigate(u.c_str());
}

void sol_webview_resize(SolWebView *view, int32_t x, int32_t y, int32_t width, int32_t height) {
    if (!view) return;
    State s = view->state;
    RECT r{x, y, x + (width > 0 ? width : 0), y + (height > 0 ? height : 0)};
    if (EqualRect(&r, &s->bounds)) return;
    bool resized = r.right - r.left != s->bounds.right - s->bounds.left || r.bottom - r.top != s->bounds.bottom - s->bounds.top;
    s->bounds = r;
    if (s->host) SetWindowPos(s->host, nullptr, r.left, r.top, r.right - r.left, r.bottom - r.top, SWP_NOZORDER | SWP_NOACTIVATE);
    if (s->controller && (resized || !s->host)) s->controller->put_Bounds(s->host ? local(r) : r);
    // The holes are where the parent draws its cards: they stay there as the page moves.
    if (!s->cuts.empty()) applyCuts(s);
}

void *sol_webview_host(SolWebView *view) { return view ? view->state->host : nullptr; }

void sol_webview_cut(SolWebView *view, const float *rects, int32_t count) {
    if (!view) return;
    State s = view->state;
    std::vector<float> cuts;
    if (rects && count > 0) cuts.assign(rects, rects + count * 5);
    if (cuts == s->cuts) return;
    s->cuts = cuts;
    applyCuts(s);
}

void sol_webview_show(SolWebView *view, int32_t shown) {
    if (!view) return;
    State s = view->state;
    if (s->shown == (shown != 0)) return;
    s->shown = shown != 0;
    if (s->host) ShowWindow(s->host, s->shown ? SW_SHOWNA : SW_HIDE);
    if (s->controller) s->controller->put_IsVisible(s->shown ? TRUE : FALSE);
}

void sol_webview_back(SolWebView *view) {
    if (view && view->state->webview) view->state->webview->GoBack();
}

void sol_webview_forward(SolWebView *view) {
    if (view && view->state->webview) view->state->webview->GoForward();
}

void sol_webview_reload(SolWebView *view) {
    if (view && view->state->webview) view->state->webview->Reload();
}

void sol_webview_stop(SolWebView *view) {
    if (view && view->state->webview) view->state->webview->Stop();
}

void sol_webview_focus(SolWebView *view) {
    if (!view || !view->state->controller) return;
    view->state->focusAskedAt = GetTickCount64();
    view->state->controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
}

void sol_webview_guard_focus(SolWebView *view, int32_t on) {
    if (view) view->state->guardFocus = on != 0;
}

void sol_webview_devtools(SolWebView *view, const uint16_t *method, const uint16_t *params, int32_t id) {
    if (!view) return;
    State s = view->state;
    auto answer = [s, id](HRESULT hr, const std::wstring &json) {
        if (!s->closed && s->callbacks.devtools)
            s->callbacks.devtools(s->callbacks.context, id, static_cast<int32_t>(hr), reinterpret_cast<const uint16_t *>(json.c_str()),
                                  static_cast<int32_t>(json.size()));
    };
    if (!s->webview || !method) return answer(E_NOT_VALID_STATE, L"");
    auto done = new Handler<ICoreWebView2CallDevToolsProtocolMethodCompletedHandler, HRESULT, LPCWSTR>([answer](HRESULT hr, LPCWSTR json) -> HRESULT {
        answer(hr, json ? std::wstring(json) : std::wstring());
        return S_OK;
    });
    HRESULT hr = s->webview->CallDevToolsProtocolMethod(reinterpret_cast<const wchar_t *>(method),
                                                        params ? reinterpret_cast<const wchar_t *>(params) : L"{}", done);
    done->Release();
    if (FAILED(hr)) answer(hr, L"");
}

void sol_webview_listen(SolWebView *view, const uint16_t *event, int32_t on) {
    if (!view || !event) return;
    State s = view->state;
    std::wstring name = reinterpret_cast<const wchar_t *>(event);
    auto had = s->listeners.find(name);
    if (!on) {
        if (had != s->listeners.end()) {
            if (had->second.receiver) {
                had->second.receiver->remove_DevToolsProtocolEventReceived(had->second.token);
                had->second.receiver->Release();
            }
            s->listeners.erase(had);
        }
        return;
    }
    if (had != s->listeners.end() || !s->webview) return;
    SolWebViewState::Listener listener;
    if (FAILED(s->webview->GetDevToolsProtocolEventReceiver(name.c_str(), &listener.receiver)) || !listener.receiver) return;
    // Weakly held: the receiver holds the handler, and the state the receiver.
    std::weak_ptr<SolWebViewState> weak = s;
    auto handler = new Handler<ICoreWebView2DevToolsProtocolEventReceivedEventHandler, ICoreWebView2 *, ICoreWebView2DevToolsProtocolEventReceivedEventArgs *>(
        [weak, name](ICoreWebView2 *, ICoreWebView2DevToolsProtocolEventReceivedEventArgs *args) -> HRESULT {
            State s = weak.lock();
            if (!s || s->closed || !s->callbacks.event) return S_OK;
            CoString json;
            args->get_ParameterObjectAsJson(&json.p);
            std::wstring j = json.str();
            s->callbacks.event(s->callbacks.context, reinterpret_cast<const uint16_t *>(name.c_str()), static_cast<int32_t>(name.size()),
                               reinterpret_cast<const uint16_t *>(j.c_str()), static_cast<int32_t>(j.size()));
            return S_OK;
        });
    HRESULT hr = listener.receiver->add_DevToolsProtocolEventReceived(handler, &listener.token);
    handler->Release();
    if (FAILED(hr)) {
        listener.receiver->Release();
        return;
    }
    s->listeners[name] = listener;
}

int32_t sol_webview_can_go_back(SolWebView *view) {
    BOOL can = FALSE;
    if (view && view->state->webview) view->state->webview->get_CanGoBack(&can);
    return can ? 1 : 0;
}

int32_t sol_webview_can_go_forward(SolWebView *view) {
    BOOL can = FALSE;
    if (view && view->state->webview) view->state->webview->get_CanGoForward(&can);
    return can ? 1 : 0;
}

int32_t sol_webview_title(SolWebView *view, uint16_t *buffer, int32_t capacity) {
    if (!view || !view->state->webview) return 0;
    CoString title;
    view->state->webview->get_DocumentTitle(&title.p);
    return copyOut(title.str(), buffer, capacity);
}

int32_t sol_webview_url(SolWebView *view, uint16_t *buffer, int32_t capacity) {
    if (!view || !view->state->webview) return 0;
    CoString url;
    view->state->webview->get_Source(&url.p);
    return copyOut(url.str(), buffer, capacity);
}

void sol_webview_capture(SolWebView *view, const uint16_t *path) {
    if (!view || !path) return;
    State s = view->state;
    auto told = [s](HRESULT hr) {
        if (!s->closed && s->callbacks.captured) s->callbacks.captured(s->callbacks.context, static_cast<int32_t>(hr));
    };
    if (!s->webview) return told(E_NOT_VALID_STATE);
    IStream *stream = nullptr;
    HRESULT hr = SHCreateStreamOnFileEx(reinterpret_cast<const wchar_t *>(path), STGM_CREATE | STGM_WRITE | STGM_SHARE_DENY_WRITE,
                                        FILE_ATTRIBUTE_NORMAL, TRUE, nullptr, &stream);
    if (FAILED(hr) || !stream) return told(FAILED(hr) ? hr : E_FAIL);
    auto done = new Handler<ICoreWebView2CapturePreviewCompletedHandler, HRESULT>([s, stream, told](HRESULT hr) -> HRESULT {
        stream->Commit(STGC_DEFAULT);
        stream->Release();
        told(hr);
        return S_OK;
    });
    hr = s->webview->CapturePreview(COREWEBVIEW2_CAPTURE_PREVIEW_IMAGE_FORMAT_PNG, stream, done);
    done->Release();
    if (FAILED(hr)) {
        stream->Release();
        told(hr);
    }
}

}  // extern "C"
