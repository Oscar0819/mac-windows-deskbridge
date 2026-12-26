using System.Diagnostics;
using System.Net.NetworkInformation;
using Microsoft.Win32;

namespace DeskBridge;

/// <summary>
/// "Projecting to this PC" keeps a Wi-Fi Direct adapter up that shares the radio, which makes the cursor
/// stutter about every 0.1 s. Only looks; changing it is left to the person, in Settings.
/// </summary>
static class Projection
{
    public static bool Disturbs()
    {
        try
        {
            using var k = Registry.LocalMachine.OpenSubKey(@"SOFTWARE\Microsoft\PlayToReceiver");
            return Disturbs(k?.GetValue("AutoEnabled") is 1, NetworkInterface.GetAllNetworkInterfaces()
                .Where(n => n.OperationalStatus == OperationalStatus.Up).Select(n => n.Description));
        }
        catch (Exception e) when (e is NetworkInformationException or UnauthorizedAccessException or System.Security.SecurityException or IOException) { return false; }
    }

    public static bool Disturbs(bool enabled, IEnumerable<string> activeAdapters) =>
        enabled && activeAdapters.Any(a => a.Contains("Wi-Fi Direct", StringComparison.OrdinalIgnoreCase));

    public static void OpenSettings() => Process.Start(new ProcessStartInfo("ms-settings:project") { UseShellExecute = true })?.Dispose();
}
