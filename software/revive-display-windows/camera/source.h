// The media source Windows' Frame Server loads for "Revive Display Camera": an activator that makes the source,
// the source, and its one video stream. Structure follows VCamSample (github.com/smourier/VCamSample, MIT),
// rewritten as plain COM so it cross-compiles with mingw (no C++/WinRT, no WIL).
#pragma once
#include "common.h"

struct MediaSource;

struct MediaStream final : IMFMediaStream2_RD, IMFAttributes, IKsControl_RD
{
    MediaStream();
    HRESULT Initialize(IMFMediaSource* source, DWORD id);
    HRESULT Start(IMFMediaType* type);
    HRESULT Stop();
    void Shutdown();
    HRESULT SetAllocator(IUnknown* allocator);
    HRESULT SetD3DManager(IUnknown* manager);
    bool Running() const { return state_ != RD_MF_STREAM_STATE_STOPPED; }

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    RD_IMPLEMENT_REFCOUNT
    // IMFMediaEventGenerator
    STDMETHODIMP GetEvent(DWORD flags, IMFMediaEvent** event) override;
    STDMETHODIMP BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state) override;
    STDMETHODIMP EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event) override;
    STDMETHODIMP QueueEvent(MediaEventType met, REFGUID ext, HRESULT status, const PROPVARIANT* value) override;
    // IMFMediaStream
    STDMETHODIMP GetMediaSource(IMFMediaSource** source) override;
    STDMETHODIMP GetStreamDescriptor(IMFStreamDescriptor** descriptor) override;
    STDMETHODIMP RequestSample(IUnknown* token) override;
    // IMFMediaStream2
    STDMETHODIMP SetStreamState(int value) override;
    STDMETHODIMP GetStreamState(int* value) override;
    // IMFAttributes
    RD_FORWARD_ATTRIBUTES(attrs_)
    // IKsControl: no camera controls (exposure etc.) to offer
    STDMETHODIMP_(LONG) KsProperty(void*, ULONG, void*, ULONG, ULONG*) override;
    STDMETHODIMP_(LONG) KsMethod(void*, ULONG, void*, ULONG, ULONG*) override;
    STDMETHODIMP_(LONG) KsEvent(void*, ULONG, void*, ULONG, ULONG*) override;

private:
    ~MediaStream();
    HRESULT FillSample(IMFSample* sample);

    CRITICAL_SECTION lock_;
    Ptr<IMFAttributes> attrs_;
    Ptr<IMFMediaEventQueue> queue_;
    Ptr<IMFStreamDescriptor> descriptor_;
    Ptr<IMFMediaSource> source_;           // a cycle with the source, broken by Shutdown
    Ptr<IMFVideoSampleAllocatorEx> allocator_;
    Ptr<IUnknown> d3dManager_;
    GUID format_ = GUID_NULL;
    int state_ = RD_MF_STREAM_STATE_STOPPED;
    bool feedUser_ = false;
    bool loggedPath_ = false;
    LONGLONG nextDue_ = 0;
};

struct MediaSource final : IMFMediaSourceEx, IMFAttributes, IMFGetService, IKsControl_RD, IMFSampleAllocatorControl_RD
{
    MediaSource();
    HRESULT Initialize(IMFAttributes* from);

    // IUnknown
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    RD_IMPLEMENT_REFCOUNT
    // IMFMediaEventGenerator
    STDMETHODIMP GetEvent(DWORD flags, IMFMediaEvent** event) override;
    STDMETHODIMP BeginGetEvent(IMFAsyncCallback* callback, IUnknown* state) override;
    STDMETHODIMP EndGetEvent(IMFAsyncResult* result, IMFMediaEvent** event) override;
    STDMETHODIMP QueueEvent(MediaEventType met, REFGUID ext, HRESULT status, const PROPVARIANT* value) override;
    // IMFMediaSource
    STDMETHODIMP GetCharacteristics(DWORD* characteristics) override;
    STDMETHODIMP CreatePresentationDescriptor(IMFPresentationDescriptor** pd) override;
    STDMETHODIMP Start(IMFPresentationDescriptor* pd, const GUID* timeFormat, const PROPVARIANT* startPosition) override;
    STDMETHODIMP Stop() override;
    STDMETHODIMP Pause() override;
    STDMETHODIMP Shutdown() override;
    // IMFMediaSourceEx
    STDMETHODIMP GetSourceAttributes(IMFAttributes** attributes) override;
    STDMETHODIMP GetStreamAttributes(DWORD streamId, IMFAttributes** attributes) override;
    STDMETHODIMP SetD3DManager(IUnknown* manager) override;
    // IMFAttributes
    RD_FORWARD_ATTRIBUTES(attrs_)
    // IMFGetService
    STDMETHODIMP GetService(REFGUID service, REFIID riid, LPVOID* ppv) override;
    // IKsControl
    STDMETHODIMP_(LONG) KsProperty(void*, ULONG, void*, ULONG, ULONG*) override;
    STDMETHODIMP_(LONG) KsMethod(void*, ULONG, void*, ULONG, ULONG*) override;
    STDMETHODIMP_(LONG) KsEvent(void*, ULONG, void*, ULONG, ULONG*) override;
    // IMFSampleAllocatorControl: the frame server hands us its sample allocator (GPU or memory samples)
    STDMETHODIMP SetDefaultAllocator(DWORD streamId, IUnknown* allocator) override;
    STDMETHODIMP GetAllocatorUsage(DWORD streamId, DWORD* inputStreamId, int* usage) override;

private:
    ~MediaSource();

    CRITICAL_SECTION lock_;
    Ptr<IMFAttributes> attrs_;
    Ptr<IMFMediaEventQueue> queue_;
    Ptr<IMFPresentationDescriptor> descriptor_;
    MediaStream* stream_ = nullptr;   // one stream (owned reference)
};

// What the frame server creates through our class factory; it makes the source when asked.
struct Activator final : IMFActivate
{
    Activator();
    HRESULT Initialize();

    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override;
    RD_IMPLEMENT_REFCOUNT
    RD_FORWARD_ATTRIBUTES(attrs_)
    STDMETHODIMP ActivateObject(REFIID riid, void** ppv) override;
    STDMETHODIMP ShutdownObject() override;
    STDMETHODIMP DetachObject() override;

private:
    ~Activator();
    CRITICAL_SECTION lock_;
    Ptr<IMFAttributes> attrs_;
    MediaSource* source_ = nullptr;
};
