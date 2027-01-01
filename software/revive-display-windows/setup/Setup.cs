// Revive Display Setup: installs Revive Display for Windows the proper way (the PC twin of the Mac installer).
//   - the app, ffmpeg, the licence and READ ME into C:\Program Files\Revive Display
//   - Start menu entry (and, if wanted, one on the desktop); Open at Login if wanted
//   - a Windows Firewall rule for the app, on every network type: a PC on an Ethernet cable straight to the iMac
//     is on an "unidentified" (Public) network, where Windows otherwise blocks finding and reaching the iMac
//   - an entry in Settings ▸ Apps, whose Uninstall removes all of it (this same program, copied as
//     "Uninstall Revive Display.exe", run with --uninstall)
// Pages: Welcome, Options, Install, Done. Dark, purple accent, like the Mac installer. Runs as administrator.
using System.Diagnostics;
using System.Drawing;
using System.IO.Compression;
using System.Reflection;
using Microsoft.Win32;
using static ReviveDisplay.Strings;

namespace ReviveDisplay;

static class SetupProgram
{
    [STAThread]
    static int Main(string[] args)
    {
        ApplicationConfiguration.Initialize();
        bool uninstall = args.Contains("--uninstall");
        Application.Run(new SetupForm(uninstall));
        return 0;
    }
}

static class Installed
{
    public static readonly string Dir = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.ProgramFiles), "Revive Display");
    public static string Exe => Path.Combine(Dir, "Revive Display.exe");
    public static string Uninstaller => Path.Combine(Dir, "Uninstall Revive Display.exe");
    public const string AppsKey = @"Software\Microsoft\Windows\CurrentVersion\Uninstall\ReviveDisplay";
    public static readonly string StartMenu = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonPrograms), "Revive Display.lnk");
    public static readonly string Desktop = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.DesktopDirectory), "Revive Display.lnk");
    public static readonly string Log = Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.CommonApplicationData), "Revive Display Setup.log");
    public const string Rule = "Revive Display";

    public static string Version =>
        Registry.LocalMachine.OpenSubKey(AppsKey)?.GetValue("DisplayVersion") as string;
}

sealed class SetupForm : Form
{
    static readonly Color Bg = Color.FromArgb(0x1c, 0x1c, 0x20), Head = Color.FromArgb(0x12, 0x12, 0x12),
        Purple = Color.FromArgb(0x6e, 0x00, 0xff), Text1 = Color.FromArgb(242, 242, 248), Soft = Color.FromArgb(160, 160, 176),
        Warn = Color.FromArgb(255, 110, 110);
    static readonly string Ver = typeof(SetupForm).Assembly.GetName().Version?.ToString(3) ?? "0";

    readonly bool uninstallMode;
    readonly Panel body = new() { Dock = DockStyle.Fill, Padding = new Padding(36, 18, 36, 12), BackColor = Bg };
    readonly FlowLayoutPanel steps = new() { Dock = DockStyle.Top, Height = 40, Padding = new Padding(32, 10, 0, 0), BackColor = Bg };
    readonly Button back = new(), next = new();
    readonly CheckBox atLogin = new(), onDesktop = new(), openNow = new();
    readonly ProgressBar bar = new() { Width = 520, Height = 8, Maximum = 100 };
    readonly Label status = new();
    int page;
    string[] pages;

    public SetupForm(bool uninstall)
    {
        uninstallMode = uninstall;
        Text = uninstall ? L("Uninstall Revive Display") : L("Install Revive Display");
        try { Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath); } catch { }
        ClientSize = new Size(720, 520);
        FormBorderStyle = FormBorderStyle.FixedSingle; MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        BackColor = Bg; ForeColor = Text1; Font = new Font("Segoe UI", 10f);
        pages = uninstall ? new[] { L("Remove"), L("Done") } : new[] { L("Welcome"), L("Options"), L("Install"), L("Done") };

