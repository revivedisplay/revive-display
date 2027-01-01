// The media source behind "Revive Display Camera". Windows' Frame Server service loads it (and each app that opens
// the camera talks to the Frame Server), so everything here runs inside a Windows service: no UI, no user files.
#include "source.h"
#include "feed.h"
#include <algorithm>
#include <new>

namespace
{
struct Locker
{
    CRITICAL_SECTION& cs;
    explicit Locker(CRITICAL_SECTION& c) : cs(c) { EnterCriticalSection(&cs); }
    ~Locker() { LeaveCriticalSection(&cs); }
};

HRESULT MakeVideoType(REFGUID subtype, UINT32 stride, UINT32 bitsPerPixel, IMFMediaType** out)
{
    Ptr<IMFMediaType> t;
    RETURN_IF_FAILED(MFCreateMediaType(t.put()));
    t->SetGUID(MF_MT_MAJOR_TYPE, RD_MFMediaType_Video);
    t->SetGUID(MF_MT_SUBTYPE, subtype);
    t->SetUINT64(MF_MT_FRAME_SIZE, ((UINT64)kWidth << 32) | kHeight);
    t->SetUINT32(MF_MT_DEFAULT_STRIDE, stride);
    t->SetUINT32(MF_MT_INTERLACE_MODE, MFVideoInterlace_Progressive);
    t->SetUINT32(MF_MT_ALL_SAMPLES_INDEPENDENT, TRUE);
    t->SetUINT64(MF_MT_FRAME_RATE, ((UINT64)kFps << 32) | 1);
    t->SetUINT64(MF_MT_PIXEL_ASPECT_RATIO, ((UINT64)1 << 32) | 1);
    t->SetUINT32(MF_MT_AVG_BITRATE, kWidth * kHeight * bitsPerPixel * kFps);
    *out = t.detach();
    return S_OK;
}

// BT.601 limited range, what webcams send and what apps expect from NV12. Each 2 x 2 block shares one U/V pair.
void BgraToNv12(const BYTE* bgra, BYTE* y, LONG yPitch, BYTE* uv, LONG uvPitch)
{
    for (UINT32 row = 0; row < kHeight; row += 2)
    {
        const BYTE* s0 = bgra + (size_t)row * kWidth * 4;
        const BYTE* s1 = s0 + kWidth * 4;
        BYTE* y0 = y + (LONG_PTR)row * yPitch;
        BYTE* y1 = y0 + yPitch;
        BYTE* c = uv + (LONG_PTR)(row / 2) * uvPitch;
        for (UINT32 x = 0; x < kWidth; x += 2)
        {
            int sb = 0, sg = 0, sr = 0;
            const BYTE* px[4] = { s0 + x * 4, s0 + x * 4 + 4, s1 + x * 4, s1 + x * 4 + 4 };
            BYTE* py[4] = { y0 + x, y0 + x + 1, y1 + x, y1 + x + 1 };
            for (int k = 0; k < 4; k++)
            {
                int b = px[k][0], g = px[k][1], r = px[k][2];
                *py[k] = (BYTE)(((66 * r + 129 * g + 25 * b + 128) >> 8) + 16);
                sb += b; sg += g; sr += r;
            }
            sb >>= 2; sg >>= 2; sr >>= 2;
            c[x] = (BYTE)(((-38 * sr - 74 * sg + 112 * sb + 128) >> 8) + 128);
            c[x + 1] = (BYTE)(((112 * sr - 94 * sg - 18 * sb + 128) >> 8) + 128);
        }
    }
}

void FillPicture(const std::vector<BYTE>* bgra, REFGUID format, BYTE* scan0, LONG pitch)
{
    if (format == RD_MFVideoFormat_NV12)
    {
        BYTE* uv = scan0 + (LONG_PTR)pitch * kHeight;   // NV12: the U/V plane follows the Y plane, same pitch
        if (bgra) { BgraToNv12(bgra->data(), scan0, pitch, uv, pitch); return; }
        for (UINT32 r = 0; r < kHeight; r++) memset(scan0 + (LONG_PTR)r * pitch, 16, kWidth);       // black
        for (UINT32 r = 0; r < kHeight / 2; r++) memset(uv + (LONG_PTR)r * pitch, 128, kWidth);
        return;
    }
    for (UINT32 r = 0; r < kHeight; r++)
    {
        BYTE* d = scan0 + (LONG_PTR)r * pitch;
        if (bgra) memcpy(d, bgra->data() + (size_t)r * kWidth * 4, kWidth * 4);
        else memset(d, 0, kWidth * 4);
    }
}

HRESULT QueueStreamEvent(IMFMediaEventQueue* q, MediaEventType met)
{
    return q ? q->QueueEventParamVar(met, GUID_NULL, S_OK, nullptr) : MF_E_SHUTDOWN;
}

const LONG kSetNotFound = (LONG)HRESULT_FROM_WIN32(ERROR_SET_NOT_FOUND);
}

