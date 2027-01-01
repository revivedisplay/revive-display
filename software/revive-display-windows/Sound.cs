using System.Net;
using System.Net.Sockets;
using NAudio.CoreAudioApi;
using NAudio.Wave;

namespace ReviveDisplay;

/// This PC's sound on the iMac's speakers (revive-audiod, UDP 47801): what Windows plays is captured with WASAPI
/// loopback, turned into 48 kHz stereo 16-bit, and sent in 5 ms packets, the same packets the Mac's sound driver
/// sends (software/common/ReviveAudioProtocol.h).
/// The iMac's microphones: Windows can't get a new microphone without a signed audio driver, so they go into
/// VB-Audio Virtual Cable when it is installed (free, vb-audio.com): played into "CABLE Input", apps pick
/// "CABLE Output" as their microphone. Paced: one packet every 5 ms from a steady clock, like the Mac's
/// driver; Windows hands over loopback audio in lumps (NAudio's default: every ~50 ms), which ran the iMac's 20 ms
/// jitter buffer dry again and again (2026-12-16: "lumpy stuttering"). The iMac's microphones: not yet (a virtual microphone for Windows
/// needs a signed driver); their packets are received and dropped.
sealed class Sound : IDisposable
{
    const uint Magic = 0x464C4F57;          // marks our packets; the same in every version
    const int IMacPort = 47801, PcPort = 47800, Frames = 240, Rate = 48000;
    readonly IPAddress address;
    WasapiCapture capture;
    MMDevice endpoint;                      // kept alive for its volume notifications
    volatile float gain = 1f;
    Thread pacer;
    volatile bool running;
    UdpClient udp;
    System.Threading.Timer hello;
    uint sequence;
    readonly List<short> pending = new();
    double resamplePos;                     // position between input samples, for the linear resampler
    float lastL, lastR;

    public Sound(IPAddress address) { this.address = address; }

    public void Start()
    {
        try { udp = new UdpClient(PcPort); } catch { udp = new UdpClient(0); }
        udp.Client.ReceiveBufferSize = 1 << 16;
        try { StartMic(); } catch (Exception e) { Log.Write($"iMac microphone: {e.Message}"); }
        _ = Drain();
        hello = new System.Threading.Timer(_ => SendPacket(2, ReadOnlySpan<short>.Empty), null, 0, 1000);
        var device = WasapiLoopbackCapture.GetDefaultLoopbackCaptureDevice();
        // Windows' volume and mute: loopback gets the sound before them, so the iMac played at full level whatever
        // the volume keys did (2026-12-16). Applied here instead, as Windows would (its dB level).
        endpoint = device;
        try
        {
            var v = device.AudioEndpointVolume;
            void Update(bool muted) { gain = muted ? 0f : (float)Math.Pow(10, v.MasterVolumeLevel / 20.0); }
            Update(v.Mute);
            v.OnVolumeNotification += d => Update(d.Muted);
            Log.Write($"sound from {device.FriendlyName}, volume follows Windows: {v.MasterVolumeLevelScalar * 100:0} %{(v.Mute ? ", muted" : "")}");
            if (device.FriendlyName.Contains("VB-Audio", StringComparison.OrdinalIgnoreCase))
                Log.Write("note: Windows plays to VB-Audio Virtual Cable: the iMac gets no sound until the speakers are the default again");
        }
        catch (Exception e) { Log.Write($"sound volume: {e.Message}"); }
        capture = new Loopback(device);
        var f = capture.WaveFormat;
        Log.Write($"sound to the iMac: {f.SampleRate} Hz, {f.Channels} channels, {f.BitsPerSample}-bit {f.Encoding}");
        capture.DataAvailable += (_, e) => OnAudio(e.Buffer, e.BytesRecorded, f);
        capture.RecordingStopped += (_, e) => { if (e.Exception != null) Log.Write($"sound capture stopped: {e.Exception.Message}"); };
        capture.StartRecording();
        running = true;
        pacer = new Thread(Pace) { IsBackground = true, Priority = ThreadPriority.Highest, Name = "sound pacer" };
        pacer.Start();
    }

    /// WASAPI loopback with a 20 ms buffer (read every ~10 ms) instead of NAudio's 100 ms.
    sealed class Loopback : WasapiCapture
    {
        public Loopback(MMDevice device) : base(device, false, 20) { }
        protected override AudioClientStreamFlags GetAudioClientStreamFlags() =>
            AudioClientStreamFlags.Loopback | base.GetAudioClientStreamFlags();
    }

