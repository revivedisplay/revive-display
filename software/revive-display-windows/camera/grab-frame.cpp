// grab-frame.exe: test tool for the virtual camera. Lists the PC's cameras, opens "Revive Display Camera" like any
// app would (Media Foundation source reader, through Windows' Frame Server), reads frames for a few seconds, reports
// the frame rate and saves the last picture as a BMP.
//   grab-frame.exe <out.bmp> [nv12|rgb32] [d3d] [seconds]
// "d3d" gives the reader a GPU device (as the Camera app does), so the camera gets GPU samples.
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mfreadwrite.h>
#include <mferror.h>
#include <d3d11.h>
#include <cstdio>
#include <string>
#include <vector>

template <class T> struct Ptr
{
    T* p = nullptr;
    ~Ptr() { if (p) p->Release(); }
    T** put() { if (p) { p->Release(); p = nullptr; } return &p; }
    T* operator->() const { return p; }
    T* get() const { return p; }
};

static const GUID kNV12 = { 0x3231564e, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 } };
static const GUID kRGB32 = { 0x00000016, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 } };

static bool SaveBmp(const wchar_t* path, const std::vector<BYTE>& bgra, int w, int h)
{
    int rowBytes = (w * 3 + 3) & ~3;
    BITMAPFILEHEADER fh = {};
    BITMAPINFOHEADER ih = {};
    fh.bfType = 0x4D42;
    fh.bfOffBits = sizeof(fh) + sizeof(ih);
    fh.bfSize = fh.bfOffBits + rowBytes * h;
    ih.biSize = sizeof(ih);
    ih.biWidth = w;
    ih.biHeight = h;   // bottom-up
    ih.biPlanes = 1;
    ih.biBitCount = 24;
    FILE* f = _wfopen(path, L"wb");
    if (!f) return false;
    fwrite(&fh, sizeof(fh), 1, f);
    fwrite(&ih, sizeof(ih), 1, f);
    std::vector<BYTE> row(rowBytes);
    for (int y = h - 1; y >= 0; y--)
    {
        for (int x = 0; x < w; x++) memcpy(&row[x * 3], &bgra[((size_t)y * w + x) * 4], 3);
        fwrite(row.data(), 1, rowBytes, f);
    }
    fclose(f);
    return true;
}

static BYTE Clamp(int v) { return (BYTE)(v < 0 ? 0 : v > 255 ? 255 : v); }

