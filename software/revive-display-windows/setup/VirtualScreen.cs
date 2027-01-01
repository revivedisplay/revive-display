// The virtual screen for the iMac (Windows): the free Virtual Display Driver (github.com/VirtualDrivers/
// Virtual-Display-Driver, MIT, signed by the SignPath Foundation) gives Windows a 2560 x 1440 screen that the app
// captures and sends; the iMac doubles it to its 5K panel (as the Mac app does). Installed and removed by the
// installer (administrator); the app attaches it to Windows' desktop only while the iMac is connected (VirtualMonitor).
// Kept to C# 5 so PowerShell's Add-Type can compile it for tests on a PC.
using System;
using System.Collections.Generic;
using System.Diagnostics;
using System.IO;
using System.IO.Pipes;
using System.Runtime.InteropServices;
using System.Security.AccessControl;
using System.Security.Cryptography.X509Certificates;
using System.Security.Principal;
using System.Text;
using Microsoft.Win32;

namespace ReviveDisplay
{
    public static class VirtualScreen
    {
        public const string HardwareId = @"Root\MttVDD";
        const string RegKey = @"SOFTWARE\MikeTheTech\VirtualDisplayDriver";      // where the driver looks for its folder
        const string OwnKey = @"SOFTWARE\Revive Display";                          // what we added (to undo exactly that)
        const string Pipe = "MTTVirtualDisplayPipe";
        static readonly Guid DisplayClass = new Guid("4D36E968-E325-11CE-BFC1-08002BE10318");

        /// The driver's settings: one screen, 2560 x 1440, 2048 x 1152 or 1920 x 1080 (by the iMac's panel and Decoding), 60 Hz. The app attaches it to
        /// the desktop only while the iMac is connected.
        public static string Settings(int count)
        {
            return "<?xml version='1.0' encoding='utf-8'?>\r\n<!-- Revive Display: the iMac's virtual screen -->\r\n<vdd_settings>\r\n" +
                "  <monitors><count>" + count + "</count></monitors>\r\n  <gpu><friendlyname>default</friendlyname></gpu>\r\n" +
                "  <global><g_refresh_rate>60</g_refresh_rate></global>\r\n" +
                "  <resolutions><resolution><width>2560</width><height>1440</height><refresh_rate>60</refresh_rate></resolution>" +
                "<resolution><width>2048</width><height>1152</height><refresh_rate>60</refresh_rate></resolution>" +
                "<resolution><width>1920</width><height>1080</height><refresh_rate>60</refresh_rate></resolution></resolutions>\r\n" +
                "  <logging><SendLogsThroughPipe>true</SendLogsThroughPipe><logging>false</logging><debuglogging>false</debuglogging></logging>\r\n" +
                "  <colour><SDR10bit>false</SDR10bit><HDRPlus>false</HDRPlus><ColourFormat>RGB</ColourFormat></colour>\r\n" +
                "  <cursor><HardwareCursor>true</HardwareCursor><CursorMaxX>128</CursorMaxX><CursorMaxY>128</CursorMaxY><AlphaCursorSupport>true</AlphaCursorSupport><XorCursorSupportLevel>2</XorCursorSupportLevel></cursor>\r\n" +
                "</vdd_settings>\r\n";
        }

        // ---- install / remove (administrator) ----

        /// dir: the driver's files (MttVDD.inf/.dll/.cat) and its settings. Returns null when done, else why not.
        public static string Install(string dir, Action<string> log)
        {
            string inf = Path.Combine(dir, "MttVDD.inf");
            if (!File.Exists(inf)) return "driver files missing in " + dir;
            File.WriteAllText(Path.Combine(dir, "vdd_settings.xml"), Settings(1));   // one screen always: 0 makes the driver fail to start
            // the driver runs as LOCAL SERVICE and rewrites its settings when the app switches the screen on and off
            DirectoryInfo di = new DirectoryInfo(dir);
            DirectorySecurity acl = di.GetAccessControl();
            acl.AddAccessRule(new FileSystemAccessRule(new SecurityIdentifier(WellKnownSidType.LocalServiceSid, null),
                FileSystemRights.Modify, InheritanceFlags.ContainerInherit | InheritanceFlags.ObjectInherit, PropagationFlags.None, AccessControlType.Allow));
            di.SetAccessControl(acl);
            using (RegistryKey k = Registry.LocalMachine.CreateSubKey(RegKey)) k.SetValue("VDDPATH", dir);

            // Windows installs a driver without asking only from a trusted publisher: trust the driver's signer
            X509Certificate2 signer = new X509Certificate2(X509Certificate.CreateFromSignedFile(Path.Combine(dir, "MttVDD.cat")));
            X509Store store = new X509Store(StoreName.TrustedPublisher, StoreLocation.LocalMachine);
            store.Open(OpenFlags.ReadWrite);
            bool had = store.Certificates.Find(X509FindType.FindByThumbprint, signer.Thumbprint, false).Count > 0;
            if (!had) store.Add(signer);
            store.Close();
            using (RegistryKey k = Registry.LocalMachine.CreateSubKey(OwnKey))
            {
                if (!had) k.SetValue("TrustedPublisherAdded", signer.Thumbprint);
            }
            log("driver signer trusted: " + signer.Subject + (had ? " (already)" : ""));

            if (Devices().Count == 0)
            {
                string e = CreateDevice();
                if (e != null) return e;
                log("virtual screen device created");
            }
            bool reboot;
            if (!UpdateDriverForPlugAndPlayDevicesW(IntPtr.Zero, HardwareId, inf, 1 /* INSTALLFLAG_FORCE */, out reboot))
                return "driver install failed (error " + Marshal.GetLastWin32Error() + ")";
            log("virtual screen driver installed" + (reboot ? " (restart needed)" : ""));
            return null;
        }

