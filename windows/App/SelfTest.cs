using System.Runtime.InteropServices;

namespace DeskBridge;

/// <summary>DeskBridge.exe --selftest report.txt: injects real input into its own window and checks what arrives.</summary>
sealed partial class SelfTest : Form
{
    readonly TextBox box = new() { Multiline = true, Dock = DockStyle.Top, Height = 120, ImeMode = ImeMode.Disable };
    readonly Panel pad = new() { Dock = DockStyle.Fill };
    readonly InputInjector input = new();
    readonly List<string> log = [], events = [];
    readonly string report;

    public SelfTest(string path)
    {
        report = path;
        Text = "DeskBridge 자체 점검 (몇 초 뒤 닫힙니다)";
        TopMost = true;
        Size = new Size(600, 400);
        StartPosition = FormStartPosition.CenterScreen;
        Controls.Add(pad);
        Controls.Add(box);
        box.KeyDown += (_, e) => events.Add("key " + e.KeyCode);
        box.MouseDown += (_, e) => events.Add("box down " + e.Button);
        box.MouseWheel += (_, e) => events.Add("wheel " + e.Delta);
        pad.MouseDown += (_, e) => events.Add("down " + e.Button);
        pad.MouseUp += (_, e) => events.Add("up " + e.Button);
        Shown += async (_, _) =>
        {
            try { await RunAsync(); }
            catch (Exception e) { log.Add("FAIL exception " + e); }
            finally
            {
                input.Deactivate();
                File.WriteAllLines(report, log);
                Close();
            }
        };
    }

    void Check(string name, bool ok, string got) => log.Add($"{(ok ? "ok  " : "FAIL")} {name}: {got}");

