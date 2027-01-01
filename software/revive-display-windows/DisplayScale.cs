using System.Runtime.InteropServices;

namespace ReviveDisplay;

/// The iMac's virtual screen gets the same scaling (100 %, 125 % …) as this PC's main screen. Windows gives a new
/// 2560 x 1440 screen 125 %; with a different scale on each screen every window is redrawn while it moves across, and
/// flashes (2026-12-16). Windows has no public call for a screen's scaling: this is the one its own Settings app
/// uses (DisplayConfigSetDeviceInfo with the "DPI scale" request, types -3 get / -4 set), as widely documented.
static class DisplayScale
{
    static readonly int[] Steps = { 100, 125, 150, 175, 200, 225, 250, 300, 350, 400, 450, 500 };

    /// Sets the screen whose monitor name contains `monitorName` to the main screen's scale. Returns what it did.
    public static string MatchMain(string monitorName)
    {
        var (paths, modes) = Query();
        if (paths == null) return "can't read the screens";
        int mainScale = -1, virtIdx = -1;
        for (int i = 0; i < paths.Length; i++)
        {
            var p = paths[i];
            var name = TargetName(p.targetAdapter, p.targetId);
            bool isMain = false;
            if (p.sourceModeIdx < modes.Length && modes[p.sourceModeIdx].infoType == 1)
                isMain = modes[p.sourceModeIdx].posX == 0 && modes[p.sourceModeIdx].posY == 0;
            if (name.Contains(monitorName, StringComparison.OrdinalIgnoreCase)) virtIdx = i;
            else if (isMain) mainScale = GetScale(p.sourceAdapter, p.sourceId).cur;
        }
        if (virtIdx < 0) return "the iMac's screen isn't there";
        if (mainScale < 0) return "the main screen isn't there";
        var v = paths[virtIdx];
        var (cur, rec) = GetScale(v.sourceAdapter, v.sourceId);
        if (cur == mainScale) return $"already {cur} %";
        int want = Array.IndexOf(Steps, mainScale), recIdx = Array.IndexOf(Steps, rec);
        if (want < 0 || recIdx < 0) return $"unknown scale {mainScale} %";
        var set = new DpiSet { header = Header(-4, Marshal.SizeOf<DpiSet>(), v.sourceAdapter, v.sourceId), scaleRel = want - recIdx };
        int r = DisplayConfigSetDeviceInfo(ref set);
        return r == 0 ? $"{cur} % -> {mainScale} %" : $"setting {mainScale} % failed ({r})";
    }

    static (int cur, int recommended) GetScale(Luid adapter, uint source)
    {
        var g = new DpiGet { header = Header(-3, Marshal.SizeOf<DpiGet>(), adapter, source) };
        if (DisplayConfigGetDeviceInfo(ref g) != 0) return (-1, -1);
        int recIdx = Math.Abs(g.minScaleRel);
        int curIdx = Math.Clamp(recIdx + g.curScaleRel, 0, Steps.Length - 1);
        return (Steps[curIdx], Steps[Math.Clamp(recIdx, 0, Steps.Length - 1)]);
    }

    static string TargetName(Luid adapter, uint target)
    {
        var t = new TargetNameInfo { header = Header(2, Marshal.SizeOf<TargetNameInfo>(), adapter, target) };
        return DisplayConfigGetDeviceInfo(ref t) == 0 ? t.monitorFriendlyDeviceName ?? "" : "";
    }

    static (Path[] paths, Mode[] modes) Query()
    {
        const uint QDC_ONLY_ACTIVE_PATHS = 2;
        if (GetDisplayConfigBufferSizes(QDC_ONLY_ACTIVE_PATHS, out uint np, out uint nm) != 0) return (null, null);
        var paths = new Path[np]; var modes = new Mode[nm];
        if (QueryDisplayConfig(QDC_ONLY_ACTIVE_PATHS, ref np, paths, ref nm, modes, IntPtr.Zero) != 0) return (null, null);
        Array.Resize(ref paths, (int)np); Array.Resize(ref modes, (int)nm);
        return (paths, modes);
    }

    static Hdr Header(int type, int size, Luid adapter, uint id) => new() { type = type, size = size, adapterId = adapter, id = id };

    [StructLayout(LayoutKind.Sequential)] struct Luid { public uint low; public int high; }
    [StructLayout(LayoutKind.Sequential)] struct Hdr { public int type; public int size; public Luid adapterId; public uint id; }

    [StructLayout(LayoutKind.Sequential)]
    struct Path
    {
        public Luid sourceAdapter; public uint sourceId; public uint sourceModeIdx; public uint sourceFlags;
        public Luid targetAdapter; public uint targetId; public uint targetModeIdx; public int outputTech; public int rotation;
        public int scaling; public uint refreshNum; public uint refreshDen; public int scanline; public int targetAvailable;
        public uint targetFlags; public uint flags;
    }

