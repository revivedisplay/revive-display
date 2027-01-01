// Revive Display for Windows: a Windows PC uses a Revive Display iMac as its display, the same way the Mac app does.
//   - the picture: this PC's screen, captured and H.264-encoded on the graphics chip by ffmpeg (ddagrab + NVENC /
//     AMF / Quick Sync / Media Foundation), sent to the iMac (TCP 47810, revive-display-rx);
//   - the iMac's keyboard and mouse work this PC (TCP 47830, revive-input);
//   - this PC's sound plays on the iMac's speakers (UDP 47801, revive-audiod);
//   - settings: brightness, name, password, start-up (TCP 47840, revive-control).
// Over an Ethernet cable, Wi-Fi, or Thunderbolt / USB4 networking. The iMac is found by Bonjour (mDNS).
// Also: Win+Alt+F1 (⌘⌥F1 on a Mac), Make a Revive Display Drive (USB stick, SD card, external drive for an iMac),
// Uninstall Revive Display (leaves nothing behind). The menu is the Mac app's menu, item for item, in its languages.
// Not yet (needs signed Windows drivers): the iMac as an extra screen (now: it shows this PC's screen), the
// iMac's camera and microphones on the PC.
// Settings and log: %LOCALAPPDATA%\Revive Display\
namespace ReviveDisplay;

static class Program
{
    [STAThread]
    static int Main(string[] args)
    {
        // the drive maker's second copy, with administrator rights (DriveMaker)
        if (args.Length > 0 && (args[0] == "--write-drive" || args[0] == "--erase-drive")) return DriveMaker.RunElevated(args);
        // the uninstaller (Revive Display Setup --uninstall) asks the app to undo its own changes first, quietly
        if (args.Length > 0 && args[0] == "--cleanup") { Uninstaller.CleanUp(); return 0; }
        using var single = new Mutex(true, "ReviveDisplayForWindows", out bool first);
        if (!first) return 0;                                 // one copy only: the tray icon is already there
        ApplicationConfiguration.Initialize();
        Log.Write($"Revive Display for Windows {App.Version} starting ({Environment.OSVersion})");
        // a virtual screen left attached (the app was killed while connected): detached until the iMac connects
        try { var vm = VirtualMonitor.Name(); if (vm != null && VirtualMonitor.Attached(vm)) Log.Write("virtual screen: detached at start " + (VirtualMonitor.Set(vm, false) ?? "")); }
        catch (Exception e) { Log.Write($"virtual screen: {e.Message}"); }
        Application.ThreadException += (_, e) => Log.Write($"error: {e.Exception}");
        AppDomain.CurrentDomain.UnhandledException += (_, e) => Log.Write($"fatal: {e.ExceptionObject}");
        using var app = new App(args);
        Application.Run(app);
        return 0;
    }
}

static class Log
{
    public static readonly string Folder = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Revive Display");
    public static readonly string File = Path.Combine(Folder, "Revive Display.log");
    static readonly object gate = new();

    public static void Write(string line)
    {
        lock (gate)
        {
            try
            {
                Directory.CreateDirectory(Folder);
                var fi = new FileInfo(File);
                if (fi.Exists && fi.Length > 4_000_000) fi.Delete();    // keep it small
                System.IO.File.AppendAllText(File, $"{DateTime.Now:HH:mm:ss} {line}\r\n");
            }
            catch { }
        }
    }
}