        public static void Remove(Action<string> log)
        {
            foreach (string id in Devices()) log("removing device " + id + ": " + (RemoveDevice(id) ? "done" : "failed"));
            // the driver package in Windows' driver store
            string list = Run("pnputil.exe", "/enum-drivers");
            string published = null;
            foreach (string raw in list.Split('\n'))
            {
                string line = raw.Trim();
                int c = line.IndexOf(':');
                if (c < 0) continue;
                string val = line.Substring(c + 1).Trim();
                if (val.StartsWith("oem", StringComparison.OrdinalIgnoreCase) && val.EndsWith(".inf", StringComparison.OrdinalIgnoreCase)) published = val;
                else if (val.Equals("mttvdd.inf", StringComparison.OrdinalIgnoreCase) && published != null)
                {
                    log("driver package " + published + ": " + Run("pnputil.exe", "/delete-driver " + published + " /uninstall /force").Trim());
                    published = null;
                }
            }
            try { Registry.LocalMachine.DeleteSubKeyTree(RegKey, false); } catch { }
            using (RegistryKey k = Registry.LocalMachine.OpenSubKey(OwnKey, true))
            {
                string thumb = k == null ? null : k.GetValue("TrustedPublisherAdded") as string;
                if (thumb != null)
                {
                    X509Store store = new X509Store(StoreName.TrustedPublisher, StoreLocation.LocalMachine);
                    store.Open(OpenFlags.ReadWrite);
                    foreach (X509Certificate2 c in store.Certificates.Find(X509FindType.FindByThumbprint, thumb, false)) store.Remove(c);
                    store.Close();
                    k.DeleteValue("TrustedPublisherAdded", false);
                    log("driver signer no longer trusted");
                }
            }
        }

        // ---- on / off (any user, through the driver's pipe) ----

        public static bool Installed { get { return Devices().Count > 0; } }

        /// The driver's own settings say a screen is on (count above 0).
        public static bool IsOn
        {
            get
            {
                try
                {
                    using (RegistryKey k = Registry.LocalMachine.OpenSubKey(RegKey))
                    {
                        string dir = k == null ? null : k.GetValue("VDDPATH") as string;
                        if (dir == null) return false;
                        string xml = File.ReadAllText(Path.Combine(dir, "vdd_settings.xml"));
                        int a = xml.IndexOf("<count>"), b = xml.IndexOf("</count>");
                        int n;
                        return a >= 0 && b > a && int.TryParse(xml.Substring(a + 7, b - a - 7).Trim(), out n) && n > 0;
                    }
                }
                catch { return false; }
            }
        }

        /// count 1 = the iMac's screen is there, 0 = gone. Returns the driver's answer, or null if it can't be reached.
        public static string SetCount(int count)
        {
            return Send("SETDISPLAYCOUNT " + count);
        }

        public static string Send(string command)
        {
            try
            {
                using (NamedPipeClientStream p = new NamedPipeClientStream(".", Pipe, PipeDirection.InOut))
                {
                    p.Connect(2000);
                    byte[] b = Encoding.Unicode.GetBytes(command);
                    p.Write(b, 0, b.Length);
                    p.Flush();
                    byte[] buf = new byte[4096];
                    StringBuilder sb = new StringBuilder();
                    try
                    {
                        p.ReadMode = PipeTransmissionMode.Byte;
                        int n;
                        System.Threading.Tasks.Task<int> t = p.ReadAsync(buf, 0, buf.Length);
                        if (t.Wait(1500) && (n = t.Result) > 0) sb.Append(Encoding.Unicode.GetString(buf, 0, n));
                    }
                    catch { }
                    return sb.ToString();
                }
            }
            catch { return null; }
        }

        // ---- SetupAPI ----

        [StructLayout(LayoutKind.Sequential)]
        struct DevInfo { public int cbSize; public Guid ClassGuid; public int DevInst; public IntPtr Reserved; }