    async Task RunAsync()
    {
        await Task.Delay(500);
        var start = Cursor.Position;
        var screen = InputInjector.VirtualScreen();
        log.Add($"screen {screen}, dpi {DeviceDpi}");

        input.MoveRelative(50, 50);
        Check("projection hint", Projection.Disturbs(true, ["Realtek", "Microsoft Wi-Fi Direct Virtual Adapter #6"])
            && !Projection.Disturbs(false, ["Microsoft Wi-Fi Direct Virtual Adapter #6"]) && !Projection.Disturbs(true, ["Realtek"]), "three cases");
        Check("ignored while inactive", Cursor.Position == start, $"{Cursor.Position}");
        input.Activate();

        MoveTo(box);
        var c = Cursor.Position;
        for (var i = 0; i < 200; i++) { input.MoveRelative(7, -3); input.MoveRelative(-6, 4); }
        for (var i = 0; i < 200; i++) input.MoveRelative(-1, -1);
        Check("relative moves are exact", Cursor.Position == c, $"{c} -> {Cursor.Position}");
        input.MoveAbsolute(65535, 65535);
        var corner = Cursor.Position;
        Check("absolute corner", corner == new Point(screen.Left + screen.Width - 1, screen.Top + screen.Height - 1), $"{corner}");

        MoveTo(box);
        for (var i = 0; i < 10 && !Safe(); i++)
        {
            TopMost = false; TopMost = true;
            BringToFront(); Activate(); SetForegroundWindow(Handle);
            await Task.Delay(200);
        }
        pad.Select(); ActiveControl = null;
        Tap(0);
        await Task.Delay(300);
        if (!box.Focused || Form.ActiveForm != this) { Check("click focuses the box", false, Diagnose()); return; }
        Check("click focuses the box", true, "focused");

        for (ushort u = 0x04; u <= 0x27; u++) Press(u);
        for (ushort u = 0x2D; u <= 0x38; u++) if (u != 0x32) Press(u);
        for (ushort u = 0x59; u <= 0x63; u++) Press(u);
        Require(); input.Key(0xE1, true); Press(0x04); input.Key(0xE1, false);
        await Task.Delay(300);
        const string want = "abcdefghijklmnopqrstuvwxyz1234567890-=[]\\;'`,./1234567890.A";
        Check("typed text", box.Text == want, box.Text);

        events.Clear();
        Require(); // Spaced out, because Windows merges repeats and wheel turns that are still queued.
        input.Key(0x05, true); await Task.Delay(80);
        input.Key(0x05, true); await Task.Delay(80);
        input.Key(0x05, false);
        input.Scroll(0, 120); await Task.Delay(80);
        input.Scroll(0, -240); await Task.Delay(80);
        Press(0x50); Press(0x4A); Press(0xE6);
        await Task.Delay(300);
        Check("repeat, wheel, arrow, home", events.Take(6).Order().SequenceEqual(
            new[] { "key B", "key B", "wheel 120", "wheel -240", "key Left", "key Home" }.Order()), string.Join(", ", events));
        Check("right Option is the Hangul key", events.Contains("key " + (Keys)0x15), events.LastOrDefault() ?? "");
        events.Clear();
        Press(0x90);  // what Caps Lock sends; also puts the IME back
        await Task.Delay(200);
        Check("Caps Lock is the Hangul key", events.Contains("key " + (Keys)0x15), string.Join(", ", events));

        var mac = new ShortcutSink(input, new FrontWindow());
        mac.Configure(ScreenSide.Right, true);
        void Mac(ushort key, params ushort[] mods)
        {
            Require();
            foreach (var m in mods) mac.Key(m, true);
            mac.Key(key, true); mac.Key(key, false);
            foreach (var m in mods) mac.Key(m, false);
        }
        box.Text = "one two three";
        box.Select(box.TextLength, 0);
        Mac(0x50, 0xE2); Mac(0x1B);              // Option-Left, x
        Mac(0x50, 0xE3); Mac(0x1C);              // Command-Left, y
        Mac(0x4F, 0xE3); Mac(0x1D);              // Command-Right, z
        await Task.Delay(200);
        Check("Option/Command arrows", box.Text == "yone two xthreez", box.Text);
        Mac(0x50, 0xE2, 0xE1);                   // Shift-Option-Left selects a word
        await Task.Delay(200);
        Check("Shift extends", box.SelectedText == "xthreez", box.SelectedText);
        Mac(0x2A, 0xE3);                         // Command-Backspace
        await Task.Delay(200);
        Check("Command-Backspace", box.Text is "" or "xthreez", $"'{box.Text}'");
        box.Text = "abc"; box.Select(3, 0);
        Mac(0x04, 0xE3); Mac(0x05);              // Command-A, b
        await Task.Delay(200);
        Check("Command-A", box.Text == "b", box.Text);

        var left = new List<ushort>();
        input.Leaving += left.Add;
        input.MoveAbsolute(0, 32768);
        input.MoveRelative(-10, 0);
        var early = left.Count;
        input.MoveRelative(-20, 0); input.MoveRelative(-20, 0); input.MoveRelative(-20, 0);
        Check("pushing the edge leaves once", early == 0 && left.Count == 1 && Math.Abs(left[0] - 32768) < 200, string.Join(",", left));

        var moved = 0;
        input.Displaced += () => moved++;
        input.Activate();
        input.MoveAbsolute(20000, 20000);
        for (var i = 0; i < 100; i++) input.MoveRelative(9, -4);
        var own = moved;
        Cursor.Position = new Point(Cursor.Position.X - 50, Cursor.Position.Y + 50);
        input.MoveRelative(1, 1); input.MoveRelative(1, 1);
        Check("notices another mouse once", own == 0 && moved == 1, $"own moves {own}, other mouse {moved}");

        MoveTo(pad);
        events.Clear();
        for (byte b = 0; b < 5; b++) Tap(b);
        await Task.Delay(300);
        Check("five buttons", string.Join(",", events) ==
            "down Left,up Left,down Right,up Right,down Middle,up Middle,down XButton1,up XButton1,down XButton2,up XButton2",
            string.Join(",", events));

        Require(); input.Key(0xE1, true); input.Key(0xE2, true); input.Key(0xE3, true); input.Button(0, true);
        await Task.Delay(100);
        input.Deactivate();
        await Task.Delay(700);
        var held = new[] { 0x10, 0x12, 0x5B, 0x01 }.Where(v => GetAsyncKeyState(v) < 0).ToList();
        Check("deactivate releases all", held.Count == 0, $"{held.Count} held");

        input.Activate(); Require(); input.Key(0xE3, true);
        await Task.Delay(100);
        input.Deactivate();
        await Task.Delay(700);
        Check("no Start menu on release", Form.ActiveForm == this, Form.ActiveForm == this ? "still in front" : "lost the foreground");

        TestClipboard();

        input.Activate();
        var now = Cursor.Position;
        input.MoveRelative(start.X - now.X, start.Y - now.Y);
    }

