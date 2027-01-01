// Shared bits of the Revive Display virtual camera (ReviveDisplayCamera.dll).
#pragma once
#define WIN32_LEAN_AND_MEAN
#define NOMINMAX
#include <winsock2.h>
#include <ws2tcpip.h>
#include <windows.h>
#include <objbase.h>
#include <shlobj.h>
#include <mfapi.h>
#include <mfidl.h>
#include <mferror.h>
#include <wincodec.h>
#include <atomic>
#include <string>
#include <vector>
#include "mf_extra.h"

// The camera's COM class. New for Revive Display (not VCamSample's): the frame server looks the DLL up by it.
// {46C00B92-A16B-40A1-BD7C-18E519ADD937}
static const GUID CLSID_ReviveDisplayCamera =
    { 0x46c00b92, 0xa16b, 0x40a1, { 0xbd, 0x7c, 0x18, 0xe5, 0x19, 0xad, 0xd9, 0x37 } };
#define RD_CLSID_STRING L"{46C00B92-A16B-40A1-BD7C-18E519ADD937}"
#define RD_CAMERA_NAME L"Revive Display Camera"

// The picture we deliver; the iMac's FaceTime camera sends the same size.
constexpr UINT32 kWidth = 1280;
constexpr UINT32 kHeight = 720;
constexpr UINT32 kFps = 30;
constexpr LONGLONG kFrameDuration = 10000000LL / kFps;   // 100 ns units, like every MF time

extern HMODULE g_module;
extern std::atomic<long> g_objects;   // live COM objects: DllCanUnloadNow must say no while any exist

// Log for when something doesn't work: the camera runs inside Windows' Frame Server service (and in every app
// that opens it), where nothing can be seen. %TEMP%\ReviveDisplayCamera.log of the process that loaded us
// (for the Frame Server: C:\Windows\ServiceProfiles\LocalService\AppData\Local\Temp). Kept small.
void Log(const char* fmt, ...);

// Minimal COM smart pointer (no WRL/WIL needed with mingw).
template <class T> class Ptr
{
    T* p = nullptr;
public:
    Ptr() = default;
    Ptr(T* raw) : p(raw) { if (p) p->AddRef(); }
    Ptr(const Ptr& o) : p(o.p) { if (p) p->AddRef(); }
    Ptr(Ptr&& o) noexcept : p(o.p) { o.p = nullptr; }
    ~Ptr() { if (p) p->Release(); }
    Ptr& operator=(const Ptr& o) { if (o.p) o.p->AddRef(); if (p) p->Release(); p = o.p; return *this; }
    Ptr& operator=(Ptr&& o) noexcept { if (this != &o) { if (p) p->Release(); p = o.p; o.p = nullptr; } return *this; }
    T* get() const { return p; }
    T* operator->() const { return p; }
    explicit operator bool() const { return p != nullptr; }
    T** put() { reset(); return &p; }
    void** putVoid() { return reinterpret_cast<void**>(put()); }
    void reset() { if (p) { T* t = p; p = nullptr; t->Release(); } }
    T* detach() { T* t = p; p = nullptr; return t; }
    void attach(T* raw) { reset(); p = raw; }
};

#define RETURN_IF_FAILED(expr) do { HRESULT hr_ = (expr); if (FAILED(hr_)) { Log("%s:%d %s -> 0x%08lX", __FILE__, __LINE__, #expr, (unsigned long)hr_); return hr_; } } while (0)

// Plain IUnknown reference counting for our objects; the derived class supplies QueryInterface.
#define RD_IMPLEMENT_REFCOUNT                                                                         \
    std::atomic<ULONG> refs_{1};                                                                      \
    STDMETHODIMP_(ULONG) AddRef() override { return ++refs_; }                                        \
    STDMETHODIMP_(ULONG) Release() override { ULONG r = --refs_; if (!r) delete this; return r; }

