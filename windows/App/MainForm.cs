namespace DeskBridge;

sealed class MainForm : Form
{
    readonly int Port = 47800;
    readonly string? rehearsal;  // test aid: where to write what happened; nothing else is saved
    readonly Label status = new() { AutoSize = true, MaximumSize = new Size(420, 0), Margin = new Padding(3, 3, 3, 12) };
    readonly Label number = new() { AutoSize = true, Font = new Font("Segoe UI", 30, FontStyle.Bold), Anchor = AnchorStyles.None, Visible = false };
    readonly Button same = new() { Text = "숫자가 같아요", AutoSize = true, Visible = false };
    readonly Button cancel = new() { Text = "취소", AutoSize = true, Visible = false };
    readonly Button find = new() { Text = "맥 찾아서 연결", AutoSize = true };
    readonly Button toggle = new() { AutoSize = true };
    readonly LinkLabel manual = new() { Text = "주소와 키를 직접 입력", AutoSize = true, Margin = new Padding(3, 12, 3, 3) };
    readonly TableLayoutPanel fields = new() { AutoSize = true, ColumnCount = 2, Visible = false };
    readonly TextBox host = new() { Width = 300, PlaceholderText = "예: 192.168.0.10" };
    readonly TextBox key = new() { Width = 300, PlaceholderText = "맥 메뉴의 ‘윈도우 연결 정보’에 있는 키", UseSystemPasswordChar = true };
    readonly CheckBox login = new() { Text = "로그인할 때 자동 실행 (트레이)", AutoSize = true, Margin = new Padding(3, 12, 3, 3) };
    readonly LinkLabel projection = new()
    {
        Text = "‘이 PC에 프로젝션’(무선 화면 수신)이 켜져 있어 커서가 끊길 수 있습니다. 쓰지 않으면 설정에서 ‘항상 꺼짐’으로 바꾸세요. 설정 열기",
        AutoSize = true, MaximumSize = new Size(420, 0), Margin = new Padding(3, 12, 3, 3), Visible = false,
    };
    readonly NotifyIcon tray = new() { Visible = true };
    readonly ToolStripMenuItem trayStatus = new() { Enabled = false }, trayToggle = new(), trayLogin = new("로그인할 때 자동 실행");
    readonly InputInjector raw = new();
    readonly SmoothSink injector;
    readonly SharedClipboard clipboard = new();
    CancellationTokenSource? running, pairing;
    TaskCompletionSource<bool>? answer;
    ClientStatus? last;
    bool quitting, explained, showing, firstRun;

    public bool IsConfigured { get; }

