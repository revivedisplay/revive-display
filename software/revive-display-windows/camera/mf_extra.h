// Declarations from the Windows 11 SDK (mfidl.h, mfvirtualcamera.h, ksmedia.h) that the mingw-w64 headers don't
// have yet. Values and method orders checked against Microsoft's metadata (github.com/microsoft/windows-rs).
// Only what the camera needs; vtable order matters, names don't.
#pragma once
#include <windows.h>
#include <mfobjects.h>
#include <mfidl.h>

// ---- GUIDs ----
static const GUID RD_MF_VIRTUALCAMERA_PROVIDE_ASSOCIATED_CAMERA_SOURCES =
    { 0xf0273718, 0x4a4d, 0x4ac5, { 0xa1, 0x5d, 0x30, 0x5e, 0xb5, 0xe9, 0x06, 0x67 } };
static const GUID RD_MF_DEVICESTREAM_FRAMESERVER_SHARED =
    { 0x1cb378e9, 0xb279, 0x41d4, { 0xaf, 0x97, 0x34, 0xa2, 0x43, 0xe6, 0x83, 0x20 } };
static const GUID RD_MF_DEVICESTREAM_ATTRIBUTE_FRAMESOURCE_TYPES =
    { 0x17145fd1, 0x1b2b, 0x423c, { 0x80, 0x01, 0x2b, 0x68, 0x33, 0xed, 0x35, 0x88 } };
static const GUID RD_MF_DEVICEMFT_SENSORPROFILE_COLLECTION =
    { 0x36ebdc44, 0xb12c, 0x441b, { 0x89, 0xf4, 0x08, 0xb2, 0xf4, 0x1a, 0x9c, 0xfc } };
static const GUID RD_MF_DEVICESTREAM_STREAM_CATEGORY =
    { 0x2939e7b8, 0xa62e, 0x4579, { 0xb6, 0x74, 0xd4, 0x07, 0x3d, 0xfa, 0xbb, 0xba } };
static const GUID RD_MF_DEVICESTREAM_STREAM_ID =
    { 0x11bd5120, 0xd124, 0x446b, { 0x88, 0xe6, 0x17, 0x06, 0x02, 0x57, 0xff, 0xf9 } };
static const GUID RD_MFT_TRANSFORM_CLSID_Attribute =
    { 0x6821c42b, 0x65a4, 0x4e82, { 0x99, 0xbc, 0x9a, 0x88, 0x20, 0x5e, 0xcd, 0x0c } };
static const GUID RD_KSCAMERAPROFILE_Legacy =
    { 0xb4894d81, 0x62b7, 0x4eec, { 0x87, 0x40, 0x80, 0x65, 0x8c, 0x4a, 0x9d, 0x3e } };
static const GUID RD_PINNAME_VIDEO_CAPTURE =
    { 0xfb6c4281, 0x0353, 0x11d1, { 0x90, 0x5f, 0x00, 0x00, 0xc0, 0xcc, 0x16, 0xba } };
// MFMediaType_Video and the two pixel formats, spelled out so no extra import library is needed
static const GUID RD_MFMediaType_Video =
    { 0x73646976, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 } };
static const GUID RD_MFVideoFormat_RGB32 =
    { 0x00000016, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 } };
static const GUID RD_MFVideoFormat_NV12 =
    { 0x3231564e, 0x0000, 0x0010, { 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71 } };

// ---- enums ----
enum RD_MF_STREAM_STATE { RD_MF_STREAM_STATE_STOPPED = 0, RD_MF_STREAM_STATE_PAUSED = 1, RD_MF_STREAM_STATE_RUNNING = 2 };
enum RD_MFSampleAllocatorUsage { RD_UsesProvidedAllocator = 0, RD_UsesCustomAllocator = 1, RD_DoesNotAllocate = 2 };
enum { RD_MFFrameSourceTypes_Color = 1 };
enum { RD_MFVirtualCameraType_SoftwareCameraSource = 0 };
enum { RD_MFVirtualCameraLifetime_Session = 0, RD_MFVirtualCameraLifetime_System = 1 };
enum { RD_MFVirtualCameraAccess_CurrentUser = 0, RD_MFVirtualCameraAccess_AllUsers = 1 };

// ---- interfaces ----
struct SENSORPROFILEID_RD { GUID Type; UINT32 Index; UINT32 Unused; };

struct IMFMediaStream2_RD : public IMFMediaStream
{
    virtual HRESULT STDMETHODCALLTYPE SetStreamState(int value) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetStreamState(int* value) = 0;
};
static const IID IID_IMFMediaStream2_RD =
    { 0xc5bc37d6, 0x75c7, 0x46a1, { 0xa1, 0x32, 0x81, 0xb5, 0xf7, 0x23, 0xc2, 0x0f } };

