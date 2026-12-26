// Probe pair <host> <port> pairs, agreeing to any number, and prints the key it got (for test servers only).
// Runs the Windows client on any OS and prints what it would inject: Probe <host> <port> <key> [seconds] [bench]
using DeskBridge;

for (int size = 100; size <= 8000; size += 79)
    for (int p = 0; p < size; p++)
        if ((long)ScreenMath.ToAbsolute(p, 0, size) * size / 65536 != p) throw new Exception($"drift at {p}/{size}");
var missing = Enumerable.Range(0x04, 0x6F - 0x04 + 1).Concat(Enumerable.Range(0xE0, 8))
    .Where(u => u is not (0x32 or 0x66) && !KeyMap.TryGet((ushort)u, out _)).ToList();
if (missing.Count > 0) throw new Exception("unmapped: " + string.Join(",", missing.Select(u => u.ToString("X"))));

SmoothCheck.Run();
ShortcutCheck.Run();
ClipCheck.Run();
if (args is ["pair", var mac, var at])
{
    var (r, got) = await Pairing.RunAsync(mac, int.Parse(at), (code, _) => { Console.WriteLine("CODE " + code); return Task.FromResult(true); }, default);
    Console.WriteLine($"{r} {(got is null ? "" : PairingKey.Format(got))}");
    return;
}
if (args is ["find", var on]) { foreach (var a in await Pairing.FindAsync(int.Parse(on), default)) Console.WriteLine("FOUND " + a); return; }
if (args.Length == 0) { Console.WriteLine("checks ok"); return; }

var psk = PairingKey.Parse(args[2]) ?? throw new Exception("bad key");
var bench = args.Length > 4 && args[4] == "bench" ? new Bench() : null;
var client = new BridgeClient(args[0], int.Parse(args[1]), psk, () => new(-1920, 0, 4480, 1440), bench is null ? new Printer() : bench);
if (bench is null) client.StatusChanged += s => Console.WriteLine($"STATUS {s}");
client.StatusChanged += s => { if (s == ClientStatus.Controlling) client.SendLeave(40000); };
client.TextReceived += t => { Console.WriteLine($"TEXT {t.Length}"); client.SendText(t.Replace("\n", "\r\n")); };
using var stop = new CancellationTokenSource(TimeSpan.FromSeconds(args.Length > 3 ? double.Parse(args[3]) : 3));
await client.RunAsync(stop.Token);
bench?.Report();

sealed class Printer : IInputSink
{
    public void Activate() => Console.WriteLine("Activate");
    public void Deactivate() => Console.WriteLine("Deactivate");
    public void Configure(ScreenSide side, bool macShortcuts) => Console.WriteLine($"Configure {side} {macShortcuts}");
    public void MoveRelative(int dx, int dy) => Console.WriteLine($"MoveRelative {dx} {dy}");
    public void MoveAbsolute(ushort x, ushort y) => Console.WriteLine($"MoveAbsolute {x} {y}");
    public void Button(byte button, bool down) => Console.WriteLine($"Button {button} {down}");
    public void Scroll(int dx, int dy) => Console.WriteLine($"Scroll {dx} {dy}");
    public void Key(ushort usage, bool down) => Console.WriteLine($"Key {usage:X} {down}");
}

/// <summary>Lateness of each 8 ms move against an even schedule that starts at the earliest arrival.</summary>
sealed class Bench : IInputSink
{
    readonly List<(double At, int Total)> arrivals = [];
    int total;
    public void Activate() { }
    public void Deactivate() { }
    public void MoveRelative(int dx, int dy) =>
        arrivals.Add((System.Diagnostics.Stopwatch.GetTimestamp() * 1000.0 / System.Diagnostics.Stopwatch.Frequency, total += dx));
    public void MoveAbsolute(ushort x, ushort y) { }
    public void Button(byte button, bool down) { }
    public void Scroll(int dx, int dy) { }
    public void Key(ushort usage, bool down) { }

