using System.Runtime.InteropServices;

namespace DeskBridge;

/// <summary>Drives SmoothSink every 8 ms while it has something to move, and sleeps otherwise.</summary>
static partial class SmoothRunner
{
    public static void Start(SmoothSink sink)
    {
        new Thread(() =>
        {
            // Normal sleeps are 15 ms coarse, and Windows 11 ignores finer requests while our window is covered.
            var timer = CreateWaitableTimerExW(0, 0, 0x2 /* HIGH_RESOLUTION */, 0x1F0003);
            while (true)
            {
                sink.Work.WaitOne();
                do
                {
                    long due = -80_000;  // 8 ms, in 100 ns units, relative
                    if (timer == 0 || SetWaitableTimer(timer, in due, 0, 0, 0, 0) == 0) Thread.Sleep(8);
                    else WaitForSingleObject(timer, 100);
                } while (sink.Tick());
            }
        }) { IsBackground = true, Priority = ThreadPriority.Highest, Name = "smooth" }.Start();
    }

    [LibraryImport("kernel32.dll")] private static partial nint CreateWaitableTimerExW(nint security, nint name, uint flags, uint access);
    [LibraryImport("kernel32.dll")] private static partial int SetWaitableTimer(nint timer, in long due, int period, nint done, nint arg, int resume);
    [LibraryImport("kernel32.dll")] private static partial uint WaitForSingleObject(nint handle, uint ms);
}
