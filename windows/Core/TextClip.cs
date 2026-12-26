using System.Buffers.Binary;
using System.Text;

namespace DeskBridge;

/// <summary>Clipboard text split into messages small enough to travel between other messages.</summary>
public static class TextClip
{
    public const int MaxBytes = 1 << 20;
    const int Chunk = 1000;
    static readonly UTF8Encoding Strict = new(false, true);

    /// <summary>Null when there is nothing to send or it is too long. Line ends travel as \n.</summary>
    public static List<byte[]>? Messages(string text)
    {
        var bytes = Encoding.UTF8.GetBytes(text.Replace("\r\n", "\n"));
        if (bytes.Length is 0 or > MaxBytes) return null;
        var begin = new byte[5];
        begin[0] = (byte)MessageType.ClipBegin;
        BinaryPrimitives.WriteUInt32LittleEndian(begin.AsSpan(1), (uint)bytes.Length);
        var all = new List<byte[]> { begin };
        foreach (var part in bytes.Chunk(Chunk)) all.Add([(byte)MessageType.ClipData, .. part]);
        return all;
    }

    public sealed class Receiver
    {
        readonly MemoryStream buffer = new();
        int expected;

        /// <summary>Returns the text once its last piece arrives. A new beginning drops an unfinished text.</summary>
        public string? Take(ReadOnlySpan<byte> m)
        {
            if (m[0] == (byte)MessageType.ClipBegin && m.Length == 5)
            {
                var n = BinaryPrimitives.ReadUInt32LittleEndian(m[1..]);
                buffer.SetLength(0);
                expected = n <= MaxBytes ? (int)n : 0;
            }
            else if (m[0] == (byte)MessageType.ClipData && expected > 0)
            {
                buffer.Write(m[1..]);
                if (buffer.Length < expected) return null;
                var whole = buffer.Length == expected ? buffer.ToArray() : null;
                buffer.SetLength(0);
                expected = 0;
                try { return whole is null ? null : Strict.GetString(whole); }
                catch (DecoderFallbackException) { }
            }
            return null;
        }
    }
}