// IMFAttributes passed on to an inner attribute store: the activator, the source and the stream all are attribute
// stores (the frame server reads its settings from them).
#define RD_FORWARD_ATTRIBUTES(inner)                                                                                       \
    STDMETHODIMP GetItem(REFGUID k, PROPVARIANT* v) override { return inner->GetItem(k, v); }                             \
    STDMETHODIMP GetItemType(REFGUID k, MF_ATTRIBUTE_TYPE* t) override { return inner->GetItemType(k, t); }               \
    STDMETHODIMP CompareItem(REFGUID k, REFPROPVARIANT v, WINBOOL* r) override { return inner->CompareItem(k, v, r); }     \
    STDMETHODIMP Compare(IMFAttributes* t, MF_ATTRIBUTES_MATCH_TYPE m, WINBOOL* r) override { return inner->Compare(t, m, r); } \
    STDMETHODIMP GetUINT32(REFGUID k, UINT32* v) override { return inner->GetUINT32(k, v); }                              \
    STDMETHODIMP GetUINT64(REFGUID k, UINT64* v) override { return inner->GetUINT64(k, v); }                              \
    STDMETHODIMP GetDouble(REFGUID k, double* v) override { return inner->GetDouble(k, v); }                              \
    STDMETHODIMP GetGUID(REFGUID k, GUID* v) override { return inner->GetGUID(k, v); }                                    \
    STDMETHODIMP GetStringLength(REFGUID k, UINT32* n) override { return inner->GetStringLength(k, n); }                  \
    STDMETHODIMP GetString(REFGUID k, LPWSTR s, UINT32 c, UINT32* n) override { return inner->GetString(k, s, c, n); }     \
    STDMETHODIMP GetAllocatedString(REFGUID k, LPWSTR* s, UINT32* n) override { return inner->GetAllocatedString(k, s, n); } \
    STDMETHODIMP GetBlobSize(REFGUID k, UINT32* n) override { return inner->GetBlobSize(k, n); }                          \
    STDMETHODIMP GetBlob(REFGUID k, UINT8* b, UINT32 c, UINT32* n) override { return inner->GetBlob(k, b, c, n); }         \
    STDMETHODIMP GetAllocatedBlob(REFGUID k, UINT8** b, UINT32* n) override { return inner->GetAllocatedBlob(k, b, n); }   \
    STDMETHODIMP GetUnknown(REFGUID k, REFIID i, LPVOID* p) override { return inner->GetUnknown(k, i, p); }               \
    STDMETHODIMP SetItem(REFGUID k, REFPROPVARIANT v) override { return inner->SetItem(k, v); }                           \
    STDMETHODIMP DeleteItem(REFGUID k) override { return inner->DeleteItem(k); }                                          \
    STDMETHODIMP DeleteAllItems() override { return inner->DeleteAllItems(); }                                            \
    STDMETHODIMP SetUINT32(REFGUID k, UINT32 v) override { return inner->SetUINT32(k, v); }                               \
    STDMETHODIMP SetUINT64(REFGUID k, UINT64 v) override { return inner->SetUINT64(k, v); }                               \
    STDMETHODIMP SetDouble(REFGUID k, double v) override { return inner->SetDouble(k, v); }                               \
    STDMETHODIMP SetGUID(REFGUID k, REFGUID v) override { return inner->SetGUID(k, v); }                                  \
    STDMETHODIMP SetString(REFGUID k, LPCWSTR v) override { return inner->SetString(k, v); }                              \
    STDMETHODIMP SetBlob(REFGUID k, const UINT8* b, UINT32 n) override { return inner->SetBlob(k, b, n); }                \
    STDMETHODIMP SetUnknown(REFGUID k, IUnknown* u) override { return inner->SetUnknown(k, u); }                          \
    STDMETHODIMP LockStore() override { return inner->LockStore(); }                                                      \
    STDMETHODIMP UnlockStore() override { return inner->UnlockStore(); }                                                  \
    STDMETHODIMP GetCount(UINT32* n) override { return inner->GetCount(n); }                                              \
    STDMETHODIMP GetItemByIndex(UINT32 i, GUID* k, PROPVARIANT* v) override { return inner->GetItemByIndex(i, k, v); }    \
    STDMETHODIMP CopyAllItems(IMFAttributes* d) override { return inner->CopyAllItems(d); }
