using System.Runtime.InteropServices;

namespace ReviveDisplay;

/// The iMac's Apple keyboard, working this PC the way a Mac user expects ("Mac Keyboard Shortcuts", on by default):
///   ⌘ works as Ctrl (⌘C ⌘V ⌘Z ⌘S ⌘F ⌘W ⌘T ⌘-click …), with Mac exceptions: ⌘Tab switches apps (Alt+Tab, held),
///   ⌘Q quits (Alt+F4), ⌘Space opens Search (the Windows key), ⌘← ⌘→ line start/end, ⌘↑ ⌘↓ document start/end,
///   ⌘⌫ deletes to the line start, ⌘⇧3 screenshot, ⌘⇧4 / ⌘⇧5 a part of the screen, ⌘M / ⌘H minimise,
///   ⌘⌥Esc Task Manager (Force Quit).
///   ⌥ ← → word by word, ⌥⌫ ⌥⌦ delete a word; ⌥ + a character key types the Mac's character for that key
///   (German Mac: ⌥L @, ⌥5 [, ⌥6 ], ⌥7 |, ⌥⇧7 \, ⌥8 {, ⌥9 }, ⌥N ~, ⌥E €; US Mac: ⌥2 ™, ⌥G ©, ⌥- – …), chosen by
///   this PC's keyboard layout; other layouts: AltGr.
///   Control stays Control, Shift stays Shift. Off: the keys pass straight through (⌘ is the Windows key).
/// Modifiers go out only as needed: ⌘ or ⌥ alone sends nothing, as on a Mac.
sealed class MacKeys
{
    // Linux key codes
    const int LCTRL = 29, RCTRL = 97, LSHIFT = 42, RSHIFT = 54, LALT = 56, RALT = 100, LMETA = 125, RMETA = 126;
    const int TAB = 15, Q = 16, SPACE = 57, LEFT = 105, RIGHT = 106, UP = 103, DOWN = 108, BACKSPACE = 14, DELETE = 111,
              ESC = 1, K3 = 4, K4 = 5, K5 = 6, M = 50, H = 35, HOME = 102, END = 107;

    readonly Action<ushort, bool, bool> key;     // scan code, extended, down
    readonly Action<char> type;                  // a character, typed as Unicode
    bool cmdL, cmdR, optL, optR, ctrlL, ctrlR, shiftL, shiftR;
    bool outCtrl, outAlt, outShift, outWin, outAltGr;
    bool altTab;                                 // ⌘Tab: Alt stays down until ⌘ is let go
    readonly HashSet<int> passed = new();        // keys sent down as themselves (their key-up follows)

    public MacKeys(Action<ushort, bool, bool> key, Action<char> type) { this.key = key; this.type = type; }

    bool Cmd => cmdL || cmdR;
    bool Opt => optL || optR;
    bool Ctrl => ctrlL || ctrlR;
    bool Shift => shiftL || shiftR;

    /// A key from the iMac (Linux code, down/up, its PC scan code). Returns true when handled here.
    public bool Key(int code, bool down, ushort scan, bool ext)
    {
        switch (code)
        {
            case LMETA: cmdL = down; ModChanged(); return true;
            case RMETA: cmdR = down; ModChanged(); return true;
            case LALT: optL = down; ModChanged(); return true;
            case RALT: optR = down; ModChanged(); return true;
            case LCTRL: ctrlL = down; ModChanged(); return true;
            case RCTRL: ctrlR = down; ModChanged(); return true;
            case LSHIFT: shiftL = down; ModChanged(); return true;
            case RSHIFT: shiftR = down; ModChanged(); return true;
        }
        if (!down)
        {
            if (passed.Remove(code)) key(scan, ext, false);
            return true;
        }
        if (Cmd) { CmdKey(code, scan, ext); return true; }
        if (Opt) { OptKey(code, scan, ext); return true; }
        Mods(Ctrl, false, Shift, false, false);
        Pass(code, scan, ext);
        return true;
    }

    /// The connection ended: no modifier may stay pressed on the PC.
    public void Reset()
    {
        cmdL = cmdR = optL = optR = ctrlL = ctrlR = shiftL = shiftR = altTab = false;
        Mods(false, false, false, false, false);
        passed.Clear();
    }

