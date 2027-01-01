using System.Security.Cryptography;
using System.Text;
using System.Text.Json;

namespace ReviveDisplay;

/// Settings in %LOCALAPPDATA%\Revive Display\settings.json. Passwords are stored encrypted for this Windows user
/// only (DPAPI), one per iMac name, like the Mac app's Keychain.
sealed class Settings
{
    public string Host { get; set; } = "";            // typed address (empty = find the iMac by Bonjour)
    public string IMacName { get; set; } = "iMac";
    public int Screen { get; set; } = 0;               // which of this PC's screens is sent (0 = the main one)
    public int Fps { get; set; } = 60;
    public int Mbps { get; set; } = 40;
    public string Encoder { get; set; } = "";         // the hardware encoder that worked last (probed once)
    public bool Sound { get; set; } = true;            // this PC's sound on the iMac's speakers
    /// Decoding on the iMac: "gpu" = its graphics chip (2048 x 1152, fastest), "cpu" = its processor (2560 x 1440, sharpest).
    public string Decoding { get; set; } = "cpu";
    /// The iMac's panel, as it reported it ("5120x2880", "4096x2304", "2560x1440", "1920x1080").
    public string Panel { get; set; } = "5120x2880";
    public bool Mic { get; set; } = true;              // the iMac's microphones into VB-Audio Virtual Cable (if installed)
    public bool MacKeys { get; set; } = true;          // the iMac's Apple keyboard with Mac shortcuts (MacKeys.cs)
    public int SoundDelayMs { get; set; } = 20;        // held back so it matches the picture (Mike, by ear on the Lenovo, 2026-12-16)
    public string Link { get; set; } = "auto";        // auto, Thunderbolt, Ethernet, Wi-Fi (Connection menu)
    public bool OpenDrives { get; set; } = true;       // the iMac's drives open in File Explorer
    public bool ShowInTaskbar { get; set; } = false;
    public bool SpokenGuidance { get; set; } = true;
    public bool CheckUpdates { get; set; } = true;     // only offers; never installs by itself
    public DateTime LastUpdateCheck { get; set; }
    public Dictionary<string, string> Passwords { get; set; } = new();

    static string FilePath => Path.Combine(Log.Folder, "settings.json");

    public static Settings Load()
    {
        try { return JsonSerializer.Deserialize<Settings>(File.ReadAllText(FilePath)) ?? new Settings(); }
        catch { return new Settings(); }
    }

    public void Save()
    {
        try
        {
            Directory.CreateDirectory(Log.Folder);
            File.WriteAllText(FilePath, JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true }));
        }
        catch (Exception e) { Log.Write($"settings not saved: {e.Message}"); }
    }

    public string GetPassword(string imac)
    {
        if (!Passwords.TryGetValue(imac, out var b64)) return null;
        try { return Encoding.UTF8.GetString(ProtectedData.Unprotect(Convert.FromBase64String(b64), null, DataProtectionScope.CurrentUser)); }
        catch { return null; }
    }

    public void SetPassword(string imac, string password)
    {
        if (string.IsNullOrEmpty(password)) Passwords.Remove(imac);
        else Passwords[imac] = Convert.ToBase64String(ProtectedData.Protect(Encoding.UTF8.GetBytes(password), null, DataProtectionScope.CurrentUser));
        Save();
    }
}