    [System.Runtime.InteropServices.DllImport("winmm.dll")] static extern uint timeBeginPeriod(uint ms);
    [System.Runtime.InteropServices.DllImport("winmm.dll")] static extern uint timeEndPeriod(uint ms);

    volatile int delayFrames;

    /// Lip sync: the sound is held back this long, because the picture takes longer to reach the iMac's screen
    /// (2026-12-16, Lenovo + 27" 5K over an Ethernet cable: picture ~100-130 ms, sound ~50-60 ms).
    public void SetDelay(int ms)
    {
        delayFrames = Math.Clamp(ms, 0, 500) * Rate / 1000;   // up to 0.5 s
        Log.Write($"sound delay: {ms} ms");
    }

    /// Sends one 5 ms packet when it is due, from a steady clock. When sound starts (or after silence) it first
    /// waits until the delay is buffered, then the queue stays about that deep. At most delay + 40 ms waits here: if
    /// more piles up (the PC's sound clock runs a little faster than the iMac's), the oldest is dropped.
    void Pace()
    {
        timeBeginPeriod(1);
        try
        {
            var clock = System.Diagnostics.Stopwatch.StartNew();
            double next = 0;
            const double every = 1000.0 * Frames / Rate;      // 5 ms
            int per = Frames * 2;
            var packet = new short[per];
            bool flowing = false;
            double emptySince = -1;
            while (running)
            {
                double now = clock.Elapsed.TotalMilliseconds;
                if (now < next) { Thread.Sleep(Math.Max(0, (int)(next - now) - 1)); continue; }
                bool have = false;
                int delay = delayFrames * 2, keep = delay + per * 16;      // samples: the delay + at most 80 ms more
                int depth;
                lock (pending)
                {
                    if (pending.Count > keep) pending.RemoveRange(0, pending.Count - keep);
                    if (!flowing && pending.Count >= delay + per) { flowing = true; emptySince = -1; }
                    if (flowing && pending.Count >= per) { pending.CopyTo(0, packet, 0, per); pending.RemoveRange(0, per); have = true; emptySince = -1; }
                    depth = pending.Count;
                }
                if (have) SendPacket(3, packet);
                else if (flowing)
                {
                    // nothing to send: a gap in Windows' delivery (keep going), or real silence for 0.3 s (then the
                    // delay is buffered again when sound comes back). Refilling at every small gap clicked (2026-12-16).
                    if (emptySince < 0) emptySince = now;
                    else if (now - emptySince > 300) flowing = false;
                }
                // follow the PC's own sound clock: a little faster when more than the delay waits, a little slower
                // when less, so the queue stays at the delay instead of running dry or being cut
                double step = every;
                if (flowing && delay > 0)
                {
                    double err = (depth - delay) / (double)Math.Max(delay, per);
                    step = every * (1 - Math.Clamp(err, -1, 1) * 0.01);
                }
                next = now - next > 50 ? now + step : next + step;   // after a long gap: start the clock afresh
            }
        }
        finally { timeEndPeriod(1); }
    }

    /// The iMac's microphones into VB-Audio Virtual Cable ("CABLE Input"), when it is installed and wanted.
    public bool MicOn;
    WasapiOut micOut;
    BufferedWaveProvider micBuf;

    /// VB-Audio Virtual Cable's playback side, or null when it isn't installed.
    public static MMDevice CableInput()
    {
        try
        {
            using var en = new MMDeviceEnumerator();
            foreach (var d in en.EnumerateAudioEndPoints(DataFlow.Render, DeviceState.Active))
                // its playback side: "CABLE Input" or, on newer packs, "Speakers (VB-Audio Virtual Cable)" (not the 16-channel one)
                if (d.FriendlyName.Contains("VB-Audio Virtual Cable", StringComparison.OrdinalIgnoreCase) &&
                    !System.Text.RegularExpressions.Regex.IsMatch(d.FriendlyName, @"16\s*ch", System.Text.RegularExpressions.RegexOptions.IgnoreCase)) return d;
        }
        catch { }
        return null;
    }

