// ReviveDisplayCamera.dll: the COM server for "Revive Display Camera" plus what the installer needs to add and
// remove the camera.
//
//   DllRegisterServer / DllUnregisterServer   COM registration in HKLM (regsvr32 works too). HKLM only: the Frame
//                                             Server service must find the class, a per-user registration it can't see.
//   ReviveCameraCreate()  -> HRESULT          adds the camera to Windows (MFCreateVirtualCamera, kept across restarts)
//   ReviveCameraRemove()  -> HRESULT          removes it again
//   InstallCamera / RemoveCamera              the same for rundll32 (register + create, remove + unregister)
// All of them need an administrator.
#include "common.h"
#include "source.h"
#include <cstdarg>
#include <cstdio>
#include <new>

HMODULE g_module = nullptr;
std::atomic<long> g_objects{0};
static std::atomic<long> g_locks{0};

// ---------------- log ----------------

void Log(const char* fmt, ...)
{
    static SRWLOCK lock = SRWLOCK_INIT;
    char line[1024];
    SYSTEMTIME t;
    GetLocalTime(&t);
    int n = snprintf(line, sizeof(line), "%04u-%02u-%02u %02u:%02u:%02u.%03u [%lu] ", t.wYear, t.wMonth, t.wDay, t.wHour,
                     t.wMinute, t.wSecond, t.wMilliseconds, GetCurrentProcessId());
    va_list ap;
    va_start(ap, fmt);
    n += vsnprintf(line + n, sizeof(line) - n - 3, fmt, ap);
    va_end(ap);
    if (n > (int)sizeof(line) - 3) n = (int)sizeof(line) - 3;
    line[n++] = '\r';
    line[n++] = '\n';

    wchar_t path[MAX_PATH + 32];
    DWORD len = GetTempPathW(MAX_PATH, path);
    if (!len || len > MAX_PATH) return;
    lstrcatW(path, L"ReviveDisplayCamera.log");
    AcquireSRWLockExclusive(&lock);
    HANDLE f = CreateFileW(path, FILE_APPEND_DATA, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, OPEN_ALWAYS, 0, nullptr);
    if (f != INVALID_HANDLE_VALUE)
    {
        LARGE_INTEGER size;
        if (GetFileSizeEx(f, &size) && size.QuadPart > 256 * 1024)   // keep it small: start over
        {
            CloseHandle(f);
            f = CreateFileW(path, GENERIC_WRITE, FILE_SHARE_READ | FILE_SHARE_WRITE, nullptr, CREATE_ALWAYS, 0, nullptr);
        }
        if (f != INVALID_HANDLE_VALUE)
        {
            DWORD w;
            WriteFile(f, line, (DWORD)n, &w, nullptr);
            CloseHandle(f);
        }
    }
    ReleaseSRWLockExclusive(&lock);
}

// ---------------- COM plumbing ----------------

BOOL WINAPI DllMain(HINSTANCE module, DWORD reason, LPVOID)
{
    if (reason == DLL_PROCESS_ATTACH)
    {
        g_module = module;
        DisableThreadLibraryCalls(module);
    }
    return TRUE;
}

namespace
{
struct ClassFactory final : IClassFactory
{
    STDMETHODIMP QueryInterface(REFIID riid, void** ppv) override
    {
        if (!ppv) return E_POINTER;
        if (riid == IID_IUnknown || riid == IID_IClassFactory) { *ppv = static_cast<IClassFactory*>(this); AddRef(); return S_OK; }
        *ppv = nullptr;
        return E_NOINTERFACE;
    }
    // one static factory: its references keep the DLL loaded through g_locks
    STDMETHODIMP_(ULONG) AddRef() override { return (ULONG)++g_locks; }
    STDMETHODIMP_(ULONG) Release() override { return (ULONG)--g_locks; }

    STDMETHODIMP CreateInstance(IUnknown* outer, REFIID riid, void** ppv) override
    {
        if (!ppv) return E_POINTER;
        *ppv = nullptr;
        if (outer) return CLASS_E_NOAGGREGATION;
        Activator* a = new (std::nothrow) Activator();
        if (!a) return E_OUTOFMEMORY;
        HRESULT hr = a->Initialize();
        if (SUCCEEDED(hr)) hr = a->QueryInterface(riid, ppv);
        a->Release();
        return hr;
    }
    STDMETHODIMP LockServer(BOOL lock) override
    {
        if (lock) g_locks++; else g_locks--;
        return S_OK;
    }
};
ClassFactory g_factory;

std::wstring ModulePath()
{
    wchar_t path[MAX_PATH * 2];
    DWORD n = GetModuleFileNameW(g_module, path, MAX_PATH * 2);
    return std::wstring(path, n);
}

const wchar_t* kClsidKey = L"Software\\Classes\\CLSID\\" RD_CLSID_STRING;
}

extern "C" HRESULT WINAPI DllGetClassObject(REFCLSID clsid, REFIID riid, void** ppv)
{
    if (!ppv) return E_POINTER;
    *ppv = nullptr;
    if (clsid != CLSID_ReviveDisplayCamera) return CLASS_E_CLASSNOTAVAILABLE;
    return g_factory.QueryInterface(riid, ppv);
}

extern "C" HRESULT WINAPI DllCanUnloadNow()
{
    return (g_objects == 0 && g_locks == 0) ? S_OK : S_FALSE;
}

