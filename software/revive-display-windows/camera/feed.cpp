// The iMac's camera picture. The iMac (revive-camera-feed) sends its FaceTime camera's own JPEG frames back to back
// on TCP port 47820, 1280 x 720 at about 30 fps, no container. We cut the stream into frames, decode the newest
// one with WIC (built into Windows) and keep it for the streams to send.
#include "feed.h"
#include <algorithm>

namespace
{
constexpr USHORT kPort = 47820;
constexpr DWORD kConnectTimeoutMs = 3000;
constexpr ULONGLONG kSilenceMs = 4000;     // no bytes this long = the link is gone: reconnect
constexpr ULONGLONG kRecheckFileMs = 1000; // how often a running connection checks whether the iMac changed
constexpr size_t kMaxBuffer = 8 << 20;     // a frame is ~100-250 KB; this much without a frame = garbage

std::string ReadAddress()
{
    HANDLE f = CreateFileW(CameraAddressFile().c_str(), GENERIC_READ, FILE_SHARE_READ | FILE_SHARE_WRITE | FILE_SHARE_DELETE,
                           nullptr, OPEN_EXISTING, 0, nullptr);
    if (f == INVALID_HANDLE_VALUE) return {};
    char buf[256] = {};
    DWORD n = 0;
    ReadFile(f, buf, sizeof(buf) - 1, &n, nullptr);
    CloseHandle(f);
    std::string s(buf, n);
    if (s.size() >= 3 && (BYTE)s[0] == 0xEF && (BYTE)s[1] == 0xBB && (BYTE)s[2] == 0xBF) s.erase(0, 3);   // UTF-8 BOM
    size_t end = s.find_first_of("\r\n");
    if (end != std::string::npos) s.resize(end);
    while (!s.empty() && (s.back() == ' ' || s.back() == '\t')) s.pop_back();
    while (!s.empty() && (s.front() == ' ' || s.front() == '\t')) s.erase(0, 1);
    return s;
}

// Connects with a timeout: an iMac that went away must not hang the reader for the system's ~20 s.
SOCKET Connect(const std::string& host, HANDLE stopEvent)
{
    addrinfo hints = {};
    hints.ai_family = AF_INET;
    hints.ai_socktype = SOCK_STREAM;
    hints.ai_protocol = IPPROTO_TCP;
    addrinfo* res = nullptr;
    char port[8];
    wsprintfA(port, "%u", kPort);
    if (getaddrinfo(host.c_str(), port, &hints, &res) != 0 || !res) return INVALID_SOCKET;
    SOCKET s = socket(res->ai_family, res->ai_socktype, res->ai_protocol);
    if (s == INVALID_SOCKET) { freeaddrinfo(res); return s; }
    u_long nonBlocking = 1;
    ioctlsocket(s, FIONBIO, &nonBlocking);
    int r = connect(s, res->ai_addr, (int)res->ai_addrlen);
    freeaddrinfo(res);
    if (r != 0 && WSAGetLastError() == WSAEWOULDBLOCK)
    {
        ULONGLONG until = GetTickCount64() + kConnectTimeoutMs;
        r = -1;
        while (GetTickCount64() < until && WaitForSingleObject(stopEvent, 0) != WAIT_OBJECT_0)
        {
            fd_set w, e;
            FD_ZERO(&w); FD_ZERO(&e);
            FD_SET(s, &w); FD_SET(s, &e);
            timeval tv = { 0, 200000 };
            int n = select(0, nullptr, &w, &e, &tv);
            if (n > 0) { r = FD_ISSET(s, &w) ? 0 : -1; break; }
            if (n < 0) break;
        }
    }
    if (r != 0) { closesocket(s); return INVALID_SOCKET; }
    int noDelay = 1;
    setsockopt(s, IPPROTO_TCP, TCP_NODELAY, (const char*)&noDelay, sizeof(noDelay));
    return s;
}

// Finds the first whole JPEG in d[0..n). Walks the marker segments by their lengths (so table bytes can't fool it)
// and the compressed data by JPEG's byte stuffing (FF is always followed by 00, a restart marker or more FF there).
// A new start-of-image before the end means the camera dropped the rest of a frame: that frame is skipped.
// Returns true with [start, end) for a frame; else false with keepFrom = where to keep the bytes from.
bool FindJpeg(const BYTE* d, size_t n, size_t& start, size_t& end, size_t& keepFrom)
{
    size_t i = 0;
    for (;;)
    {
        while (i + 1 < n && !(d[i] == 0xFF && d[i + 1] == 0xD8)) i++;
        if (i + 1 >= n) { keepFrom = n ? n - 1 : 0; return false; }
        start = i;
        size_t j = i + 2;
        bool restart = false;
        for (;;)
        {
            if (j + 1 >= n) { keepFrom = start; return false; }
            if (d[j] != 0xFF) { restart = true; i = start + 2; break; }   // not a marker where one must be: corrupt
            BYTE m = d[j + 1];
            if (m == 0xFF) { j++; continue; }                                    // fill byte
            if (m == 0xD9) { end = j + 2; return true; }                         // end of image
            if (m == 0xD8) { restart = true; i = j; break; }                     // a new image began: drop the partial one
            if (m == 0x01 || (m >= 0xD0 && m <= 0xD7)) { j += 2; continue; }     // markers without a length
            if (j + 3 >= n) { keepFrom = start; return false; }
            size_t len = ((size_t)d[j + 2] << 8) | d[j + 3];
            if (len < 2) { restart = true; i = start + 2; break; }
            j += 2 + len;
            if (m == 0xDA)   // start of scan: compressed data up to the next real marker
            {
                for (;;)
                {
                    if (j + 1 >= n) { keepFrom = start; return false; }
                    if (d[j] != 0xFF) { j++; continue; }
                    BYTE x = d[j + 1];
                    if (x == 0x00 || (x >= 0xD0 && x <= 0xD7)) { j += 2; continue; }
                    if (x == 0xFF) { j++; continue; }
                    break;   // a marker: handled by the outer loop
                }
            }
        }
        if (!restart) break;
    }
    keepFrom = start;
    return false;
}
}

