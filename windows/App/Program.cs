namespace DeskBridge;

static class Program
{
    [STAThread]
    static void Main(string[] args)
    {
        if (args is ["--selftest", var report])
        {
            ApplicationConfiguration.Initialize();
            Application.Run(new SelfTest(report));
            return;
        }
        using var single = new Mutex(true, "DeskBridge.SingleInstance", out var first);
        if (!first) { MessageBox.Show("DeskBridge가 이미 실행 중입니다."); return; }
        ApplicationConfiguration.Initialize();
        Application.Run(new MainForm());
    }
}

sealed class MainForm : Form
{
    const int Port = 47800;
    readonly TextBox host = new() { Dock = DockStyle.Fill, PlaceholderText = "예: 192.168.0.10" };
    readonly TextBox key = new() { Dock = DockStyle.Fill, PlaceholderText = "맥 메뉴의 ‘윈도우 연결 정보’에 있는 키" };
    readonly Button connect = new() { Text = "연결", AutoSize = true };
    readonly Label status = new() { AutoSize = true, Text = "맥 주소와 연결 키를 입력하세요." };
    readonly InputInjector raw = new();
    readonly SmoothSink injector;
    CancellationTokenSource? running;

    public MainForm()
    {
        injector = new SmoothSink(new ShortcutSink(raw, new FrontWindow()));
        Text = "DeskBridge";
        Font = new Font("Malgun Gothic", 10);
        AutoScaleMode = AutoScaleMode.Dpi;
        ClientSize = new Size(460, 190);
        FormBorderStyle = FormBorderStyle.FixedSingle;
        MaximizeBox = false;
        StartPosition = FormStartPosition.CenterScreen;
        AcceptButton = connect;

        var grid = new TableLayoutPanel { Dock = DockStyle.Fill, ColumnCount = 2, RowCount = 4, Padding = new Padding(14) };
        grid.ColumnStyles.Add(new ColumnStyle(SizeType.AutoSize));
        grid.ColumnStyles.Add(new ColumnStyle(SizeType.Percent, 100));
        grid.Controls.Add(new Label { Text = "맥 주소", AutoSize = true, Anchor = AnchorStyles.Left }, 0, 0);
        grid.Controls.Add(host, 1, 0);
        grid.Controls.Add(new Label { Text = "연결 키", AutoSize = true, Anchor = AnchorStyles.Left }, 0, 1);
        grid.Controls.Add(key, 1, 1);
        grid.Controls.Add(connect, 1, 2);
        grid.Controls.Add(status, 0, 3);
        grid.SetColumnSpan(status, 2);
        Controls.Add(grid);

        SmoothRunner.Start(injector);
        connect.Click += (_, _) => { if (running is null) Start(save: true); else Stop(); };
        FormClosing += (_, _) => { Stop(); injector.Deactivate(); };
        Shown += (_, _) =>
        {
            if (Settings.Load() is not { } s) return;
            (host.Text, key.Text) = s;
            Start(save: false);
        };
    }

    void Start(bool save)
    {
        var address = host.Text.Trim();
        if (address.Length == 0) { status.Text = "맥 주소를 입력하세요."; return; }
        if (PairingKey.Parse(key.Text) is not { } psk) { status.Text = "연결 키 형식이 맞지 않습니다. 26자를 다시 확인하세요."; return; }
        if (save)
        {
            try { Settings.Save(address, key.Text.Trim()); }
            catch (Exception e) { MessageBox.Show(this, "설정을 저장하지 못했습니다: " + e.Message); }
        }
        var stop = running = new CancellationTokenSource();
        host.Enabled = key.Enabled = false;
        connect.Text = "연결 끊기";
        var client = new BridgeClient(address, Port, psk, InputInjector.VirtualScreen, injector);
        void Leave(ushort y) => client.SendLeave(y);
        raw.Leaving += Leave;
        stop.Token.Register(() => raw.Leaving -= Leave);
        client.StatusChanged += s => Log.Write($"status {s}");
        client.StatusChanged += s => Post(() => { if (running == stop) status.Text = Describe(s); });
        Task.Run(async () =>
        {
            try { await client.RunAsync(stop.Token); }
            catch (Exception e) { Post(() => { if (running == stop) { Stop(); status.Text = "오류: " + e.Message; } }); }
        });
    }

    void Stop()
    {
        running?.Cancel();
        running = null;
        host.Enabled = key.Enabled = true;
        connect.Text = "연결";
        status.Text = "연결을 끊었습니다.";
    }

    void Post(Action a)
    {
        try { if (IsHandleCreated) BeginInvoke(a); }
        catch (InvalidOperationException) { }  // the window is closing
    }

    static string Describe(ClientStatus s) => s switch
    {
        ClientStatus.Connecting => "맥에 연결하는 중…",
        ClientStatus.Connected => "연결됨. 맥에서 ⌃⌥⌘Space를 누르면 이 PC를 조작합니다.",
        ClientStatus.Controlling => "맥이 이 PC를 조작하는 중",
        ClientStatus.Unreachable => "맥을 찾지 못했습니다. 주소와 네트워크를 확인하세요. 다시 시도합니다.",
        ClientStatus.WrongKey => "연결 키가 맞지 않습니다. 맥에 표시된 키를 확인하세요.",
        _ => "연결이 끊겼습니다. 다시 연결합니다.",
    };
}
