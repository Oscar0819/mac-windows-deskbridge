using System.Buffers.Binary;
using System.Security.Cryptography;

namespace DeskBridge;

public enum MessageType : byte
{
    ClientInfo = 0x01, Ping = 0x02, Pong = 0x03, Filler = 0x04,
    Activate = 0x10, Deactivate = 0x11, Leave = 0x12, Config = 0x13, Prefer = 0x14,
    ClipBegin = 0x15, ClipData = 0x16, Displaced = 0x17, View = 0x18,
    ScreenInfo = 0x40, Picture = 0x41, GotPicture = 0x42,
    MoveRelative = 0x20, MoveAbsolute = 0x21, Button = 0x22, Scroll = 0x23, Key = 0x30,
}

/// <summary>Where the Windows screen sits relative to the Mac's.</summary>
public enum ScreenSide : byte { None = 0, Left = 1, Right = 2 }

public readonly record struct ScreenInfo(int Left, int Top, int Width, int Height);

/// <summary>Receives input commands. Calls come from one thread at a time.</summary>
public interface IInputSink
{
    void Activate();
    /// <summary>Must release every key and button still held.</summary>
    void Deactivate();
    void MoveRelative(int dx, int dy);
    void MoveAbsolute(ushort x, ushort y);
    void Button(byte button, bool down);
    void Scroll(int dx, int dy);
    void Key(ushort usage, bool down);
    void Configure(ScreenSide side, bool macShortcuts) { }
}

public static class PairingKey
{
    const string Alphabet = "0123456789ABCDEFGHJKMNPQRSTVWXYZ";

    /// <summary>Returns the 16 key bytes, or null when the text is not a valid key.</summary>
    public static byte[]? Parse(string text)
    {
        var bytes = new List<byte>();
        int acc = 0, bits = 0, count = 0;
        foreach (var raw in text.ToUpperInvariant())
        {
            if (raw == '-' || char.IsWhiteSpace(raw)) continue;
            var c = raw switch { 'O' => '0', 'I' or 'L' => '1', _ => raw };
            var v = Alphabet.IndexOf(c);
            if (v < 0) return null;
            count++;
            acc = (acc << 5 | v) & 0xFFF;
            bits += 5;
            if (bits >= 8) { bits -= 8; bytes.Add((byte)(acc >> bits)); }
        }
        return count == 26 && bytes.Count == 16 && (acc & 3) == 0 ? bytes.ToArray() : null;
    }

    public static string Format(byte[] key)
    {
        var text = new System.Text.StringBuilder();
        int acc = 0, bits = 0;
        void Put(int v) { if (text.Length % 6 == 5) text.Append('-'); text.Append(Alphabet[v & 31]); }
        foreach (var b in key)
        {
            acc = (acc << 8 | b) & 0xFFFF;
            for (bits += 8; bits >= 5; ) Put(acc >> (bits -= 5));
        }
        if (bits > 0) Put(acc << (5 - bits));
        return text.ToString();
    }
}

public sealed class SecureChannel(byte[] sendKey, byte[] receiveKey) : IDisposable
{
    readonly AesGcm send = new(sendKey, 16), receive = new(receiveKey, 16);
    ulong sendCount, receiveCount;

    static byte[] Nonce(ulong n)
    {
        var b = new byte[12];
        BinaryPrimitives.WriteUInt64LittleEndian(b.AsSpan(4), n);
        return b;
    }

    public byte[] Seal(ReadOnlySpan<byte> plain)
    {
        var f = new byte[2 + plain.Length + 16];
        BinaryPrimitives.WriteUInt16LittleEndian(f, (ushort)(plain.Length + 16));
        send.Encrypt(Nonce(sendCount++), plain, f.AsSpan(2, plain.Length), f.AsSpan(2 + plain.Length));
        return f;
    }

    public byte[] Open(ReadOnlySpan<byte> body)
    {
        var plain = new byte[body.Length - 16];
        receive.Decrypt(Nonce(receiveCount), body[..^16], body[^16..], plain);
        receiveCount++;
        return plain;
    }

    public void Dispose() { send.Dispose(); receive.Dispose(); }
}

/// <summary>Client side of the handshake in PROTOCOL.md.</summary>
public sealed class Handshake : IDisposable
{
    public const int HelloSize = 69;
    readonly ECDiffieHellman key = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
    public byte[] Hello { get; }

    public Handshake()
    {
        var q = key.ExportParameters(false).Q;
        Hello = [.. "DBR1"u8, 4, .. q.X!, .. q.Y!];
    }

    public SecureChannel Finish(byte[] serverHello, byte[] psk)
    {
        if (serverHello.Length != HelloSize || !serverHello.AsSpan(0, 5).SequenceEqual(Hello.AsSpan(0, 5)))
            throw new InvalidDataException("not a DeskBridge server");
        using var peer = ECDiffieHellman.Create(new ECParameters
        {
            Curve = ECCurve.NamedCurves.nistP256,
            Q = new ECPoint { X = serverHello[5..37], Y = serverHello[37..69] },
        });
        using var pub = peer.PublicKey;
        var secret = key.DeriveRawSecretAgreement(pub);
        byte[] info = [.. "DeskBridge v1"u8, .. Hello.AsSpan(4), .. serverHello.AsSpan(4)];
        var okm = HKDF.DeriveKey(HashAlgorithmName.SHA256, secret, 64, psk, info);
        return new SecureChannel(okm[..32], okm[32..]);
    }

    public void Dispose() => key.Dispose();
}
