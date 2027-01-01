using System.Diagnostics;
using System.Net;
using Microsoft.Win32;
using static ReviveDisplay.Strings;

namespace ReviveDisplay;

/// The tray icon and its menu (the same menu as the Mac app's, item for item), and the connection: find the iMac,
/// settings connection first (password), then keyboard and mouse, the picture and the sound. Anything dropping
/// ends all of it; it reconnects after 3 s. Win+Alt+F1 (or Ctrl+Alt+F1) does what ⌘⌥F1 does on a Mac.
sealed class App : ApplicationContext
{
    public static string Version => typeof(App).Assembly.GetName().Version?.ToString(3) ?? "0";
    const string ReleasesPage = "https://github.com/revivedisplay/revive-display-windows/releases";
    const string UpdateManifest = "https://github.com/revivedisplay/revive-display-windows/releases/latest/download/revive-display-windows-update.json";

    readonly Settings settings = Settings.Load();
    readonly NotifyIcon tray = new();
    readonly ContextMenuStrip menu = new();
    readonly System.Windows.Forms.Control ui = new();
    readonly Hotkey hotkey = new();
    readonly ToolStripMenuItem linkItem = new() { Enabled = false };
    readonly ToolStripMenuItem connectNowItem = new(L("Connect Now"));
    readonly ToolStripMenuItem titleItem = new() { Enabled = false };
    readonly TrackBar slider = new() { Minimum = 0, Maximum = 100, TickStyle = TickStyle.None, Width = 210, Value = 70 };
    readonly ToolStripMenuItem sleepItem = new(L("Sleep iMac Display"));
    readonly ToolStripMenuItem clamItem = new(L("Clamshell Mode"));
    readonly ToolStripMenuItem connMenu = new(L("Connection"));
    readonly ToolStripMenuItem wifiItem = new(L("iMac Wi-Fi…"));
    readonly ToolStripMenuItem drivesMenu = new(L("Drives"));
    readonly ToolStripMenuItem drivesItem = new(L("Open the iMac's Drives on This PC"));
    readonly ToolStripMenuItem soundMenu = new(L("Sound & Camera"));
    readonly Dictionary<string, ToolStripMenuItem> switches = new();
    readonly ToolStripMenuItem airPwItem = new(L("Set AirPlay Password…"));
    readonly ToolStripMenuItem pinItem = new(L("Set AirPlay Code…"));
    readonly ToolStripMenuItem imacMenu = new("iMac");
    readonly ToolStripMenuItem renameItem = new();
    readonly ToolStripMenuItem passwordItem = new(L("Set iMac Password…"));
    readonly ToolStripMenuItem autoBootItem = new(L("Start Revive Display Automatically")) { Enabled = false };
    readonly ToolStripMenuItem upMenu = new(L("Updates"));
    readonly ToolStripMenuItem upStatus = new() { Enabled = false };
    readonly ToolStripMenuItem upVersions = new() { Enabled = false };
    readonly ToolStripMenuItem taskbarItem = new(L("Show in Taskbar"));
    readonly ToolStripMenuItem loginItem = new(L("Open at Login"));
    readonly ToolStripMenuItem guidanceItem = new(L("Spoken Guidance"));
    readonly System.Windows.Forms.Timer brightnessTimer = new() { Interval = 60 };
    Form taskbarButton;
    int? pendingBrightness;
    List<string> driveNames = new();

    volatile bool wanted;                  // connected (or connecting) to the iMac; standby when off
    volatile bool speak;                   // Win+Alt+F1 used: every step is said out loud
    Control control;
    Picture picture;
    InputReceiver input;
    Sound sound;
    IPAddress imacAddress;
    string linkKind = "";
    bool imacAsleep, clamOn;
    readonly AutoResetEvent wake = new(false);