    [StructLayout(LayoutKind.Explicit, Size = 64)]
    struct Mode
    {
        [FieldOffset(0)] public int infoType;          // 1 = source (a desktop area), 2 = target
        [FieldOffset(4)] public uint id;
        [FieldOffset(8)] public Luid adapterId;
        [FieldOffset(16)] public uint width;
        [FieldOffset(20)] public uint height;
        [FieldOffset(24)] public int pixelFormat;
        [FieldOffset(28)] public int posX;
        [FieldOffset(32)] public int posY;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct TargetNameInfo
    {
        public Hdr header; public uint flags; public int outputTech; public ushort edidManufacture; public ushort edidProduct;
        public uint connectorInstance;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 64)] public string monitorFriendlyDeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string monitorDevicePath;
    }

    [StructLayout(LayoutKind.Sequential)] struct DpiGet { public Hdr header; public int minScaleRel; public int curScaleRel; public int maxScaleRel; }
    [StructLayout(LayoutKind.Sequential)] struct DpiSet { public Hdr header; public int scaleRel; }

    [DllImport("user32.dll")] static extern int GetDisplayConfigBufferSizes(uint flags, out uint paths, out uint modes);
    [DllImport("user32.dll")] static extern int QueryDisplayConfig(uint flags, ref uint np, [Out] Path[] paths, ref uint nm, [Out] Mode[] modes, IntPtr topology);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref TargetNameInfo info);
    [DllImport("user32.dll")] static extern int DisplayConfigGetDeviceInfo(ref DpiGet info);
    [DllImport("user32.dll")] static extern int DisplayConfigSetDeviceInfo(ref DpiSet info);
}

/// Attaches the iMac's virtual screen to Windows' desktop while the iMac is connected and detaches it afterwards
/// (what Settings ▸ Display ▸ "Disconnect this display" does; no administrator needed). The driver keeps its one
/// screen all the time: switching it to none through its pipe made it fail to start (2026-12-16).
static class VirtualMonitor
{
    /// The virtual screen's Windows name (\\.\DISPLAYn), or null when the driver isn't there.
    public static string Name()
    {
        var dd = new DisplayDevice { cb = Marshal.SizeOf<DisplayDevice>() };
        for (uint i = 0; EnumDisplayDevices(null, i, ref dd, 0); i++, dd = new DisplayDevice { cb = Marshal.SizeOf<DisplayDevice>() })
            if (dd.DeviceString != null && dd.DeviceString.Contains("Virtual Display", StringComparison.OrdinalIgnoreCase)) return dd.DeviceName;
        return null;
    }

    public static bool Attached(string name)
    {
        var dd = new DisplayDevice { cb = Marshal.SizeOf<DisplayDevice>() };
        for (uint i = 0; EnumDisplayDevices(null, i, ref dd, 0); i++, dd = new DisplayDevice { cb = Marshal.SizeOf<DisplayDevice>() })
            if (dd.DeviceName == name) return (dd.StateFlags & 1) != 0;      // DISPLAY_DEVICE_ATTACHED_TO_DESKTOP
        return false;
    }

    /// On: 2560 x 1440, to the right of the main screen. Off: detached. Returns null when done, else the error.
    public static string Set(string name, bool on, int width = 2560, int height = 1440)
    {
        var dm = new DevMode { dmSize = (short)Marshal.SizeOf<DevMode>() };
        dm.dmFields = DM_POSITION | DM_PELSWIDTH | DM_PELSHEIGHT;
        if (on)
        {
            dm.dmPelsWidth = width; dm.dmPelsHeight = height;
            dm.dmPositionX = Screen.PrimaryScreen?.Bounds.Width ?? 1920; dm.dmPositionY = 0;
        }
        int r = ChangeDisplaySettingsEx(name, ref dm, IntPtr.Zero, CDS_UPDATEREGISTRY | CDS_NORESET, IntPtr.Zero);
        if (r != 0) return $"change {r}";
        r = ChangeDisplaySettingsEx(null, IntPtr.Zero, IntPtr.Zero, 0, IntPtr.Zero);
        return r == 0 ? null : $"apply {r}";
    }

    const int DM_POSITION = 0x20, DM_PELSWIDTH = 0x80000, DM_PELSHEIGHT = 0x100000;
    const uint CDS_UPDATEREGISTRY = 1, CDS_NORESET = 0x10000000;

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DisplayDevice
    {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 128)] public string DeviceKey;
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    struct DevMode
    {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public int dmFields;
        public int dmPositionX, dmPositionY;
        public int dmDisplayOrientation, dmDisplayFixedOutput;
        public short dmColor, dmDuplex, dmYResolution, dmTTOption, dmCollate;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst = 32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
        public int dmICMMethod, dmICMIntent, dmMediaType, dmDitherType, dmReserved1, dmReserved2, dmPanningWidth, dmPanningHeight;
    }

    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern bool EnumDisplayDevices(string device, uint i, ref DisplayDevice dd, uint flags);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string name, ref DevMode dm, IntPtr hwnd, uint flags, IntPtr param);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] static extern int ChangeDisplaySettingsEx(string name, IntPtr dm, IntPtr hwnd, uint flags, IntPtr param);
}
