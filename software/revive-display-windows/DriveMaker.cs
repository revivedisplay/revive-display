using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Microsoft.Win32.SafeHandles;
using static ReviveDisplay.Strings;

namespace ReviveDisplay;

/// "Make a Revive Display Drive…" on a PC (a PC is never the iMac, so it only ever makes external drives): writes the
/// Revive Display image onto a USB stick, SD card or external drive, with the settings typed in (name, Wi-Fi,
/// passwords, applied on the iMac's first start), or erases a drive back to an empty one. The writing runs in a
/// second copy of the app with administrator rights (Windows asks once): Revive Display.exe --write-drive / --erase-drive.
static class DriveMaker
{
    sealed record Disk(int Number, string FriendlyName, long Size, string BusType, bool IsBoot, bool IsSystem);

    static List<Disk> ExternalDisks()
    {
        var p = Process.Start(new ProcessStartInfo("powershell", "-NoProfile -Command \"Get-Disk | Select-Object Number,FriendlyName,Size,@{n='BusType';e={[string]$_.BusType}},IsBoot,IsSystem | ConvertTo-Json -Compress\"")
            { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true });
        var json = p!.StandardOutput.ReadToEnd(); p.WaitForExit();
        if (string.IsNullOrWhiteSpace(json)) return new();
        if (json.TrimStart().StartsWith("{")) json = "[" + json + "]";
        var all = JsonSerializer.Deserialize<List<Disk>>(json) ?? new();
        return all.Where(d => !d.IsBoot && !d.IsSystem && new[] { "USB", "SD", "MMC", "1394" }.Contains(d.BusType)).ToList();
    }