    public MainForm(bool preview = false, int rehearsalPort = 0, string? report = null)
    {
        if (report is not null) (Port, rehearsal) = (rehearsalPort, report);
        injector = new SmoothSink(new ShortcutSink(raw, new FrontWindow()));
        Text = "DeskBridge";
        Font = new Font("Malgun Gothic", 10);
        AutoScaleMode = AutoScaleMode.Dpi;
        AutoSize = true;
        AutoSizeMode = AutoSizeMode.GrowAndShrink;
        MinimumSize = new Size(480, 0);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;

        fields.Controls.Add(new Label { Text = "맥 주소", AutoSize = true, Anchor = AnchorStyles.Left }, 0, 0);
        fields.Controls.Add(host, 1, 0);
        fields.Controls.Add(new Label { Text = "연결 키", AutoSize = true, Anchor = AnchorStyles.Left }, 0, 1);
        fields.Controls.Add(key, 1, 1);
        FlowLayoutPanel Row(params Control[] c) { var p = new FlowLayoutPanel { AutoSize = true, WrapContents = false, Margin = Padding.Empty }; p.Controls.AddRange(c); return p; }
        var rows = new TableLayoutPanel { AutoSize = true, ColumnCount = 1, Padding = new Padding(18) };
        foreach (var c in new Control[] { status, number, Row(same, cancel), Row(find, toggle), manual, fields, login, projection }) rows.Controls.Add(c);
        Controls.Add(rows);

        var menu = new ContextMenuStrip();
        menu.Items.AddRange([trayStatus, new ToolStripSeparator(), new ToolStripMenuItem("DeskBridge 창 열기", null, (_, _) => Reveal()),
            trayToggle, trayLogin, new ToolStripSeparator(), new ToolStripMenuItem("종료", null, (_, _) => Quit())]);
        menu.Opening += (_, _) => trayLogin.Checked = Autostart.Enabled;
        tray.ContextMenuStrip = menu;
        tray.MouseClick += (_, e) => { if (e.Button == MouseButtons.Left) Reveal(); };

        find.Click += async (_, _) => await PairAsync();
        same.Click += (_, _) => answer?.TrySetResult(true);
        cancel.Click += (_, _) => pairing?.Cancel();
        toggle.Click += (_, _) => Toggle();
        trayToggle.Click += (_, _) => Toggle();
        manual.LinkClicked += (_, _) => fields.Visible = !fields.Visible;
        login.Click += (_, _) => { if (!firstRun) SetAutostart(login.Checked); };  // on the first run it counts once connected
        projection.LinkArea = new LinkArea(projection.Text.Length - 5, 5);
        projection.LinkClicked += (_, _) => Projection.OpenSettings();
        trayLogin.Click += (_, _) => SetAutostart(!trayLogin.Checked);
        VisibleChanged += (_, _) => { if (Visible && !firstRun) login.Checked = Autostart.Enabled; if (Visible) CheckProjection(); };
        Activated += (_, _) => CheckProjection();  // coming back from Settings
        FormClosing += (_, e) =>
        {
            if (quitting || e.CloseReason != CloseReason.UserClosing) { Shutdown(); return; }
            e.Cancel = true;
            pairing?.Cancel();
            Hide();
            if (explained) return;
            explained = true;
            tray.ShowBalloonTip(5000, "DeskBridge", "트레이에서 계속 실행됩니다. 끝내려면 아이콘을 우클릭해 ‘종료’를 고르세요.", ToolTipIcon.Info);
        };

        if (preview) { tray.Visible = false; return; }
        SmoothRunner.Start(injector);
        _ = Handle;  // the tray needs this thread's message loop even while the window was never shown
        ShowStatus("맥에서 DeskBridge를 켜 두세요.", null);
        if (rehearsal is null && Settings.Load() is { } s)
        {
            (host.Text, key.Text) = s;
            IsConfigured = true;
            Start(save: false);
            Task.Run(Autostart.Refresh);
        }
        else
        {
            firstRun = login.Checked = true;
            Shown += async (_, _) => await PairAsync(patient: true);
        }
    }

    void Rehearse(string what) { if (rehearsal is not null) File.AppendAllText(rehearsal, what + "\n"); }

    void CheckProjection() { if (tray.Visible) Task.Run(() => { var on = Projection.Disturbs(); Post(() => projection.Visible = on); }); }

    public void SavePicture(string path)
    {
        ShowStatus("맥 화면에도 같은 숫자가 보이나요? 다르면 다른 기기가 끼어든 것이니 취소하세요.", null);
        number.Text = "123 456";
        number.Visible = same.Visible = cancel.Visible = projection.Visible = login.Checked = true;
        Show();
        Application.DoEvents();
        using var bmp = new Bitmap(Width, Height);
        DrawToBitmap(bmp, new Rectangle(Point.Empty, Size));
        bmp.Save(path);
    }

    public void ShowFromAnywhere() => Post(Reveal);

    void Reveal()
    {
        Show();
        WindowState = FormWindowState.Normal;
        Activate();
    }

    void Quit() { quitting = true; Shutdown(); Application.ExitThread(); }

    void Shutdown()
    {
        pairing?.Cancel();
        Stop();
        injector.Deactivate();
        tray.Visible = false;
    }

    void Toggle() { if (running is null) Start(save: true); else Stop(); }

