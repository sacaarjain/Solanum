// WebView2 for the Web Pages extension (see webview.h). Built from the WebView2 SDK's headers and its static loader,
// which build.ps1 fetches; the runtime itself is Edge's, already on Windows 10 and 11.

#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <windows.h>
#include <objbase.h>
#include <shlwapi.h>
#include <wincrypt.h>

#include <functional>
#include <memory>
#include <string>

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
    bool closed = false;
    bool shown = false;
    /// The disk cache is being cleared before the first page: a page asked for waits in `pendingURL`.
    bool clearing = false;
    std::wstring profile;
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

static void attach(const State &s, ICoreWebView2Controller *controller) {
    s->controller.reset(controller);
    controller->AddRef();
    controller->get_CoreWebView2(s->webview.out());
    if (!s->webview) return;
    controller->put_Bounds(s->bounds);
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
            if (s && s->callbacks.focused) s->callbacks.focused(s->callbacks.context);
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

SolWebView *sol_webview_create(void *parent, const uint16_t *userData, const uint16_t *profile, SolWebViewCallbacks callbacks, int32_t *result) {
    auto view = new SolWebView{std::make_shared<SolWebViewState>()};
    State s = view->state;
    s->callbacks = callbacks;
    s->parent = static_cast<HWND>(parent);
    if (profile) s->profile = reinterpret_cast<const wchar_t *>(profile);
    // The window's own drawing stays out from under the page.
    LONG_PTR style = GetWindowLongPtrW(s->parent, GWL_STYLE);
    if (!(style & WS_CLIPCHILDREN)) SetWindowLongPtrW(s->parent, GWL_STYLE, style | WS_CLIPCHILDREN);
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
                SUCCEEDED(options->put_ProfileName(s->profile.c_str()))) {
                made = environment10->CreateCoreWebView2ControllerWithOptions(s->parent, options.p, controllerMade);
            }
            if (FAILED(made)) made = environment->CreateCoreWebView2Controller(s->parent, controllerMade);
            controllerMade->Release();
            if (FAILED(made)) fail(made);
            return S_OK;
        });
    HRESULT hr = CreateCoreWebView2EnvironmentWithOptions(nullptr, reinterpret_cast<const wchar_t *>(userData), nullptr, environmentMade);
    environmentMade->Release();
    if (result) *result = static_cast<int32_t>(hr);
    if (FAILED(hr)) {
        s->closed = true;
        delete view;
        return nullptr;
    }
    return view;
}

void sol_webview_destroy(SolWebView *view) {
    if (!view) return;
    State s = view->state;
    s->closed = true;
    if (s->controller) s->controller->Close();
    s->webview.reset();
    s->controller.reset();
    s->environment.reset();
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
    s->bounds = r;
    if (s->controller) s->controller->put_Bounds(r);
}

void sol_webview_show(SolWebView *view, int32_t shown) {
    if (!view) return;
    State s = view->state;
    if (s->shown == (shown != 0)) return;
    s->shown = shown != 0;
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
    if (view && view->state->controller) view->state->controller->MoveFocus(COREWEBVIEW2_MOVE_FOCUS_REASON_PROGRAMMATIC);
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
