using System.Net;
using System.Net.Sockets;
using System.Runtime.InteropServices;

namespace ReviveDisplay;

/// Keyboards and mice plugged into the iMac work this PC (revive-input, TCP 47830): 8-byte records, big endian:
/// u16 type, u16 code, s32 value (Linux input events). Typed and clicked here with SendInput: keys as scan codes
/// (Linux key codes are the PC's own set-1 scan codes for the main keys), mouse moves relative.
sealed class InputReceiver : IDisposable
{
    public const int Port = 47830;
    readonly IPAddress address;
    TcpClient tcp;
    volatile bool stopping;
    /// The iMac keyboard's brightness keys change the iMac's brightness (delta in percent).
    public Action<int> Brightness;

    /// Mac shortcuts on the Apple keyboard (⌘ as Ctrl, ⌘Tab, ⌥ characters …); off: keys pass straight through.
    public bool MacKeysOn;
    /// ⌃⌥⌘ + / − on the iMac's Apple keyboard (with Mac Keyboard Shortcuts): Sound Delay ±10 ms.
    public Action<int> Nudge { set => mac.Nudge = value; }
    readonly MacKeys mac;

    public InputReceiver(IPAddress address)
    {
        this.address = address;
        mac = new MacKeys((scan, ext, down) => SendScan(scan, ext, down), TypeChar);
    }

    static void SendScan(ushort scan, bool ext, bool down) =>
        Send(new INPUT { type = KEYBOARD, ki = new KEYBDINPUT { wScan = scan, dwFlags = SCANCODE | (ext ? EXTENDED : 0) | (down ? 0 : KEYUP) } });

    static void TypeChar(char c)
    {
        const uint UNICODE = 0x4;
        Send(new INPUT { type = KEYBOARD, ki = new KEYBDINPUT { wScan = c, dwFlags = UNICODE } });
        Send(new INPUT { type = KEYBOARD, ki = new KEYBDINPUT { wScan = c, dwFlags = UNICODE | KEYUP } });
    }

    public void Start()
    {
        tcp = new TcpClient { NoDelay = true };
        tcp.Connect(address, Port);
        var s = tcp.GetStream();
        new Thread(() =>
        {
            var rec = new byte[8];
            int dx = 0, dy = 0;
            try
            {
                while (true)
                {
                    int got = 0;
                    while (got < 8)
                    {
                        int n = s.Read(rec, got, 8 - got);
                        if (n <= 0) throw new EndOfStreamException();
                        got += n;
                    }
                    int type = rec[0] << 8 | rec[1], code = rec[2] << 8 | rec[3];
                    int value = rec[4] << 24 | rec[5] << 16 | rec[6] << 8 | rec[7];
                    switch (type)
                    {
                        case 0x02:                                      // EV_REL
                            if (code == 0x00) dx += value;              // REL_X
                            else if (code == 0x01) dy += value;         // REL_Y
                            else if (code == 0x08) Wheel(value, false); // REL_WHEEL
                            else if (code == 0x06) Wheel(value, true);  // REL_HWHEEL
                            break;
                        case 0x00:                                      // EV_SYN: one report complete
                            if (dx != 0 || dy != 0) { Move(dx, dy); dx = dy = 0; }
                            break;
                        case 0x01:                                      // EV_KEY
                            Key(code, value);
                            break;
                    }
                }
            }
            catch (Exception e) { if (!stopping) Log.Write($"iMac keyboard and mouse: {e.Message}"); }
        }) { IsBackground = true, Name = "input" }.Start();
    }

    // MARK: SendInput