    /// A mouse button with ⌘ or ⌥ held: Ctrl-click / Alt-click.
    public void BeforeClick() { if (Cmd || Opt) Mods(Cmd || Ctrl, Opt && !Cmd, Shift, false, false); }

    void ModChanged()
    {
        if (!Cmd && altTab) { altTab = false; }
        // with no ⌘/⌥ held, the output follows Control and Shift at once; ⌘/⌥ wait for the next key
        if (!Cmd && !Opt) Mods(Ctrl, false, Shift, false, false);
        else if (altTab) Mods(false, true, Shift, false, false);
        else Mods(outCtrl && (Cmd || Ctrl), outAlt && Opt, Shift, false, outAltGr && Opt);
    }

    /// ⌃⌥⌘ + / − on the Apple keyboard: Sound Delay 10 ms later / earlier (as on the Mac).
    public Action<int> Nudge;

    void CmdKey(int code, ushort scan, bool ext)
    {
        bool sh = Shift;
        if (Ctrl && Opt && !sh && (code == 13 || code == 78 || code == 12 || code == 74))   // = + (keypad) − −(keypad)
        {
            Nudge?.Invoke(code == 13 || code == 78 ? 10 : -10);
            return;
        }
        if (code == TAB) { altTab = true; Mods(false, true, sh, false, false); Tap(0x0F, false); return; }
        if (code == Q) { Mods(false, true, false, false, false); Tap(0x3E, false); return; }          // Alt+F4
        if (code == SPACE) { Mods(false, false, false, false, false); Tap(0x5B, true); return; }       // the Windows key
        if (code == ESC && Opt) { Mods(true, false, true, false, false); Tap(0x01, false); return; }   // Ctrl+Shift+Esc
        if (code == LEFT) { Mods(false, false, sh, false, false); Tap(0x47, true); return; }           // Home
        if (code == RIGHT) { Mods(false, false, sh, false, false); Tap(0x4F, true); return; }          // End
        if (code == UP) { Mods(true, false, sh, false, false); Tap(0x47, true); return; }              // Ctrl+Home
        if (code == DOWN) { Mods(true, false, sh, false, false); Tap(0x4F, true); return; }            // Ctrl+End
        if (code == BACKSPACE) { Mods(false, false, true, false, false); Tap(0x47, true); Mods(false, false, false, false, false); Tap(0x0E, false); return; }
        if (sh && code == K3) { Mods(false, false, false, false, false); Tap(0x37, true); return; }    // Print Screen
        if (sh && (code == K4 || code == K5)) { Mods(false, false, true, true, false); Tap(0x1F, false); return; }   // Win+Shift+S
        if (code == M || code == H) { Mods(false, false, false, true, false); Tap(0x50, true); return; } // Win+Down
        Mods(true, Opt, sh, false, false);
        Pass(code, scan, ext);
    }

    void OptKey(int code, ushort scan, bool ext)
    {
        bool sh = Shift;
        if (code == LEFT || code == RIGHT || code == UP || code == DOWN) { Mods(true, false, sh, false, false); Pass(code, scan, ext); return; }
        if (code == BACKSPACE || code == DELETE) { Mods(true, false, false, false, false); Pass(code, scan, ext); return; }
        var c = MacChar(code, sh);
        if (c != '\0') { Mods(false, false, false, false, false); type(c); return; }
        if (code >= 2 && code <= 53)                                                   // a character key: AltGr
        {
            Mods(false, false, sh, false, true);
            Pass(code, scan, ext);
            return;
        }
        Mods(Ctrl, true, sh, false, false);                                            // anything else: Alt
        Pass(code, scan, ext);
    }

    void Pass(int code, ushort scan, bool ext) { if (scan == 0) return; passed.Add(code); key(scan, ext, true); }
    void Tap(ushort scan, bool ext) { key(scan, ext, true); key(scan, ext, false); }