// ================= stream =================

MediaStream::MediaStream()
{
    InitializeCriticalSection(&lock_);
    MFCreateAttributes(attrs_.put(), 8);
    g_objects++;
}

MediaStream::~MediaStream()
{
    if (feedUser_) CameraFeed::Instance().RemoveUser();
    DeleteCriticalSection(&lock_);
    g_objects--;
}

HRESULT MediaStream::Initialize(IMFMediaSource* source, DWORD id)
{
    if (!attrs_) return E_OUTOFMEMORY;
    source_ = source;
    // what the frame server needs to treat this as a colour camera stream that several apps can share
    RETURN_IF_FAILED(attrs_->SetGUID(RD_MF_DEVICESTREAM_STREAM_CATEGORY, RD_PINNAME_VIDEO_CAPTURE));
    RETURN_IF_FAILED(attrs_->SetUINT32(RD_MF_DEVICESTREAM_STREAM_ID, id));
    RETURN_IF_FAILED(attrs_->SetUINT32(RD_MF_DEVICESTREAM_FRAMESERVER_SHARED, 1));
    RETURN_IF_FAILED(attrs_->SetUINT32(RD_MF_DEVICESTREAM_ATTRIBUTE_FRAMESOURCE_TYPES, RD_MFFrameSourceTypes_Color));
    RETURN_IF_FAILED(MFCreateEventQueue(queue_.put()));

    // NV12 first: what most apps (Teams, browsers, Camera) ask for; RGB32 for the rest
    IMFMediaType* types[2] = {};
    RETURN_IF_FAILED(MakeVideoType(RD_MFVideoFormat_NV12, kWidth, 12, &types[0]));
    HRESULT hr = MakeVideoType(RD_MFVideoFormat_RGB32, kWidth * 4, 32, &types[1]);
    if (SUCCEEDED(hr)) hr = MFCreateStreamDescriptor(id, 2, types, descriptor_.put());
    Ptr<IMFMediaTypeHandler> handler;
    if (SUCCEEDED(hr)) hr = descriptor_->GetMediaTypeHandler(handler.put());
    if (SUCCEEDED(hr)) hr = handler->SetCurrentMediaType(types[0]);
    for (auto t : types) if (t) t->Release();
    return hr;
}

HRESULT MediaStream::SetAllocator(IUnknown* allocator)
{
    if (!allocator) return E_POINTER;
    Locker g(lock_);
    allocator_.reset();
    RETURN_IF_FAILED(allocator->QueryInterface(__uuidof(IMFVideoSampleAllocatorEx), allocator_.putVoid()));
    if (d3dManager_) allocator_->SetDirectXManager(d3dManager_.get());
    return S_OK;
}

HRESULT MediaStream::SetD3DManager(IUnknown* manager)
{
    // With a D3D manager the allocator hands out GPU samples (textures); we still write the picture through
    // IMF2DBuffer, and Media Foundation uploads it. Without one, samples are plain memory.
    Locker g(lock_);
    d3dManager_ = manager;
    if (allocator_) RETURN_IF_FAILED(allocator_->SetDirectXManager(manager));
    return S_OK;
}

HRESULT MediaStream::Start(IMFMediaType* type)
{
    Locker g(lock_);
    if (!queue_ || !allocator_) return MF_E_SHUTDOWN;
    Ptr<IMFMediaType> current(type);
    if (!current)
    {
        Ptr<IMFMediaTypeHandler> handler;
        RETURN_IF_FAILED(descriptor_->GetMediaTypeHandler(handler.put()));
        RETURN_IF_FAILED(handler->GetCurrentMediaType(current.put()));
    }
    RETURN_IF_FAILED(current->GetGUID(MF_MT_SUBTYPE, &format_));
    RETURN_IF_FAILED(allocator_->InitializeSampleAllocator(10, current.get()));
    if (!feedUser_) { CameraFeed::Instance().AddUser(); feedUser_ = true; }
    loggedPath_ = false;
    nextDue_ = 0;
    state_ = RD_MF_STREAM_STATE_RUNNING;
    Log("stream: started, %s, %s samples", format_ == RD_MFVideoFormat_NV12 ? "NV12" : "RGB32", d3dManager_ ? "GPU" : "memory");
    return QueueStreamEvent(queue_.get(), MEStreamStarted);
}

