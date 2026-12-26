using System.Runtime.InteropServices;

namespace DeskBridge;

/// <summary>Turns commands from the Mac into Windows input.</summary>
sealed unsafe partial class InputInjector : IInputSink
{
    readonly object gate = new();
    readonly HashSet<ushort> keys = [];
    readonly HashSet<byte> buttons = [];
    bool active, leaving;
    ScreenSide side;
    int pushed;
    long lastPush, activatedAt;
    /// <summary>Where our own moves left the cursor; null before the first one and once something else moved it.</summary>
    POINT? expected;
    bool displaced;

    /// <summary>The cursor was pushed against the edge facing the Mac; the value is 0-65535 down the screen.</summary>
    public event Action<ushort>? Leaving;
    /// <summary>This PC's own mouse or an app moved the cursor. Raised at most once per activation.</summary>
    public event Action? Displaced;

    public void Configure(ScreenSide where, bool macShortcuts)
    {
        Log.Write($"config: Windows is on the {where}, Mac shortcuts {macShortcuts}");
        lock (gate) { side = where; pushed = 0; }
    }

    public static ScreenInfo VirtualScreen() =>
        new(GetSystemMetrics(76), GetSystemMetrics(77), GetSystemMetrics(78), GetSystemMetrics(79));

    public void Activate()
    {
        Log.Write("activate");
        lock (gate) { active = true; leaving = false; pushed = 0; activatedAt = Environment.TickCount64; expected = null; displaced = false; }
    }

    public void Deactivate()
    {
        lock (gate)
        {
            // Releasing a lone Win or Alt opens a menu; an unassigned key in between prevents that.
            if (keys.Overlaps([0xE2, 0xE3, 0xE6, 0xE7])) { SendKey(new(0, false, 0xE8), true); SendKey(new(0, false, 0xE8), false); }
            foreach (var u in keys) if (KeyMap.TryGet(u, out var k)) SendKey(k, false);
            foreach (var b in buttons) SendButton(b, false);
            keys.Clear();
            buttons.Clear();
            active = false;
        }
    }

    public void MoveRelative(int dx, int dy)
    {
        lock (gate)
        {
            // Sent as an absolute position: the Mac already applied acceleration, and Windows would add its own.
            if (!active || !GetCursorPos(out var p)) return;
            var s = VirtualScreen();
            if (!displaced && expected is { } e && (Math.Abs(e.X - p.X) > 2 || Math.Abs(e.Y - p.Y) > 2))
            {
                displaced = true;
                Displaced?.Invoke();
            }
            MoveTo(p.X + dx, p.Y + dy, s);
            CheckEdge(p.X + dx, p.Y + dy, dx, s);
        }
    }

    public void MoveAbsolute(ushort x, ushort y)
    {
        lock (gate)
        {
            var s = VirtualScreen();
            if (active) MoveTo(s.Left + (int)((long)x * (s.Width - 1) / 65535), s.Top + (int)((long)y * (s.Height - 1) / 65535), s);
        }
    }

    void CheckEdge(int x, int y, int dx, ScreenInfo s)
    {
        // Windows on the Mac's right means the Mac is past our left edge.
        var beyond = side switch
        {
            ScreenSide.Right when dx < 0 => s.Left - x,
            ScreenSide.Left when dx > 0 => x - (s.Left + s.Width - 1),
            _ => 0,
        };
        var now = Environment.TickCount64;
        // Just after entering, a stray backward move must not send the cursor straight home.
        if (beyond <= 0 || buttons.Count > 0 || now - activatedAt < 250) { pushed = 0; return; }
        if (now - lastPush > 300) pushed = 0;
        lastPush = now;
        pushed += beyond;
        if (pushed < 40 || leaving) return;
        leaving = true;
        Log.Write($"pushed towards the Mac, last step {dx}");
        Leaving?.Invoke((ushort)(Math.Clamp((double)(y - s.Top) / s.Height, 0, 1) * 65535));
    }

    void MoveTo(int x, int y, ScreenInfo s)
    {
        if (s.Width <= 0 || s.Height <= 0) return;
        x = Math.Clamp(x, s.Left, s.Left + s.Width - 1);
        y = Math.Clamp(y, s.Top, s.Top + s.Height - 1);
        expected = new POINT { X = x, Y = y };
        SendMouse(ScreenMath.ToAbsolute(x, s.Left, s.Width), ScreenMath.ToAbsolute(y, s.Top, s.Height), 0,
            0x0001 | 0x8000 | 0x4000);  // MOVE | ABSOLUTE | VIRTUALDESK
    }

    public void Button(byte button, bool down)
    {
        lock (gate)
        {
            if (!active || button > 4) return;
            if (down ? buttons.Add(button) : buttons.Remove(button)) SendButton(button, down);
        }
    }

    static void SendButton(byte b, bool down)
    {
        // "Swap mouse buttons" also swaps injected ones; swap back so the Mac's left click stays a left click.
        if (b < 2 && GetSystemMetrics(23) != 0) b ^= 1;
        uint flag = b switch { 0 => 0x0002, 1 => 0x0008, 2 => 0x0020, _ => 0x0080 };
        SendMouse(0, 0, b switch { 3 => 1, 4 => 2, _ => 0 }, down ? flag : flag << 1);
    }

    public void Scroll(int dx, int dy)
    {
        lock (gate)
        {
            if (!active) return;
            if (dy != 0) SendMouse(0, 0, dy, 0x0800);
            if (dx != 0) SendMouse(0, 0, dx, 0x1000);
        }
    }

    public void Key(ushort usage, bool down)
    {
        lock (gate)
        {
            if (!active || !KeyMap.TryGet(usage, out var k)) return;
            if (down) keys.Add(usage);  // a repeated down is key repeat
            else if (!keys.Remove(usage)) return;
            SendKey(k, down);
        }
    }

    static void SendKey(WinKey k, bool down)
    {
        uint flags = (down ? 0u : 2u) | (k.Extended ? 1u : 0u) | (k.Vk == 0 ? 8u : 0u);
        var i = new INPUT { Type = 1 };
        i.U.Ki = new KEYBDINPUT { Vk = k.Vk, Scan = k.Scan, Flags = flags };
        SendInput(1, &i, sizeof(INPUT));
    }

    static void SendMouse(int x, int y, int data, uint flags)
    {
        var i = new INPUT { Type = 0 };
        i.U.Mi = new MOUSEINPUT { X = x, Y = y, Data = data, Flags = flags };
        SendInput(1, &i, sizeof(INPUT));
    }

    struct POINT { public int X, Y; }
    struct MOUSEINPUT { public int X, Y, Data; public uint Flags, Time; public nint Extra; }
    struct KEYBDINPUT { public ushort Vk, Scan; public uint Flags, Time; public nint Extra; }
    [StructLayout(LayoutKind.Explicit)]
    struct UNION { [FieldOffset(0)] public MOUSEINPUT Mi; [FieldOffset(0)] public KEYBDINPUT Ki; }
    struct INPUT { public uint Type; public UNION U; }

    [LibraryImport("user32.dll")] private static partial uint SendInput(uint count, INPUT* inputs, int size);
    [LibraryImport("user32.dll")] [return: MarshalAs(UnmanagedType.Bool)] private static partial bool GetCursorPos(out POINT p);
    [LibraryImport("user32.dll")] private static partial int GetSystemMetrics(int index);
}