    public static void Open(Settings settings)
    {
        var f = new Form { Text = L("Make a Revive Display Drive"), FormBorderStyle = FormBorderStyle.FixedDialog, MaximizeBox = false,
                           StartPosition = FormStartPosition.CenterScreen, ClientSize = new Size(560, 520) };
        int y = 14;
        Label Lbl(string t, bool bold = false) { var l = new Label { Text = t, Left = 16, Top = y, Width = 528, AutoSize = false, Height = 34,
            Font = bold ? new Font(SystemFonts.MessageBoxFont, FontStyle.Bold) : SystemFonts.MessageBoxFont }; f.Controls.Add(l); y += 36; return l; }
        Lbl(L("A Revive Display drive starts an iMac as a display: plug it into the iMac and hold Option at start-up."), true);
        Lbl(L("Drive (USB stick, SD card, external drive). Everything on it is erased:"));
        var drives = new ComboBox { Left = 16, Top = y, Width = 420, DropDownStyle = ComboBoxStyle.DropDownList };
        var refresh = new Button { Text = L("Refresh"), Left = 444, Top = y - 1, Width = 100 };
        f.Controls.Add(drives); f.Controls.Add(refresh); y += 36;
        List<Disk> list = new();
        void Fill()
        {
            drives.Items.Clear();
            list = ExternalDisks();
            foreach (var d in list) drives.Items.Add($"{d.FriendlyName} — {d.Size / 1_000_000_000} GB ({d.BusType})");
            if (drives.Items.Count > 0) drives.SelectedIndex = 0;
        }
        refresh.Click += (_, _) => Fill();
        Lbl(L("Revive Display image (.img):"));
        var img = new TextBox { Left = 16, Top = y, Width = 420, Text = FindImage() };
        var pick = new Button { Text = L("Choose…"), Left = 444, Top = y - 1, Width = 100 };
        pick.Click += (_, _) =>
        {
            using var d = new OpenFileDialog { Filter = "Revive Display image (*.img)|*.img" };
            if (d.ShowDialog() == DialogResult.OK) img.Text = d.FileName;
        };
        f.Controls.Add(img); f.Controls.Add(pick); y += 40;
        TextBox Field(string label, bool secret, string value = "")
        {
            f.Controls.Add(new Label { Text = label, Left = 16, Top = y + 3, Width = 170 });
            var t = new TextBox { Left = 190, Top = y, Width = 354, UseSystemPasswordChar = secret, Text = value };
            f.Controls.Add(t); y += 32; return t;
        }
        var name = Field(L("Name"), false, "iMac");
        var wifi = Field(L("Wi-Fi network"), false);
        var wifiPw = Field(L("Wi-Fi password"), true);
        var dispPw = Field(L("Display password"), true);
        var airPw = Field(L("AirPlay password"), true);
        var agree = new CheckBox { Text = L("I have backed up the data on this device and I agree that any data loss is my own responsibility."),
                                   Left = 16, Top = y + 4, Width = 528, Height = 40 };
        f.Controls.Add(agree); y += 50;
        var bar = new ProgressBar { Left = 16, Top = y, Width = 528, Height = 16 };
        var state = new Label { Left = 16, Top = y + 20, Width = 528 };
        f.Controls.Add(bar); f.Controls.Add(state); y += 46;
        var make = new Button { Text = L("Make Drive"), Left = 236, Top = y, Width = 100, Enabled = false };
        var erase = new Button { Text = L("Erase Drive"), Left = 340, Top = y, Width = 100, Enabled = false };
        var close = new Button { Text = L("Close"), Left = 444, Top = y, Width = 100 };
        f.Controls.AddRange(new System.Windows.Forms.Control[] { make, erase, close });
        void Update() { make.Enabled = erase.Enabled = agree.Checked && drives.SelectedIndex >= 0; }
        agree.CheckedChanged += (_, _) => Update();
        drives.SelectedIndexChanged += (_, _) => Update();
        close.Click += (_, _) => f.Close();

        void Elevated(string args, Action done)
        {
            var status = Path.Combine(Path.GetTempPath(), $"revive-drive-{Guid.NewGuid():N}.txt");
            File.WriteAllText(status, "");
            Process p;
            try
            {
                p = Process.Start(new ProcessStartInfo(Application.ExecutablePath, $"{args} \"{status}\"") { UseShellExecute = true, Verb = "runas" });
            }
            catch { state.Text = L("Cancelled."); return; }
            make.Enabled = erase.Enabled = false;
            var t = new System.Windows.Forms.Timer { Interval = 400 };
            t.Tick += (_, _) =>
            {
                var lines = File.Exists(status) ? File.ReadAllLines(status) : Array.Empty<string>();
                var last = lines.LastOrDefault() ?? "";
                if (last.StartsWith("STEP ") && int.TryParse(last.Split(' ')[1], out var pc)) { bar.Value = Math.Clamp(pc, 0, 100); state.Text = last.Split(' ', 3).ElementAtOrDefault(2); }
                if (last == "DONE" || last.StartsWith("FAILED") || p.HasExited)
                {
                    t.Stop();
                    try { File.Delete(status); } catch { }
                    state.Text = last == "DONE" ? L("Done.") : (last.StartsWith("FAILED") ? last[7..] : L("Stopped."));
                    if (last == "DONE") done();
                    Update();
                }
            };
            t.Start();
        }

        make.Click += (_, _) =>
        {
            var d = list[drives.SelectedIndex];
            if (!File.Exists(img.Text)) { MessageBox.Show(L("Choose the Revive Display image (.img) first.")); return; }
            if (MessageBox.Show(L("Everything on %@ is erased.", d.FriendlyName), L("Make a Revive Display Drive"), MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK) return;
            // the settings, next to the status file, for the elevated copy
            var dir = Path.Combine(Path.GetTempPath(), $"revive-settings-{Guid.NewGuid():N}");
            Directory.CreateDirectory(dir);
            if (wifi.Text.Trim().Length > 0) File.WriteAllText(Path.Combine(dir, "wifi.txt"), $"# Revive Display Wi-Fi (from the PC)\r\nSSID={wifi.Text.Trim()}\r\nPASSWORD={wifiPw.Text}\r\n");
            var s = new StringBuilder("# Revive Display settings from the PC: applied on the first start, then deleted\n");
            if (name.Text.Trim().Length > 0) s.Append($"NAME={Control.Hex(name.Text.Trim())}\n");
            if (dispPw.Text.Length > 0) s.Append($"DISPLAY_PASSWORD={Control.Hex(dispPw.Text)}\n");
            if (airPw.Text.Length > 0) s.Append($"AIRPLAY_PASSWORD={Control.Hex(airPw.Text)}\n");
            File.WriteAllText(Path.Combine(dir, "settings.txt"), s.ToString());
            Elevated($"--write-drive {d.Number} \"{img.Text}\" \"{dir}\"", () =>
                MessageBox.Show(L("Plug the drive into the iMac, start the iMac and hold the Option key, then pick Revive Display."), L("The Revive Display drive is ready")));
        };
        erase.Click += (_, _) =>
        {
            var d = list[drives.SelectedIndex];
            if (MessageBox.Show(L("%@ is erased back to an empty drive (called Untitled). Everything on it is deleted.", d.FriendlyName), L("Erase Drive"),
                    MessageBoxButtons.OKCancel, MessageBoxIcon.Warning) != DialogResult.OK) return;
            Elevated($"--erase-drive {d.Number}", () => { });
        };
        Fill();
        f.Show();
    }

    /// A Revive Display image next to the app or in Downloads (newest first).
    static string FindImage()
    {
        var dirs = new[] { AppContext.BaseDirectory, Path.Combine(Environment.GetFolderPath(Environment.SpecialFolder.UserProfile), "Downloads") };
        return dirs.Where(Directory.Exists).SelectMany(d => Directory.GetFiles(d, "*revive-display*.img").Concat(Directory.GetFiles(d, "revive-os-*.img")))
                   .OrderByDescending(File.GetLastWriteTimeUtc).FirstOrDefault() ?? "";
    }

    // MARK: the elevated part (Program.Main hands these arguments here)

    public static int RunElevated(string[] a)
    {
        var status = a[^1];
        void S(string line) { try { File.AppendAllText(status, line + "\r\n"); } catch { } }
        try
        {
            if (a[0] == "--erase-drive")
            {
                int n = int.Parse(a[1]);
                S("STEP 20 " + L("Erasing the drive…"));
                Diskpart($"select disk {n}\nclean\nconvert gpt\ncreate partition primary\nformat fs=exfat quick label=Untitled\nassign\n");
                S("STEP 100 " + L("Done.")); S("DONE");
                return 0;
            }
            if (a[0] == "--write-drive")
            {
                int n = int.Parse(a[1]);
                string img = a[2], settingsDir = a[3];
                S("STEP 2 " + L("Preparing…"));
                Diskpart($"select disk {n}\nclean\n");                     // removes its partitions (and their drive letters)
                Write(n, img, pc => S($"STEP {pc} " + L("Writing Revive Display…")));
                S("STEP 92 " + L("Adding your settings…"));
                Diskpart("rescan\n");
                var letter = WaitForVolume("REVIVE OS", n);
                if (letter != null)
                {
                    foreach (var f in new[] { "wifi.txt", "settings.txt" })
                        if (File.Exists(Path.Combine(settingsDir, f))) File.Copy(Path.Combine(settingsDir, f), $"{letter}:\\{f}", true);
                }
                else S("STEP 95 " + L("The settings could not be added (type them in on the iMac)."));
                try { Directory.Delete(settingsDir, true); } catch { }
                S("STEP 100 " + L("Done.")); S("DONE");
                return 0;
            }
        }
        catch (Exception e) { S("FAILED " + e.Message); Log.Write($"drive: {e}"); }
        return 1;
    }

    static void Diskpart(string script)
    {
        var f = Path.GetTempFileName();
        File.WriteAllText(f, script);
        var p = Process.Start(new ProcessStartInfo("diskpart", $"/s \"{f}\"") { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true });
        var o = p!.StandardOutput.ReadToEnd(); p.WaitForExit();
        File.Delete(f);
        Log.Write($"diskpart: {o.Trim().Split('\n').LastOrDefault()}");
        if (p.ExitCode != 0) throw new Exception("diskpart: " + o.Trim().Split('\n').LastOrDefault());
    }

    [DllImport("kernel32.dll", SetLastError = true, CharSet = CharSet.Unicode)]
    static extern SafeFileHandle CreateFile(string name, uint access, uint share, IntPtr sec, uint disposition, uint flags, IntPtr template);

    /// The image onto the whole drive, raw, then the first 256 MB read back and compared.
    static void Write(int disk, string img, Action<int> progress)
    {
        const uint READ = 0x80000000, WRITE = 0x40000000, SHARE = 3, OPEN = 3, NOBUF = 0x20000000, THROUGH = 0x80000000;
        using var h = CreateFile($@"\\.\PhysicalDrive{disk}", READ | WRITE, SHARE, IntPtr.Zero, OPEN, NOBUF | THROUGH, IntPtr.Zero);
        if (h.IsInvalid) throw new Exception($"can't open the drive ({Marshal.GetLastWin32Error()})");
        using var dst = new FileStream(h, FileAccess.ReadWrite, 0, false);
        using var src = File.OpenRead(img);
        long total = src.Length, done = 0;
        var buf = GC.AllocateUninitializedArray<byte>(4 << 20, pinned: true);
        int n;
        while ((n = src.Read(buf, 0, buf.Length)) > 0)
        {
            int len = (n + 511) / 512 * 512;                  // whole sectors
            if (len > n) Array.Clear(buf, n, len - n);
            dst.Write(buf, 0, len);
            done += n;
            progress(5 + (int)(80 * done / total));
        }
        dst.Flush(true);
        progress(86);
        dst.Seek(0, SeekOrigin.Begin);
        src.Seek(0, SeekOrigin.Begin);
        var a = new byte[4 << 20]; var b = GC.AllocateUninitializedArray<byte>(4 << 20, pinned: true);
        for (long checkedBytes = 0; checkedBytes < Math.Min(total, 256L << 20); checkedBytes += a.Length)
        {
            int x = src.Read(a, 0, a.Length); dst.Read(b, 0, (x + 511) / 512 * 512);
            if (!a.AsSpan(0, x).SequenceEqual(b.AsSpan(0, x))) throw new Exception(L("Revive Display was not written correctly (check failed)."));
        }
        progress(90);
    }

    /// The drive letter of the partition with this label on that disk (Windows mounts it after the rescan).
    static string WaitForVolume(string label, int disk)
    {
        for (int i = 0; i < 20; i++)
        {
            var p = Process.Start(new ProcessStartInfo("powershell", $"-NoProfile -Command \"(Get-Partition -DiskNumber {disk} | Get-Volume | Where-Object FileSystemLabel -eq '{label}').DriveLetter\"")
                { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true });
            var o = p!.StandardOutput.ReadToEnd().Trim(); p.WaitForExit();
            if (o.Length == 1) return o;
            if (i == 5)   // no letter yet: give the partition one
                Process.Start(new ProcessStartInfo("powershell", $"-NoProfile -Command \"Get-Partition -DiskNumber {disk} | Where-Object {{ $_.Type -eq 'Basic' }} | Add-PartitionAccessPath -AssignDriveLetter\"")
                    { CreateNoWindow = true, UseShellExecute = false })?.WaitForExit();
            Thread.Sleep(1000);
        }
        return null;
    }
}
