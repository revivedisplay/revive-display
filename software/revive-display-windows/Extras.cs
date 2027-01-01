using System.Diagnostics;
using System.IO.Compression;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using Microsoft.Win32;
using static ReviveDisplay.Strings;

namespace ReviveDisplay;

/// Win+Alt+F1 (the Mac's ⌘⌥F1; Windows itself doesn't use it), or Ctrl+Alt+F1 when another app has Win+Alt+F1.
/// Both are registered when they can be.
sealed class Hotkey : NativeWindow, IDisposable
{
    [DllImport("user32.dll")] static extern bool RegisterHotKey(IntPtr hWnd, int id, uint mods, uint vk);
    [DllImport("user32.dll")] static extern bool UnregisterHotKey(IntPtr hWnd, int id);
    const uint ALT = 1, CTRL = 2, WIN = 8, NOREPEAT = 0x4000, F1 = 0x70;
    const int WM_HOTKEY = 0x312;
    public event Action Pressed;
    /// Ctrl+Alt+Win + / − (main keys or keypad): Sound Delay 10 ms later / earlier.
    public event Action<int> Nudge;

    public Hotkey() { CreateHandle(new CreateParams()); }

    /// The shortcuts that work (null: none).
    public string Register()
    {
        var ok = new List<string>();
        if (RegisterHotKey(Handle, 1, WIN | ALT | NOREPEAT, F1)) ok.Add("Win+Alt+F1");
        if (RegisterHotKey(Handle, 2, CTRL | ALT | NOREPEAT, F1)) ok.Add("Ctrl+Alt+F1");
        // Sound Delay ±10 ms (Windows uses Win + / − for the magnifier, not with Ctrl+Alt): keys = and −, keypad + and −
        bool n = RegisterHotKey(Handle, 3, CTRL | ALT | WIN, 0xBB) | RegisterHotKey(Handle, 4, CTRL | ALT | WIN, 0xBD) |
                 RegisterHotKey(Handle, 5, CTRL | ALT | WIN, 0x6B) | RegisterHotKey(Handle, 6, CTRL | ALT | WIN, 0x6D);
        if (n) ok.Add("Ctrl+Alt+Win +/-");
        return ok.Count > 0 ? string.Join(", ", ok) : null;
    }

    protected override void WndProc(ref Message m)
    {
        if (m.Msg == WM_HOTKEY)
        {
            int id = (int)m.WParam;
            if (id == 3 || id == 5) Nudge?.Invoke(10);
            else if (id == 4 || id == 6) Nudge?.Invoke(-10);
            else Pressed?.Invoke();
        }
        base.WndProc(ref m);
    }

    public void Dispose()
    {
        for (int i = 1; i <= 6; i++) UnregisterHotKey(Handle, i);
        DestroyHandle();
    }
}

/// "Clamshell Mode" on a laptop: closing the lid does nothing (instead of sleep), so the laptop keeps running on the
/// iMac's screen. Windows' own power setting (powercfg, the current plan); put back when switched off or on quit.
static class Lid
{
    const string Sub = "SUB_BUTTONS", Action = "LIDACTION";
    public static bool Set(bool keepRunning)
    {
        var key = Registry.CurrentUser.CreateSubKey(@"Software\Revive Display");
        string ac = keepRunning ? "0" : (key.GetValue("LidAC") as string ?? "1"), dc = keepRunning ? "0" : (key.GetValue("LidDC") as string ?? "1");
        if (keepRunning)
        {
            key.SetValue("LidAC", Query("AC") ?? "1");    // the settings before, to put back
            key.SetValue("LidDC", Query("DC") ?? "1");
        }
        bool ok = Run($"/setacvalueindex SCHEME_CURRENT {Sub} {Action} {ac}") && Run($"/setdcvalueindex SCHEME_CURRENT {Sub} {Action} {dc}") && Run("/setactive SCHEME_CURRENT");
        Log.Write($"clamshell mode {(keepRunning ? "on" : "off")}: {(ok ? "done" : "failed")}");
        return ok;
    }

    static string Query(string which)
    {
        var p = Process.Start(new ProcessStartInfo("powercfg", $"/query SCHEME_CURRENT {Sub} {Action}") { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true });
        var o = p!.StandardOutput.ReadToEnd(); p.WaitForExit();
        var line = o.Split('\n').FirstOrDefault(l => l.Contains(which == "AC" ? "Current AC Power Setting Index" : "Current DC Power Setting Index"));
        return line == null ? null : Convert.ToInt32(line.Split(':').Last().Trim(), 16).ToString();
    }

    static bool Run(string args)
    {
        var p = Process.Start(new ProcessStartInfo("powercfg", args) { CreateNoWindow = true, UseShellExecute = false });
        p!.WaitForExit();
        return p.ExitCode == 0;
    }
}

/// "Send Logs To Dev…": the app's log (and the iMac's report, if connected) zipped and uploaded to
/// revivedisplay.com, which emails it to the developer. No mail program. The user can add a note first.
static class SendLogs
{
    const string Endpoint = "https://revivedisplay.com/api/send-logs";