    void StartMic()
    {
        if (!MicOn) return;
        var cable = CableInput();
        if (cable == null) { Log.Write("iMac microphone: VB-Audio Virtual Cable isn't installed"); return; }
        micBuf = new BufferedWaveProvider(new WaveFormat(Rate, 16, 2)) { DiscardOnBufferOverflow = true, BufferDuration = TimeSpan.FromMilliseconds(300) };
        micOut = new WasapiOut(cable, AudioClientShareMode.Shared, true, 30);
        micOut.Init(micBuf);
        micOut.Play();
        Log.Write($"iMac microphone: into {cable.FriendlyName} (apps: choose \"CABLE Output\" as the microphone)");
    }

    async Task Drain()
    {
        try
        {
            while (udp != null)
            {
                var r = await udp.ReceiveAsync();
                var b = r.Buffer;
                if (micBuf == null || b.Length < 16 || BitConverter.ToUInt32(b, 0) != Magic || b[6] != 4) continue;   // 4 = Mic
                int frames = BitConverter.ToUInt16(b, 12), bytes = Math.Min(frames * 4, b.Length - 16);
                // keep the delay small: if more than 60 ms waits (clock drift), start from the newest
                if (micBuf.BufferedDuration.TotalMilliseconds > 60) micBuf.ClearBuffer();
                micBuf.AddSamples(b, 16, bytes);
            }
        }
        catch { }
    }

    void OnAudio(byte[] buf, int bytes, WaveFormat f)
    {
        int ch = f.Channels, bps = f.BitsPerSample / 8, frames = bytes / (ch * bps);
        bool isFloat = f.Encoding == WaveFormatEncoding.IeeeFloat ||
                       (f.Encoding == WaveFormatEncoding.Extensible && bps == 4);
        float Sample(int frame, int c)
        {
            int o = (frame * ch + Math.Min(c, ch - 1)) * bps;
            if (isFloat) return BitConverter.ToSingle(buf, o);
            if (bps == 2) return BitConverter.ToInt16(buf, o) / 32768f;
            if (bps == 3) return (buf[o] << 8 | buf[o + 1] << 16 | buf[o + 2] << 24) / 2147483648f;
            return BitConverter.ToInt32(buf, o) / 2147483648f;
        }
        double step = (double)f.SampleRate / Rate;     // input samples per output sample
        lock (pending)
        {
            // linear resampling to 48 kHz (no change when the PC already runs at 48 kHz)
            while (resamplePos < frames)
            {
                int i = (int)resamplePos;
                double t = resamplePos - i;
                float l0 = i == 0 ? lastL : Sample(i - 1, 0), r0 = i == 0 ? lastR : Sample(i - 1, 1);
                float l1 = Sample(i, 0), r1 = Sample(i, 1);
                if (f.SampleRate == Rate) { l0 = l1; r0 = r1; t = 0; }
                pending.Add(ToShort(l0 + (float)((l1 - l0) * t)));
                pending.Add(ToShort(r0 + (float)((r1 - r0) * t)));
                resamplePos += step;
            }
            resamplePos -= frames;
            if (frames > 0) { lastL = Sample(frames - 1, 0); lastR = Sample(frames - 1, 1); }
            // sent by Pace(), one packet every 5 ms
        }
    }

    short ToShort(float v) => (short)Math.Clamp((int)(v * gain * 32767f), short.MinValue, short.MaxValue);

    /// type 2 = Hello (no audio), 3 = Speaker audio.
    void SendPacket(byte type, ReadOnlySpan<short> samples)
    {
        var p = new byte[16 + samples.Length * 2];
        BitConverter.TryWriteBytes(p.AsSpan(0), Magic);
        BitConverter.TryWriteBytes(p.AsSpan(4), (ushort)1);         // version
        p[6] = type;
        p[7] = 2;                                                  // channels
        BitConverter.TryWriteBytes(p.AsSpan(8), sequence++);
        BitConverter.TryWriteBytes(p.AsSpan(12), (ushort)(samples.Length / 2));
        for (int i = 0; i < samples.Length; i++) BitConverter.TryWriteBytes(p.AsSpan(16 + i * 2), samples[i]);
        try { udp?.Send(p, p.Length, new IPEndPoint(address, IMacPort)); } catch { }
    }

    public void Dispose()
    {
        running = false;
        try { micOut?.Stop(); micOut?.Dispose(); } catch { }
        micOut = null; micBuf = null;
        try { capture?.StopRecording(); capture?.Dispose(); } catch { }
        pacer?.Join(200);
        hello?.Dispose();
        var u = udp; udp = null;
        try { u?.Dispose(); } catch { }
    }
}
