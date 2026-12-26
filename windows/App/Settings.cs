using System.Security.Cryptography;
using System.Text;

namespace DeskBridge;

/// <summary>Address and key, encrypted for this Windows user.</summary>
static class Settings
{
    static readonly string File = Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DeskBridge", "settings.dat");

    public static (string Host, string Key)? Load()
    {
        try
        {
            var parts = Encoding.UTF8.GetString(ProtectedData.Unprotect(
                System.IO.File.ReadAllBytes(File), null, DataProtectionScope.CurrentUser)).Split('\n');
            return parts.Length == 2 ? (parts[0], parts[1]) : null;
        }
        catch (Exception e) when (e is IOException or UnauthorizedAccessException or CryptographicException) { return null; }
    }

    public static void Save(string host, string key)
    {
        Directory.CreateDirectory(Path.GetDirectoryName(File)!);
        System.IO.File.WriteAllBytes(File, ProtectedData.Protect(
            Encoding.UTF8.GetBytes(host + "\n" + key), null, DataProtectionScope.CurrentUser));
    }
}
