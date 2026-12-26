using System.Diagnostics;
using System.Runtime.InteropServices;

namespace DeskBridge;

sealed unsafe partial class FrontWindow : IFrontWindow
{
    static readonly HashSet<string> Terminals = new(StringComparer.OrdinalIgnoreCase)
        { "WindowsTerminal", "OpenConsole", "conhost", "cmd", "powershell", "pwsh", "mintty", "wezterm-gui", "alacritty", "putty", "kitty" };
    static readonly HashSet<string> Browsers = new(StringComparer.OrdinalIgnoreCase)
        { "chrome", "msedge", "firefox", "whale", "brave", "opera", "vivaldi" };

    public FrontApp Kind
    {
        get
        {
            var window = GetForegroundWindow();
            var thread = GetWindowThreadProcessId(window, out var id);
            if (window == 0) return FrontApp.Other;
            if (ClassOf(window) == "ConsoleWindowClass") return FrontApp.Terminal;
            string name;
            try { using var p = Process.GetProcessById((int)id); name = p.ProcessName; }
            catch (Exception e) when (e is ArgumentException or InvalidOperationException) { return FrontApp.Other; }
            if (Terminals.Contains(name)) return FrontApp.Terminal;
            if (Browsers.Contains(name)) return FrontApp.Browser;
            if (!name.Equals("explorer", StringComparison.OrdinalIgnoreCase)) return FrontApp.Other;
            // Only the file list itself: while renaming or typing in Explorer, it is a normal text field.
            var info = new GUITHREADINFO { Size = sizeof(GUITHREADINFO) };
            return GetGUIThreadInfo(thread, ref info) != 0 && ClassOf(info.Focus) is "DirectUIHWND" or "SysListView32"
                ? FrontApp.FileList : FrontApp.Other;
        }
    }

    public void Minimize() => PostMessageW(GetForegroundWindow(), 0x0112 /* WM_SYSCOMMAND */, 0xF020 /* SC_MINIMIZE */, 0);

    static string ClassOf(nint window)
    {
        var text = stackalloc char[128];
        return new string(text, 0, GetClassNameW(window, text, 128));
    }

    struct GUITHREADINFO
    {
        public int Size, Flags;
        public nint Active, Focus, Capture, MenuOwner, MoveSize, Caret;
        public int Left, Top, Right, Bottom;
    }

    [LibraryImport("user32.dll")] private static partial nint GetForegroundWindow();
    [LibraryImport("user32.dll")] private static partial uint GetWindowThreadProcessId(nint window, out uint process);
    [LibraryImport("user32.dll")] private static partial int GetClassNameW(nint window, char* text, int max);
    [LibraryImport("user32.dll")] private static partial int GetGUIThreadInfo(uint thread, ref GUITHREADINFO info);
    [LibraryImport("user32.dll")] private static partial int PostMessageW(nint window, uint message, nint w, nint l);
}