std::wstring CameraAddressFile()
{
    // %ProgramData% is the same for every account, including the LOCAL SERVICE account the Frame Server runs as.
    PWSTR base = nullptr;
    std::wstring path = L"C:\\ProgramData";
    if (SUCCEEDED(SHGetKnownFolderPath(FOLDERID_ProgramData, 0, nullptr, &base)) && base) path = base;
    if (base) CoTaskMemFree(base);
    return path + L"\\Revive Display\\camera.txt";
}

CameraFeed& CameraFeed::Instance()
{
    // never destroyed: a static destructor would run inside DllMain, where joining a thread can deadlock
    static CameraFeed* feed = new CameraFeed();
    return *feed;
}

void CameraFeed::AddUser()
{
    std::lock_guard<std::mutex> g(usersLock_);
    if (users_++ > 0) return;
    // a fresh stop event per reader: an old reader still winding down must not miss its own stop
    HANDLE stop = CreateEventW(nullptr, TRUE, FALSE, nullptr);
    stopEvent_ = stop;
    thread_ = std::thread([this, stop] { Run(stop); CloseHandle(stop); });
}

void CameraFeed::RemoveUser()
{
    std::thread t;
    {
        std::lock_guard<std::mutex> g(usersLock_);
        if (users_ == 0 || --users_ > 0) return;
        SetEvent(stopEvent_);
        t = std::move(thread_);
    }
    if (t.joinable()) t.join();   // every wait in Run() is short and wakes on the stop event
    Publish(nullptr);
}

std::shared_ptr<const std::vector<BYTE>> CameraFeed::Latest()
{
    AcquireSRWLockShared(&frameLock_);
    auto f = latest_;
    ReleaseSRWLockShared(&frameLock_);
    return f;
}

void CameraFeed::Publish(std::shared_ptr<const std::vector<BYTE>> frame)
{
    AcquireSRWLockExclusive(&frameLock_);
    latest_.swap(frame);
    ReleaseSRWLockExclusive(&frameLock_);
}

static bool Stopping(HANDLE stop, DWORD waitMs)
{
    return WaitForSingleObject(stop, waitMs) == WAIT_OBJECT_0;
}

bool CameraFeed::Decode(IWICImagingFactory* wic, const BYTE* jpeg, size_t size)
{
    Ptr<IWICStream> stream;
    Ptr<IWICBitmapDecoder> decoder;
    Ptr<IWICBitmapFrameDecode> frame;
    Ptr<IWICFormatConverter> converter;
    UINT w = 0, h = 0;
    if (FAILED(wic->CreateStream(stream.put())) ||
        FAILED(stream->InitializeFromMemory(const_cast<BYTE*>(jpeg), (DWORD)size)) ||
        FAILED(wic->CreateDecoderFromStream(stream.get(), nullptr, WICDecodeMetadataCacheOnDemand, decoder.put())) ||
        FAILED(decoder->GetFrame(0, frame.put())) || FAILED(frame->GetSize(&w, &h)) || !w || !h ||
        FAILED(wic->CreateFormatConverter(converter.put())) ||
        FAILED(converter->Initialize(frame.get(), GUID_WICPixelFormat32bppBGRA, WICBitmapDitherTypeNone, nullptr, 0,
                                     WICBitmapPaletteTypeCustom)))
        return false;

    IWICBitmapSource* src = converter.get();
    Ptr<IWICBitmapScaler> scaler;
    if (w != kWidth || h != kHeight)   // another camera size: scale so the media type stays true
    {
        if (FAILED(wic->CreateBitmapScaler(scaler.put())) ||
            FAILED(scaler->Initialize(converter.get(), kWidth, kHeight, WICBitmapInterpolationModeLinear)))
            return false;
        src = scaler.get();
    }
    auto out = std::make_shared<std::vector<BYTE>>((size_t)kWidth * kHeight * 4);
    if (FAILED(src->CopyPixels(nullptr, kWidth * 4, (UINT)out->size(), out->data()))) return false;
    Publish(std::move(out));
    return true;
}

