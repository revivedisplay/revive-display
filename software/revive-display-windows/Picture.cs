using System.Diagnostics;
using System.Net;
using System.Net.Sockets;

namespace ReviveDisplay;

/// The picture: ffmpeg (next to the app, ffmpeg.exe) captures one of this PC's screens with Desktop Duplication
/// (ddagrab, on the graphics chip) and encodes H.264 with the chip's own encoder; the app sends the stream to the
/// iMac (revive-display-rx, TCP 47810) as it comes. The same stream the Mac app sends: plain H.264 (Annex B), no
/// B-frames, an access unit delimiter after every frame (so the iMac shows a frame the moment it is complete).
sealed class Picture : IDisposable
{
    public const int Port = 47810;
    static string Ffmpeg => Path.Combine(AppContext.BaseDirectory, "ffmpeg.exe");

    /// The encoders tried, best first. Each needs its own options; ddagrab gives D3D11 frames on the graphics chip.
    static readonly (string name, string args)[] Encoders =
    {
        ("nvenc", "-c:v h264_nvenc -preset p1 -tune ull -zerolatency 1 -rc cbr -b:v {M}M -maxrate {M}M -bufsize {B}k -bf 0 -g {G} -delay 0"),
        ("amf",   "-c:v h264_amf -usage ultralowlatency -quality speed -rc cbr -b:v {M}M -maxrate {M}M -bufsize {B}k -bf 0 -g {G}"),
        ("qsv",   "-vf hwmap=derive_device=qsv,format=qsv -c:v h264_qsv -preset medium -low_delay_brc 1 -look_ahead 0 -b:v {M}M -maxrate {M}M -bufsize {B}k -bf 0 -g {G}"),
        ("mf",    "-vf hwdownload,format=bgra,format=nv12 -c:v h264_mf -hw_encoding 1 -scenario display_remoting -rate_control cbr -b:v {M}M -bf 0 -g {G}"),
    };

    readonly IPAddress address;
    readonly Settings settings;
    Process ff;
    TcpClient tcp;
    volatile bool stopping;
    public event Action Stopped;
    public long SentBytes;

    /// Which of Windows' screens (DXGI output) is sent: the iMac's virtual screen when there is one, else the setting.
    public int Output = -1;
    static readonly byte[] AccessUnitDelimiter = { 0, 0, 0, 1, 0x09, 0xF0 };

    /// Held back this long before sending (Sound Delay below 0: the sound arrives after the picture).
    public volatile int DelayMs;

    public Picture(IPAddress address, Settings settings) { this.address = address; this.settings = settings; }

    static string Args(string encoderArgs, Settings s, bool probe, int screen = -1)
    {
        int g = s.Fps * 4;                                  // a full frame every 4 s, like the Mac app
        var input = $"-f lavfi -i ddagrab=output_idx={(screen >= 0 ? screen : s.Screen)}:framerate={(probe ? 10 : s.Fps)}:draw_mouse=1";
        // buffer: 6 frames' worth. With 2 the encoder's quality jumped from frame to frame ("the colour is dancing",
        // 2026-12-16); 6 frames at 60 fps is still only 100 ms of rate smoothing, not 100 ms of delay.
        var enc = encoderArgs.Replace("{M}", s.Mbps.ToString()).Replace("{B}", (s.Mbps * 1000 / s.Fps * 6).ToString()).Replace("{G}", g.ToString());
        // The encoders turn the screen's RGB into TV-range video (16-235) but QSV marked it full range, so the iMac
        // showed black as grey and everything washed out (2026-12-16, measured: Y 16-239 flagged "pc"). Say TV range.
        var output = probe ? "-frames:v 5 -f null -"
            : "-color_range tv -bsf:v h264_metadata=video_full_range_flag=0 -flush_packets 1 -f h264 pipe:1";
        return $"-hide_banner -loglevel warning -fflags nobuffer {input} {enc} {output}";
    }

    /// The first encoder that works on this PC (a short test capture each), remembered in the settings.
    public static string FindEncoder(Settings s)
    {
        foreach (var (name, args) in Encoders.OrderBy(e => e.name == s.Encoder ? 0 : 1))
        {
            try
            {
                using var p = Process.Start(new ProcessStartInfo(Ffmpeg, Args(args, s, probe: true))
                    { CreateNoWindow = true, UseShellExecute = false, RedirectStandardError = true });
                var err = p.StandardError.ReadToEndAsync();
                if (!p.WaitForExit(15000)) { try { p.Kill(); } catch { } continue; }
                if (p.ExitCode == 0) { Log.Write($"encoder: {name}"); return name; }
                Log.Write($"encoder {name} doesn't work here: {err.Result.Trim().Split('\n').LastOrDefault()}");
            }
            catch (Exception e) { Log.Write($"encoder {name}: {e.Message}"); }
        }
        return null;
    }