    public void Report()
    {
        if (arrivals.Count < 2) { Console.WriteLine("no data"); return; }
        var raw = arrivals.Select(a => a.At - a.Total * 8.0).ToList();
        var late = raw.Select(r => r - raw.Min()).ToList();
        var gaps = arrivals.Zip(arrivals.Skip(1), (a, b) => b.At - a.At).ToList();
        static string P(List<double> v) { var s = v.Order().ToList(); return string.Join("  ", new[] { .5, .9, .95, .99, 1 }.Select(q => $"p{q * 100}={s[(int)((s.Count - 1) * q)]:F1}")); }
        Console.WriteLine($"moves {total} in {arrivals.Count} messages\nlate ms  {P(late)}\ngap ms   {P(gaps)}");
        Console.WriteLine($"gaps over 30 ms: {gaps.Count(g => g > 30)}, over 60 ms: {gaps.Count(g => g > 60)}");
        foreach (var smooth in new[] { false, true }) Console.WriteLine(Replay.Describe(arrivals.Select(a => a.At).ToList(), smooth));
    }
}

/// <summary>Replays arrival times and looks at the cursor the way a 60 Hz screen would.</summary>
static class Replay
{
    public static (List<int> Frames, double Lag) Run(List<double> arrivals, bool smooth)
    {
        double now = arrivals[0];
        int x = 0, seen = 0, next = 0, sent = 0, lagN = 0;
        double lagSum = 0;
        var cursor = new Cursor(v => x += v);
        IInputSink sink = smooth ? new SmoothSink(cursor) { Clock = () => now } : cursor;
        var frames = new List<int>();
        double tick = now, frame = now;
        for (var end = arrivals[^1] + 200; now < end; now += 0.5)
        {
            while (next < arrivals.Count && arrivals[next] <= now) { sink.MoveRelative(4, 0); next++; sent += 4; }
            if (now >= tick) { (sink as SmoothSink)?.Tick(); tick += 8; }
            if (now < frame) continue;
            frame += 1000 / 60.0;
            if (next < arrivals.Count) { frames.Add(x - seen); lagSum += sent - x; lagN++; }
            seen = x;
        }
        if (x != arrivals.Count * 4) throw new Exception($"lost movement: {x} of {arrivals.Count * 4}");
        return (frames, lagSum / lagN / 4 * 8);  // one move is 8 ms of motion
    }

    public static string Describe(List<double> arrivals, bool smooth)
    {
        var (f, lag) = Run(arrivals, smooth);
        int run = 0, longest = 0;
        foreach (var d in f) { run = d == 0 ? run + 1 : 0; longest = Math.Max(longest, run); }
        var mean = f.Average();
        return $"{(smooth ? "smoothed" : "raw     ")}: frozen frames {100.0 * f.Count(d => d == 0) / f.Count:F0}%, longest freeze {longest * 16.7:F0} ms, "
            + $"unevenness {Math.Sqrt(f.Average(d => (d - mean) * (d - mean))) / mean:F2}, added delay {lag:F0} ms";
    }

    sealed class Cursor(Action<int> move) : IInputSink
    {
        public void MoveRelative(int dx, int dy) => move(dx);
        public void Activate() { }
        public void Deactivate() { }
        public void MoveAbsolute(ushort x, ushort y) { }
        public void Button(byte button, bool down) { }
        public void Scroll(int dx, int dy) { }
        public void Key(ushort usage, bool down) { }
    }
}

static class SmoothCheck
{
    public static void Run()
    {
        // A good network, including pauses of the hand, must not be delayed at all.
        var good = Enumerable.Range(0, 500).Select(i => i * 8.0 + i / 50 * 150).ToList();
        if (Replay.Run(good, true).Lag > 0.01) throw new Exception("smoothing delays a good network");
        // Clumps every 72 ms must freeze far less.
        var clumps = Enumerable.Range(0, 900).Select(i => Math.Ceiling(i / 9.0) * 72).ToList();
        int Frozen(bool s) => Replay.Run(clumps, s).Frames.Count(d => d == 0);
        if (Frozen(true) * 5 > Frozen(false)) throw new Exception($"smoothing too weak: {Frozen(false)} -> {Frozen(true)}");
        // A click finishes the move first.
        double now = 0;
        var order = new Order();
        var sink = new SmoothSink(order) { Clock = () => now };
        sink.MoveRelative(1, 0); now = 70; sink.MoveRelative(1, 0); sink.MoveRelative(1, 0); sink.MoveRelative(9, 0);
        sink.Button(0, true);
        if (order.X != 12 || order.XAtClick != 12) throw new Exception("click overtook the move");
    }

