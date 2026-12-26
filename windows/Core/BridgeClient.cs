using System.Buffers.Binary;
using System.Net.Sockets;
using System.Security.Cryptography;

namespace DeskBridge;

public enum ClientStatus { Connecting, Connected, Controlling, Unreachable, WrongKey, Lost }

/// <summary>Keeps a connection to the Mac and passes its input commands to the sink.</summary>
public sealed class BridgeClient(string host, int port, byte[] psk, Func<ScreenInfo> screen, IInputSink sink)
{
    static readonly TimeSpan Silence = TimeSpan.FromSeconds(4);
    public event Action<ClientStatus>? StatusChanged;
    /// <summary>Tells the Mac that something else moved the cursor, so it stops relying on its own reckoning.</summary>
    public void SendDisplaced() => outbox?.TryWrite([(byte)MessageType.Displaced]);

    /// <summary>Clipboard text from the Mac.</summary>
    public event Action<string>? TextReceived;
    /// <summary>The address of the Mac that wants to see this screen, or null when it no longer does.</summary>
    public event Action<string?>? ViewWanted;
    volatile System.Threading.Channels.ChannelWriter<byte[]>? outbox;
    volatile bool sharesClipboard;
    TextClip.Receiver clip = new();

    /// <summary>Tells the Mac the cursor was pushed out towards it. Safe from any thread; dropped when not connected.</summary>
    public void SendLeave(ushort y) => outbox?.TryWrite([(byte)MessageType.Leave, (byte)y, (byte)(y >> 8)]);

    /// <summary>Sends clipboard text, unless sharing is off on the Mac. Safe from any thread; dropped when not connected.</summary>
    public void SendText(string text)
    {
        if (!sharesClipboard || outbox is not { } o || TextClip.Messages(text) is not { } all) return;
        foreach (var m in all) o.TryWrite(m);
    }

