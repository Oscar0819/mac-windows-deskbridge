using System.Runtime.InteropServices;

namespace DeskBridge;

/// <summary>The Windows clipboard as text. Use on the window's thread only. Contents are never logged.</summary>
sealed partial class SharedClipboard
{
    /// <summary>What was there before DeskBridge started stays on this PC.</summary>
    uint seen = GetClipboardSequenceNumber();

    /// <summary>Text copied since the last call, if any.</summary>
    public string? TakeNew()
    {
        var now = GetClipboardSequenceNumber();
        if (now == seen) return null;
        try
        {
            var data = Clipboard.GetDataObject();
            seen = now;
            return data is null || IsSecret(data) ? null : data.GetData(DataFormats.UnicodeText) as string;
        }
        catch (ExternalException) { return null; }  // another app is using it; try again next time
    }

    public bool Put(string text)
    {
        try { Clipboard.SetDataObject(text.ReplaceLineEndings("\r\n"), true, 10, 50); }
        catch (ExternalException) { return false; }
        seen = GetClipboardSequenceNumber();
        return true;
    }

    /// <summary>Password managers use these formats to keep a secret out of clipboard history and the cloud.</summary>
    static bool IsSecret(IDataObject data)
    {
        if (data.GetDataPresent("ExcludeClipboardContentFromMonitorProcessing", false)) return true;
        foreach (var name in new[] { "CanIncludeInClipboardHistory", "CanUploadToCloudClipboard" })
            if (data.GetDataPresent(name, false) && data.GetData(name, false) is MemoryStream s && s.ReadByte() == 0) return true;
        return false;
    }

    [LibraryImport("user32.dll")] private static partial uint GetClipboardSequenceNumber();
}
