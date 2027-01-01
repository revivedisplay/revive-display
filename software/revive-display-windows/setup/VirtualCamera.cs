// The iMac's FaceTime camera as a webcam on the PC (Windows 11): "Revive Display Camera", a Media Foundation virtual
// camera. Its media source is ReviveDisplayCamera.dll (camera/ in this repo), which Windows' Frame Server service
// loads; it reads the iMac's camera (MJPEG, TCP 47820) at the address the app writes to
// C:\ProgramData\Revive Display\camera.txt (one line; missing or empty = no iMac: the camera shows black).
// Installed and removed by the installer (administrator). Windows 10 has no virtual cameras: Install says so.
// Kept to C# 5 so PowerShell's Add-Type can compile it for tests on a PC.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Principal;
using Microsoft.Win32;

namespace ReviveDisplay
{
    public static class VirtualCamera
    {
        public const string Name = "Revive Display Camera";
        public const string Clsid = "{46C00B92-A16B-40A1-BD7C-18E519ADD937}";
        const string ClsidKey = @"SOFTWARE\Classes\CLSID\" + Clsid + @"\InprocServer32";

        /// Where the app tells the camera which iMac to read from (the camera runs in a Windows service).
        public static string AddressFile
        {
            get { return Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Revive Display", "camera.txt"); }
        }

        /// dllPath: ReviveDisplayCamera.dll in a folder every account can read (Program Files is fine; not a user
        /// folder: the Frame Server runs as LOCAL SERVICE). Returns null when done, else why not.
        public static string Install(string dllPath, Action<string> log)
        {
            if (!File.Exists(dllPath)) return "camera file missing: " + dllPath;
            if (Environment.OSVersion.Version.Build < 22000) return "virtual cameras need Windows 11";

            // the app (running as the user, not administrator) must be able to write camera.txt
            string dir = Path.GetDirectoryName(AddressFile);
            Directory.CreateDirectory(dir);
            DirectoryInfo di = new DirectoryInfo(dir);
            DirectorySecurity acl = di.GetAccessControl();
            acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.BuiltinUsersSid, null),
                FileSystemRights.Modify, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            di.SetAccessControl(acl);

            int hr = Call(dllPath, "DllRegisterServer");
            log("camera COM server registered: 0x" + hr.ToString("X8"));
            if (hr < 0) return "camera registration failed (0x" + hr.ToString("X8") + ")";
            hr = Call(dllPath, "ReviveCameraCreate");
            log("virtual camera \"" + Name + "\" created: 0x" + hr.ToString("X8"));
            if (hr < 0) return "virtual camera not created (0x" + hr.ToString("X8") + ")";
            return null;
        }

        /// Removes the camera and its registration; the DLL file itself is left for the uninstaller to delete. If
        /// Windows still has it loaded (the Frame Server keeps it a while), it's renamed aside and deleted at the next
        /// restart, so deleting or replacing the install folder works.
        public static void Remove(Action<string> log)
        {
            string dll = null;
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(ClsidKey))
                if (k != null) dll = k.GetValue(null) as string;
            if (dll != null && File.Exists(dll))
            {
                log("virtual camera removed: 0x" + Call(dll, "ReviveCameraRemove").ToString("X8"));
                log("camera COM server unregistered: 0x" + Call(dll, "DllUnregisterServer").ToString("X8"));
                FreeFile(dll, log);
            }
            else
            {
                try { Registry.LocalMachine.DeleteSubKeyTree(@"SOFTWARE\Classes\CLSID\" + Clsid, false); } catch { }
                log("virtual camera: no camera DLL registered" + (dll != null ? " (" + dll + " missing)" : ""));
            }
            try { File.Delete(AddressFile); } catch { }
        }

        /// Makes a loaded DLL's path free: renamed aside, deleted at the next restart.
        public static void FreeFile(string path, Action<string> log)
        {
            try
            {
                using (new FileStream(path, FileMode.Open, FileAccess.ReadWrite, FileShare.None)) { }
                return;   // not in use
            }
            catch (IOException) { }
            catch (UnauthorizedAccessException) { }
            string aside = path + "." + DateTime.Now.Ticks + ".old";
            try
            {
                File.Move(path, aside);
                MoveFileExW(aside, null, 4 /* MOVEFILE_DELAY_UNTIL_REBOOT */);
                log(Path.GetFileName(path) + " still in use by Windows: deleted at the next restart");
            }
            catch (Exception e) { log(Path.GetFileName(path) + ": " + e.Message); }
        }

        // The DLL's exports all take nothing and return an HRESULT. Loaded only for the call, so it isn't kept locked.
        [UnmanagedFunctionPointer(CallingConvention.StdCall)]
        delegate int HResultFunction();

        static int Call(string dll, string export)
        {
            IntPtr module = LoadLibraryW(dll);
            if (module == IntPtr.Zero) return Marshal.GetHRForLastWin32Error();
            try
            {
                IntPtr f = GetProcAddress(module, export);
                if (f == IntPtr.Zero) return unchecked((int)0x8007007F);   // ERROR_PROC_NOT_FOUND
                HResultFunction fn = (HResultFunction)Marshal.GetDelegateForFunctionPointer(f, typeof(HResultFunction));
                return fn();
            }
            finally { FreeLibrary(module); }
        }

        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern IntPtr LoadLibraryW(string path);
        [DllImport("kernel32.dll", CharSet = CharSet.Ansi, SetLastError = true)]
        static extern IntPtr GetProcAddress(IntPtr module, string name);
        [DllImport("kernel32.dll")]
        static extern bool FreeLibrary(IntPtr module);
        [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)]
        static extern bool MoveFileExW(string existing, string newName, int flags);
    }
}
