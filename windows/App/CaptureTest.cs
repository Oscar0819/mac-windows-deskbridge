using System.Diagnostics;

namespace DeskBridge;

/// <summary>Measures capture and compression with a small moving picture on screen. Keeps numbers only, never the picture.</summary>
static class CaptureTest
{
    public static void Run(string report)
    {
        var lines = new List<string>();
        var form = new Form { Text = "DeskBridge 화면 시험", Size = new Size(640, 420), TopMost = true, StartPosition = FormStartPosition.CenterScreen };
        typeof(Control).GetProperty("DoubleBuffered", System.Reflection.BindingFlags.NonPublic | System.Reflection.BindingFlags.Instance)!.SetValue(form, true);
        var turn = 0;
        form.Paint += (_, e) => { for (var i = 0; i < 40; i++) using (var b = new SolidBrush(Color.FromArgb((i * 40 + turn * 3) % 256, (i * 90) % 256, (turn * 5) % 256))) e.Graphics.FillRectangle(b, (i * 37 + turn * 7) % 620, i * 10, 60, 30); };
        var paint = new System.Windows.Forms.Timer { Interval = 15 };
        paint.Tick += (_, _) => { turn++; form.Invalidate(); };
        paint.Start();
        var work = new Thread(() =>
        {
            try { Measure(lines); } catch (Exception e) { lines.Add("FAIL " + e); }
            File.WriteAllLines(report, lines);
            form.BeginInvoke(form.Close);
        });
        form.Shown += (_, _) =>
        {
            form.WindowState = FormWindowState.Minimized;  // a scheduled task may open windows behind others
            form.WindowState = FormWindowState.Normal;
            form.Activate();
            lines.Add($"window {form.Bounds}, visible {form.Visible}");
            work.Start();
        };
        Application.Run(form);
    }

    static void Measure(List<string> lines)
    {
        const int fps = 60;
        var w = Stopwatch.StartNew();
        using var encoder = new ScreenEncoder(12_000_000, fps);
        lines.Add($"opened {encoder.Name} {encoder.Width}x{encoder.Height} in {w.ElapsedMilliseconds} ms");
        var submitted = new Queue<double>();
        var delays = new List<double>();
        long bytes = 0; int pictures = 0, keys = 0, captures = 0; var first = "";
        w.Restart();
        var cpu = Process.GetCurrentProcess().TotalProcessorTime;
        var forced = false;
        var fresh = false;
        while (w.ElapsedMilliseconds < 8000)
        {
            if (encoder.Capture(4)) { captures++; fresh = true; }
            encoder.Pump(Done);
            if (!forced && w.ElapsedMilliseconds > 3000) { forced = true; encoder.ForceKeyFrame(); }
            if (fresh && encoder.Submit(w.Elapsed.Ticks, fps)) { submitted.Enqueue(w.Elapsed.TotalMilliseconds); fresh = false; }
            encoder.Pump(Done);
        }
        lines.Add("captured: " + encoder.Grid());
        using (var shot = new Bitmap(encoder.Width, encoder.Height, System.Drawing.Imaging.PixelFormat.Format32bppRgb))
        {
            using (var g = Graphics.FromImage(shot)) g.CopyFromScreen(0, 0, 0, 0, shot.Size);
            var bits = shot.LockBits(new Rectangle(Point.Empty, shot.Size), System.Drawing.Imaging.ImageLockMode.ReadOnly, shot.PixelFormat);
            unsafe { lines.Add("on screen: " + ScreenEncoder.Fields((byte*)bits.Scan0, bits.Stride, shot.Width, shot.Height)); }
            shot.UnlockBits(bits);
        }
        var used = (Process.GetCurrentProcess().TotalProcessorTime - cpu).TotalMilliseconds / w.ElapsedMilliseconds;
        delays.Sort();
        lines.Add($"captured {captures}, encoded {pictures} in {w.ElapsedMilliseconds} ms, key frames {keys}, {bytes * 8 / 1e6 / w.Elapsed.TotalSeconds:F1} Mbit/s, one core {used:P0}");
        if (delays.Count > 0) lines.Add($"encode ms p50 {delays[delays.Count / 2]:F1} p95 {delays[delays.Count * 95 / 100]:F1} max {delays[^1]:F1}");
        lines.Add("first units: " + first);

        void Done(byte[] data, bool key)
        {
            pictures++; bytes += data.Length; if (key) keys++;
            if (submitted.TryDequeue(out var t)) delays.Add(w.Elapsed.TotalMilliseconds - t);
            if (pictures > 1) return;
            for (var i = 0; i + 3 < Math.Min(data.Length, 400); i++) if (data[i] == 0 && data[i + 1] == 0 && data[i + 2] == 1) first += $"{data[i + 3] & 31} ";
        }
    }
}
