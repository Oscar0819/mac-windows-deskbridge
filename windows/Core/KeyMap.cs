namespace DeskBridge;

/// <summary>How to inject a key: a set 1 scan code (layout independent), or a virtual key when Vk is not 0.</summary>
public readonly record struct WinKey(ushort Scan, bool Extended, ushort Vk);

public static class KeyMap
{
    /// <summary>A key Windows assigns to nothing. Pressed while Alt or Win is held, it stops their release from opening a menu.</summary>
    public const ushort NoKey = 0xFFE8;

    static readonly Dictionary<ushort, WinKey> Map = Build();

    public static bool TryGet(ushort usage, out WinKey key) => Map.TryGetValue(usage, out key);
    public static int Count => Map.Count;

    static Dictionary<ushort, WinKey> Build()
    {
        var m = new Dictionary<ushort, WinKey>();
        void Run(ushort first, params byte[] scans)
        {
            for (var i = 0; i < scans.Length; i++) m.Add((ushort)(first + i), new(scans[i], false, 0));
        }
        void Ext(ushort usage, byte scan) => m.Add(usage, new(scan, true, 0));
        void Vk(ushort usage, ushort vk) => m.Add(usage, new(0, false, vk));

        // a-z
        Run(0x04, 0x1E, 0x30, 0x2E, 0x20, 0x12, 0x21, 0x22, 0x23, 0x17, 0x24, 0x25, 0x26, 0x32,
                  0x31, 0x18, 0x19, 0x10, 0x13, 0x1F, 0x14, 0x16, 0x2F, 0x11, 0x2D, 0x15, 0x2C);
        // 1-9 0, enter esc backspace tab space, - = [ ] \
        Run(0x1E, 0x02, 0x03, 0x04, 0x05, 0x06, 0x07, 0x08, 0x09, 0x0A, 0x0B,
                  0x1C, 0x01, 0x0E, 0x0F, 0x39, 0x0C, 0x0D, 0x1A, 0x1B, 0x2B);
        // ; ' ` , . / caps, F1-F12
        Run(0x33, 0x27, 0x28, 0x29, 0x33, 0x34, 0x35, 0x3A,
                  0x3B, 0x3C, 0x3D, 0x3E, 0x3F, 0x40, 0x41, 0x42, 0x43, 0x44, 0x57, 0x58);
        Vk(0x46, 0x2C);        // Print Screen
        Run(0x47, 0x46);       // Scroll Lock
        Vk(0x48, 0x13);        // Pause
        Ext(0x49, 0x52); Ext(0x4A, 0x47); Ext(0x4B, 0x49); Ext(0x4C, 0x53); Ext(0x4D, 0x4F); Ext(0x4E, 0x51);
        Ext(0x4F, 0x4D); Ext(0x50, 0x4B); Ext(0x51, 0x50); Ext(0x52, 0x48);
        Vk(0x53, 0x90);        // Num Lock
        Ext(0x54, 0x35);
        Run(0x55, 0x37, 0x4A, 0x4E);
        Ext(0x58, 0x1C);
        // Keypad digits as virtual keys, so they type digits even when Num Lock is off
        for (ushort i = 0; i < 9; i++) Vk((ushort)(0x59 + i), (ushort)(0x61 + i));
        Vk(0x62, 0x60);
        Vk(0x63, 0x6E);
        Run(0x64, 0x56);       // ISO key
        Ext(0x65, 0x5D);       // Menu
        Run(0x67, 0x59);       // keypad =
        for (ushort i = 0; i < 12; i++) Vk((ushort)(0x68 + i), (ushort)(0x7C + i));  // F13-F24
        Vk(0x90, 0x15);        // Hangul
        Vk(0x91, 0x19);        // Hanja
        Vk(NoKey, 0xE8);
        Run(0xE0, 0x1D, 0x2A, 0x38);
        Ext(0xE3, 0x5B);
        Ext(0xE4, 0x1D);
        Run(0xE5, 0x36);
        Ext(0xE6, 0x38); Ext(0xE7, 0x5C);
        return m;
    }
}

public static class ScreenMath
{
    /// <summary>Pixel to SendInput's 0-65535 range, aimed at the pixel's centre so repeated moves do not drift.</summary>
    public static int ToAbsolute(int pixel, int origin, int size) =>
        (int)(((long)(pixel - origin) * 65536 + 32768) / size);
}