    /// <summary>Skipped when the clipboard holds something this could not put back.</summary>
    void TestClipboard()
    {
        var before = Clipboard.GetDataObject();
        var formats = before?.GetFormats(false) ?? [];
        var plain = new[] { "UnicodeText", "Text", "OEMText", "Locale", "System.String" };
        if (formats.Except(plain).Any()) { log.Add("skip clipboard: it holds more than plain text"); return; }
        var text = Clipboard.ContainsText() ? Clipboard.GetText() : null;
        try
        {
            var shared = new SharedClipboard();
            Check("old clipboard stays here", shared.TakeNew() is null, "nothing taken");
            shared.Put("맥에서\n온 글");
            Check("clipboard from the Mac", Clipboard.GetText() == "맥에서\r\n온 글" && shared.TakeNew() is null, "stored, not sent back");
            Clipboard.SetDataObject("copied here", true);
            Check("clipboard to the Mac", shared.TakeNew() == "copied here" && shared.TakeNew() is null, "taken once");
            var secret = new DataObject("a password");
            secret.SetData("ExcludeClipboardContentFromMonitorProcessing", false, new MemoryStream(new byte[4]));
            Clipboard.SetDataObject(secret, true);
            Check("marked secrets stay here", shared.TakeNew() is null, "nothing taken");
        }
        finally { if (text is null) Clipboard.Clear(); else Clipboard.SetText(text); }
    }

    /// <summary>True only when input would land in this window and nowhere else.</summary>
    bool Safe()
    {
        var p = Cursor.Position;
        GetWindowThreadProcessId(GetForegroundWindow(), out var front);
        GetWindowThreadProcessId(WindowFromPoint((long)p.Y << 32 | (uint)p.X), out var under);
        return front == Environment.ProcessId && under == Environment.ProcessId;
    }

    void Require()
    {
        if (!Safe()) throw new InvalidOperationException("stopped before sending input to another window: " + Diagnose());
    }

    string Diagnose()
    {
        var p = Cursor.Position;
        GetWindowThreadProcessId(GetForegroundWindow(), out var front);
        GetWindowThreadProcessId(WindowFromPoint((long)p.Y << 32 | (uint)p.X), out var under);
        static string Name(uint id) { try { return System.Diagnostics.Process.GetProcessById((int)id).ProcessName; } catch { return "?"; } }
        return $"cursor {p}, box {box.RectangleToScreen(box.ClientRectangle)}, focused {box.Focused}, "
            + $"front {Name(front)}, under cursor {Name(under)}, swapped {SystemInformation.MouseButtonsSwapped}, events [{string.Join(",", events)}]";
    }

    void MoveTo(Control c)
    {
        var p = c.PointToScreen(new Point(c.Width / 2, c.Height / 2));
        var now = Cursor.Position;
        input.MoveRelative(p.X - now.X, p.Y - now.Y);
    }

    void Press(ushort usage) { Require(); input.Key(usage, true); input.Key(usage, false); }
    void Tap(byte button) { Require(); input.Button(button, true); input.Button(button, false); }

    [LibraryImport("user32.dll")] private static partial nint GetForegroundWindow();
    [LibraryImport("user32.dll")] private static partial int SetForegroundWindow(nint window);
    [LibraryImport("user32.dll")] private static partial nint WindowFromPoint(long xy);
    [LibraryImport("user32.dll")] private static partial uint GetWindowThreadProcessId(nint window, out uint process);
    [LibraryImport("user32.dll")] private static partial short GetAsyncKeyState(int vk);
}