    void SetAutostart(bool on)
    {
        try { Autostart.Enabled = on; }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException)
        {
            MessageBox.Show(this, "자동 실행을 바꾸지 못했습니다: " + e.Message);
        }
        login.Checked = Autostart.Enabled;
    }

    /// <summary>Finds the Mac that is waiting for a new PC, compares the number, and stores the key it hands over.</summary>
    /// <param name="patient">Keeps looking for ten minutes, so the Mac can be started later.</param>
    async Task PairAsync(bool patient = false)
    {
        var stop = pairing = new CancellationTokenSource();
        find.Enabled = toggle.Enabled = trayToggle.Enabled = false;
        cancel.Visible = true;
        try
        {
            status.Text = patient ? "맥을 찾는 중입니다. 맥에서도 DeskBridge를 켜 두세요. 찾으면 두 화면에 숫자가 나옵니다."
                : "같은 네트워크에서 맥을 찾는 중…";
            Rehearse("looking");
            var until = DateTime.UtcNow + (patient ? TimeSpan.FromMinutes(10) : TimeSpan.Zero);
            var result = PairResult.NotWaiting;
            var macs = await Pairing.FindAsync(Port, stop.Token);
            while (true)
            {
                foreach (var mac in macs)
                {
                    (result, var psk) = await Pairing.RunAsync(mac, Port, AskAsync, stop.Token);
                    if (psk is not null)
                    {
                        Stop();
                        (host.Text, key.Text) = (mac, PairingKey.Format(psk));
                        Start(save: true);
                        if (firstRun) { firstRun = false; if (login.Checked && rehearsal is null) SetAutostart(true); }
                    }
                    if (result != PairResult.NotWaiting) break;
                }
                if (result != PairResult.NotWaiting || DateTime.UtcNow >= until) break;
                await Task.Delay(3000, stop.Token);
                macs = await Pairing.FindAsync(Port, stop.Token);
                Rehearse($"looked again: {macs.Count}");
            }
            if (result == PairResult.Refused) status.Text = "연결하지 않았습니다. 맥에서 취소했거나 시간이 지났습니다.";
            else if (result == PairResult.NotWaiting)
                status.Text = macs.Count == 0 ? "맥을 찾지 못했습니다. 같은 공유기에 연결되어 있고 맥에서 DeskBridge가 켜져 있는지 확인하세요."
                    : "맥은 찾았지만 기다리고 있지 않습니다. 맥 메뉴바의 DeskBridge에서 ‘새 윈도우 PC 연결…’을 먼저 여세요.";
        }
        catch (OperationCanceledException) { status.Text = "취소했습니다."; }
        finally
        {
            pairing = null;
            number.Visible = same.Visible = cancel.Visible = false;
            find.Enabled = toggle.Enabled = trayToggle.Enabled = true;
        }
    }

    /// <summary>Called off the window's thread.</summary>
    async Task<bool> AskAsync(string code, CancellationToken over)
    {
        var reply = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        using var _ = over.Register(() => reply.TrySetCanceled(over));
        Post(() =>
        {
            answer = reply;
            number.Text = code[..3] + " " + code[3..];
            number.Visible = same.Visible = true;
            status.Text = "맥 화면에도 같은 숫자가 보이나요? 다르면 다른 기기가 끼어든 것이니 취소하세요.";
            Reveal();
            if (rehearsal is not null) { Rehearse("number " + number.Text); same.PerformClick(); }
        });
        var yes = await reply.Task.ConfigureAwait(false);
        Post(() => { same.Visible = false; status.Text = "맥에서도 ‘숫자가 같아요’를 누르세요."; });
        return yes;
    }

    void Start(bool save)
    {
        var address = host.Text.Trim();
        if (address.Length == 0 || PairingKey.Parse(key.Text) is not { } psk)
        {
            fields.Visible = true;
            ShowStatus(address.Length == 0 ? "맥 주소를 입력하세요." : "연결 키 형식이 맞지 않습니다. 26자를 다시 확인하세요.", null);
            return;
        }
        if (save && rehearsal is null)
        {
            try { Settings.Save(address, key.Text.Trim()); }
            catch (Exception e) { MessageBox.Show(this, "설정을 저장하지 못했습니다: " + e.Message); }
        }
        var stop = running = new CancellationTokenSource();
        host.Enabled = key.Enabled = false;
        ShowStatus(Describe(ClientStatus.Connecting), ClientStatus.Connecting);
        var client = new BridgeClient(address, Port, psk, InputInjector.VirtualScreen, injector);
        void Leave(ushort y) => client.SendLeave(y);
        raw.Leaving += Leave;
        raw.Displaced += client.SendDisplaced;
        stop.Token.Register(() => { raw.Leaving -= Leave; raw.Displaced -= client.SendDisplaced; });
        var sender = new ScreenSender(psk, Port);
        sender.Showing += on => { Log.Write(on ? "showing the screen" : "not showing the screen"); Post(() => { if (running == stop) { showing = on; ShowStatus(last is { } l ? Describe(l) : status.Text, last); } }); };
        client.ViewWanted += mac => { if (mac is null) sender.Stop(); else sender.Start(mac); };
        client.StatusChanged += s => Log.Write($"status {s}");
        client.StatusChanged += s => Post(() =>
        {
            if (running != stop) return;
            Rehearse($"status {s}");
            if (rehearsal is not null && s == ClientStatus.Connected) { Quit(); return; }
            // Control just went back to the Mac: take along what was copied here.
            if (last == ClientStatus.Controlling && s == ClientStatus.Connected && clipboard.TakeNew() is { } text)
            {
                Log.Write("sending clipboard text");
                client.SendText(text);
            }
            if (pairing is null) ShowStatus(Describe(s), s); else last = s;
        });
        client.TextReceived += t => Post(() =>
        {
            if (running == stop) Log.Write(clipboard.Put(t) ? "received clipboard text" : "clipboard busy, text dropped");
        });
        Task.Run(async () =>
        {
            try { await client.RunAsync(stop.Token); }
            catch (Exception e) { Post(() => { if (running == stop) { Stop(); status.Text = "오류: " + e.Message; } }); }
        });
    }

    void Stop()
    {
        if (running is null) return;
        running.Cancel();
        running = null;
        showing = false;
        host.Enabled = key.Enabled = true;
        ShowStatus("연결을 끊었습니다.", null);
    }

    void ShowStatus(string text, ClientStatus? s)
    {
        last = s;
        if (showing && s is not null) text = "맥에 이 화면을 보여주는 중. " + text;
        status.Text = trayStatus.Text = text;
        tray.Text = (showing ? "화면을 맥에 보여주는 중: " : "DeskBridge: ") + s switch
        {
            ClientStatus.Connected => "연결됨", ClientStatus.Controlling => "맥이 조작하는 중", null => "연결 안 함", _ => "맥을 기다리는 중",
        };
        var old = tray.Icon;
        tray.Icon = Icon = TrayIcon.Draw(s);
        old?.Dispose();
        toggle.Text = trayToggle.Text = running is null ? "연결" : "연결 끊기";
    }

    void Post(Action a)
    {
        try { if (IsHandleCreated) BeginInvoke(a); }
        catch (InvalidOperationException) { }  // the window is closing
    }

    static string Describe(ClientStatus s) => s switch
    {
        ClientStatus.Connecting => "맥에 연결하는 중…",
        ClientStatus.Connected => "연결됨. 커서를 맥 화면 끝으로 밀거나 맥에서 ⌃⌥⌘Space를 누르면 이 PC를 조작합니다.",
        ClientStatus.Controlling => "맥이 이 PC를 조작하는 중",
        ClientStatus.Unreachable => "맥을 찾지 못했습니다. 계속 다시 시도합니다. 맥 주소가 바뀌었다면 ‘맥 찾아서 연결’을 누르세요.",
        ClientStatus.WrongKey => "연결 키가 맞지 않습니다. ‘맥 찾아서 연결’로 다시 연결하세요.",
        _ => "연결이 끊겼습니다. 다시 연결합니다.",
    };
}