        [DllImport("setupapi.dll", SetLastError = true)] static extern IntPtr SetupDiCreateDeviceInfoList(ref Guid g, IntPtr hwnd);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiCreateDeviceInfoW(IntPtr set, string name, ref Guid g, string desc, IntPtr hwnd, int flags, ref DevInfo d);
        [DllImport("setupapi.dll", SetLastError = true)]
        static extern bool SetupDiSetDeviceRegistryPropertyW(IntPtr set, ref DevInfo d, int prop, byte[] buf, int size);
        [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiCallClassInstaller(int fn, IntPtr set, ref DevInfo d);
        [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiDestroyDeviceInfoList(IntPtr set);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern IntPtr SetupDiGetClassDevsW(IntPtr g, string enumerator, IntPtr hwnd, int flags);
        [DllImport("setupapi.dll", SetLastError = true)] static extern bool SetupDiEnumDeviceInfo(IntPtr set, int i, ref DevInfo d);
        [DllImport("setupapi.dll", SetLastError = true)]
        static extern bool SetupDiGetDeviceRegistryPropertyW(IntPtr set, ref DevInfo d, int prop, out int type, byte[] buf, int size, out int req);
        [DllImport("setupapi.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool SetupDiGetDeviceInstanceIdW(IntPtr set, ref DevInfo d, StringBuilder id, int size, out int req);
        [DllImport("newdev.dll", SetLastError = true, CharSet = CharSet.Unicode)]
        static extern bool UpdateDriverForPlugAndPlayDevicesW(IntPtr hwnd, string hwid, string inf, int flags, out bool reboot);

        const int DIF_REMOVE = 0x05, DIF_REGISTERDEVICE = 0x19, DICD_GENERATE_ID = 1, SPDRP_HARDWAREID = 1, DIGCF_ALLCLASSES = 4;

        static string CreateDevice()
        {
            Guid g = DisplayClass;
            IntPtr set = SetupDiCreateDeviceInfoList(ref g, IntPtr.Zero);
            try
            {
                DevInfo d = new DevInfo(); d.cbSize = Marshal.SizeOf(typeof(DevInfo));
                if (!SetupDiCreateDeviceInfoW(set, "Display", ref g, null, IntPtr.Zero, DICD_GENERATE_ID, ref d))
                    return "can't create the virtual screen device (error " + Marshal.GetLastWin32Error() + ")";
                byte[] hw = Encoding.Unicode.GetBytes(HardwareId + "\0\0");
                if (!SetupDiSetDeviceRegistryPropertyW(set, ref d, SPDRP_HARDWAREID, hw, hw.Length))
                    return "can't name the virtual screen device (error " + Marshal.GetLastWin32Error() + ")";
                if (!SetupDiCallClassInstaller(DIF_REGISTERDEVICE, set, ref d))
                    return "can't register the virtual screen device (error " + Marshal.GetLastWin32Error() + ")";
                return null;
            }
            finally { SetupDiDestroyDeviceInfoList(set); }
        }

        /// Instance ids of every device with our hardware id (present or not).
        public static List<string> Devices()
        {
            List<string> found = new List<string>();
            IntPtr set = SetupDiGetClassDevsW(IntPtr.Zero, null, IntPtr.Zero, DIGCF_ALLCLASSES);
            try
            {
                DevInfo d = new DevInfo(); d.cbSize = Marshal.SizeOf(typeof(DevInfo));
                byte[] buf = new byte[2048];
                for (int i = 0; SetupDiEnumDeviceInfo(set, i, ref d); i++)
                {
                    int type, req;
                    if (!SetupDiGetDeviceRegistryPropertyW(set, ref d, SPDRP_HARDWAREID, out type, buf, buf.Length, out req)) continue;
                    string ids = Encoding.Unicode.GetString(buf, 0, Math.Max(0, req - 2));
                    foreach (string id in ids.Split('\0'))
                        if (id.Equals(HardwareId, StringComparison.OrdinalIgnoreCase))
                        {
                            StringBuilder sb = new StringBuilder(512);
                            if (SetupDiGetDeviceInstanceIdW(set, ref d, sb, sb.Capacity, out req)) found.Add(sb.ToString());
                            break;
                        }
                }
            }
            finally { SetupDiDestroyDeviceInfoList(set); }
            return found;
        }

        static bool RemoveDevice(string instanceId)
        {
            IntPtr set = SetupDiGetClassDevsW(IntPtr.Zero, null, IntPtr.Zero, DIGCF_ALLCLASSES);
            try
            {
                DevInfo d = new DevInfo(); d.cbSize = Marshal.SizeOf(typeof(DevInfo));
                for (int i = 0; SetupDiEnumDeviceInfo(set, i, ref d); i++)
                {
                    StringBuilder sb = new StringBuilder(512); int req;
                    if (SetupDiGetDeviceInstanceIdW(set, ref d, sb, sb.Capacity, out req) && sb.ToString() == instanceId)
                        return SetupDiCallClassInstaller(DIF_REMOVE, set, ref d);
                }
                return false;
            }
            finally { SetupDiDestroyDeviceInfoList(set); }
        }

        static string Run(string exe, string args)
        {
            try
            {
                ProcessStartInfo si = new ProcessStartInfo(exe, args);
                si.UseShellExecute = false; si.CreateNoWindow = true; si.RedirectStandardOutput = true; si.RedirectStandardError = true;
                Process p = Process.Start(si);
                string o = p.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd();
                p.WaitForExit();
                return o;
            }
            catch (Exception e) { return e.Message; }
        }
    }
}
