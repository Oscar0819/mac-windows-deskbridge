using System.Drawing.Drawing2D;
using System.Runtime.InteropServices;

namespace DeskBridge;

/// <summary>Two screens; filled blue while the Mac is controlling this PC, grey while not connected.</summary>
static partial class TrayIcon
{
    public static Icon Draw(ClientStatus? status)
    {
        using var bmp = new Bitmap(32, 32);
        using (var g = Graphics.FromImage(bmp))
        {
            g.SmoothingMode = SmoothingMode.AntiAlias;
            var on = status is ClientStatus.Connected or ClientStatus.Controlling;
            var color = on ? Color.FromArgb(38, 132, 255) : Color.FromArgb(140, 140, 140);
            using var pen = new Pen(color, 3) { LineJoin = LineJoin.Round };
            using var fill = new SolidBrush(color);
            using var back = new SolidBrush(Color.White);
            g.FillRectangle(back, 2, 4, 18, 14); g.DrawRectangle(pen, 2, 4, 18, 14);
            g.FillRectangle(status == ClientStatus.Controlling ? fill : back, 12, 14, 18, 14); g.DrawRectangle(pen, 12, 14, 18, 14);
        }
        var handle = bmp.GetHicon();
        try { using var borrowed = Icon.FromHandle(handle); return (Icon)borrowed.Clone(); }
        finally { DestroyIcon(handle); }
    }

    [LibraryImport("user32.dll")] private static partial int DestroyIcon(nint icon);
}