int wmain(int argc, wchar_t** argv)
{
    if (argc < 2) { wprintf(L"usage: grab-frame <out.bmp> [nv12|rgb32] [d3d] [seconds]\n"); return 2; }
    GUID want = kNV12;
    bool d3d = false;
    int seconds = 5;
    for (int i = 2; i < argc; i++)
    {
        if (!_wcsicmp(argv[i], L"rgb32")) want = kRGB32;
        else if (!_wcsicmp(argv[i], L"nv12")) want = kNV12;
        else if (!_wcsicmp(argv[i], L"d3d")) d3d = true;
        else seconds = _wtoi(argv[i]);
    }
    CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    MFStartup(MF_VERSION, MFSTARTUP_FULL);

    Ptr<IMFAttributes> q;
    MFCreateAttributes(q.put(), 1);
    q->SetGUID(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE, MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_GUID);
    IMFActivate** devices = nullptr;
    UINT32 count = 0;
    HRESULT hr = MFEnumDeviceSources(q.get(), &devices, &count);
    wprintf(L"cameras: %u (0x%08lX)\n", count, (unsigned long)hr);
    IMFActivate* ours = nullptr;
    for (UINT32 i = 0; i < count; i++)
    {
        wchar_t* name = nullptr;
        UINT32 len = 0;
        devices[i]->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_FRIENDLY_NAME, &name, &len);
        wchar_t* link = nullptr;
        devices[i]->GetAllocatedString(MF_DEVSOURCE_ATTRIBUTE_SOURCE_TYPE_VIDCAP_SYMBOLIC_LINK, &link, &len);
        wprintf(L"  %ls  %ls\n", name ? name : L"?", link ? link : L"");
        if (name && wcsstr(name, L"Revive Display") && !ours) ours = devices[i];
        CoTaskMemFree(name);
        CoTaskMemFree(link);
    }
    if (!ours) { wprintf(L"Revive Display Camera not found\n"); return 1; }

    Ptr<IMFMediaSource> source;
    hr = ours->ActivateObject(IID_IMFMediaSource, (void**)source.put());
    wprintf(L"activate: 0x%08lX\n", (unsigned long)hr);
    if (FAILED(hr)) return 1;

    Ptr<IMFAttributes> ra;
    MFCreateAttributes(ra.put(), 2);
    Ptr<ID3D11Device> device;
    Ptr<IMFDXGIDeviceManager> manager;
    if (d3d)
    {
        UINT token = 0;
        hr = D3D11CreateDevice(nullptr, D3D_DRIVER_TYPE_HARDWARE, nullptr, D3D11_CREATE_DEVICE_VIDEO_SUPPORT | D3D11_CREATE_DEVICE_BGRA_SUPPORT,
                               nullptr, 0, D3D11_SDK_VERSION, device.put(), nullptr, nullptr);
        Ptr<ID3D10Multithread> mt;
        if (SUCCEEDED(hr) && SUCCEEDED(device->QueryInterface(IID_ID3D10Multithread, (void**)mt.put()))) mt->SetMultithreadProtected(TRUE);
        if (SUCCEEDED(hr)) hr = MFCreateDXGIDeviceManager(&token, manager.put());
        if (SUCCEEDED(hr)) hr = manager->ResetDevice(device.get(), token);
        if (SUCCEEDED(hr)) ra->SetUnknown(MF_SOURCE_READER_D3D_MANAGER, manager.get());
        wprintf(L"d3d: 0x%08lX\n", (unsigned long)hr);
    }
    Ptr<IMFSourceReader> reader;
    hr = MFCreateSourceReaderFromMediaSource(source.get(), ra.get(), reader.put());
    wprintf(L"reader: 0x%08lX\n", (unsigned long)hr);
    if (FAILED(hr)) return 1;

    UINT32 w = 0, h = 0;
    for (DWORD i = 0;; i++)
    {
        Ptr<IMFMediaType> t;
        if (FAILED(reader->GetNativeMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM, i, t.put()))) break;
        GUID sub;
        UINT64 size = 0, rate = 0;
        t->GetGUID(MF_MT_SUBTYPE, &sub);
        t->GetUINT64(MF_MT_FRAME_SIZE, &size);
        t->GetUINT64(MF_MT_FRAME_RATE, &rate);
        wprintf(L"  type %lu: %ls %ux%u @ %u/%u\n", i, sub == kNV12 ? L"NV12" : sub == kRGB32 ? L"RGB32" : L"other",
                (UINT32)(size >> 32), (UINT32)size, (UINT32)(rate >> 32), (UINT32)rate);
        if (sub == want && !w)
        {
            hr = reader->SetCurrentMediaType(MF_SOURCE_READER_FIRST_VIDEO_STREAM, nullptr, t.get());
            wprintf(L"  -> selected: 0x%08lX\n", (unsigned long)hr);
            w = (UINT32)(size >> 32);
            h = (UINT32)size;
        }
    }
    if (!w) { wprintf(L"format not offered\n"); return 1; }

    std::vector<BYTE> bgra((size_t)w * h * 4);
    ULONGLONG start = GetTickCount64(), firstAt = 0;
    int frames = 0, gpu = 0;
    LONGLONG firstTs = 0, lastTs = 0;
    while (GetTickCount64() - start < (ULONGLONG)seconds * 1000)
    {
        DWORD stream = 0, flags = 0;
        LONGLONG ts = 0;
        Ptr<IMFSample> sample;
        hr = reader->ReadSample(MF_SOURCE_READER_FIRST_VIDEO_STREAM, 0, &stream, &flags, &ts, sample.put());
        if (FAILED(hr)) { wprintf(L"ReadSample: 0x%08lX\n", (unsigned long)hr); break; }
        if (!sample.get()) continue;
        if (!frames) { firstAt = GetTickCount64(); firstTs = ts; }
        lastTs = ts;
        frames++;
        Ptr<IMFMediaBuffer> b;
        sample->GetBufferByIndex(0, b.put());
        Ptr<IMFDXGIBuffer> dx;
        if (b.get() && SUCCEEDED(b->QueryInterface(IID_IMFDXGIBuffer, (void**)dx.put()))) gpu++;
        Ptr<IMFMediaBuffer> flat;
        if (FAILED(sample->ConvertToContiguousBuffer(flat.put()))) continue;
        BYTE* data = nullptr;
        DWORD len = 0;
        if (FAILED(flat->Lock(&data, nullptr, &len))) continue;
        if (want == kRGB32 && len >= w * h * 4) memcpy(bgra.data(), data, (size_t)w * h * 4);
        else if (want == kNV12 && len >= w * h * 3 / 2)
        {
            const BYTE* uv = data + (size_t)w * h;
            for (UINT32 y = 0; y < h; y++)
                for (UINT32 x = 0; x < w; x++)
                {
                    int Y = data[(size_t)y * w + x] - 16, U = uv[(size_t)(y / 2) * w + (x & ~1u)] - 128, V = uv[(size_t)(y / 2) * w + (x & ~1u) + 1] - 128;
                    BYTE* o = &bgra[((size_t)y * w + x) * 4];
                    o[0] = Clamp((298 * Y + 516 * U + 128) >> 8);
                    o[1] = Clamp((298 * Y - 100 * U - 208 * V + 128) >> 8);
                    o[2] = Clamp((298 * Y + 409 * V + 128) >> 8);
                    o[3] = 255;
                }
        }
        flat->Unlock();
    }
    double secs = frames > 1 ? (GetTickCount64() - firstAt) / 1000.0 : 0;
    wprintf(L"frames: %d (%d on GPU), %.1f fps by clock, %.1f fps by timestamps, first after %llu ms\n", frames, gpu,
            secs > 0 ? (frames - 1) / secs : 0.0, lastTs > firstTs ? (frames - 1) * 1e7 / (double)(lastTs - firstTs) : 0.0,
            firstAt ? firstAt - start : 0ULL);
    // brightness check, so a black picture is obvious in the text output too
    unsigned long long sum = 0;
    for (size_t i = 0; i < bgra.size(); i += 4) sum += bgra[i] + bgra[i + 1] + bgra[i + 2];
    wprintf(L"mean level: %.1f\n", sum / (3.0 * w * h));
    bool saved = frames > 0 && SaveBmp(argv[1], bgra, (int)w, (int)h);
    wprintf(L"saved: %ls\n", saved ? argv[1] : L"no");
    reader.put();
    source->Shutdown();
    ours->ShutdownObject();
    for (UINT32 i = 0; i < count; i++) devices[i]->Release();
    CoTaskMemFree(devices);
    MFShutdown();
    return frames > 0 ? 0 : 1;
}