    sealed class Order : IInputSink
    {
        public int X, XAtClick = -1;
        public void MoveRelative(int dx, int dy) => X += dx;
        public void Button(byte button, bool down) => XAtClick = X;
        public void Activate() { }
        public void Deactivate() { }
        public void MoveAbsolute(ushort x, ushort y) { }
        public void Scroll(int dx, int dy) { }
        public void Key(ushort usage, bool down) { }
    }
}

/// <summary>Presses Mac shortcuts and compares what Windows would see: the modifiers down at each key press.</summary>
static class ShortcutCheck
{
    const ushort Cmd = 0xE3, RCmd = 0xE7, Opt = 0xE2, Ctl = 0xE0, Sh = 0xE1;

    sealed class Fake : IInputSink, IFrontWindow
    {
        public readonly List<ushort> Down = [], Presses = [];
        public readonly List<string> Log = [];
        public FrontApp Kind { get; set; }
        public int Minimized;
        public void Minimize() => Minimized++;
        static string Name(ushort u) => u switch
        {
            0xE0 => "ctrl", 0xE1 => "shift", 0xE2 => "alt", 0xE7 => "win", KeyMap.NoKey => "none", 0x4A => "home", 0x4D => "end",
            0x2A => "bs", 0x4C => "del", 0x3D => "f4", 0x2B => "tab", 0x49 => "ins", 0x90 => "hangul", 0x50 => "left", 0x4F => "right",
            >= 4 and <= 0x1D => ((char)('a' + u - 4)).ToString(), _ => u.ToString("X"),
        };
        public void Key(ushort usage, bool down)
        {
            if (!down) { if (!Down.Remove(usage)) throw new Exception("released a key that was not down"); return; }
            if (!Down.Contains(usage)) Down.Add(usage);
            if (usage is >= 0xE0 and <= 0xE7 || usage == KeyMap.NoKey) return;
            Log.Add(string.Join("+", Down.Where(d => d is >= 0xE0 and <= 0xE7).Order().Append(usage).Select(Name)));
        }
        public void Activate() { }
        public void Deactivate() { }
        public void MoveRelative(int dx, int dy) { }
        public void MoveAbsolute(ushort x, ushort y) { }
        public void Button(byte button, bool down) => Log.Add(string.Join("+", Down.Select(Name)) + "+click");
        public void Scroll(int dx, int dy) { }
    }

    static void Expect(string want, FrontApp app, ushort key, params ushort[] mods)
    {
        var f = new Fake { Kind = app };
        var s = new ShortcutSink(f, f);
        s.Configure(ScreenSide.Right, true);
        foreach (var m in mods) s.Key(m, true);
        s.Key(key, true); s.Key(key, false);
        // The held modifiers must still work for the next key.
        foreach (var m in mods) s.Key(m, false);
        if (f.Down.Count > 0) throw new Exception($"{want}: left {f.Down.Count} keys down");
        var got = string.Join(" ", f.Log);
        if (got != want) throw new Exception($"expected {want}, got {got}");
    }