    /// The DXGI output that is width x height (the virtual screen), or -1. Each output is opened once by ffmpeg.
    public static int FindOutput(int width, int height)
    {
        for (int i = 0; i < 6; i++)
        {
            try
            {
                using var p = Process.Start(new ProcessStartInfo(Ffmpeg, $"-hide_banner -f lavfi -i ddagrab=output_idx={i} -frames:v 1 -f null -")
                    { CreateNoWindow = true, UseShellExecute = false, RedirectStandardError = true });
                var err = p.StandardError.ReadToEndAsync();
                if (!p.WaitForExit(8000)) { try { p.Kill(); } catch { } continue; }
                if (err.Result.Contains("Failed to enumerate DXGI output")) return -1;     // no more screens
                if (err.Result.Contains($", {width}x{height}")) return i;
            }
            catch (Exception e) { Log.Write($"screen {i}: {e.Message}"); }
        }
        return -1;
    }

    public bool Start()
    {
        if (!File.Exists(Ffmpeg)) { Log.Write("ffmpeg.exe is missing next to the app"); return false; }
        (string name, string args)? enc = null;
        var known = Encoders.FirstOrDefault(e => e.name == settings.Encoder);
        if (known.name != null) enc = known;
        if (enc == null)
        {
            var found = FindEncoder(settings);
            if (found == null) { Log.Write("no H.264 encoder works on this PC"); return false; }
            settings.Encoder = found; settings.Save();
            enc = Encoders.First(e => e.name == found);
        }
        tcp = new TcpClient { NoDelay = true, SendBufferSize = 1 << 20 };
        tcp.Connect(address, Port);
        var net = tcp.GetStream();
        var args = Args(enc.Value.args, settings, probe: false, Output);
        Log.Write($"picture: ffmpeg {args}");
        ff = Process.Start(new ProcessStartInfo(Ffmpeg, args)
            { CreateNoWindow = true, UseShellExecute = false, RedirectStandardOutput = true, RedirectStandardError = true });
        ff.ErrorDataReceived += (_, e) => { if (!string.IsNullOrWhiteSpace(e.Data)) Log.Write($"ffmpeg: {e.Data}"); };
        ff.BeginErrorReadLine();
        // lip sync the other way round (Sound Delay below 0): the picture waits DelayMs before it is sent
        var queue = new System.Collections.Concurrent.BlockingCollection<(long at, byte[] data)>();
        var clock = Stopwatch.StartNew();
        new Thread(() =>
        {
            try
            {
                foreach (var (at, data) in queue.GetConsumingEnumerable())
                {
                    long wait = at + DelayMs - clock.ElapsedMilliseconds;
                    if (wait > 0) Thread.Sleep((int)wait);
                    net.Write(data, 0, data.Length);
                    Interlocked.Add(ref SentBytes, data.Length);
                }
            }
            catch (Exception e) { if (!stopping) Log.Write($"picture send: {e.Message}"); }
        }) { IsBackground = true, Name = "picture send" }.Start();
        new Thread(() =>
        {
            var buf = new byte[256 * 1024];
            var src = ff.StandardOutput.BaseStream;
            void Out(byte[] data, int n)
            {
                if (DelayMs <= 0) { net.Write(data, 0, n); Interlocked.Add(ref SentBytes, n); }
                else queue.Add((clock.ElapsedMilliseconds, data.AsSpan(0, n).ToArray()));
            }
            try
            {
                // End of frame: ffmpeg writes a frame in one go, then nothing until the next one. When the pipe stays
                // quiet for 2 ms the frame is complete: an access unit delimiter goes out after it, as the Mac app
                // sends, so the iMac shows the frame at once instead of waiting for the next frame to start
                // (2026-12-16: a whole frame of delay, on a still screen much more).
                bool sinceMark = false;
                while (true)
                {
                    var read = src.ReadAsync(buf, 0, buf.Length);
                    if (sinceMark && !read.Wait(2)) { Out(AccessUnitDelimiter, AccessUnitDelimiter.Length); sinceMark = false; }
                    int n = read.Result;
                    if (n <= 0) break;
                    Out(buf, n);
                    sinceMark = true;
                }
            }
            catch (Exception e) { if (!stopping) Log.Write($"picture stopped: {e.Message}"); }
            queue.CompleteAdding();
            if (!stopping) { Log.Write("picture: stream ended"); Stopped?.Invoke(); }
            Dispose();
        }) { IsBackground = true, Name = "picture" }.Start();
        return true;
    }

    public void Dispose()
    {
        stopping = true;
        try { if (ff != null && !ff.HasExited) ff.Kill(); } catch { }
        try { tcp?.Close(); } catch { }
    }
}