void CameraFeed::Run(HANDLE stop)
{
    HRESULT co = CoInitializeEx(nullptr, COINIT_MULTITHREADED);
    WSADATA wsa;
    WSAStartup(MAKEWORD(2, 2), &wsa);
    Ptr<IWICImagingFactory> wic;
    HRESULT hr = CoCreateInstance(CLSID_WICImagingFactory, nullptr, CLSCTX_INPROC_SERVER, IID_IWICImagingFactory, wic.putVoid());
    if (FAILED(hr)) Log("feed: WIC unavailable 0x%08lX", (unsigned long)hr);

    std::string lastLogged = "?";
    std::vector<BYTE> buf;
    std::vector<BYTE> chunk(256 * 1024);
    while (wic && !Stopping(stop, 0))
    {
        std::string host = ReadAddress();
        if (host.empty())
        {
            if (lastLogged != host) Log("feed: no iMac (%ls missing or empty)", CameraAddressFile().c_str());
            lastLogged = host;
            Publish(nullptr);
            if (Stopping(stop, 1000)) break;
            continue;
        }
        SOCKET s = Connect(host, stop);
        if (s == INVALID_SOCKET)
        {
            if (lastLogged != host + "!") Log("feed: can't reach %s:%u", host.c_str(), kPort);
            lastLogged = host + "!";
            Publish(nullptr);
            if (Stopping(stop, 1500)) break;
            continue;
        }
        Log("feed: connected to %s:%u", host.c_str(), kPort);
        lastLogged = host;
        buf.clear();
        ULONGLONG lastData = GetTickCount64(), lastCheck = lastData;
        unsigned frames = 0, bad = 0;
        while (!Stopping(stop, 0))
        {
            ULONGLONG now = GetTickCount64();
            if (now - lastCheck >= kRecheckFileMs)
            {
                lastCheck = now;
                if (ReadAddress() != host) { Log("feed: iMac changed"); break; }
            }
            if (now - lastData > kSilenceMs) { Log("feed: no data from %s for %llu ms", host.c_str(), now - lastData); break; }

            fd_set r;
            FD_ZERO(&r);
            FD_SET(s, &r);
            timeval tv = { 0, 200000 };
            int ready = select(0, &r, nullptr, nullptr, &tv);
            if (ready < 0) break;
            if (ready == 0) continue;
            int got = recv(s, (char*)chunk.data(), (int)chunk.size(), 0);
            if (got == SOCKET_ERROR && WSAGetLastError() == WSAEWOULDBLOCK) continue;
            if (got <= 0) { Log("feed: %s closed the connection", host.c_str()); break; }
            lastData = now;
            buf.insert(buf.end(), chunk.begin(), chunk.begin() + got);

            // take every whole frame out; decode only the newest (if we fell behind, older ones are stale anyway)
            size_t consumed = 0, newestStart = 0, newestEnd = 0;
            for (;;)
            {
                size_t start, end, keep;
                if (FindJpeg(buf.data() + consumed, buf.size() - consumed, start, end, keep))
                {
                    newestStart = consumed + start;
                    newestEnd = consumed + end;
                    consumed += end;
                }
                else { consumed += keep; break; }
            }
            if (newestEnd > newestStart)
            {
                if (Decode(wic.get(), buf.data() + newestStart, newestEnd - newestStart)) frames++;
                else if (bad++ < 3) Log("feed: a frame didn't decode (%u bytes)", (unsigned)(newestEnd - newestStart));
                if (frames == 1) Log("feed: first picture from %s", host.c_str());
            }
            buf.erase(buf.begin(), buf.begin() + consumed);
            if (buf.size() > kMaxBuffer) buf.clear();
        }
        closesocket(s);
        Publish(nullptr);
        Log("feed: disconnected after %u frames", frames);
    }
    WSACleanup();
    wic.reset();
    if (SUCCEEDED(co)) CoUninitialize();
}