    public static void Run()
    {
        const FrontApp O = FrontApp.Other, T = FrontApp.Terminal, B = FrontApp.Browser, L = FrontApp.FileList;
        Expect("ctrl+c", O, 0x06, Cmd); Expect("ctrl+ins", T, 0x06, Cmd); Expect("shift+ins", T, 0x19, Cmd);
        Expect("ctrl+c", T, 0x06, Ctl); Expect("ctrl+z", O, 0x1D, Cmd); Expect("ctrl+y", O, 0x1D, Cmd, Sh);
        Expect("ctrl+shift+t", B, 0x17, Cmd, Sh); Expect("alt+f4", O, 0x14, Cmd); Expect("win+s", O, 0x2C, Cmd);
        Expect("home", O, 0x50, Cmd); Expect("shift+end", O, 0x4F, Cmd, Sh); Expect("ctrl+home", O, 0x52, Cmd);
        Expect("ctrl+shift+end", O, 0x51, Cmd, Sh); Expect("ctrl+left", O, 0x50, Opt); Expect("ctrl+shift+right", O, 0x4F, Opt, Sh);
        Expect("ctrl+bs", O, 0x2A, Opt); Expect("shift+home bs", O, 0x2A, Cmd); Expect("del", L, 0x2A, Cmd); Expect("ctrl+home", T, 0x2A, Cmd);
        Expect("alt+left", B, 0x2F, Cmd); Expect("alt+right", L, 0x30, Cmd); Expect("ctrl+2F", O, 0x2F, Cmd);
        Expect("shift+win+s", O, 0x21, Cmd, Sh); Expect("shift+win+s", O, 0x22, Cmd, Sh);
        Expect("ctrl+win+left", O, 0x50, Ctl); Expect("win+tab", O, 0x52, Ctl); Expect("hangul", O, 0x2C, Ctl); Expect("hangul", O, 0x90);
        Expect("win+e", O, 0x08, RCmd); Expect("alt+a", O, 0x04, Opt); Expect("a", O, 0x04);

        var f = new Fake();
        var s = new ShortcutSink(f, f);
        s.Key(Cmd, true); s.Key(0x04, true); s.Key(0x04, false); s.Key(Cmd, false);
        if (f.Log.Count != 1 || f.Log[0] != "E3+a") throw new Exception("must pass everything while off");
        f.Log.Clear();
        s.Configure(ScreenSide.Right, true);
        // Command-Tab-Tab keeps Alt down between tabs; a repeat of Command-Left stays Home; clicks see Ctrl.
        s.Key(Cmd, true); s.Key(0x2B, true); s.Key(0x2B, false);
        if (!f.Down.SequenceEqual(new ushort[] { 0xE2 })) throw new Exception("the switcher closed early");
        s.Key(0x2B, true); s.Key(0x2B, false); s.Key(Cmd, false);
        s.Key(Cmd, true); s.Key(0x50, true); s.Key(0x50, true); s.Key(0x50, false); s.Button(0, true);
        s.Key(0x10, true); s.Key(0x10, false);
        s.Deactivate();
        var got = string.Join(" ", f.Log);
        if (got != "alt+tab alt+tab home home ctrl+click" || f.Minimized != 1 || f.Down.Count > 0) throw new Exception("sequence: " + got);
    }
}

static class ClipCheck
{
    public static void Run()
    {
        var r = new TextClip.Receiver();
        string? All(string t) { string? got = null; foreach (var m in TextClip.Messages(t)!) got = r.Take(m) ?? got; return got; }
        var text = string.Concat(Enumerable.Repeat("한글 🎹 text\r\n", 3000));
        if (All(text) != text.Replace("\r\n", "\n")) throw new Exception("text changed on the way");
        foreach (var m in TextClip.Messages(text)!.Take(5)) r.Take(m);
        if (All("b") != "b") throw new Exception("an unfinished text got in the way");
        r.Take([0x15, 255, 255, 255, 255]);
        if (r.Take([0x16, 65]) is not null) throw new Exception("accepted a huge text");
        r.Take([0x15, 1, 0, 0, 0]);
        if (r.Take([0x16, 0xFF]) is not null) throw new Exception("accepted broken UTF-8");
        for (var i = 0; i < 50; i++)
        {
            var k = System.Security.Cryptography.RandomNumberGenerator.GetBytes(16);
            var s = PairingKey.Format(k);
            if (s.Length != 31 || !PairingKey.Parse(s)!.SequenceEqual(k)) throw new Exception("key text " + s);
        }
        if (Pairing.Range(0xC0A80105, 24).Count() != 254 || Pairing.Range(0x0A000105, 8).First() != 0x0A000101) throw new Exception("range");
    }
}