HRESULT MediaStream::Stop()
{
    bool release = false;
    HRESULT hr;
    {
        Locker g(lock_);
        if (!queue_ || !allocator_) return MF_E_SHUTDOWN;
        allocator_->UninitializeSampleAllocator();
        state_ = RD_MF_STREAM_STATE_STOPPED;
        release = feedUser_;
        feedUser_ = false;
        hr = QueueStreamEvent(queue_.get(), MEStreamStopped);
    }
    if (release) CameraFeed::Instance().RemoveUser();   // outside our lock: it waits for the reader thread
    Log("stream: stopped");
    return hr;
}

void MediaStream::Shutdown()
{
    bool release = false;
    {
        Locker g(lock_);
        if (queue_) queue_->Shutdown();
        queue_.reset();
        descriptor_.reset();
        source_.reset();
        allocator_.reset();
        d3dManager_.reset();
        if (attrs_) attrs_->DeleteAllItems();
        state_ = RD_MF_STREAM_STATE_STOPPED;
        release = feedUser_;
        feedUser_ = false;
    }
    if (release) CameraFeed::Instance().RemoveUser();
}

STDMETHODIMP MediaStream::QueryInterface(REFIID riid, void** ppv)
{
    if (!ppv) return E_POINTER;
    if (riid == IID_IUnknown || riid == __uuidof(IMFMediaEventGenerator) || riid == __uuidof(IMFMediaStream) || riid == IID_IMFMediaStream2_RD)
        *ppv = static_cast<IMFMediaStream2_RD*>(this);
    else if (riid == __uuidof(IMFAttributes)) *ppv = static_cast<IMFAttributes*>(this);
    else if (riid == IID_IKsControl_RD) *ppv = static_cast<IKsControl_RD*>(this);
    else { *ppv = nullptr; return E_NOINTERFACE; }
    AddRef();
    return S_OK;
}