    public async Task RunAsync(CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            StatusChanged?.Invoke(ClientStatus.Connecting);
            var target = preferred ?? host;
            switching = false;
            var result = await SessionAsync(target, stop).ConfigureAwait(false);
            if (stop.IsCancellationRequested) return;
            if (switching) continue;
            if (preferred is not null && result == ClientStatus.Unreachable)
            {
                // The better address does not work from here; go back and do not try it again for a while.
                refused = preferred;
                refusedAt = Environment.TickCount64;
                preferred = null;
                continue;
            }
            StatusChanged?.Invoke(result);
            try { await Task.Delay(result == ClientStatus.WrongKey ? 10000 : 2000, stop).ConfigureAwait(false); }
            catch (OperationCanceledException) { return; }
        }
    }

    string? preferred, refused;
    long refusedAt;
    bool switching;

    async Task<ClientStatus> SessionAsync(string target, CancellationToken stop)
    {
        var stage = ClientStatus.Unreachable;
        SecureChannel? channel = null;
        var writer = Task.CompletedTask;
        using var over = CancellationTokenSource.CreateLinkedTokenSource(stop);
        using var tcp = new TcpClient { NoDelay = true };
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(stop);
        try
        {
            limit.CancelAfter(TimeSpan.FromSeconds(5));
            await tcp.ConnectAsync(target, port, limit.Token).ConfigureAwait(false);
            var stream = tcp.GetStream();

            using var hs = new Handshake();
            await stream.WriteAsync(hs.Hello, limit.Token).ConfigureAwait(false);
            var hello = new byte[Handshake.HelloSize];
            await stream.ReadExactlyAsync(hello, limit.Token).ConfigureAwait(false);
            channel = hs.Finish(hello, psk);
            clip = new();

            var s = screen();
            var info = new byte[17];
            info[0] = (byte)MessageType.ClientInfo;
            BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(1), s.Left);
            BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(5), s.Top);
            BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(9), s.Width);
            BinaryPrimitives.WriteInt32LittleEndian(info.AsSpan(13), s.Height);
            await stream.WriteAsync(channel.Seal(info), limit.Token).ConfigureAwait(false);

            stage = ClientStatus.WrongKey;  // until the first frame decrypts
            // One task does all further writing, because frames must go out in the order they are sealed.
            var queue = System.Threading.Channels.Channel.CreateUnbounded<byte[]>();
            outbox = queue.Writer;
            writer = WriteAsync(stream, channel, queue.Reader, over.Token);

            var head = new byte[2];
            while (true)
            {
                limit.CancelAfter(Silence);
                await stream.ReadExactlyAsync(head, limit.Token).ConfigureAwait(false);
                var n = BinaryPrimitives.ReadUInt16LittleEndian(head);
                if (n is <= 16 or > 1024) throw new InvalidDataException("bad frame length");
                var body = new byte[n];
                await stream.ReadExactlyAsync(body, limit.Token).ConfigureAwait(false);
                var m = channel.Open(body);
                if (stage != ClientStatus.Lost)
                {
                    stage = ClientStatus.Lost;
                    StatusChanged?.Invoke(ClientStatus.Connected);
                }
                if (m[0] == (byte)MessageType.Ping && m.Length == 5)
                {
                    m[0] = (byte)MessageType.Pong;
                    queue.Writer.TryWrite(m);
                }
                else if (m[0] == (byte)MessageType.Prefer && m.Length == 5)
                {
                    var better = $"{m[1]}.{m[2]}.{m[3]}.{m[4]}";
                    if (better == target || better == refused && Environment.TickCount64 - refusedAt < 600_000) continue;
                    preferred = better;
                    switching = true;
                    return stage;
                }
                else if (m[0] == (byte)MessageType.View && m.Length == 2) ViewWanted?.Invoke(m[1] != 0 ? target : null);
                else Dispatch(m);
            }
        }
        catch (Exception e) when (e is IOException or SocketException or OperationCanceledException
                                      or CryptographicException or InvalidDataException)
        {
            return stage;
        }
        finally
        {
            outbox = null;
            ViewWanted?.Invoke(null);
            over.Cancel();
            await writer.ConfigureAwait(false);
            channel?.Dispose();
            sink.Deactivate();  // whatever ended the session, leave nothing held down
        }
    }

    static async Task WriteAsync(Stream stream, SecureChannel channel,
        System.Threading.Channels.ChannelReader<byte[]> queue, CancellationToken stop)
    {
        try
        {
            await foreach (var m in queue.ReadAllAsync(stop).ConfigureAwait(false))
                await stream.WriteAsync(channel.Seal(m), stop).ConfigureAwait(false);
        }
        catch (Exception e) when (e is OperationCanceledException or IOException or ObjectDisposedException) { }
    }

    void Dispatch(byte[] m)
    {
        short I16(int at) => BinaryPrimitives.ReadInt16LittleEndian(m.AsSpan(at));
        ushort U16(int at) => BinaryPrimitives.ReadUInt16LittleEndian(m.AsSpan(at));
        switch ((MessageType)m[0], m.Length)
        {
            case (MessageType.Activate, 1): sink.Activate(); StatusChanged?.Invoke(ClientStatus.Controlling); break;
            case (MessageType.Deactivate, 1): sink.Deactivate(); StatusChanged?.Invoke(ClientStatus.Connected); break;
            case (MessageType.Config, 4): sharesClipboard = m[3] != 0; sink.Configure((ScreenSide)m[1], m[2] != 0); break;
            case (MessageType.ClipBegin or MessageType.ClipData, _):
                if (clip.Take(m) is { } text && sharesClipboard) TextReceived?.Invoke(text);
                break;
            case (MessageType.MoveRelative, 5): sink.MoveRelative(I16(1), I16(3)); break;
            case (MessageType.MoveAbsolute, 5): sink.MoveAbsolute(U16(1), U16(3)); break;
            case (MessageType.Button, 3): sink.Button(m[1], m[2] != 0); break;
            case (MessageType.Scroll, 5): sink.Scroll(I16(1), I16(3)); break;
            case (MessageType.Key, 4): sink.Key(U16(1), m[3] != 0); break;
        }
    }
}
