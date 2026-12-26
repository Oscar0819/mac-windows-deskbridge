using System.Buffers.Binary;
using System.Diagnostics;
using System.Net.Sockets;
using System.Runtime.InteropServices;
using System.Security.Cryptography;

namespace DeskBridge;

/// <summary>Shows this screen to the Mac over a connection of its own, for as long as the Mac asks for it.</summary>
sealed class ScreenSender(byte[] psk, int port)
{
    const int Fps = 60, OnTheWay = 4, Part = 60000, MinRate = 2_000_000, StartRate = 10_000_000, MaxRate = 18_000_000;
    CancellationTokenSource? running;
    readonly object gate = new();
    /// <summary>True while the Mac sees this screen. Raised on a background thread.</summary>
    public event Action<bool>? Showing;

    public void Start(string mac)
    {
        lock (gate)
        {
            if (running is not null) return;
            var stop = running = new();
            new Thread(() => Run(mac, stop.Token)) { IsBackground = true, Name = "screen", Priority = ThreadPriority.AboveNormal }.Start();
        }
    }

    public void Stop() { lock (gate) { running?.Cancel(); running = null; } }

    void Run(string mac, CancellationToken stop)
    {
        while (!stop.IsCancellationRequested)
        {
            try { Session(mac, stop); }
            catch (Exception e) when (e is IOException or SocketException or CryptographicException or InvalidDataException or ObjectDisposedException)
            {
                if (!stop.IsCancellationRequested) Log.Write("screen connection ended: " + e.GetType().Name);
            }
            catch (Exception e)
            {
                Log.Write("cannot show the screen: " + e);
                return;
            }
            finally { Showing?.Invoke(false); }
            stop.WaitHandle.WaitOne(1000);
        }
    }

    void Session(string mac, CancellationToken stop)
    {
        using var tcp = new TcpClient { NoDelay = true, SendTimeout = 4000, ReceiveTimeout = 4000 };
        if (!tcp.ConnectAsync(mac, port).Wait(4000, CancellationToken.None)) throw new IOException("no answer");
        using var end = stop.Register(tcp.Close);
        var stream = tcp.GetStream();
        using var hs = new Handshake();
        stream.Write(hs.Hello);
        var hello = new byte[Handshake.HelloSize];
        stream.ReadExactly(hello);
        using var channel = hs.Finish(hello, psk);
        var sealing = new object();
        void Send(ReadOnlySpan<byte> m) { lock (sealing) stream.Write(channel.Seal(m)); }

        var unseen = 0;
        var broken = false;
        ScreenEncoder? encoder = null;
        long pictures = 0, bytes = 0;
        var wait = 1000;
        try
        {
            encoder = Open(stop, StartRate);
            if (encoder is null) return;
            SendInfo();
            Showing?.Invoke(true);
            var reader = new Thread(Read) { IsBackground = true, Name = "screen acks" };
            reader.Start();

            var clock = Stopwatch.StartNew();
            int rate = StartRate, repeats = 0;
            double lastSubmit = 0, blocked = 0, lastLoop = 0, rated = 0, logged = 0;
            var fresh = false;
            while (!stop.IsCancellationRequested && !Volatile.Read(ref broken))
            {
                try
                {
                    if (encoder.Capture(4)) { fresh = true; repeats = 0; }
                    encoder.Pump(Picture);
                    var now = clock.Elapsed.TotalMilliseconds;
                    var full = Volatile.Read(ref unseen) >= OnTheWay;
                    if (full && fresh) blocked += now - lastLoop;
                    lastLoop = now;
                    // A few repeats once the screen is still let the encoder sharpen what it rushed.
                    var again = !fresh && repeats < 6 && now - lastSubmit > 80;
                    if (!full && (fresh || again) && encoder.Submit(clock.Elapsed.Ticks, Fps))
                    {
                        Interlocked.Increment(ref unseen);
                        if (again) repeats++;
                        fresh = false;
                        lastSubmit = now;
                    }
                    encoder.Pump(Picture);

                    // Less detail when the network falls behind, more when it keeps up.
                    if (now - rated > 1000)
                    {
                        var next = blocked > 200 ? rate * 7 / 10 : blocked < 30 ? rate + rate / 12 : rate;
                        next = Math.Clamp(next, MinRate, MaxRate);
                        if (next != rate) encoder.SetBitrate(rate = next);
                        rated = now; blocked = 0;
                    }
                    if (now - logged > 10000)
                    {
                        if (logged > 0) Log.Write($"screen: {pictures * 1000 / (now - logged):F0} pictures/s, {bytes * 8 / 1000.0 / (now - logged):F1} Mbit/s, limit {rate / 1e6:F1}");
                        logged = now; pictures = bytes = 0;
                    }
                }
                catch (COMException e)
                {
                    // The lock screen, a UAC prompt or a new resolution ends the capture; start over when it is back.
                    Log.Write($"capture restarts: {e.Message} {e.HResult:X8}");
                    encoder.Dispose();
                    encoder = Open(stop, rate);
                    if (encoder is null) return;
                    Interlocked.Exchange(ref unseen, 0);
                    fresh = false;
                    SendInfo();
                }
            }
        }
        finally
        {
            tcp.Close();
            encoder?.Dispose();
        }

        ScreenEncoder? Open(CancellationToken over, int bitrate)
        {
            for (var tries = 0; !over.IsCancellationRequested && !Volatile.Read(ref broken); tries++)
            {
                try { return new ScreenEncoder(bitrate, Fps); }
                catch (COMException e)
                {
                    if (tries == 0) Log.Write($"capture not ready: {e.Message} {e.HResult:X8}");
                    over.WaitHandle.WaitOne(wait);
                }
            }
            return null;
        }

        void SendInfo()
        {
            var m = new byte[17];
            m[0] = (byte)MessageType.ScreenInfo;
            BinaryPrimitives.WriteInt32LittleEndian(m.AsSpan(1), encoder!.Left);
            BinaryPrimitives.WriteInt32LittleEndian(m.AsSpan(5), encoder.Top);
            BinaryPrimitives.WriteInt32LittleEndian(m.AsSpan(9), encoder.Width);
            BinaryPrimitives.WriteInt32LittleEndian(m.AsSpan(13), encoder.Height);
            Send(m);
        }

        void Picture(byte[] data, bool key)
        {
            pictures++; bytes += data.Length;
            for (var at = 0; at < data.Length; at += Part)
            {
                var n = Math.Min(Part, data.Length - at);
                var m = new byte[2 + n];
                m[0] = (byte)MessageType.Picture;
                m[1] = (byte)((at + n == data.Length ? 1 : 0) | (key ? 2 : 0));
                data.AsSpan(at, n).CopyTo(m.AsSpan(2));
                Send(m);
            }
        }

        void Read()
        {
            try
            {
                var head = new byte[2];
                while (true)
                {
                    stream.ReadExactly(head);
                    var n = BinaryPrimitives.ReadUInt16LittleEndian(head);
                    if (n is <= 16 or > 1024) return;
                    var body = new byte[n];
                    stream.ReadExactly(body);
                    var m = channel.Open(body);
                    if (m[0] == (byte)MessageType.Ping && m.Length == 5) { m[0] = (byte)MessageType.Pong; Send(m); }
                    else if (m[0] == (byte)MessageType.GotPicture && Interlocked.Decrement(ref unseen) < 0) Interlocked.Exchange(ref unseen, 0);
                }
            }
            catch (Exception e) when (e is IOException or CryptographicException or ObjectDisposedException) { }
            finally { Volatile.Write(ref broken, true); }
        }
    }
}