struct IMFSampleAllocatorControl_RD : public IUnknown
{
    virtual HRESULT STDMETHODCALLTYPE SetDefaultAllocator(DWORD outputStreamId, IUnknown* allocator) = 0;
    virtual HRESULT STDMETHODCALLTYPE GetAllocatorUsage(DWORD outputStreamId, DWORD* inputStreamId, int* usage) = 0;
};
static const IID IID_IMFSampleAllocatorControl_RD =
    { 0xda62b958, 0x3a38, 0x4a97, { 0xbd, 0x27, 0x14, 0x9c, 0x64, 0x0c, 0x07, 0x71 } };

// IKsControl, declared here with plain pointers so ks.h (which clashes with ksproxy.h) isn't needed
struct IKsControl_RD : public IUnknown
{
    virtual LONG STDMETHODCALLTYPE KsProperty(void* property, ULONG propertyLength, void* data, ULONG dataLength, ULONG* returned) = 0;
    virtual LONG STDMETHODCALLTYPE KsMethod(void* method, ULONG methodLength, void* data, ULONG dataLength, ULONG* returned) = 0;
    virtual LONG STDMETHODCALLTYPE KsEvent(void* event, ULONG eventLength, void* data, ULONG dataLength, ULONG* returned) = 0;
};
static const IID IID_IKsControl_RD =
    { 0x28f54685, 0x06fd, 0x11d2, { 0xb2, 0x7a, 0x00, 0xa0, 0xc9, 0x22, 0x31, 0x96 } };

struct IMFSensorProfile_RD : public IUnknown
{
    virtual HRESULT STDMETHODCALLTYPE GetProfileId(SENSORPROFILEID_RD* id) = 0;
    virtual HRESULT STDMETHODCALLTYPE AddProfileFilter(UINT32 streamId, LPCWSTR filter) = 0;
    virtual HRESULT STDMETHODCALLTYPE IsMediaTypeSupported(UINT32 streamId, IMFMediaType* type, BOOL* supported) = 0;
    virtual HRESULT STDMETHODCALLTYPE AddBlockedControl(LPCWSTR control) = 0;
};

struct IMFSensorProfileCollection_RD : public IUnknown
{
    virtual DWORD STDMETHODCALLTYPE GetProfileCount() = 0;
    virtual HRESULT STDMETHODCALLTYPE GetProfile(DWORD index, IMFSensorProfile_RD** profile) = 0;
    virtual HRESULT STDMETHODCALLTYPE AddProfile(IMFSensorProfile_RD* profile) = 0;
    virtual HRESULT STDMETHODCALLTYPE FindProfile(SENSORPROFILEID_RD* id, IMFSensorProfile_RD** profile) = 0;
    virtual void STDMETHODCALLTYPE RemoveProfileByIndex(DWORD index) = 0;
    virtual void STDMETHODCALLTYPE RemoveProfile(SENSORPROFILEID_RD* id) = 0;
};

struct IMFVirtualCamera_RD : public IMFAttributes
{
    virtual HRESULT STDMETHODCALLTYPE AddDeviceSourceInfo(LPCWSTR deviceSourceInfo) = 0;
    virtual HRESULT STDMETHODCALLTYPE AddProperty(const void* key, ULONG type, const BYTE* data, ULONG size) = 0;
    virtual HRESULT STDMETHODCALLTYPE AddRegistryEntry(LPCWSTR name, LPCWSTR subkey, DWORD type, const BYTE* data, ULONG size) = 0;
    virtual HRESULT STDMETHODCALLTYPE Start(IMFAsyncCallback* callback) = 0;
    virtual HRESULT STDMETHODCALLTYPE Stop() = 0;
    virtual HRESULT STDMETHODCALLTYPE Remove() = 0;
    virtual HRESULT STDMETHODCALLTYPE GetMediaSource(IMFMediaSource** source) = 0;
    virtual HRESULT STDMETHODCALLTYPE SendCameraProperty(REFGUID set, ULONG id, ULONG flags, void* payload, ULONG payloadSize,
                                                         void* data, ULONG dataSize, ULONG* returned) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateSyncEvent(REFGUID set, ULONG id, ULONG flags, HANDLE event, IUnknown** obj) = 0;
    virtual HRESULT STDMETHODCALLTYPE CreateSyncSemaphore(REFGUID set, ULONG id, ULONG flags, HANDLE sem, LONG adjust, IUnknown** obj) = 0;
    virtual HRESULT STDMETHODCALLTYPE Shutdown() = 0;
};

// mfsensorgroup.dll (Windows 10 1809+ for the profiles, Windows 11 for MFCreateVirtualCamera). Loaded at run time so
// the DLL still loads (and DllRegisterServer works) on systems without it.
typedef HRESULT(WINAPI* PFN_MFCreateSensorProfile)(REFGUID type, UINT32 index, LPCWSTR constraints, IMFSensorProfile_RD** profile);
typedef HRESULT(WINAPI* PFN_MFCreateSensorProfileCollection)(IMFSensorProfileCollection_RD** collection);
typedef HRESULT(WINAPI* PFN_MFCreateVirtualCamera)(int type, int lifetime, int access, LPCWSTR friendlyName, LPCWSTR sourceId,
                                                   const GUID* categories, ULONG categoryCount, IMFVirtualCamera_RD** camera);
