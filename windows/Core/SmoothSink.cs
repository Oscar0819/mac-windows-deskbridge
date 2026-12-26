namespace DeskBridge;

/// <summary>
/// Evens out mouse moves that a busy Wi-Fi delivers in clumps. On a good network it passes moves straight
/// through; only after seeing clumps does it spread moves over the time the next clump is expected to take.
/// Clicks, keys and scrolling first finish any pending move, so they always land in the right place.
/// </summary>
public sealed class SmoothSink(IInputSink inner) : IInputSink
{
    public const double MaxSpreadMs = 80;
    readonly object gate = new();
    int dx, dy;
    double lastArrival = double.NegativeInfinity, lastGap, spread, deadline, lastTick;

    /// <summary>Milliseconds from any fixed start; replaceable for simulation.</summary>
    public Func<double> Clock { get; init; } =
        () => System.Diagnostics.Stopwatch.GetTimestamp() * 1000.0 / System.Diagnostics.Stopwatch.Frequency;

    /// <summary>Signalled when Tick needs to be called every few milliseconds.</summary>
    public AutoResetEvent Work { get; } = new(false);

    public void MoveRelative(int x, int y)
    {
        lock (gate)
        {
            var now = Clock();
            var gap = now - lastArrival;
            lastArrival = now;
            // Several moves at once right after a silence is a clump. A silence alone is just a still hand.
            if (gap < 3 && lastGap is > 20 and < 400) spread = Math.Max(spread, Math.Min(lastGap, MaxSpreadMs));
            else if (gap < 400) spread *= Math.Exp(-gap / 1500);
            if (gap >= 3) lastGap = gap;

            if (dx == 0 && dy == 0) lastTick = now;
            dx += x; dy += y;
            if (spread < 12) { Flush(); return; }
            deadline = now + spread;
            Work.Set();
        }
    }

    /// <summary>Moves part of the way. Returns false when nothing is left to do.</summary>
    public bool Tick()
    {
        lock (gate)
        {
            if (dx == 0 && dy == 0) return false;
            var now = Clock();
            var left = deadline - lastTick;
            var part = left <= 0 ? 1 : Math.Clamp((now - lastTick) / left, 0, 1);
            lastTick = now;
            if (part >= 1) { Flush(); return false; }
            int x = (int)Math.Round(dx * part), y = (int)Math.Round(dy * part);
            if (x != 0 || y != 0) { dx -= x; dy -= y; inner.MoveRelative(x, y); }
            return true;
        }
    }

    void Flush()
    {
        if (dx == 0 && dy == 0) return;
        inner.MoveRelative(dx, dy);
        dx = dy = 0;
    }

    void After(Action action) { lock (gate) { Flush(); action(); } }

    public void Activate() => After(inner.Activate);
    public void Deactivate() => After(inner.Deactivate);
    public void MoveAbsolute(ushort x, ushort y) => After(() => inner.MoveAbsolute(x, y));
    public void Button(byte button, bool down) => After(() => inner.Button(button, down));
    public void Scroll(int x, int y) => After(() => inner.Scroll(x, y));
    public void Configure(ScreenSide side, bool macShortcuts) => After(() => inner.Configure(side, macShortcuts));
    public void Key(ushort usage, bool down) => After(() => inner.Key(usage, down));
}