    public static void Compose(string imacName, Control control)
    {
        var note = App.Prompt(L("Your logs are sent to the developer. You can add a note (what happened, what you expected):"), "", title: L("Send logs to the developer?"));
        if (note == null) return;
        var about = $"Revive Display for Windows {App.Version}\r\n{Environment.OSVersion}\r\nPC: {Environment.MachineName}\r\niMac: {imacName}\r\n";
        _ = Task.Run(async () =>
        {
            var zip = Path.Combine(Path.GetTempPath(), $"Revive Display logs {DateTime.Now:yyyy-MM-dd HH.mm}.zip");
            try
            {
                File.Delete(zip);
                using (var z = ZipFile.Open(zip, ZipArchiveMode.Create))
                {
                    var e = z.CreateEntry("about.txt");
                    using (var w = new StreamWriter(e.Open())) w.Write(about);
                    if (File.Exists(Log.File))
                    {
                        var log = z.CreateEntry("windows-app.log");
                        using var src = new FileStream(Log.File, FileMode.Open, FileAccess.Read, FileShare.ReadWrite);
                        using var dst = log.Open();
                        if (src.Length > 2_000_000) src.Seek(-2_000_000, SeekOrigin.End);
                        await src.CopyToAsync(dst);
                    }
                }
                using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(60) };
                var body = new ByteArrayContent(await File.ReadAllBytesAsync(zip));
                body.Headers.ContentType = new MediaTypeHeaderValue("application/zip");
                var req = new HttpRequestMessage(HttpMethod.Post, Endpoint) { Content = body };
                req.Headers.Add("X-Revive-Logs", "1");
                req.Headers.Add("X-Revive-Title", Uri.EscapeDataString($"Windows PC · {imacName}"));
                req.Headers.Add("X-Revive-Note", Uri.EscapeDataString(note));
                req.Headers.Add("X-Revive-About", Uri.EscapeDataString(about));
                var r = await http.SendAsync(req);
                if (r.IsSuccessStatusCode)
                {
                    File.Delete(zip);
                    MessageBox.Show(L("Logs sent. Thank you!"), "Revive Display");
                }
                else
                {
                    var why = (int)r.StatusCode == 429 ? L("Too many sent in the last hour. Please try again later.") : $"HTTP {(int)r.StatusCode}";
                    MessageBox.Show(why, L("Couldn't send the logs"));
                    Process.Start("explorer.exe", $"/select,\"{zip}\"");
                }
            }
            catch (Exception ex)
            {
                MessageBox.Show(ex.Message, L("Couldn't send the logs"));
                if (File.Exists(zip)) Process.Start("explorer.exe", $"/select,\"{zip}\"");
            }
        });
    }
}

/// "Uninstall Revive Display…": takes Revive Display for Windows off this PC and leaves nothing of it behind: the
/// login entry, its settings and saved passwords, its log, the clamshell setting, and the app's own files (the
/// app, ffmpeg.exe, the read-me and licence, then the folder if it is empty). Nothing else is touched.
static class Uninstaller
{
    static readonly string[] OwnFiles = { "Revive Display.exe", "ffmpeg.exe", "READ ME FIRST.txt", "FFmpeg licence (LGPL).txt" };

    /// Installed with the installer (Program Files): its uninstaller removes everything, the same as Settings ▸ Apps.
    public static string InstalledUninstaller =>
        Path.Combine(AppContext.BaseDirectory, "Uninstall Revive Display.exe") is var u && File.Exists(u) ? u : null;

    /// What the app itself changed on this PC: clamshell mode, Open at Login, its settings, passwords and log.
    public static void CleanUp()
    {
        try
        {
            Lid.Set(false);
            using (var run = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", true)) run?.DeleteValue("Revive Display", false);
            Registry.CurrentUser.DeleteSubKeyTree(@"Software\Revive Display", false);
            if (Directory.Exists(Log.Folder)) Directory.Delete(Log.Folder, true);
        }
        catch (Exception e) { Log.Write($"clean-up: {e.Message}"); }
    }

    public static void Run(App app)
    {
        if (InstalledUninstaller is string un)
        {
            // installed: the installer's own uninstaller does it all (files, Start menu, firewall rule, Apps entry)
            try { Process.Start(new ProcessStartInfo(un, "--uninstall") { UseShellExecute = true }); } catch (Exception e) { Log.Write($"uninstall: {e.Message}"); return; }
            app.Quit();
            return;
        }
        if (MessageBox.Show(L("Revive Display, its settings, its saved passwords and its log are removed from this PC. Nothing else is touched."),
                L("Uninstall Revive Display?"), MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK) return;
        try
        {
            Lid.Set(false);
            using (var run = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", true)) run?.DeleteValue("Revive Display", false);
            Registry.CurrentUser.DeleteSubKeyTree(@"Software\Revive Display", false);
        }
        catch (Exception e) { Log.Write($"uninstall: {e.Message}"); }
        // the app's folder: only our own files, then the folder if nothing else is in it; done by a small helper
        // after the app has quit (a running app can't delete itself)
        var dir = AppContext.BaseDirectory.TrimEnd('\\');
        var dels = string.Join(" & ", OwnFiles.Select(f => $"del /f /q \"{Path.Combine(dir, f)}\""));
        var cmd = $"/c timeout /t 3 /nobreak >nul & {dels} & rmdir \"{dir}\" 2>nul & rmdir /s /q \"{Log.Folder}\"";
        Process.Start(new ProcessStartInfo("cmd.exe", cmd) { CreateNoWindow = true, UseShellExecute = false, WindowStyle = ProcessWindowStyle.Hidden });
        MessageBox.Show(L("Revive Display is removed from this PC."), "Revive Display");
        app.Quit();
    }
}