        // header: the name with a short subtitle under it, left-aligned (as on the Mac)
        var header = new Panel { Dock = DockStyle.Top, Height = 92, BackColor = Head };
        header.Controls.Add(new Label { Text = "Revive Display", Font = new Font("Segoe UI Semibold", 20f), ForeColor = Text1, AutoSize = true, Location = new Point(32, 14) });
        header.Controls.Add(new Label { Text = string.Format(L("Installer for Windows, version %@").Replace("%@", "{0}"), Ver), ForeColor = Soft, AutoSize = true, Location = new Point(35, 56) });
        var line = new Panel { Dock = DockStyle.Top, Height = 2, BackColor = Purple };

        var foot = new Panel { Dock = DockStyle.Bottom, Height = 64, BackColor = Bg };
        Style(back, false); Style(next, true);
        back.Text = L("Back"); back.Location = new Point(468, 14); back.Click += (_, _) => Show(page - 1);
        next.Location = new Point(590, 14); next.Click += (_, _) => Next();
        foot.Controls.Add(back); foot.Controls.Add(next);

        Controls.Add(body); Controls.Add(steps); Controls.Add(line); Controls.Add(header); Controls.Add(foot);
        atLogin.Checked = true; openNow.Checked = true;
        Show(0);
    }

    static void Style(Button b, bool primary)
    {
        b.Size = new Size(110, 34); b.FlatStyle = FlatStyle.Flat;
        b.BackColor = primary ? Purple : Color.FromArgb(70, 70, 78); b.ForeColor = Color.White;
        b.FlatAppearance.BorderSize = 0; b.Font = new Font("Segoe UI Semibold", 10f);
    }

    Label Para(string text, Color? color = null, float size = 10.5f, bool bold = false) => new()
    {
        Text = text, ForeColor = color ?? Text1, AutoSize = true, MaximumSize = new Size(640, 0),
        Font = new Font(bold ? "Segoe UI Semibold" : "Segoe UI", size), Margin = new Padding(0, 0, 0, 12)
    };

    CheckBox Box(CheckBox c, string text) { c.Text = text; c.AutoSize = true; c.ForeColor = Text1; c.Margin = new Padding(0, 0, 0, 10); return c; }

    void Show(int p)
    {
        page = Math.Clamp(p, 0, pages.Length - 1);
        steps.Controls.Clear();
        for (int i = 0; i < pages.Length; i++)
            steps.Controls.Add(new Label { Text = $"{i + 1}  {pages[i]}", AutoSize = true, Margin = new Padding(0, 0, 22, 0),
                ForeColor = i == page ? Text1 : Soft, Font = new Font(i == page ? "Segoe UI Semibold" : "Segoe UI", 10f) });
        body.Controls.Clear();
        var v = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, AutoScroll = true, BackColor = Bg };
        body.Controls.Add(v);
        back.Visible = page > 0 && pages[page] != L("Install") && pages[page] != L("Done") && !uninstallMode;
        next.Enabled = true;
        var name = pages[page];

        if (uninstallMode && page == 0)
        {
            v.Controls.Add(Para(L("Remove Revive Display from this PC?"), size: 14f, bold: true));
            v.Controls.Add(Para(L("Revive Display, its Start menu entry, its firewall rule, its settings, its saved passwords and its log are removed. Nothing else is touched.")));
            next.Text = L("Remove");
        }
        else if (name == L("Welcome"))
        {
            v.Controls.Add(Para(L("Install Revive Display on this PC"), size: 14f, bold: true));
            v.Controls.Add(Para(L("Revive Display uses an Intel iMac (2012 to 2020) with Revive Display as this PC's display: the picture, this PC's sound on the iMac's speakers, and the iMac's keyboard and mouse working this PC. Over an Ethernet cable, Wi‑Fi, or a Thunderbolt / USB4 cable.")));
            v.Controls.Add(Para(L("The installer puts the app into Program Files, adds it to the Start menu, and lets it through the Windows Firewall, so it can find the iMac on any connection.")));
            v.Controls.Add(Para(L("Free, with the full source code: revivedisplay.com"), Soft));
            if (Installed.Version is string old)
                v.Controls.Add(Para(string.Format(L("Revive Display %@ is installed now: it is replaced.").Replace("%@", "{0}"), old), Soft));
            next.Text = L("Continue");
        }
        else if (name == L("Options"))
        {
            v.Controls.Add(Para(L("Options"), size: 14f, bold: true));
            v.Controls.Add(Box(atLogin, L("Open Revive Display when you log in (it waits in the notification area: Win+Alt+F1 connects)")));
            v.Controls.Add(Box(onDesktop, L("Put a shortcut on the desktop")));
            v.Controls.Add(Para(string.Format(L("Installs into %@").Replace("%@", "{0}"), Installed.Dir), Soft, 9.5f));
            next.Text = L("Install");
        }
        else if (name == L("Install"))
        {
            v.Controls.Add(Para(uninstallMode ? L("Removing…") : L("Installing…"), size: 14f, bold: true));
            v.Controls.Add(bar);
            status.AutoSize = true; status.ForeColor = Soft; status.Margin = new Padding(0, 12, 0, 0); status.MaximumSize = new Size(640, 0);
            v.Controls.Add(status);
            next.Enabled = false; next.Text = L("Continue");
        }
        else if (name == L("Done"))
        {
            if (uninstallMode)
            {
                v.Controls.Add(Para(L("Revive Display is removed from this PC."), size: 14f, bold: true));
                next.Text = L("Close");
            }
            else
            {
                v.Controls.Add(Para(L("Revive Display is installed."), size: 14f, bold: true));
                v.Controls.Add(Para(L("Start the iMac with Revive Display, then press Win+Alt+F1 (or click the Revive Display icon next to the clock and choose Connect Now).")));
                v.Controls.Add(Para(L("To remove it later: Settings ▸ Apps ▸ Revive Display ▸ Uninstall."), Soft));
                v.Controls.Add(Box(openNow, L("Open Revive Display now")));
                next.Text = L("Close");
            }
        }
    }

    async void Next()
    {
        var name = pages[page];
        if (uninstallMode && page == 0)
        {
            body.Controls.Clear();
            var v = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, BackColor = Bg };
            v.Controls.Add(Para(L("Removing…"), size: 14f, bold: true)); v.Controls.Add(bar);
            status.AutoSize = true; status.ForeColor = Soft; v.Controls.Add(status);
            body.Controls.Add(v); next.Enabled = false; back.Visible = false;
            var err = await Task.Run(Uninstall);
            if (err != null) { Fail(err); return; }
            Show(1);
            return;
        }
        if (name == L("Options")) { Show(page + 1); await RunInstall(); return; }
        if (name == L("Done"))
        {
            if (!uninstallMode && openNow.Checked)
                try { Process.Start(new ProcessStartInfo(Installed.Exe) { UseShellExecute = true, WorkingDirectory = Installed.Dir }); } catch { }
            if (uninstallMode) SelfDelete();
            Close();
            return;
        }
        Show(page + 1);
    }

    void Fail(string err)
    {
        Write($"FAILED: {err}");
        body.Controls.Clear();
        var v = new FlowLayoutPanel { Dock = DockStyle.Fill, FlowDirection = FlowDirection.TopDown, WrapContents = false, BackColor = Bg };
        v.Controls.Add(Para(L("Something went wrong"), Warn, 14f, true));
        v.Controls.Add(Para(err));
        v.Controls.Add(Para(string.Format(L("Details: %@").Replace("%@", "{0}"), Installed.Log), Soft, 9.5f));
        body.Controls.Add(v);
        next.Text = L("Close"); next.Enabled = true; next.Click += (_, _) => Close();
    }

    void Progress(int pc, string what) => BeginInvoke(() => { bar.Value = Math.Clamp(pc, 0, 100); status.Text = what; Write(what); });

    static void Write(string line) { try { File.AppendAllText(Installed.Log, $"{DateTime.Now:yyyy-MM-dd HH:mm:ss} {line}\r\n"); } catch { } }

    async Task RunInstall()
    {
        bool login = atLogin.Checked, desk = onDesktop.Checked;
        var err = await Task.Run(() => Install(login, desk));
        if (err != null) { Fail(err); return; }
        Show(page + 1);
    }

    string Install(bool login, bool desktop)
    {
        try
        {
            Write($"=== Revive Display Setup {Ver}: install");
            Progress(5, L("Closing Revive Display…"));
            StopApp();

            Progress(15, L("Copying the app…"));
            Directory.CreateDirectory(Installed.Dir);
            using (var s = Assembly.GetExecutingAssembly().GetManifestResourceStream("payload.zip"))
            {
                if (s == null) return "the installer has no app inside (payload.zip missing)";
                using var zip = new ZipArchive(s, ZipArchiveMode.Read);
                int n = 0;
                foreach (var e in zip.Entries)
                {
                    if (string.IsNullOrEmpty(e.Name)) continue;
                    var dst = Path.Combine(Installed.Dir, e.FullName);
                    Directory.CreateDirectory(Path.GetDirectoryName(dst)!);
                    e.ExtractToFile(dst, true);
                    Progress(15 + 50 * ++n / Math.Max(1, zip.Entries.Count), string.Format(L("Copying %@…").Replace("%@", "{0}"), e.Name));
                }
            }
            File.Copy(Application.ExecutablePath, Installed.Uninstaller, true);

            Progress(66, L("Adding the iMac's screen to Windows…"));
            var vdd = Path.Combine(Installed.Dir, "Display");
            if (Directory.Exists(vdd))
            {
                var e = VirtualScreen.Install(vdd, Write);
                if (e != null) Write("virtual screen: " + e + " (the app sends this PC's own screen instead)");
            }

            Progress(70, L("Letting Revive Display through the Windows Firewall…"));
            Netsh($"advfirewall firewall delete rule name=\"{Installed.Rule}\"");
            var ok = Netsh($"advfirewall firewall add rule name=\"{Installed.Rule}\" dir=in action=allow program=\"{Installed.Exe}\" enable=yes profile=any")
                  && Netsh($"advfirewall firewall add rule name=\"{Installed.Rule}\" dir=out action=allow program=\"{Installed.Exe}\" enable=yes profile=any");
            if (!ok) Write("firewall rule: netsh failed (see above); the app still works where Windows allows it");

            Progress(80, L("Adding the Start menu entry…"));
            Shortcut(Installed.StartMenu);
            if (desktop) Shortcut(Installed.Desktop);

            using (var run = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run"))
            {
                if (login) run.SetValue("Revive Display", $"\"{Installed.Exe}\" --standby");
                else run.DeleteValue("Revive Display", false);
            }

            Progress(90, L("Adding Revive Display to Settings ▸ Apps…"));
            using (var k = Registry.LocalMachine.CreateSubKey(Installed.AppsKey))
            {
                k.SetValue("DisplayName", "Revive Display");
                k.SetValue("DisplayVersion", Ver);
                k.SetValue("Publisher", "Revive Display");
                k.SetValue("DisplayIcon", $"\"{Installed.Exe}\",0");
                k.SetValue("InstallLocation", Installed.Dir);
                k.SetValue("UninstallString", $"\"{Installed.Uninstaller}\" --uninstall");
                k.SetValue("URLInfoAbout", "https://revivedisplay.com");
                k.SetValue("HelpLink", "mailto:info@revivedisplay.com");
                k.SetValue("NoModify", 1, RegistryValueKind.DWord);
                k.SetValue("NoRepair", 1, RegistryValueKind.DWord);
                long kb = new DirectoryInfo(Installed.Dir).EnumerateFiles("*", SearchOption.AllDirectories).Sum(f => f.Length) / 1024;
                k.SetValue("EstimatedSize", (int)Math.Min(kb, int.MaxValue), RegistryValueKind.DWord);
            }
            Progress(100, L("Done."));
            return null;
        }
        catch (Exception e) { Write(e.ToString()); return e.Message; }
    }

    string Uninstall()
    {
        try
        {
            Write($"=== Revive Display Setup {Ver}: uninstall");
            Progress(10, L("Closing Revive Display…"));
            StopApp();
            Progress(30, L("Removing its settings…"));
            if (File.Exists(Installed.Exe))
            {
                // the app undoes its own changes (clamshell mode, Open at Login, settings, passwords, log)
                var p = Process.Start(new ProcessStartInfo(Installed.Exe, "--cleanup") { UseShellExecute = false, CreateNoWindow = true });
                p?.WaitForExit(15000);
            }
            using (var run = Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run", true)) run?.DeleteValue("Revive Display", false);
            Progress(45, L("Removing the iMac's screen from Windows…"));
            try { VirtualScreen.Remove(Write); } catch (Exception e) { Write("virtual screen: " + e.Message); }
            Progress(55, L("Removing the firewall rule…"));
            Netsh($"advfirewall firewall delete rule name=\"{Installed.Rule}\"");
            Progress(70, L("Removing the app…"));
            foreach (var f in new[] { Installed.StartMenu, Installed.Desktop }) try { File.Delete(f); } catch { }
            if (Directory.Exists(Installed.Dir))
                foreach (var f in Directory.EnumerateFiles(Installed.Dir, "*", SearchOption.AllDirectories))
                    if (!string.Equals(f, Application.ExecutablePath, StringComparison.OrdinalIgnoreCase)) try { File.Delete(f); } catch (Exception e) { Write($"{f}: {e.Message}"); }
            Registry.LocalMachine.DeleteSubKeyTree(Installed.AppsKey, false);
            Progress(100, L("Done."));
            return null;
        }
        catch (Exception e) { Write(e.ToString()); return e.Message; }
    }

    /// A running program can't delete itself: a short helper removes the uninstaller and the folder after it quits.
    static void SelfDelete()
    {
        if (!Application.ExecutablePath.StartsWith(Installed.Dir, StringComparison.OrdinalIgnoreCase)) return;
        var cmd = $"/c timeout /t 2 /nobreak >nul & del /f /q \"{Application.ExecutablePath}\" & rmdir \"{Installed.Dir}\"";
        try { Process.Start(new ProcessStartInfo("cmd.exe", cmd) { CreateNoWindow = true, UseShellExecute = false, WindowStyle = ProcessWindowStyle.Hidden }); } catch { }
    }

    static void StopApp()
    {
        foreach (var p in Process.GetProcessesByName("Revive Display"))
            try { p.Kill(true); p.WaitForExit(5000); } catch { }
        foreach (var p in Process.GetProcessesByName("ffmpeg"))
            try { if (p.MainModule?.FileName?.StartsWith(Installed.Dir, StringComparison.OrdinalIgnoreCase) == true) p.Kill(); } catch { }
    }

    static bool Netsh(string args)
    {
        try
        {
            var p = Process.Start(new ProcessStartInfo("netsh", args) { UseShellExecute = false, CreateNoWindow = true, RedirectStandardOutput = true, RedirectStandardError = true });
            var o = p!.StandardOutput.ReadToEnd() + p.StandardError.ReadToEnd(); p.WaitForExit();
            Write($"netsh {args}: {p.ExitCode} {o.Trim()}");
            return p.ExitCode == 0;
        }
        catch (Exception e) { Write($"netsh {args}: {e.Message}"); return false; }
    }

    static void Shortcut(string lnk)
    {
        // Windows' own shell object writes the .lnk (no extra library)
        var t = Type.GetTypeFromProgID("WScript.Shell");
        dynamic sh = Activator.CreateInstance(t!)!;
        dynamic s = sh.CreateShortcut(lnk);
        s.TargetPath = Installed.Exe;
        s.WorkingDirectory = Installed.Dir;
        s.IconLocation = Installed.Exe + ",0";
        s.Description = "Revive Display";
        s.Save();
    }
}