STDMETHODIMP MediaStream::GetEvent(DWORD flags, IMFMediaEvent** event)
{
    // not under our lock: a blocking GetEvent would hold it
    Ptr<IMFMediaEventQueue> q;
    { Locker g(lock_); q = queue_; }
    return q ? q->GetEvent(flags, event) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaStream::BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state)
{
    Locker g(lock_);
    return queue_ ? queue_->BeginGetEvent(callback, state) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaStream::EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event)
{
    Locker g(lock_);
    return queue_ ? queue_->EndGetEvent(result, event) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaStream::QueueEvent(MediaEventType met, REFGUID ext, HRESULT status, const PROPVARIANT* value)
{
    Locker g(lock_);
    return queue_ ? queue_->QueueEventParamVar(met, ext, status, value) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaStream::GetMediaSource(IMFMediaSource** source)
{
    if (!source) return E_POINTER;
    Locker g(lock_);
    *source = nullptr;
    if (!source_) return MF_E_SHUTDOWN;
    *source = source_.get();
    (*source)->AddRef();
    return S_OK;
}

STDMETHODIMP MediaStream::GetStreamDescriptor(IMFStreamDescriptor** descriptor)
{
    if (!descriptor) return E_POINTER;
    Locker g(lock_);
    *descriptor = nullptr;
    if (!descriptor_) return MF_E_SHUTDOWN;
    *descriptor = descriptor_.get();
    (*descriptor)->AddRef();
    return S_OK;
}

HRESULT MediaStream::FillSample(IMFSample* sample)
{
    Ptr<IMFMediaBuffer> buffer;
    RETURN_IF_FAILED(sample->GetBufferByIndex(0, buffer.put()));
    auto picture = CameraFeed::Instance().Latest();   // null = black

    // IMF2DBuffer gives the real pitch (GPU textures are padded); plain memory buffers fall back to Lock
    Ptr<IMF2DBuffer2> b2;
    if (SUCCEEDED(buffer->QueryInterface(__uuidof(IMF2DBuffer2), b2.putVoid())))
    {
        BYTE *scan0 = nullptr, *start = nullptr;
        LONG pitch = 0;
        DWORD length = 0;
        HRESULT hr = b2->Lock2DSize(MF2DBuffer_LockFlags_Write, &scan0, &pitch, &start, &length);
        if (SUCCEEDED(hr))
        {
            FillPicture(picture.get(), format_, scan0, pitch);
            b2->Unlock2D();
            return S_OK;
        }
        if (!loggedPath_) Log("stream: Lock2DSize failed 0x%08lX", (unsigned long)hr);
    }
    Ptr<IMF2DBuffer> b1;
    if (SUCCEEDED(buffer->QueryInterface(__uuidof(IMF2DBuffer), b1.putVoid())))
    {
        BYTE* scan0 = nullptr;
        LONG pitch = 0;
        if (SUCCEEDED(b1->Lock2D(&scan0, &pitch)))
        {
            FillPicture(picture.get(), format_, scan0, pitch);
            b1->Unlock2D();
            return S_OK;
        }
    }
    BYTE* data = nullptr;
    DWORD max = 0;
    RETURN_IF_FAILED(buffer->Lock(&data, &max, nullptr));
    LONG pitch = format_ == RD_MFVideoFormat_NV12 ? (LONG)kWidth : (LONG)kWidth * 4;
    DWORD need = format_ == RD_MFVideoFormat_NV12 ? kWidth * kHeight * 3 / 2 : kWidth * kHeight * 4;
    if (max >= need) FillPicture(picture.get(), format_, data, pitch);
    buffer->Unlock();
    buffer->SetCurrentLength(need);
    return max >= need ? S_OK : E_UNEXPECTED;
}

STDMETHODIMP MediaStream::RequestSample(IUnknown* token)
{
    // Deliver at the camera's 30 fps, however fast the frame server asks: the picture is the newest one the
    // iMac sent. The wait happens before taking the lock so Stop never waits on it.
    LONGLONG now = MFGetSystemTime();
    if (nextDue_ > now)
    {
        DWORD ms = (DWORD)std::min<LONGLONG>((nextDue_ - now) / 10000, 40);
        if (ms) Sleep(ms);
        now = MFGetSystemTime();
    }
    // keep a steady 30 fps cadence; if the caller paused (slow to ask), restart the cadence from now
    nextDue_ = (nextDue_ == 0 || now - nextDue_ > kFrameDuration) ? now + kFrameDuration : nextDue_ + kFrameDuration;

    Locker g(lock_);
    if (!queue_ || !allocator_) return MF_E_SHUTDOWN;
    if (state_ != RD_MF_STREAM_STATE_RUNNING) return MF_E_INVALIDREQUEST;
    Ptr<IMFSample> sample;
    RETURN_IF_FAILED(allocator_->AllocateSample(sample.put()));
    RETURN_IF_FAILED(sample->SetSampleTime(now));
    RETURN_IF_FAILED(sample->SetSampleDuration(kFrameDuration));
    HRESULT hr = FillSample(sample.get());
    if (!loggedPath_)
    {
        Ptr<IMFMediaBuffer> b;
        Ptr<IUnknown> dxgi;
        sample->GetBufferByIndex(0, b.put());
        bool gpu = b && SUCCEEDED(b->QueryInterface(__uuidof(IMFDXGIBuffer), dxgi.putVoid()));
        Log("stream: first sample, %s buffer, fill 0x%08lX", gpu ? "GPU" : "memory", (unsigned long)hr);
        loggedPath_ = true;
    }
    RETURN_IF_FAILED(hr);
    if (token) RETURN_IF_FAILED(sample->SetUnknown(MFSampleExtension_Token, token));
    return queue_->QueueEventParamUnk(MEMediaSample, GUID_NULL, S_OK, sample.get());
}

STDMETHODIMP MediaStream::SetStreamState(int value)
{
    if (value == state_) return S_OK;
    switch (value)
    {
    case RD_MF_STREAM_STATE_PAUSED:
        if (state_ != RD_MF_STREAM_STATE_RUNNING) return MF_E_INVALID_STATE_TRANSITION;
        state_ = value;
        return S_OK;
    case RD_MF_STREAM_STATE_RUNNING: return Start(nullptr);
    case RD_MF_STREAM_STATE_STOPPED: return Stop();
    default: return MF_E_INVALID_STATE_TRANSITION;
    }
}

STDMETHODIMP MediaStream::GetStreamState(int* value)
{
    if (!value) return E_POINTER;
    *value = state_;
    return S_OK;
}

STDMETHODIMP_(LONG) MediaStream::KsProperty(void*, ULONG, void*, ULONG, ULONG*) { return kSetNotFound; }
STDMETHODIMP_(LONG) MediaStream::KsMethod(void*, ULONG, void*, ULONG, ULONG*) { return kSetNotFound; }
STDMETHODIMP_(LONG) MediaStream::KsEvent(void*, ULONG, void*, ULONG, ULONG*) { return kSetNotFound; }

// ================= source =================

MediaSource::MediaSource()
{
    InitializeCriticalSection(&lock_);
    MFCreateAttributes(attrs_.put(), 8);
    g_objects++;
}

MediaSource::~MediaSource()
{
    if (stream_) stream_->Release();
    DeleteCriticalSection(&lock_);
    g_objects--;
}

HRESULT MediaSource::Initialize(IMFAttributes* from)
{
    if (!attrs_) return E_OUTOFMEMORY;
    if (from) RETURN_IF_FAILED(from->CopyAllItems(attrs_.get()));

    // camera profiles: apps that pick a profile (the Camera app, Teams) find the "legacy" one, up to 30 fps
    if (HMODULE sg = LoadLibraryW(L"mfsensorgroup.dll"))
    {
        auto createProfile = (PFN_MFCreateSensorProfile)(void*)GetProcAddress(sg, "MFCreateSensorProfile");
        auto createCollection = (PFN_MFCreateSensorProfileCollection)(void*)GetProcAddress(sg, "MFCreateSensorProfileCollection");
        Ptr<IMFSensorProfileCollection_RD> collection;
        Ptr<IMFSensorProfile_RD> profile;
        if (createProfile && createCollection && SUCCEEDED(createCollection(collection.put())) &&
            SUCCEEDED(createProfile(RD_KSCAMERAPROFILE_Legacy, 0, nullptr, profile.put())) &&
            SUCCEEDED(profile->AddProfileFilter(0, L"((RES==;FRT<=30,1;SUT==))")) &&
            SUCCEEDED(collection->AddProfile(profile.get())))
            attrs_->SetUnknown(RD_MF_DEVICEMFT_SENSORPROFILE_COLLECTION, collection.get());
        // the module stays loaded: the collection's code lives in it
    }

    stream_ = new (std::nothrow) MediaStream();
    if (!stream_) return E_OUTOFMEMORY;
    RETURN_IF_FAILED(stream_->Initialize(this, 0));
    Ptr<IMFStreamDescriptor> sd;
    RETURN_IF_FAILED(stream_->GetStreamDescriptor(sd.put()));
    IMFStreamDescriptor* list[1] = { sd.get() };
    RETURN_IF_FAILED(MFCreatePresentationDescriptor(1, list, descriptor_.put()));
    RETURN_IF_FAILED(MFCreateEventQueue(queue_.put()));
    return S_OK;
}

STDMETHODIMP MediaSource::QueryInterface(REFIID riid, void** ppv)
{
    if (!ppv) return E_POINTER;
    if (riid == IID_IUnknown || riid == __uuidof(IMFMediaEventGenerator) || riid == __uuidof(IMFMediaSource) || riid == __uuidof(IMFMediaSourceEx))
        *ppv = static_cast<IMFMediaSourceEx*>(this);
    else if (riid == __uuidof(IMFAttributes)) *ppv = static_cast<IMFAttributes*>(this);
    else if (riid == __uuidof(IMFGetService)) *ppv = static_cast<IMFGetService*>(this);
    else if (riid == IID_IKsControl_RD) *ppv = static_cast<IKsControl_RD*>(this);
    else if (riid == IID_IMFSampleAllocatorControl_RD) *ppv = static_cast<IMFSampleAllocatorControl_RD*>(this);
    else { *ppv = nullptr; return E_NOINTERFACE; }
    AddRef();
    return S_OK;
}

STDMETHODIMP MediaSource::GetEvent(DWORD flags, IMFMediaEvent** event)
{
    Ptr<IMFMediaEventQueue> q;
    { Locker g(lock_); q = queue_; }
    return q ? q->GetEvent(flags, event) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaSource::BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state)
{
    Locker g(lock_);
    return queue_ ? queue_->BeginGetEvent(callback, state) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaSource::EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event)
{
    Locker g(lock_);
    return queue_ ? queue_->EndGetEvent(result, event) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaSource::QueueEvent(MediaEventType met, REFGUID ext, HRESULT status, const PROPVARIANT* value)
{
    Locker g(lock_);
    return queue_ ? queue_->QueueEventParamVar(met, ext, status, value) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaSource::GetCharacteristics(DWORD* characteristics)
{
    if (!characteristics) return E_POINTER;
    *characteristics = MFMEDIASOURCE_IS_LIVE;
    return S_OK;
}

STDMETHODIMP MediaSource::CreatePresentationDescriptor(IMFPresentationDescriptor** pd)
{
    if (!pd) return E_POINTER;
    Locker g(lock_);
    *pd = nullptr;
    return descriptor_ ? descriptor_->Clone(pd) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaSource::Start(IMFPresentationDescriptor* pd, const GUID* timeFormat, const PROPVARIANT* startPosition)
{
    if (!pd || !startPosition) return E_POINTER;
    if (timeFormat && *timeFormat != GUID_NULL) return MF_E_UNSUPPORTED_TIME_FORMAT;
    Locker g(lock_);
    if (!queue_ || !descriptor_ || !stream_) return MF_E_SHUTDOWN;

    DWORD count = 0;
    RETURN_IF_FAILED(pd->GetStreamDescriptorCount(&count));
    if (count != 1) return E_INVALIDARG;
    BOOL selected = FALSE;
    Ptr<IMFStreamDescriptor> sd;
    RETURN_IF_FAILED(pd->GetStreamDescriptorByIndex(0, &selected, sd.put()));

    // the only work: start or stop our one stream to match what the caller selected
    if (selected && !stream_->Running())
    {
        RETURN_IF_FAILED(descriptor_->SelectStream(0));
        RETURN_IF_FAILED(queue_->QueueEventParamUnk(MENewStream, GUID_NULL, S_OK, static_cast<IMFMediaStream2_RD*>(stream_)));
        Ptr<IMFMediaTypeHandler> handler;
        Ptr<IMFMediaType> type;
        RETURN_IF_FAILED(sd->GetMediaTypeHandler(handler.put()));
        RETURN_IF_FAILED(handler->GetCurrentMediaType(type.put()));
        RETURN_IF_FAILED(stream_->Start(type.get()));
    }
    else if (!selected && stream_->Running())
    {
        RETURN_IF_FAILED(descriptor_->DeselectStream(0));
        RETURN_IF_FAILED(stream_->Stop());
    }

    PROPVARIANT time;
    PropVariantInit(&time);
    time.vt = VT_I8;
    time.hVal.QuadPart = MFGetSystemTime();
    return queue_->QueueEventParamVar(MESourceStarted, GUID_NULL, S_OK, &time);
}

STDMETHODIMP MediaSource::Stop()
{
    Locker g(lock_);
    if (!queue_ || !descriptor_ || !stream_) return MF_E_SHUTDOWN;
    if (stream_->Running()) RETURN_IF_FAILED(stream_->Stop());
    descriptor_->DeselectStream(0);
    PROPVARIANT time;
    PropVariantInit(&time);
    time.vt = VT_I8;
    time.hVal.QuadPart = MFGetSystemTime();
    return queue_->QueueEventParamVar(MESourceStopped, GUID_NULL, S_OK, &time);
}

STDMETHODIMP MediaSource::Pause()
{
    return MF_E_INVALID_STATE_TRANSITION;   // a live camera can't pause
}

STDMETHODIMP MediaSource::Shutdown()
{
    Locker g(lock_);
    if (!queue_) return MF_E_SHUTDOWN;
    queue_->Shutdown();
    queue_.reset();
    if (stream_) stream_->Shutdown();   // also breaks the stream -> source reference cycle
    descriptor_.reset();
    if (attrs_) attrs_->DeleteAllItems();
    return S_OK;
}

STDMETHODIMP MediaSource::GetSourceAttributes(IMFAttributes** attributes)
{
    if (!attributes) return E_POINTER;
    *attributes = static_cast<IMFAttributes*>(this);
    AddRef();
    return S_OK;
}

STDMETHODIMP MediaSource::GetStreamAttributes(DWORD streamId, IMFAttributes** attributes)
{
    if (!attributes) return E_POINTER;
    *attributes = nullptr;
    Locker g(lock_);
    if (streamId != 0 || !stream_) return E_INVALIDARG;
    *attributes = static_cast<IMFAttributes*>(stream_);
    (*attributes)->AddRef();
    return S_OK;
}

STDMETHODIMP MediaSource::SetD3DManager(IUnknown* manager)
{
    Locker g(lock_);
    Log("source: D3D manager %s", manager ? "given" : "removed");
    return stream_ ? stream_->SetD3DManager(manager) : MF_E_SHUTDOWN;
}

STDMETHODIMP MediaSource::GetService(REFGUID, REFIID, LPVOID* ppv)
{
    if (ppv) *ppv = nullptr;
    return MF_E_UNSUPPORTED_SERVICE;
}

STDMETHODIMP_(LONG) MediaSource::KsProperty(void*, ULONG, void*, ULONG, ULONG*) { return kSetNotFound; }
STDMETHODIMP_(LONG) MediaSource::KsMethod(void*, ULONG, void*, ULONG, ULONG*) { return kSetNotFound; }
STDMETHODIMP_(LONG) MediaSource::KsEvent(void*, ULONG, void*, ULONG, ULONG*) { return kSetNotFound; }

STDMETHODIMP MediaSource::SetDefaultAllocator(DWORD streamId, IUnknown* allocator)
{
    Locker g(lock_);
    if (streamId != 0 || !stream_) return E_INVALIDARG;
    return stream_->SetAllocator(allocator);
}

STDMETHODIMP MediaSource::GetAllocatorUsage(DWORD streamId, DWORD* inputStreamId, int* usage)
{
    if (!inputStreamId || !usage) return E_POINTER;
    if (streamId != 0) return E_INVALIDARG;
    *inputStreamId = streamId;
    *usage = RD_UsesProvidedAllocator;
    return S_OK;
}

// ================= activator =================

Activator::Activator()
{
    InitializeCriticalSection(&lock_);
    MFCreateAttributes(attrs_.put(), 4);
    g_objects++;
}

Activator::~Activator()
{
    if (source_) source_->Release();
    DeleteCriticalSection(&lock_);
    g_objects--;
}

HRESULT Activator::Initialize()
{
    if (!attrs_) return E_OUTOFMEMORY;
    // tells the frame server this virtual camera is a whole camera of its own (not an add-on to a real one)
    RETURN_IF_FAILED(attrs_->SetUINT32(RD_MF_VIRTUALCAMERA_PROVIDE_ASSOCIATED_CAMERA_SOURCES, 1));
    RETURN_IF_FAILED(attrs_->SetGUID(RD_MFT_TRANSFORM_CLSID_Attribute, CLSID_ReviveDisplayCamera));
    return S_OK;
}

STDMETHODIMP Activator::QueryInterface(REFIID riid, void** ppv)
{
    if (!ppv) return E_POINTER;
    if (riid == IID_IUnknown || riid == __uuidof(IMFAttributes) || riid == __uuidof(IMFActivate))
    {
        *ppv = static_cast<IMFActivate*>(this);
        AddRef();
        return S_OK;
    }
    *ppv = nullptr;
    return E_NOINTERFACE;
}

STDMETHODIMP Activator::ActivateObject(REFIID riid, void** ppv)
{
    if (!ppv) return E_POINTER;
    *ppv = nullptr;
    Locker g(lock_);
    if (!source_)
    {
        source_ = new (std::nothrow) MediaSource();
        if (!source_) return E_OUTOFMEMORY;
        HRESULT hr = source_->Initialize(attrs_.get());
        if (FAILED(hr)) { source_->Release(); source_ = nullptr; Log("activator: source failed 0x%08lX", (unsigned long)hr); return hr; }
    }
    return source_->QueryInterface(riid, ppv);
}

STDMETHODIMP Activator::ShutdownObject()
{
    return S_OK;   // the frame server shuts the source down itself (a second Shutdown would only fail)
}

STDMETHODIMP Activator::DetachObject()
{
    Locker g(lock_);
    if (source_) { source_->Release(); source_ = nullptr; }
    return S_OK;
}