    /// Bring the PC's modifiers to this state (only the differences are sent).
    void Mods(bool ctrl, bool alt, bool shift, bool win, bool altGr)
    {
        if (outCtrl != ctrl) { key(0x1D, false, ctrl); outCtrl = ctrl; }
        if (outAlt != alt) { key(0x38, false, alt); outAlt = alt; }
        if (outShift != shift) { key(0x2A, false, shift); outShift = shift; }
        if (outWin != win) { key(0x5B, true, win); outWin = win; }
        if (outAltGr != altGr) { key(0x38, true, altGr); outAltGr = altGr; }
    }

    // ---- the Mac's ⌥ characters, by this PC's keyboard layout ----

    [DllImport("user32.dll")] static extern IntPtr GetKeyboardLayout(uint thread);
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, IntPtr pid);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();

    static int Language()
    {
        var hkl = GetKeyboardLayout(GetWindowThreadProcessId(GetForegroundWindow(), IntPtr.Zero));
        return (int)((long)hkl & 0x3FF);          // primary language: 0x07 German, 0x09 English
    }

    // Linux code → (⌥, ⌥⇧). Only keys whose Mac character is typed straight (no accent keys that wait for a letter).
    static readonly Dictionary<int, (char, char)> German = new()
    {
        [38] = ('@', '‚'), [6] = ('[', '\0'), [7] = (']', '\0'), [8] = ('|', '\\'), [9] = ('{', '\0'), [10] = ('}', '\0'),
        [49] = ('~', '\0'), [18] = ('€', '\0'), [16] = ('«', '»'), [2] = ('¡', '¬'), [3] = ('“', '”'), [4] = ('¶', '#'),
        [5] = ('¢', '£'), [11] = ('≠', '\0'), [12] = ('¿', '\0'), [34] = ('©', '\0'), [19] = ('®', '\0'),
        [30] = ('å', 'Å'), [24] = ('ø', 'Ø'), [25] = ('π', '∏'), [32] = ('∂', '\0'), [33] = ('ƒ', '\0'),
        [36] = ('º', '\0'), [37] = ('∆', '\0'), [44] = ('¥', '\0'), [45] = ('≈', '\0'), [46] = ('ç', 'Ç'), [47] = ('√', '◊'),
        [48] = ('∫', '\0'), [50] = ('µ', '\0'), [51] = ('∞', '\0'), [52] = ('…', '÷'), [53] = ('–', '—'),
        [31] = ('‚', '\0'), [21] = ('Ω', '\0'), [20] = ('†', '\0'), [17] = ('∑', '„'),
    };

    static readonly Dictionary<int, (char, char)> English = new()
    {
        [2] = ('¡', '⁄'), [3] = ('™', '€'), [4] = ('£', '‹'), [5] = ('¢', '›'), [6] = ('∞', 'ﬁ'), [7] = ('§', 'ﬂ'),
        [8] = ('¶', '‡'), [9] = ('•', '°'), [10] = ('ª', '·'), [11] = ('º', '‚'), [12] = ('–', '—'), [13] = ('≠', '±'),
        [16] = ('œ', 'Œ'), [17] = ('∑', '„'), [19] = ('®', '‰'), [20] = ('†', 'ˇ'), [21] = ('¥', 'Á'), [24] = ('ø', 'Ø'),
        [25] = ('π', '∏'), [26] = ('“', '”'), [27] = ('‘', '’'), [43] = ('«', '»'), [30] = ('å', 'Å'), [31] = ('ß', 'Í'),
        [32] = ('∂', 'Î'), [33] = ('ƒ', 'Ï'), [34] = ('©', '˝'), [35] = ('˙', 'Ó'), [36] = ('∆', 'Ô'), [37] = ('˚', '\0'),
        [38] = ('¬', 'Ò'), [39] = ('…', 'Ú'), [40] = ('æ', 'Æ'), [44] = ('Ω', '¸'), [45] = ('≈', '˛'), [46] = ('ç', 'Ç'),
        [47] = ('√', '◊'), [48] = ('∫', 'ı'), [50] = ('µ', 'Â'), [51] = ('≤', '¯'), [52] = ('≥', '˘'), [53] = ('÷', '¿'),
    };

    static char MacChar(int code, bool shift)
    {
        var table = Language() switch { 0x07 => German, 0x09 => English, _ => null };
        if (table == null || !table.TryGetValue(code, out var c)) return '\0';
        return shift ? c.Item2 : c.Item1;
    }
}
