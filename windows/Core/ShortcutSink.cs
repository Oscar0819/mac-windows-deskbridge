namespace DeskBridge;

public enum FrontApp { Other, Terminal, Browser, FileList }

/// <summary>What the shortcut translation needs to know about, or do to, the window in front.</summary>
public interface IFrontWindow
{
    FrontApp Kind { get; }
    void Minimize();
}

/// <summary>
/// Turns Mac shortcuts into their Windows equivalents. Left Command acts as Ctrl, right Command as the Windows
/// key and left Option as Alt; combinations that differ between the systems are replaced one by one.
/// </summary>
public sealed class ShortcutSink(IInputSink inner, IFrontWindow front) : IInputSink
{
    const ushort Ctrl = 0xE0, Shift = 0xE1, Alt = 0xE2, LeftCmd = 0xE3, Win = 0xE7;
    const ushort C = 0x06, M = 0x10, Q = 0x14, S = 0x16, V = 0x19, Y = 0x1C, Z = 0x1D, Four = 0x21, Five = 0x22,
        Backspace = 0x2A, Tab = 0x2B, Space = 0x2C, OpenBracket = 0x2F, CloseBracket = 0x30, F4 = 0x3D,
        Insert = 0x49, Home = 0x4A, Delete = 0x4C, End = 0x4D, Right = 0x4F, Left = 0x50, Down = 0x51, Up = 0x52,
        Hangul = 0x90;

    readonly object gate = new();
    readonly HashSet<ushort> physical = [];  // modifier keys held on the Mac
    readonly HashSet<ushort> passed = [];    // ordinary keys whose press went through unchanged
    readonly List<ushort> emitted = [];      // modifiers Windows currently sees, in press order
    bool enabled, switching, usedSinceModifier;

    public void Configure(ScreenSide side, bool macShortcuts)
    {
        lock (gate)
        {
            if (enabled != macShortcuts) { ReleaseAll(); enabled = macShortcuts; }
            inner.Configure(side, macShortcuts);
        }
    }

    public void Key(ushort usage, bool down)
    {
        lock (gate)
        {
            if (!enabled) { inner.Key(usage, down); return; }
            // Right Option is the Hangul key on a Korean PC keyboard, so it is an ordinary key here.
            if (usage is >= 0xE0 and <= 0xE7 and not 0xE6)
            {
                if (down ? !physical.Add(usage) : !physical.Remove(usage)) return;
                if (usage == LeftCmd && !down) switching = false;
                Sync(Base(), forChord: false);
            }
            else if (!down)
            {
                if (passed.Remove(usage)) inner.Key(usage, false);
            }
            else if (!Translate(usage))
            {
                passed.Add(usage);
                usedSinceModifier = true;
                inner.Key(usage, true);
            }
        }
    }

    bool Held(params ReadOnlySpan<ushort> keys)
    {
        foreach (var k in keys) if (physical.Contains(k)) return true;
        return false;
    }

    List<ushort> Base()
    {
        var m = new List<ushort>();
        var cmd = Held(LeftCmd);
        if (Held(Ctrl, 0xE4) || cmd && !switching) m.Add(Ctrl);
        if (Held(Alt) || switching) m.Add(Alt);
        if (Held(Shift, 0xE5)) m.Add(Shift);
        if (Held(Win)) m.Add(Win);
        return m;
    }

    /// <summary>Makes Windows see exactly these modifiers.</summary>
    void Sync(List<ushort> want, bool forChord)
    {
        foreach (var k in emitted.ToArray())
        {
            if (want.Contains(k)) continue;
            // A lone Alt focuses the menu bar and a lone Win opens Start. The user can still tap Win on purpose.
            if (!usedSinceModifier && (k == Alt || k == Win && forChord)) Tap(KeyMap.NoKey);
            inner.Key(k, false);
            emitted.Remove(k);
        }
        foreach (var k in want)
        {
            if (emitted.Contains(k)) continue;
            inner.Key(k, true);
            emitted.Add(k);
            usedSinceModifier = false;
        }
    }

    void Tap(ushort key)
    {
        inner.Key(key, true);
        inner.Key(key, false);
        usedSinceModifier = true;
    }

    bool Send(List<ushort> modifiers, params ReadOnlySpan<ushort> keys)
    {
        Sync(modifiers, forChord: true);
        foreach (var k in keys) Tap(k);
        Sync(Base(), forChord: true);
        return true;
    }

    /// <summary>Sends the Windows equivalent and returns true, or returns false to let the key through as it is.</summary>
    bool Translate(ushort key)
    {
        if (switching || Held(Win)) return false;
        bool cmd = Held(LeftCmd), alt = Held(Alt), ctrl = Held(Ctrl, 0xE4), shift = Held(Shift, 0xE5);
        // Shift extends the selection on both systems, so movement keeps it.
        List<ushort> With(params ReadOnlySpan<ushort> m) => shift ? [.. m, Shift] : [.. m];

        if (cmd && !alt && !ctrl)
        {
            switch (key)
            {
                case Tab:
                    switching = true;  // Alt stays down until Command is released, like the Mac switcher
                    Sync(Base(), forChord: true);
                    return false;
                case Left: return Send(With(), Home);
                case Right: return Send(With(), End);
                case Up: return Send(With(Ctrl), Home);
                case Down: return Send(With(Ctrl), End);
                case Z when shift: return Send([Ctrl], Y);
                case Four or Five when shift: return Send([Win, Shift], S);
            }
            if (shift) return false;
            switch (key)
            {
                case Q: return Send([Alt], F4);
                case M: front.Minimize(); return true;
                case Space: return Send([Win], S);
                case Backspace:
                    switch (front.Kind)
                    {
                        case FrontApp.FileList: return Send([], Delete);
                        case FrontApp.Terminal: return Send([Ctrl], Home);  // deletes to the start of the line there
                    }
                    Send([Shift], Home);
                    return Send([], Backspace);
                case OpenBracket or CloseBracket when front.Kind is FrontApp.Browser or FrontApp.FileList:
                    return Send([Alt], key == OpenBracket ? Left : Right);
                // Ctrl+C would interrupt the running command
                case C when front.Kind == FrontApp.Terminal: return Send([Ctrl], Insert);
                case V when front.Kind == FrontApp.Terminal: return Send([Shift], Insert);
            }
            return false;
        }
        if (alt && !cmd && !ctrl)
            return key switch
            {
                Left or Right => Send(With(Ctrl), key),
                Backspace when !shift => Send([Ctrl], Backspace),
                _ => false,
            };
        if (ctrl && !cmd && !alt && !shift)
            return key switch
            {
                Left or Right => Send([Ctrl, Win], key),
                Up => Send([Win], Tab),
                Space => Send([], Hangul),
                _ => false,
            };
        return false;
    }

    void ReleaseAll()
    {
        foreach (var k in passed) inner.Key(k, false);
        passed.Clear();
        physical.Clear();
        switching = false;
        Sync([], forChord: true);
    }

    public void Activate() { lock (gate) inner.Activate(); }
    public void Deactivate() { lock (gate) { ReleaseAll(); inner.Deactivate(); } }
    public void MoveRelative(int dx, int dy) => inner.MoveRelative(dx, dy);
    public void MoveAbsolute(ushort x, ushort y) => inner.MoveAbsolute(x, y);
    public void Button(byte button, bool down) { lock (gate) { usedSinceModifier = true; inner.Button(button, down); } }
    public void Scroll(int dx, int dy) { lock (gate) { usedSinceModifier = true; inner.Scroll(dx, dy); } }
}