extern "C" HRESULT WINAPI DllRegisterServer()
{
    std::wstring path = ModulePath();
    HKEY key;
    std::wstring sub = std::wstring(kClsidKey) + L"\\InprocServer32";
    LONG r = RegCreateKeyExW(HKEY_LOCAL_MACHINE, sub.c_str(), 0, nullptr, 0, KEY_WRITE, nullptr, &key, nullptr);
    if (r != ERROR_SUCCESS) return HRESULT_FROM_WIN32(r);
    r = RegSetValueExW(key, nullptr, 0, REG_SZ, (const BYTE*)path.c_str(), (DWORD)((path.size() + 1) * sizeof(wchar_t)));
    // "Both": the frame server calls us from its own MTA threads
    static const wchar_t model[] = L"Both";
    if (r == ERROR_SUCCESS) r = RegSetValueExW(key, L"ThreadingModel", 0, REG_SZ, (const BYTE*)model, sizeof(model));
    RegCloseKey(key);
    if (r == ERROR_SUCCESS && RegOpenKeyExW(HKEY_LOCAL_MACHINE, kClsidKey, 0, KEY_WRITE, &key) == ERROR_SUCCESS)
    {
        static const wchar_t name[] = RD_CAMERA_NAME;
        RegSetValueExW(key, nullptr, 0, REG_SZ, (const BYTE*)name, sizeof(name));
        RegCloseKey(key);
    }
    Log("registered %ls: %ld", path.c_str(), r);
    return HRESULT_FROM_WIN32(r);
}

extern "C" HRESULT WINAPI DllUnregisterServer()
{
    LONG r = RegDeleteTreeW(HKEY_LOCAL_MACHINE, kClsidKey);
    if (r == ERROR_FILE_NOT_FOUND) r = ERROR_SUCCESS;
    Log("unregistered: %ld", r);
    return HRESULT_FROM_WIN32(r);
}

// ---------------- the virtual camera ----------------

namespace
{
PFN_MFCreateVirtualCamera CreateVirtualCameraFunction()
{
    HMODULE sg = LoadLibraryW(L"mfsensorgroup.dll");
    return sg ? (PFN_MFCreateVirtualCamera)(void*)GetProcAddress(sg, "MFCreateVirtualCamera") : nullptr;
}

// The camera is identified by our CLSID (its "source id"); creating it again with the same one gives the same camera,
// which is also how it's found again to remove it.
HRESULT OpenCamera(PFN_MFCreateVirtualCamera create, int access, IMFVirtualCamera_RD** cam)
{
    return create(RD_MFVirtualCameraType_SoftwareCameraSource, RD_MFVirtualCameraLifetime_System, access, RD_CAMERA_NAME,
                  RD_CLSID_STRING, nullptr, 0, cam);
}
}

extern "C" HRESULT WINAPI ReviveCameraCreate()
{
    auto create = CreateVirtualCameraFunction();
    if (!create) { Log("create: MFCreateVirtualCamera missing (needs Windows 11)"); return HRESULT_FROM_WIN32(ERROR_OLD_WIN_VERSION); }
    HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_LITE);
    if (FAILED(hr)) return hr;
    // for every account on the PC (needs an administrator); for this account only if Windows says no
    const int accesses[] = { RD_MFVirtualCameraAccess_AllUsers, RD_MFVirtualCameraAccess_CurrentUser };
    for (int access : accesses)
    {
        Ptr<IMFVirtualCamera_RD> cam;
        hr = OpenCamera(create, access, cam.put());
        if (SUCCEEDED(hr)) hr = cam->Start(nullptr);   // Start makes Windows add the camera device
        Log("create (%s): 0x%08lX", access == RD_MFVirtualCameraAccess_AllUsers ? "all users" : "this user", (unsigned long)hr);
        // no Shutdown(): with the System lifetime the camera stays after we let go (Shutdown would stop it)
        if (SUCCEEDED(hr)) break;
    }
    MFShutdown();
    return hr;
}

extern "C" HRESULT WINAPI ReviveCameraRemove()
{
    auto create = CreateVirtualCameraFunction();
    if (!create) return S_OK;   // no virtual cameras before Windows 11: nothing to remove
    HRESULT hr = MFStartup(MF_VERSION, MFSTARTUP_LITE);
    if (FAILED(hr)) return hr;
    HRESULT result = S_OK;
    const int accesses[] = { RD_MFVirtualCameraAccess_AllUsers, RD_MFVirtualCameraAccess_CurrentUser };
    for (int access : accesses)
    {
        Ptr<IMFVirtualCamera_RD> cam;
        hr = OpenCamera(create, access, cam.put());
        if (SUCCEEDED(hr)) hr = cam->Remove();
        Log("remove (%s): 0x%08lX", access == RD_MFVirtualCameraAccess_AllUsers ? "all users" : "this user", (unsigned long)hr);
        if (access == RD_MFVirtualCameraAccess_AllUsers) result = hr;
    }
    MFShutdown();
    return result;
}

// rundll32 "<path>\ReviveDisplayCamera.dll",InstallCamera   (as administrator)
extern "C" void CALLBACK InstallCamera(HWND, HINSTANCE, LPSTR, int)
{
    if (SUCCEEDED(DllRegisterServer())) ReviveCameraCreate();
}

// rundll32 "<path>\ReviveDisplayCamera.dll",RemoveCamera    (as administrator)
extern "C" void CALLBACK RemoveCamera(HWND, HINSTANCE, LPSTR, int)
{
    ReviveCameraRemove();
    DllUnregisterServer();
}
