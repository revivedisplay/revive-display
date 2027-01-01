using System.Net;
using System.Net.Sockets;
using System.Security.Cryptography;
using System.Text;

namespace ReviveDisplay;

/// The settings connection to the iMac (revive-control, TCP 47840): one command per line, answers per line.
/// It comes first: if the iMac has a password, the PC proves it here (HMAC-SHA256 of the iMac's challenge), and
/// only then does the iMac take the picture, the keyboard and the sound from this PC.
sealed class Control : IDisposable
{
    public const int Port = 47840;
    readonly IPAddress address;
    TcpClient tcp;
    StreamWriter writer;
    readonly object sendLock = new();
    public bool Authed { get; private set; }
    public bool HasPassword { get; private set; }
    string tryingPassword;
    bool triedSaved, lastFailed;

    /// Lines from the iMac, on a background thread (App handles them on the UI thread).
    public event Action<string> Line;
    public event Action Closed;
    /// The iMac asks for its password: return it (null = cancelled). wrong: the last one was wrong.
    public Func<bool, string> AskPassword;
    public Func<string> SavedPassword;
    public Action<string> PasswordAccepted;

    public Control(IPAddress address) { this.address = address; }

    public void Start()
    {
        tcp = new TcpClient { NoDelay = true };
        tcp.Connect(address, Port);
        var stream = tcp.GetStream();
        writer = new StreamWriter(stream, new UTF8Encoding(false)) { NewLine = "\n", AutoFlush = true };
        var reader = new StreamReader(stream, Encoding.UTF8);
        new Thread(() =>
        {
            try
            {
                string line;
                while ((line = reader.ReadLine()) != null) Handle(line.Trim());
            }
            catch (Exception e) { Log.Write($"settings connection: {e.Message}"); }
            Closed?.Invoke();
        }) { IsBackground = true, Name = "control" }.Start();
    }

    public void Send(string line)
    {
        lock (sendLock)
        {
            try { writer?.WriteLine(line); } catch (Exception e) { Log.Write($"send failed: {e.Message}"); }
        }
    }

    void Handle(string line)
    {
        if (line.StartsWith("auth ") && line != "auth ok" && line != "auth failed")
        {
            var challenge = line[5..];
            string pw = null;
            if (!triedSaved) { triedSaved = true; pw = SavedPassword?.Invoke(); }
            if (pw == null)
            {
                pw = AskPassword?.Invoke(lastFailed);
                if (pw == null) { Log.Write("password asked: cancelled"); return; }
            }
            tryingPassword = pw;
            lastFailed = false;
            Send("auth " + Answer(pw, challenge));
            return;
        }
        if (line == "auth failed") { lastFailed = true; Log.Write("wrong password"); }
        if (line == "auth ok") { PasswordAccepted?.Invoke(tryingPassword); Log.Write("password accepted"); }
        if (line == "password yes" || line == "password no")
        {
            // so the iMac doesn't take this for an older version, for which it keeps its earlier service names
            if (!Authed) Send("app " + System.Reflection.Assembly.GetExecutingAssembly().GetName().Version?.ToString(3));
            HasPassword = line == "password yes";
            Authed = true;
        }
        if (line.StartsWith("brightness ") && !Authed) Authed = true;   // an iMac without password support
        Line?.Invoke(line);
    }

    /// Same as the Mac app (reviveAuthAnswer): HMAC-SHA256, key = the password's UTF-8 bytes, message = the challenge text.
    public static string Answer(string password, string challenge)
    {
        using var h = new HMACSHA256(Encoding.UTF8.GetBytes(password));
        return Convert.ToHexString(h.ComputeHash(Encoding.UTF8.GetBytes(challenge))).ToLowerInvariant();
    }

    public static string Hex(string s) => Convert.ToHexString(Encoding.UTF8.GetBytes(s)).ToLowerInvariant();
    public static string Unhex(string h)
    {
        try { return Encoding.UTF8.GetString(Convert.FromHexString(h)); } catch { return null; }
    }

    public void Dispose()
    {
        try { tcp?.Close(); } catch { }
        tcp = null;
    }
}
