using Microsoft.Win32;

namespace DeskBridge;

/// <summary>
/// Starts DeskBridge in the tray when this user signs in. The entry points at a copy in the user's
/// program folder, so the downloaded file can be deleted.
/// </summary>
static class Autostart
{
    const string Run = @"Software\Microsoft\Windows\CurrentVersion\Run", Name = "DeskBridge";
    static readonly string Installed = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "Programs", "DeskBridge", "DeskBridge.exe");
    static string Command => $"\"{Installed}\" --tray";
    static bool IsInstalledCopy => string.Equals(Environment.ProcessPath, Installed, StringComparison.OrdinalIgnoreCase);

    public static bool Enabled
    {
        get
        {
            using var k = Registry.CurrentUser.OpenSubKey(Run);
            return string.Equals(k?.GetValue(Name) as string, Command, StringComparison.OrdinalIgnoreCase);
        }
        set
        {
            if (value) Install();
            using var k = Registry.CurrentUser.CreateSubKey(Run);
            if (value) k.SetValue(Name, Command); else k.DeleteValue(Name, false);
        }
    }

    /// <summary>A newer download was started: let the next sign-in use it too.</summary>
    public static void Refresh()
    {
        try { if (Enabled) Install(); }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or System.Security.SecurityException) { Log.Write("could not update the installed copy"); }
    }

    static void Install()
    {
        if (IsInstalledCopy || Environment.ProcessPath is not { } me) return;
        Directory.CreateDirectory(Path.GetDirectoryName(Installed)!);
        var part = Installed + ".new";
        using (var from = new FileStream(me, FileMode.Open, FileAccess.Read, FileShare.ReadWrite | FileShare.Delete))
        using (var to = File.Create(part)) from.CopyTo(to);
        File.Move(part, Installed, overwrite: true);
    }
}