    public App(string[] args)
    {
        ui.CreateControl();
        // Opened at login: standby (Win+Alt+F1 or Connect Now connects). Opened by hand: connects at once, like the Mac app.
        wanted = !args.Contains("--standby");
        BuildMenu();
        tray.Icon = Icon.ExtractAssociatedIcon(Application.ExecutablePath) ?? SystemIcons.Application;
        tray.ContextMenuStrip = menu;
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) ShowMenu(); };
        tray.Visible = true;
        brightnessTimer.Tick += (_, _) =>
        {
            if (pendingBrightness is int v) { pendingBrightness = null; control?.Send($"brightness {v}"); }
        };
        brightnessTimer.Start();
        hotkey.Pressed += () => OnUI(ForceOntoIMac);
        hotkey.Nudge += d => OnUI(() => NudgeDelay(d));
        Log.Write("shortcut: " + (hotkey.Register() ?? "none could be registered"));
        SystemEvents.PowerModeChanged += (_, e) =>
        {
            if (e.Mode == PowerModes.Suspend) control?.Send("sleep");
            if (e.Mode == PowerModes.Resume) { control?.Send("wake"); wake.Set(); }
        };
        if (settings.ShowInTaskbar) SetTaskbarButton(true);
        RefreshLink();
        new Thread(Run) { IsBackground = true, Name = "connection" }.Start();
        _ = CheckUpdates(quiet: true);
    }

    // MARK: menu (the Mac menu's order)

    void BuildMenu()
    {
        menu.Items.Add(linkItem);
        connectNowItem.Click += (_, _) => { wanted = true; wake.Set(); RefreshLink(); };
        menu.Items.Add(connectNowItem);
        menu.Items.Add(new ToolStripSeparator());
        titleItem.Text = L("%@ brightness", settings.IMacName);
        menu.Items.Add(titleItem);
        slider.Scroll += (_, _) => pendingBrightness = slider.Value;
        menu.Items.Add(new ToolStripControlHost(slider) { AutoSize = false, Width = 230, Height = 30 });
        menu.Items.Add(new ToolStripSeparator());

        sleepItem.Click += (_, _) => SetIMacAsleep(!imacAsleep);
        menu.Items.Add(sleepItem);
        clamItem.ToolTipText = L("This laptop keeps running with its lid closed, on the iMac's screen (with the iMac's keyboard and mouse).");
        clamItem.Click += (_, _) => { if (Lid.Set(!clamOn)) clamOn = !clamOn; clamItem.Checked = clamOn; };
        clamItem.Visible = SystemInformation.PowerStatus.BatteryChargeStatus != BatteryChargeStatus.NoSystemBattery;
        menu.Items.Add(clamItem);
        menu.Items.Add(new ToolStripSeparator());

        // Connection: which link, and which of this PC's screens is sent
        foreach (var (mode, title) in new[] {
            ("auto", L("Automatic (Thunderbolt 3, Ethernet cable, Thunderbolt 2, then Wi-Fi)")),
            ("Thunderbolt", L("Thunderbolt only")), ("Ethernet", L("Ethernet cable only")), ("Wi-Fi", L("Wi-Fi only")) })
        {
            var i = new ToolStripMenuItem(title) { Checked = settings.Link == mode, Tag = mode };
            i.Click += (_, _) =>
            {
                settings.Link = mode; settings.Save();
                foreach (var o in connMenu.DropDownItems.OfType<ToolStripMenuItem>().Where(x => x.Tag is string)) o.Checked = (string)o.Tag == mode;
                Restart();
            };
            connMenu.DropDownItems.Add(i);
        }
        connMenu.DropDownItems.Add(new ToolStripSeparator());
        var screenMenu = new ToolStripMenuItem(L("Screen Shown on the iMac"));
        screenMenu.DropDownOpening += (_, _) => FillScreens(screenMenu);
        FillScreens(screenMenu);
        connMenu.DropDownItems.Add(screenMenu);
        connMenu.DropDownItems.Add(L("Connect to Address…"), null, (_, _) => ConnectToAddress());
        connMenu.DropDownItems.Add(new ToolStripSeparator());
        wifiItem.Click += (_, _) => ChangeWifi();
        connMenu.DropDownItems.Add(wifiItem);
        menu.Items.Add(connMenu);

        drivesItem.Checked = settings.OpenDrives;
        drivesItem.Click += (_, _) => { settings.OpenDrives = !settings.OpenDrives; drivesItem.Checked = settings.OpenDrives; settings.Save(); if (settings.OpenDrives) OpenDrives(); };
        RefreshDrives();
        menu.Items.Add(drivesMenu);

        foreach (var (key, title) in new[] { ("speakers", L("Speakers")), ("mic", L("Microphones")), ("camera", L("Camera")) })
        {
            var i = new ToolStripMenuItem(title) { Enabled = false, Checked = true };
            i.Click += (_, _) => control?.Send($"set {key} {(i.Checked ? "off" : "on")}");
            switches[key] = i;
            soundMenu.DropDownItems.Add(i);
        }
        soundMenu.DropDownItems.Add(new ToolStripSeparator());
        var pcSound = new ToolStripMenuItem(L("This PC's Sound on the iMac")) { Checked = settings.Sound };
        pcSound.Click += (_, _) => { settings.Sound = !settings.Sound; pcSound.Checked = settings.Sound; settings.Save(); Restart(); };
        soundMenu.DropDownItems.Add(pcSound);
        // Decoding ▸ where the iMac turns the stream back into pictures (the user's choice: speed or sharpness)
        var decMenu = new ToolStripMenuItem(L("Decoding"));
        foreach (var (key, title) in new[] { ("gpu", L("Graphics Chip")), ("cpu", L("Processor")) })
        {
            var it = new ToolStripMenuItem(title) { Checked = settings.Decoding == key };
            it.Click += (_, _) =>
            {
                if (settings.Decoding == key) return;
                settings.Decoding = key; settings.Save();
                foreach (ToolStripMenuItem o in decMenu.DropDownItems) o.Checked = o == it;
                Log.Write($"decoding: {key}");
                Restart();
            };
            decMenu.DropDownItems.Add(it);
        }
        // the iMac's microphones on this PC: through VB-Audio Virtual Cable (Windows needs a signed driver for a microphone)
        var micItem = new ToolStripMenuItem(L("iMac Microphone on This PC")) { Checked = settings.Mic };
        micItem.Click += (_, _) =>
        {
            if (!settings.Mic && Sound.CableInput() == null)
            {
                var r = MessageBox.Show(L("Windows needs a virtual microphone for this: install VB-Audio Virtual Cable (free) from vb-audio.com, then turn this on again. In your apps, choose \"CABLE Output\" as the microphone."),
                    L("iMac Microphone on This PC"), MessageBoxButtons.OKCancel, MessageBoxIcon.Information);
                if (r == DialogResult.OK) Open("https://vb-audio.com/Cable/");
                return;
            }
            settings.Mic = !settings.Mic; micItem.Checked = settings.Mic; settings.Save(); Restart();
        };
        soundMenu.DropDownItems.Add(micItem);
        // the picture takes longer to reach the iMac than the sound: the sound waits this long (lip sync)
        var delay = new ToolStripMenuItem(L("Sound Delay"));
        delayMenu = delay;
        // above 0: the sound waits (it was early); below 0: the picture waits (the sound was late)
        // up to +300 ms: a video player times its picture to this PC's own speakers, which can be well over 100 ms
        // behind the sound Windows hands us (2026-12-16: +150 ms close but not right on the Lenovo)
        foreach (var ms in new[] { -300, -250, -200, -150, -100, -50, 0, 50, 100, 120, 140, 160, 180, 200, 220, 240, 260, 280, 300 })   // ±300 ms (Mike)
        {
            var it = new ToolStripMenuItem(ms > 0 ? $"+{ms} ms" : $"{ms} ms") { Checked = settings.SoundDelayMs == ms };
            it.Click += (_, _) =>
            {
                settings.SoundDelayMs = ms; settings.Save();
                foreach (ToolStripMenuItem o in delay.DropDownItems) o.Checked = o == it;
                ApplyDelay();
            };
            delay.DropDownItems.Add(it);
        }
        soundMenu.DropDownItems.Add(delay);
        menu.Items.Add(soundMenu);
        menu.Items.Add(decMenu);     // after Sound & Camera, as on the Mac

        var air = new ToolStripMenuItem(L("AirPlay"));
        airPwItem.Click += (_, _) => SetAirPlayPassword();
        air.DropDownItems.Add(airPwItem);
        pinItem.Click += (_, _) => SetAirPlayCode();
        air.DropDownItems.Add(pinItem);
        menu.Items.Add(air);

        renameItem.Click += (_, _) => Rename();
        imacMenu.DropDownItems.Add(renameItem);
        passwordItem.Click += (_, _) => SetPassword();
        imacMenu.DropDownItems.Add(passwordItem);
        imacMenu.DropDownItems.Add(new ToolStripSeparator());
        autoBootItem.Click += (_, _) => control?.Send($"bootauto {(autoBootItem.Checked ? "off" : "on")}");
        imacMenu.DropDownItems.Add(autoBootItem);
        imacMenu.DropDownItems.Add(L("Restart iMac into macOS…"), null, (_, _) => RestartIntoMacOS());
        menu.Items.Add(imacMenu);
        ShowName();
        menu.Items.Add(new ToolStripSeparator());

        upMenu.DropDownItems.Add(upStatus);
        upMenu.DropDownItems.Add(upVersions);
        upMenu.DropDownItems.Add(new ToolStripSeparator());
        upMenu.DropDownItems.Add(L("Check Now"), null, (_, _) => _ = CheckUpdates(quiet: false));
        var upAuto = new ToolStripMenuItem(L("Check Automatically")) { Checked = settings.CheckUpdates };
        upAuto.Click += (_, _) => { settings.CheckUpdates = !settings.CheckUpdates; upAuto.Checked = settings.CheckUpdates; settings.Save(); };
        upMenu.DropDownItems.Add(upAuto);
        upMenu.DropDownItems.Add(L("Open Releases Page"), null, (_, _) => Open(ReleasesPage));
        RefreshUpdates(null);
        menu.Items.Add(upMenu);
        menu.Items.Add(L("Buy Me a Coffee…"), null, (_, _) => Open("https://buymeacoffee.com/revivedisplay"));
        menu.Items.Add(L("Send Logs To Dev…"), null, (_, _) => SendLogs.Compose(settings.IMacName, control));
        taskbarItem.Checked = settings.ShowInTaskbar;
        taskbarItem.Click += (_, _) => { settings.ShowInTaskbar = !settings.ShowInTaskbar; taskbarItem.Checked = settings.ShowInTaskbar; settings.Save(); SetTaskbarButton(settings.ShowInTaskbar); };
        menu.Items.Add(taskbarItem);
        loginItem.Checked = OpenAtLogin;
        loginItem.Click += (_, _) => { OpenAtLogin = !OpenAtLogin; loginItem.Checked = OpenAtLogin; };
        menu.Items.Add(loginItem);
        var sh = new ToolStripMenuItem(L("Shortcuts"));
        foreach (var (keys, what) in new[] { ("Win+Alt+F1", L("Everything onto the iMac (works without seeing the screen)")),
                                             ("Ctrl+Alt+F1", L("The same, if Win+Alt+F1 is taken")),
                                             ("Win+P", L("Duplicate or extend displays (Windows)")),
                                             ("Ctrl+Alt+Win +/-", L("Sound Delay 10 ms later / earlier")) })
            sh.DropDownItems.Add(new ToolStripMenuItem($"{keys}   {what}") { Enabled = false });
        sh.DropDownItems.Add(new ToolStripSeparator());
        guidanceItem.Checked = settings.SpokenGuidance;
        guidanceItem.Click += (_, _) => { settings.SpokenGuidance = !settings.SpokenGuidance; guidanceItem.Checked = settings.SpokenGuidance; settings.Save(); };
        sh.DropDownItems.Add(guidanceItem);
        // the iMac's Apple keyboard with Mac shortcuts (⌘C, ⌘Tab, ⌥← …): MacKeys.cs
        var macKeys = new ToolStripMenuItem(L("Mac Keyboard Shortcuts")) { Checked = settings.MacKeys };
        macKeys.Click += (_, _) => { settings.MacKeys = !settings.MacKeys; macKeys.Checked = settings.MacKeys; settings.Save(); if (input != null) input.MacKeysOn = settings.MacKeys; };
        sh.DropDownItems.Add(macKeys);
        menu.Items.Add(sh);
        menu.Items.Add(new ToolStripSeparator());
        // PC only: a Revive Display drive for an iMac, and the uninstaller (the Mac has these in its installer and menu)
        menu.Items.Add(L("Make a Revive Display Drive…"), null, (_, _) => DriveMaker.Open(settings));
        menu.Items.Add(L("Uninstall Revive Display…"), null, (_, _) => Uninstaller.Run(this));
        menu.Items.Add(new ToolStripSeparator());
        menu.Items.Add(new ToolStripMenuItem(L("Version %@", Version)) { Enabled = false });   // as on the Mac, above Quit
        menu.Items.Add(L("Quit Revive Display"), null, (_, _) => Quit());
    }

    void ShowMenu()
    {
        typeof(NotifyIcon).GetMethod("ShowContextMenu", System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)?.Invoke(tray, null);
    }

    public void Quit()
    {
        wanted = false;
        Disconnect();
        if (clamOn) Lid.Set(false);
        hotkey.Dispose();
        tray.Visible = false;
        Application.Exit();
    }

    void FillScreens(ToolStripMenuItem m)
    {
        m.DropDownItems.Clear();
        var screens = Screen.AllScreens;
        for (int i = 0; i < screens.Length; i++)
        {
            int k = i;
            var s = screens[i];
            var item = new ToolStripMenuItem($"{i + 1}: {s.Bounds.Width}×{s.Bounds.Height}{(s.Primary ? " " + L("(main)") : "")}") { Checked = settings.Screen == i };
            item.Click += (_, _) => { settings.Screen = k; settings.Save(); Restart(); };
            m.DropDownItems.Add(item);
        }
    }

    /// "Show in Taskbar": a taskbar button that opens the same menu (for a full notification area).
    void SetTaskbarButton(bool on)
    {
        if (!on) { taskbarButton?.Close(); taskbarButton = null; return; }
        if (taskbarButton != null) return;
        taskbarButton = new Form { Text = "Revive Display", ShowInTaskbar = true, WindowState = FormWindowState.Minimized,
                                   Icon = tray.Icon, FormBorderStyle = FormBorderStyle.FixedToolWindow, Opacity = 0 };
        taskbarButton.Resize += (_, _) =>
        {
            if (taskbarButton.WindowState != FormWindowState.Minimized)
            {
                taskbarButton.WindowState = FormWindowState.Minimized;
                menu.Show(Cursor.Position);
            }
        };
        taskbarButton.FormClosing += (s, e) => { if (settings.ShowInTaskbar && e.CloseReason == CloseReason.UserClosing) e.Cancel = true; };
        taskbarButton.Show();
    }

    static bool OpenAtLogin
    {
        get => Registry.CurrentUser.OpenSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run")?.GetValue("Revive Display") != null;
        set
        {
            using var k = Registry.CurrentUser.CreateSubKey(@"Software\Microsoft\Windows\CurrentVersion\Run");
            if (value) k.SetValue("Revive Display", $"\"{Application.ExecutablePath}\" --standby");
            else k.DeleteValue("Revive Display", false);
        }
    }

    static void Open(string url) { try { Process.Start(new ProcessStartInfo(url) { UseShellExecute = true }); } catch { } }
    void OnUI(Action a) { if (ui.IsHandleCreated) ui.BeginInvoke(a); }

    void RefreshLink()
    {
        OnUI(() =>
        {
            connectNowItem.Visible = !wanted;
            var t = !wanted ? L("Standby · Win+Alt+F1 connects")
                  : string.IsNullOrEmpty(linkKind) || control == null ? L("%@: not connected", settings.IMacName)
                  : $"{settings.IMacName} · {linkKind}";
            linkItem.Text = t;
            var tip = L("Revive Display: %@", t);
            tray.Text = tip.Length > 63 ? tip[..63] : tip;
        });
    }

    void ShowName()
    {
        var n = settings.IMacName;
        titleItem.Text = L("%@ brightness", n);
        imacMenu.Text = n;
        renameItem.Text = L("Rename %@…", n);
    }

    void RefreshDrives()
    {
        drivesMenu.DropDownItems.Clear();
        drivesMenu.DropDownItems.Add(drivesItem);
        drivesMenu.DropDownItems.Add(new ToolStripSeparator());
        if (driveNames.Count == 0) drivesMenu.DropDownItems.Add(new ToolStripMenuItem(L("No drives on the iMac")) { Enabled = false });
        foreach (var n in driveNames)
            drivesMenu.DropDownItems.Add(n, null, (_, _) => { if (imacAddress != null) Open($@"\\{imacAddress}\{n}"); });
    }

    void OpenDrives()
    {
        if (imacAddress != null && driveNames.Count > 0) Open($@"\\{imacAddress}");
    }

    // MARK: Win+Alt+F1 (the Mac's ⌘⌥F1)

    /// Everything onto the iMac: connects (from standby too), shows this PC's screen there, sends the sound, and
    /// says each step out loud (the user may not see any screen). Pressed again while connected: back to standby.
    void ForceOntoIMac()
    {
        speak = true;
        if (wanted && picture != null)
        {
            wanted = false;
            Disconnect();
            Say(L("Revive Display is off. Press Windows Alt F1 to connect again."));
            RefreshLink();
            return;
        }
        System.Media.SystemSounds.Asterisk.Play();
        Say(L("Searching for your iMac with Revive Display."));
        wanted = true;
        settings.Sound = true;
        wake.Set();
        RefreshLink();
    }

    void Say(string text)
    {
        if (!settings.SpokenGuidance) { Log.Write($"say (guidance off): {text}"); return; }
        Log.Write($"say: {text}");
        new Thread(() =>
        {
            try { dynamic v = Activator.CreateInstance(Type.GetTypeFromProgID("SAPI.SpVoice")!); v.Speak(text, 1); Thread.Sleep(8000); }
            catch (Exception e) { Log.Write($"speech: {e.Message}"); }
        }) { IsBackground = true }.Start();
    }

    // MARK: connection (worker thread)

    void Run()
    {
        while (true)
        {
            if (!wanted) { RefreshLink(); wake.WaitOne(); continue; }
            try { Connect(); }
            catch (Exception e) { Log.Write($"connect: {e.Message}"); }
            Disconnect();
            wake.WaitOne(3000);
        }
    }

    void Connect()
    {
        IPAddress addr;
        string name;
        if (!string.IsNullOrWhiteSpace(settings.Host))
        {
            addr = Dns.GetHostAddresses(settings.Host).First(a => a.AddressFamily == System.Net.Sockets.AddressFamily.InterNetwork);
            name = settings.IMacName; linkKind = settings.Host;
        }
        else
        {
            var any = Discovery.Browse();
            var all = any.Where(f => settings.Link == "auto" || f.Link == settings.Link).ToList();
            // the chosen connection (Connection menu) has no iMac, but another link does: use that one rather than
            // never connecting (2026-12-16: "Thunderbolt" was picked on a PC with only an Ethernet cable)
            if (all.Count == 0 && any.Count > 0) { Log.Write($"no iMac over {settings.Link}: using {any[0].Link}"); all = any; }
            if (all.Count == 0) { RefreshLink(); return; }
            var f = all.FirstOrDefault(x => x.Name == settings.IMacName && x.Rank == all[0].Rank) ?? all[0];
            addr = f.Address; name = f.Name; linkKind = f.Link;
            Log.Write($"found: {string.Join(", ", all.Select(x => $"{x.Name} at {x.Address} ({x.Link})"))}");
        }
        Rename(name);
        var done = new ManualResetEventSlim();
        var c = new Control(addr)
        {
            SavedPassword = () => settings.GetPassword(settings.IMacName),
            AskPassword = wrong =>
            {
                if (speak) Say(wrong ? L("Wrong password. Type the password for %@ again and press Return.", settings.IMacName)
                                     : L("%@ needs its password. Type it and press Return.", settings.IMacName));
                string r = null;
                ui.Invoke(() => r = Prompt(wrong ? L("Wrong password for %@. Try again:", settings.IMacName) : L("%@ needs its password:", settings.IMacName), "", secret: true));
                return r;
            },
            PasswordAccepted = pw => settings.SetPassword(settings.IMacName, pw),
        };
        c.Line += OnLine;
        c.Closed += () => done.Set();
        control = c;
        imacAddress = addr;
        c.Start();
        var until = DateTime.UtcNow.AddSeconds(120);
        while (!c.Authed && !done.IsSet && DateTime.UtcNow < until) Thread.Sleep(100);
        if (!c.Authed) return;
        RefreshLink();
        c.Send("wifistatus");
        Log.Write($"connected to {name} at {addr} ({linkKind})");
        input = new InputReceiver(addr) { MacKeysOn = settings.MacKeys, Nudge = d => OnUI(() => NudgeDelay(d)), Brightness = d => OnUI(() => { slider.Value = Math.Clamp(slider.Value + d, 0, 100); pendingBrightness = slider.Value; }) };
        try { input.Start(); } catch (Exception e) { Log.Write($"keyboard and mouse: {e.Message}"); }
        picture = new Picture(addr, settings);
        picture.Output = ScreenOn();
        picture.DelayMs = Math.Max(0, -settings.SoundDelayMs);
        picture.Stopped += () => done.Set();
        if (!picture.Start()) { done.Wait(30000); return; }
        if (settings.Sound) { sound = new Sound(addr) { MicOn = settings.Mic }; sound.SetDelay(Math.Max(0, settings.SoundDelayMs)); try { sound.Start(); } catch (Exception e) { Log.Write($"sound: {e.Message}"); } }
        if (speak) { System.Media.SystemSounds.Asterisk.Play(); Say(L("Everything is on %@.", name)); speak = false; }
        if (settings.OpenDrives) OnUI(() => { if (driveNames.Count > 0) OpenDrives(); });
        long last = 0;
        while (!done.Wait(3000))
        {
            c.Send("disks");
            long now = Interlocked.Read(ref picture.SentBytes);
            last = now;
        }
    }

    /// The iMac's own screen on this PC (the installer's virtual screen driver): switched on now, found among
    /// Windows' screens, and sent. Without the driver, or if it doesn't show up: this PC's screen, as before.
    int ScreenOn()
    {
        var name = VirtualMonitor.Name();
        if (name == null) { Log.Write("no virtual screen driver: sending this PC's screen"); return -1; }
        // Decoding ▸ graphics chip: 2048 x 1152 (the most the iMac's video decoder takes); processor: 2560 x 1440
        var (w, h) = PictureSize(settings.Panel, settings.Decoding == "gpu");
        shownSize = (w, h);
        {
            var e = VirtualMonitor.Set(name, true, w, h);
            if (e != null) { Log.Write($"virtual screen: can't attach at {w} x {h} ({e}): sending this PC's screen"); return -1; }
        }
        screenOn = true;
        for (int t = 0; t < 10; t++)
        {
            int o = Picture.FindOutput(w, h);
            if (o >= 0)
            {
                Log.Write($"virtual screen: on ({name}, screen {o}, {w} x {h})");
                // the same scaling as this PC's own screen, else windows flash while they move across
                try { Log.Write("virtual screen scale: " + DisplayScale.MatchMain("VDD")); } catch (Exception e) { Log.Write($"virtual screen scale: {e.Message}"); }
                return o;
            }
            Thread.Sleep(1000);
        }
        Log.Write("virtual screen: attached but not found: sending this PC's screen");
        return -1;
    }

    volatile bool screenOn;
    (int, int) shownSize;

    /// The picture's size for an iMac panel (the iMac says "panel WxH" when we connect): 27" 5K 2560x1440 (2x;
    /// graphics chip 2048x1152), 21.5" 4K 2048x1152 (2x), 27" 2012-13 2560x1440 (1:1; chip 2048x1152),
    /// 21.5" 1080p 1920x1080 (1:1). The same rule as the Mac app.
    static (int, int) PictureSize(string panel, bool gpu) => panel switch
    {
        "4096x2304" => (2048, 1152),
        "1920x1080" => (1920, 1080),
        _ => gpu ? (2048, 1152) : (2560, 1440),
    };

    ToolStripMenuItem delayMenu;

    /// Ctrl+Alt+Win + / − (and ⌃⌥⌘ + / − on the iMac's keyboard): Sound Delay ±10 ms, −300 … +300, shown briefly.
    void NudgeDelay(int by)
    {
        int ms = Math.Clamp(settings.SoundDelayMs + by, -300, 300);
        settings.SoundDelayMs = ms; settings.Save();
        if (delayMenu != null)
            foreach (ToolStripMenuItem o in delayMenu.DropDownItems) o.Checked = o.Text == (ms > 0 ? $"+{ms} ms" : $"{ms} ms");
        ApplyDelay();
        tray.ShowBalloonTip(1200, L("Sound Delay"), ms > 0 ? $"+{ms} ms" : $"{ms} ms", ToolTipIcon.None);
    }

    /// Sound Delay: above 0 the sound is held back, below 0 the picture.
    void ApplyDelay()
    {
        int ms = settings.SoundDelayMs;
        sound?.SetDelay(Math.Max(0, ms));
        if (picture != null) picture.DelayMs = Math.Max(0, -ms);
        Log.Write($"lip sync: {(ms >= 0 ? $"sound waits {ms} ms" : $"picture waits {-ms} ms")}");
    }

    void ScreenOff()
    {
        if (!screenOn) return;
        screenOn = false;
        var name = VirtualMonitor.Name();
        if (name != null) Log.Write("virtual screen: off " + (VirtualMonitor.Set(name, false) ?? ""));
    }

    void Disconnect()
    {
        sound?.Dispose(); sound = null;
        picture?.Dispose(); picture = null;
        ScreenOff();
        input?.Dispose(); input = null;
        control?.Dispose(); control = null;
        RefreshLink();
    }

    void Restart() { Disconnect(); wake.Set(); }

    void OnLine(string line)
    {
        if (line.StartsWith("brightness ") && int.TryParse(line[11..], out var b))
            OnUI(() => slider.Value = Math.Clamp(b, 0, 100));
        else if (line.StartsWith("name ") && Control.Unhex(line[5..]) is string n)
            Rename(n);
        else if (line == "password yes" || line == "password no")
            OnUI(() => passwordItem.Text = line == "password yes" ? L("Change iMac Password…") : L("Set iMac Password…"));
        else if (line == "airplay code yes" || line == "airplay code no")
            OnUI(() => pinItem.Text = line == "airplay code yes" ? L("Change AirPlay Code…") : L("Set AirPlay Code…"));
        else if (line.StartsWith("airplay password "))
            OnUI(() => airPwItem.Text = line.EndsWith(" set") ? L("Change AirPlay Password…") : L("Set AirPlay Password…"));
        else if (line.StartsWith("boot "))
            OnUI(() => { autoBootItem.Enabled = true; autoBootItem.Checked = line.Contains("auto=on"); });
        else if (line.StartsWith("panel "))
        {
            var panel = line[6..].Trim();
            bool changed = settings.Panel != panel;
            settings.Panel = panel; settings.Save();
            // already showing a picture of the wrong size (another iMac model): again with the right one
            if (changed && screenOn && shownSize != PictureSize(panel, settings.Decoding == "gpu")) { Log.Write($"iMac panel {panel}: new picture size"); Restart(); }
        }
        else if (line.StartsWith("version "))
            OnUI(() => { imacVersion = line[8..]; RefreshUpdates(null); });
        else if (line.StartsWith("settings "))
        {
            var vals = line[9..].Split(' ').Select(kv => kv.Split('=')).Where(p => p.Length == 2).ToDictionary(p => p[0], p => p[1] == "on");
            OnUI(() => { foreach (var (k, i) in switches) { i.Enabled = true; i.Checked = !vals.TryGetValue(k, out var on) || on; } });
        }
        else if (line.StartsWith("disks"))
        {
            var names = line.Split('\t', StringSplitOptions.RemoveEmptyEntries).Skip(1)
                .Where(x => x.Length <= 120 && !x.Contains('/') && !x.Contains('\\') && !x.Contains("..") && !x.StartsWith(".")).ToList();
            if (!names.SequenceEqual(driveNames)) OnUI(() => { driveNames = names; RefreshDrives(); });
        }
        else if (line.StartsWith("wifi status "))
        {
            var p = line.Split(' ');
            var ssid = p.Length > 2 && p[2] != "-" ? Control.Unhex(p[2]) : null;
            var ip = p.Length > 3 && p[3] != "-" ? p[3] : null;
            OnUI(() => wifiItem.Text = ssid != null ? L("iMac Wi-Fi: %@…", ssid + (ip != null ? $" ({ip})" : "")) : L("iMac Wi-Fi…"));
        }
        else if (line.StartsWith("wifi networks") && wifiScanAsked)
        {
            wifiScanAsked = false;
            var nets = line.Split('\t').Skip(1).Select(f => f.Split(',')).Where(p => p.Length >= 4)
                .Select(p => (name: Control.Unhex(p[0]), secured: p[1] != "open", now: p[3] == "1")).Where(x => x.name != null).ToList();
            OnUI(() => ShowWifiDialog(nets));
        }
        else if (line.StartsWith("wifi connected ") || line.StartsWith("wifi failed "))
        {
            bool ok = line.StartsWith("wifi connected ");
            control?.Send("wifistatus");
            OnUI(() => MessageBox.Show(ok ? L("Address %@. AirPlay and Revive Display now work over Wi-Fi too.", line[15..]) : line[12..],
                ok ? L("%@ is on Wi-Fi", settings.IMacName) : L("%@ couldn't join the Wi-Fi", settings.IMacName)));
        }
        else if (line == "setpw ok")
            OnUI(() => MessageBox.Show(L("Other computers need it to use %@. This PC keeps it, encrypted for your Windows account.", settings.IMacName), L("%@'s password is set", settings.IMacName)));
        else if (line == "setpin ok")
            OnUI(() => MessageBox.Show(L("AirPlay to %@ restarts once to use it.", settings.IMacName), L("AirPlay code saved")));
        else if (line == "setpw failed" || line == "setpin failed")
            OnUI(() => MessageBox.Show(L("%@ didn't take the change", settings.IMacName), "Revive Display"));
        else if (line == "restartmacos failed")
            OnUI(() => MessageBox.Show(L("Restart the iMac and hold the Option key, then pick macOS."), L("%@ can't pick macOS by itself", settings.IMacName)));
    }

    void Rename(string name)
    {
        if (name == settings.IMacName) { OnUI(ShowName); return; }
        var pw = settings.GetPassword(settings.IMacName);       // the saved password follows the name
        if (pw != null) settings.SetPassword(name, pw);
        settings.IMacName = name; settings.Save();
        OnUI(() => { ShowName(); RefreshLink(); });
    }

    void SetIMacAsleep(bool asleep)
    {
        imacAsleep = asleep;
        sleepItem.Text = asleep ? L("Wake iMac Display") : L("Sleep iMac Display");
        control?.Send(asleep ? "sleep" : "wake");
    }

    // MARK: updates (offered, never installed by themselves)

    string imacVersion;
    string available;
    void RefreshUpdates(string status)
    {
        upStatus.Text = status ?? (available != null ? L("Update available: %@", available) : L("Check for updates to see what's new."));
        upVersions.Text = $"Revive Display {Version} · {settings.IMacName}: Revive Display {imacVersion ?? "–"}";
        upMenu.Text = available != null ? L("Updates (available)") : L("Updates");
    }

    async Task CheckUpdates(bool quiet)
    {
        if (quiet && (!settings.CheckUpdates || (DateTime.UtcNow - settings.LastUpdateCheck).TotalHours < 20)) return;
        try
        {
            using var http = new HttpClient { Timeout = TimeSpan.FromSeconds(15) };
            var r = await http.GetAsync(UpdateManifest);
            settings.LastUpdateCheck = DateTime.UtcNow; settings.Save();
            if (!r.IsSuccessStatusCode)
            {
                var why = r.StatusCode == HttpStatusCode.NotFound ? L("No release published yet.") : L("The server answered %@.", ((int)r.StatusCode).ToString());
                OnUI(() => RefreshUpdates(L("Couldn't check for updates.") + " " + why));
                if (!quiet) OnUI(() => MessageBox.Show(why, L("Couldn't check for updates.")));
                return;
            }
            var j = System.Text.Json.JsonDocument.Parse(await r.Content.ReadAsStringAsync()).RootElement;
            var v = j.GetProperty("version").GetString();
            if (new Version(v) > new Version(Version))
            {
                available = v;
                OnUI(() => RefreshUpdates(null));
                if (!quiet && MessageBox.Show(L("You have %@. Nothing is installed unless you choose to.", Version), L("Update available: %@", v), MessageBoxButtons.OKCancel) == DialogResult.OK)
                    Open(j.TryGetProperty("url", out var u) ? u.GetString() : ReleasesPage);
            }
            else
            {
                OnUI(() => RefreshUpdates(L("You have the latest version.")));
                if (!quiet) OnUI(() => MessageBox.Show(L("Revive Display %@", Version), L("You have the latest version.")));
            }
        }
        catch (Exception e)
        {
            OnUI(() => RefreshUpdates(L("Couldn't check for updates.")));
            if (!quiet) OnUI(() => MessageBox.Show(e.Message, L("Couldn't check for updates.")));
        }
    }

    // MARK: dialogs (UI thread)

    bool NotConnected()
    {
        if (control?.Authed == true) return false;
        MessageBox.Show(L("Not connected to %@ yet", settings.IMacName), "Revive Display");
        return true;
    }

    void Rename()
    {
        if (NotConnected()) return;
        var n = Prompt(L("The new name shows for AirPlay, Revive Display, the camera, the sound device and the drives."), settings.IMacName, title: L("Rename %@", settings.IMacName));
        if (!string.IsNullOrWhiteSpace(n) && n.Trim() != settings.IMacName) control?.Send($"setname {Control.Hex(n.Trim())}");
    }

    void SetPassword()
    {
        if (NotConnected()) return;
        var a = Prompt(L("New password for %@ (empty: no password):", settings.IMacName), "", secret: true);
        if (a == null) return;
        var b = Prompt(L("Type it again:"), "", secret: true);
        if (b == null) return;
        if (a != b) { MessageBox.Show(L("The two passwords are different"), "Revive Display"); return; }
        settings.SetPassword(settings.IMacName, a);
        control.Send($"setpw {Control.Hex(a)}");
    }

    void SetAirPlayPassword()
    {
        if (NotConnected()) return;
        var a = Prompt(L("AirPlay password for %@ (empty: none). iPhones, iPads and Macs ask for it once.", settings.IMacName), "", secret: true);
        if (a != null) control.Send($"setairpw {Control.Hex(a)}");
    }

    void SetAirPlayCode()
    {
        if (NotConnected()) return;
        var a = Prompt(L("A 4-digit AirPlay code for %@ (empty: none):", settings.IMacName), "");
        if (a == null) return;
        a = a.Trim();
        if (a.Length == 0) control.Send("setpin off");
        else if (a.Length == 4 && a.All(char.IsDigit)) control.Send($"setpin {a}");
        else MessageBox.Show(L("The code is 4 digits."), "Revive Display");
    }

    bool wifiScanAsked;
    void ChangeWifi()
    {
        if (NotConnected()) return;
        wifiScanAsked = true;
        control.Send("wifiscan");
    }

    void ShowWifiDialog(List<(string name, bool secured, bool now)> nets)
    {
        using var f = new Form { Text = L("iMac Wi-Fi…"), FormBorderStyle = FormBorderStyle.FixedDialog, MinimizeBox = false, MaximizeBox = false,
                                 StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(420, 170), TopMost = true };
        var l1 = new Label { Text = L("Network"), Left = 14, Top = 16, Width = 100 };
        var box = new ComboBox { Left = 120, Top = 12, Width = 286, DropDownStyle = ComboBoxStyle.DropDown };
        foreach (var n in nets) box.Items.Add(n.name);
        box.Text = nets.FirstOrDefault(n => n.now).name ?? nets.FirstOrDefault().name ?? "";
        var l2 = new Label { Text = L("Password"), Left = 14, Top = 56, Width = 100 };
        var pw = new TextBox { Left = 120, Top = 52, Width = 286, UseSystemPasswordChar = true };
        var ok = new Button { Text = L("Join"), Left = 230, Top = 124, Width = 84, DialogResult = DialogResult.OK };
        var cancel = new Button { Text = L("Cancel"), Left = 322, Top = 124, Width = 84, DialogResult = DialogResult.Cancel };
        f.Controls.AddRange(new System.Windows.Forms.Control[] { l1, box, l2, pw, ok, cancel });
        f.AcceptButton = ok; f.CancelButton = cancel;
        if (f.ShowDialog() != DialogResult.OK || string.IsNullOrWhiteSpace(box.Text)) return;
        control?.Send($"wifi {Control.Hex(box.Text)}{(pw.Text.Length > 0 ? " " + Control.Hex(pw.Text) : "")}");
    }

    void RestartIntoMacOS()
    {
        if (NotConnected()) return;
        var text = autoBootItem.Checked
            ? L("%@ starts macOS once and stops being a display. Restart it again from macOS to come back to Revive Display.", settings.IMacName)
            : L("%@ starts macOS and stops being a display. To come back: restart it and hold Option, then pick Revive Display.", settings.IMacName);
        if (MessageBox.Show(text, L("Restart %@ into macOS?", settings.IMacName), MessageBoxButtons.OKCancel, MessageBoxIcon.Question) == DialogResult.OK)
            control.Send("restartmacos");
    }

    void ConnectToAddress()
    {
        var a = Prompt(L("The iMac's address (empty: find it by itself):"), settings.Host);
        if (a == null) return;
        settings.Host = a.Trim(); settings.Save();
        Restart();
    }

    public static string Prompt(string text, string value, bool secret = false, string title = "Revive Display")
    {
        using var f = new Form { Text = title, FormBorderStyle = FormBorderStyle.FixedDialog, MinimizeBox = false, MaximizeBox = false,
                                 StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(420, 140), TopMost = true };
        var label = new Label { Text = text, Left = 14, Top = 12, Width = 392, Height = 44 };
        var box = new TextBox { Left = 14, Top = 62, Width = 392, Text = value, UseSystemPasswordChar = secret };
        var ok = new Button { Text = L("OK"), Left = 230, Top = 100, Width = 84, DialogResult = DialogResult.OK };
        var cancel = new Button { Text = L("Cancel"), Left = 322, Top = 100, Width = 84, DialogResult = DialogResult.Cancel };
        f.Controls.AddRange(new System.Windows.Forms.Control[] { label, box, ok, cancel });
        f.AcceptButton = ok; f.CancelButton = cancel;
        return f.ShowDialog() == DialogResult.OK ? box.Text : null;
    }

    protected override void Dispose(bool disposing)
    {
        if (disposing) { Disconnect(); tray.Dispose(); menu.Dispose(); hotkey.Dispose(); }
        base.Dispose(disposing);
    }
}
