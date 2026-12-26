namespace DeskBridge;

/// <summary>State changes only, never which keys were pressed. Restarted at each launch.</summary>
static class Log
{
    static readonly object Gate = new();
    static readonly string Path = System.IO.Path.Combine(
        Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData), "DeskBridge", "log.txt");
    static bool started;

    public static void Write(string text)
    {
        lock (Gate)
        {
            try
            {
                Directory.CreateDirectory(System.IO.Path.GetDirectoryName(Path)!);
                var line = $"{DateTime.Now:HH:mm:ss.fff} {text}{Environment.NewLine}";
                if (started) File.AppendAllText(Path, line); else File.WriteAllText(Path, line);
                started = true;
            }
            catch (Exception e) when (e is IOException or UnauthorizedAccessException) { }
        }
    }
}
