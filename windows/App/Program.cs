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
        if (args is ["--capturetest", var numbers])
        {
            ApplicationConfiguration.Initialize();
            CaptureTest.Run(numbers);
            return;
        }
        if (args is ["--picture", var png])  // draws the window without connecting, to check its layout
        {
            ApplicationConfiguration.Initialize();
            new MainForm(preview: true).SavePicture(png);
            return;
        }
        using var single = new Mutex(true, "DeskBridge.SingleInstance", out var first);
        using var show = new EventWaitHandle(false, EventResetMode.AutoReset, "DeskBridge.Show");
        if (!first) { show.Set(); return; }  // bring up the window of the one that is running
        ApplicationConfiguration.Initialize();
        var form = new MainForm();
        ThreadPool.RegisterWaitForSingleObject(show, (_, _) => form.ShowFromAnywhere(), null, Timeout.Infinite, false);
        if (!args.Contains("--tray") || !form.IsConfigured) form.Show();
        Application.Run();
        GC.KeepAlive(form);
    }
}
