// PDFs, videos and audio in the file panel, as the Mac's MediaPreview: Windows' own PDF renderer (Windows.Data.Pdf,
// through C++/WinRT, which needs exceptions, so this is compiled apart from the canvas), and Explorer's thumbnails and
// details for media. Every call here is made on a background thread.

#define NOMINMAX
#include <windows.h>
#include <shobjidl.h>
#include <shlobj.h>
#include <propkey.h>
#include <propvarutil.h>
#include <wincodec.h>
#include <wrl/client.h>
#include <winrt/base.h>
#include <winrt/Windows.Foundation.h>
#include <winrt/Windows.Data.Pdf.h>
#include <winrt/Windows.Storage.Streams.h>
#include <cstring>
#include <vector>
#include "canvas.h"

using Microsoft::WRL::ComPtr;
namespace pdf = winrt::Windows::Data::Pdf;
namespace streams = winrt::Windows::Storage::Streams;

namespace {
    /// This thread in the multithreaded apartment (a background thread), as waiting on WinRT's async calls needs.
    void apartment() {
        static thread_local bool done = false;
        if (!done) {
            CoInitializeEx(nullptr, COINIT_MULTITHREADED);
            done = true;
        }
    }

    uint8_t *copyOut(const uint8_t *bytes, size_t count, int32_t *length) {
        auto *out = static_cast<uint8_t *>(malloc(count ? count : 1));
        if (!out) return nullptr;
        if (count) memcpy(out, bytes, count);
        *length = static_cast<int32_t>(count);
        return out;
    }

    struct PdfHandle {
        pdf::PdfDocument document{nullptr};
    };
}

void sol_free(void *p) { free(p); }

void *sol_pdf_open(const uint8_t *bytes, int32_t length, int32_t *pages) {
    try {
        apartment();
        streams::InMemoryRandomAccessStream stream;
        streams::DataWriter writer(stream);
        writer.WriteBytes(winrt::array_view<const uint8_t>(bytes, bytes + length));
        writer.StoreAsync().get();
        writer.DetachStream();
        stream.Seek(0);
        auto document = pdf::PdfDocument::LoadFromStreamAsync(stream).get();
        if (document.IsPasswordProtected()) return nullptr;
        auto *handle = new PdfHandle{document};
        *pages = static_cast<int32_t>(document.PageCount());
        return handle;
    } catch (...) {
        return nullptr;
    }
}

void sol_pdf_page_size(void *handle, int32_t page, float *width, float *height) {
    *width = 0;
    *height = 0;
    try {
        apartment();
        auto size = static_cast<PdfHandle *>(handle)->document.GetPage(static_cast<uint32_t>(page)).Size();
        *width = size.Width;
        *height = size.Height;
    } catch (...) {}
}

uint8_t *sol_pdf_render(void *handle, int32_t page, uint32_t width, int32_t *length) {
    try {
        apartment();
        auto p = static_cast<PdfHandle *>(handle)->document.GetPage(static_cast<uint32_t>(page));
        pdf::PdfPageRenderOptions options;
        options.DestinationWidth(width);
        streams::InMemoryRandomAccessStream out;
        p.RenderToStreamAsync(out, options).get();
        auto size = static_cast<uint32_t>(out.Size());
        out.Seek(0);
        streams::DataReader reader(out);
        reader.LoadAsync(size).get();
        std::vector<uint8_t> bytes(size);
        reader.ReadBytes(bytes);
        return copyOut(bytes.data(), bytes.size(), length);
    } catch (...) {
        return nullptr;
    }
}

void sol_pdf_close(void *handle) {
    delete static_cast<PdfHandle *>(handle);
}

uint8_t *sol_shell_thumbnail(const uint16_t *path, int32_t size, int32_t *length) {
    apartment();
    ComPtr<IShellItemImageFactory> factory;
    if (FAILED(SHCreateItemFromParsingName(reinterpret_cast<const wchar_t *>(path), nullptr, IID_PPV_ARGS(&factory)))) return nullptr;
    HBITMAP bitmap = nullptr;
    // A thumbnail of what's in it (a video's frame, an album's cover), not the file type's icon.
    if (FAILED(factory->GetImage(SIZE{size, size}, SIIGBF_THUMBNAILONLY | SIIGBF_BIGGERSIZEOK, &bitmap)) || !bitmap) return nullptr;
    uint8_t *png = nullptr;
    ComPtr<IWICImagingFactory> wic;
    ComPtr<IWICBitmap> source;
    ComPtr<IStream> stream;
    ComPtr<IWICBitmapEncoder> encoder;
    ComPtr<IWICBitmapFrameEncode> frame;
    if (SUCCEEDED(CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_PPV_ARGS(&wic))) &&
        SUCCEEDED(wic->CreateBitmapFromHBITMAP(bitmap, nullptr, WICBitmapUsePremultipliedAlpha, &source)) &&
        SUCCEEDED(CreateStreamOnHGlobal(nullptr, TRUE, &stream)) &&
        SUCCEEDED(wic->CreateEncoder(GUID_ContainerFormatPng, nullptr, &encoder)) &&
        SUCCEEDED(encoder->Initialize(stream.Get(), WICBitmapEncoderNoCache)) &&
        SUCCEEDED(encoder->CreateNewFrame(&frame, nullptr)) && SUCCEEDED(frame->Initialize(nullptr)) &&
        SUCCEEDED(frame->WriteSource(source.Get(), nullptr)) && SUCCEEDED(frame->Commit()) && SUCCEEDED(encoder->Commit())) {
        HGLOBAL global = nullptr;
        if (SUCCEEDED(GetHGlobalFromStream(stream.Get(), &global))) {
            auto count = GlobalSize(global);
            if (auto *bytes = static_cast<const uint8_t *>(GlobalLock(global))) {
                png = copyOut(bytes, count, length);
                GlobalUnlock(global);
            }
        }
    }
    DeleteObject(bitmap);
    return png;
}

double sol_media_duration(const uint16_t *path) {
    apartment();
    ComPtr<IPropertyStore> store;
    if (FAILED(SHGetPropertyStoreFromParsingName(reinterpret_cast<const wchar_t *>(path), nullptr, GPS_DEFAULT, IID_PPV_ARGS(&store)))) return 0;
    PROPVARIANT value;
    PropVariantInit(&value);
    double seconds = 0;
    if (SUCCEEDED(store->GetValue(PKEY_Media_Duration, &value)) && value.vt == VT_UI8) seconds = static_cast<double>(value.uhVal.QuadPart) / 10'000'000.0;
    PropVariantClear(&value);
    return seconds;
}
