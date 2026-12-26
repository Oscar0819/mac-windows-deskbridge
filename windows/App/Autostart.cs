using Microsoft.Win32;

namespace DeskBridge;

/// <summary>Starts DeskBridge in the tray when this user signs in. Off until the person turns it on.</summary>
static class Autostart
{
    const string Run = @"Software\Microsoft\Windows\CurrentVersion\Run", Name = "DeskBridge";
    static string Command => $"\"{Environment.ProcessPath}\" --tray";

    public static bool Enabled
    {
        get
        {
            using var k = Registry.CurrentUser.OpenSubKey(Run);
            return k?.GetValue(Name) as string == Command;
        }
        set
        {
            using var k = Registry.CurrentUser.CreateSubKey(Run);
            if (value) k.SetValue(Name, Command); else k.DeleteValue(Name, false);
        }
    }
}