    [StructLayout(LayoutKind.Sequential)]
    struct MOUSEINPUT { public int dx, dy; public uint mouseData, dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Sequential)]
    struct KEYBDINPUT { public ushort wVk, wScan; public uint dwFlags, time; public IntPtr dwExtraInfo; }
    [StructLayout(LayoutKind.Explicit)]
    struct INPUT
    {
        [FieldOffset(0)] public uint type;
        [FieldOffset(8)] public MOUSEINPUT mi;
        [FieldOffset(8)] public KEYBDINPUT ki;
    }
    [DllImport("user32.dll", SetLastError = true)]
    static extern uint SendInput(uint n, INPUT[] inputs, int size);

    const uint MOUSE = 0, KEYBOARD = 1;
    const uint MOVE = 0x1, LDOWN = 0x2, LUP = 0x4, RDOWN = 0x8, RUP = 0x10, MDOWN = 0x20, MUP = 0x40,
               XDOWN = 0x80, XUP = 0x100, WHEEL = 0x800, HWHEEL = 0x1000;
    const uint KEYUP = 0x2, SCANCODE = 0x8, EXTENDED = 0x1;

    static void Send(INPUT i) => SendInput(1, new[] { i }, Marshal.SizeOf<INPUT>());

    static void Move(int dx, int dy) =>
        Send(new INPUT { type = MOUSE, mi = new MOUSEINPUT { dx = dx, dy = dy, dwFlags = MOVE } });

    static void Wheel(int clicks, bool horizontal) =>
        Send(new INPUT { type = MOUSE, mi = new MOUSEINPUT { mouseData = (uint)(clicks * 120), dwFlags = horizontal ? HWHEEL : WHEEL } });

    void Key(int code, int value)
    {
        if (value == 2) value = 1;                         // auto-repeat from the iMac: another key-down (SendInput doesn't repeat)
        bool down = value != 0;
        // mouse buttons (⌘-click = Ctrl-click with Mac shortcuts)
        if (code >= 0x110 && code <= 0x114 && down && MacKeysOn) mac.BeforeClick();
        switch (code)
        {
            case 0x110: Send(Btn(down ? LDOWN : LUP, 0)); return;
            case 0x111: Send(Btn(down ? RDOWN : RUP, 0)); return;
            case 0x112: Send(Btn(down ? MDOWN : MUP, 0)); return;
            case 0x113: Send(Btn(down ? XDOWN : XUP, 1)); return;   // BTN_SIDE: back
            case 0x114: Send(Btn(down ? XDOWN : XUP, 2)); return;   // BTN_EXTRA: forward
        }
        // the iMac's brightness keys: the iMac itself
        if (code == 224 || code == 225) { if (down) Brightness?.Invoke(code == 225 ? 6 : -6); return; }
        // media and volume keys: as virtual keys
        ushort vk = code switch
        {
            113 => 0xAD, 114 => 0xAE, 115 => 0xAF,               // mute, volume down, up
            163 => 0xB0, 165 => 0xB1, 164 => 0xB3, 166 => 0xB2,  // next, previous, play/pause, stop
            _ => 0,
        };
        if (vk != 0)
        {
            Send(new INPUT { type = KEYBOARD, ki = new KEYBDINPUT { wVk = vk, dwFlags = down ? 0 : KEYUP } });
            return;
        }
        var (scan, ext) = Scan(code);
        if (MacKeysOn && mac.Key(code, down, scan, ext)) return;
        if (scan == 0) return;
        Send(new INPUT { type = KEYBOARD, ki = new KEYBDINPUT { wScan = scan, dwFlags = SCANCODE | (ext ? EXTENDED : 0) | (down ? 0 : KEYUP) } });
    }

    static INPUT Btn(uint flags, uint x) =>
        new() { type = MOUSE, mi = new MOUSEINPUT { dwFlags = flags, mouseData = x } };

    /// Linux key code → PC scan code (set 1) and whether it is an "extended" (E0) key.
    static (ushort, bool) Scan(int code)
    {
        switch (code)
        {
            case 96: return (0x1C, true);    // KEY_KPENTER
            case 97: return (0x1D, true);    // KEY_RIGHTCTRL
            case 98: return (0x35, true);    // KEY_KPSLASH
            case 99: return (0x37, true);    // KEY_SYSRQ (Print Screen)
            case 100: return (0x38, true);   // KEY_RIGHTALT
            case 102: return (0x47, true);   // KEY_HOME
            case 103: return (0x48, true);   // KEY_UP
            case 104: return (0x49, true);   // KEY_PAGEUP
            case 105: return (0x4B, true);   // KEY_LEFT
            case 106: return (0x4D, true);   // KEY_RIGHT
            case 107: return (0x4F, true);   // KEY_END
            case 108: return (0x50, true);   // KEY_DOWN
            case 109: return (0x51, true);   // KEY_PAGEDOWN
            case 110: return (0x52, true);   // KEY_INSERT
            case 111: return (0x53, true);   // KEY_DELETE
            case 117: return (0x59, false);  // KEY_KPEQUAL
            case 119: return (0x45, false);  // KEY_PAUSE (simplified)
            case 125: return (0x5B, true);   // KEY_LEFTMETA: the Apple keyboard's ⌘ = the Windows key
            case 126: return (0x5C, true);   // KEY_RIGHTMETA
            case 127: return (0x5D, true);   // KEY_COMPOSE (menu key)
        }
        if (code >= 1 && code <= 88) return ((ushort)code, false);              // the main block, F1–F12
        if (code >= 183 && code <= 193) return ((ushort)(0x64 + code - 183), false);   // F13–F23
        if (code == 194) return (0x76, false);                                         // F24
        return (0, false);
    }

    public void Dispose()
    {
        stopping = true;
        try { tcp?.Close(); } catch { }
        try { mac.Reset(); } catch { }
    }
}
