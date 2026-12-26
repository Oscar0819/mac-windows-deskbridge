using System.Buffers.Binary;
using System.Net;
using System.Net.NetworkInformation;
using System.Net.Sockets;
using System.Security.Cryptography;

namespace DeskBridge;

public enum PairResult { Paired, NotWaiting, Refused }

/// <summary>Gets the pairing key from a Mac after people compared a number on both screens. See PROTOCOL.md.</summary>
public static class Pairing
{
    const int Key = 65, Nonce = 16;

    public static string Code(byte[] clientKey, byte[] serverKey, byte[] clientNonce, byte[] serverNonce)
    {
        var h = SHA256.HashData([.. "DeskBridge pair code"u8, .. clientKey, .. serverKey, .. clientNonce, .. serverNonce]);
        return (BinaryPrimitives.ReadUInt32BigEndian(h) % 1_000_000).ToString("D6");
    }

    /// <param name="agree">Shows the number and returns whether the person says it matches. Cancelled if the Mac gives up.</param>
    public static async Task<(PairResult, byte[]?)> RunAsync(string host, int port,
        Func<string, CancellationToken, Task<bool>> agree, CancellationToken stop)
    {
        var result = PairResult.NotWaiting;
        using var over = CancellationTokenSource.CreateLinkedTokenSource(stop);
        using var tcp = new TcpClient { NoDelay = true };
        using var limit = CancellationTokenSource.CreateLinkedTokenSource(stop);
        try
        {
            limit.CancelAfter(TimeSpan.FromSeconds(5));
            await tcp.ConnectAsync(host, port, limit.Token).ConfigureAwait(false);
            var stream = tcp.GetStream();
            using var key = ECDiffieHellman.Create(ECCurve.NamedCurves.nistP256);
            var q = key.ExportParameters(false).Q;
            byte[] mine = [4, .. q.X!, .. q.Y!];
            var nonce = RandomNumberGenerator.GetBytes(Nonce);
            var commitment = SHA256.HashData([.. "DeskBridge pair commit"u8, .. mine, .. nonce]);
            await stream.WriteAsync((byte[])[.. "DBP1"u8, .. commitment], limit.Token).ConfigureAwait(false);

            var hello = new byte[Key + Nonce];
            await stream.ReadExactlyAsync(hello, limit.Token).ConfigureAwait(false);
            byte[] theirs = hello[..Key], theirNonce = hello[Key..];
            if (theirs[0] != 4) return (result, null);
            await stream.WriteAsync((byte[])[.. mine, .. nonce], limit.Token).ConfigureAwait(false);

            using var peer = ECDiffieHellman.Create(new ECParameters
            {
                Curve = ECCurve.NamedCurves.nistP256, Q = new ECPoint { X = theirs[1..33], Y = theirs[33..65] },
            });
            using var pub = peer.PublicKey;
            var okm = HKDF.DeriveKey(HashAlgorithmName.SHA256, key.DeriveRawSecretAgreement(pub), 64, [],
                [.. "DeskBridge pair v1"u8, .. mine, .. theirs, .. nonce, .. theirNonce]);
            using var channel = new SecureChannel(okm[..32], okm[32..]);

            result = PairResult.Refused;
            limit.CancelAfter(TimeSpan.FromMinutes(2));
            var frame = new byte[2 + 16 + 16];
            var arrival = stream.ReadExactlyAsync(frame, limit.Token).AsTask();
            var answer = agree(Code(mine, theirs, nonce, theirNonce), over.Token);
            if (await Task.WhenAny(arrival, answer).ConfigureAwait(false) == arrival)
            {
                // The Mac may not send anything before we agree, so this is a hang-up.
                over.Cancel();
                try { await answer.ConfigureAwait(false); } catch (OperationCanceledException) { }
                await arrival.ConfigureAwait(false);
                return (result, null);
            }
            if (!await answer.ConfigureAwait(false))
            {
                limit.Cancel();
                try { await arrival.ConfigureAwait(false); } catch (Exception e) when (IsNetwork(e)) { }
                return (result, null);
            }
            await stream.WriteAsync(channel.Seal([1]), limit.Token).ConfigureAwait(false);
            await arrival.ConfigureAwait(false);
            if (BinaryPrimitives.ReadUInt16LittleEndian(frame) != 32) return (result, null);
            var psk = channel.Open(frame.AsSpan(2));
            await stream.WriteAsync(channel.Seal([2]), limit.Token).ConfigureAwait(false);
            // Wait for the Mac to hang up, so closing first cannot swallow the last message.
            limit.CancelAfter(TimeSpan.FromSeconds(2));
            try { await stream.ReadAsync(new byte[1], limit.Token).ConfigureAwait(false); } catch (Exception e) when (IsNetwork(e)) { }
            return (PairResult.Paired, psk);
        }
        catch (Exception e) when (IsNetwork(e) || e is CryptographicException)
        {
            stop.ThrowIfCancellationRequested();
            return (result, null);
        }
    }

    static bool IsNetwork(Exception e) => e is IOException or SocketException or OperationCanceledException or ObjectDisposedException;

    /// <summary>Addresses on this PC's own networks that answer on the port, fastest first. Only run when asked to.</summary>
    public static async Task<List<string>> FindAsync(int port, CancellationToken stop)
    {
        var found = new List<string>();
        await Task.WhenAll(Neighbours().Select(async a =>
        {
            using var tcp = new TcpClient();
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(stop);
            limit.CancelAfter(2500);
            try { await tcp.ConnectAsync(a, port, limit.Token).ConfigureAwait(false); }
            catch (Exception e) when (IsNetwork(e)) { return; }
            lock (found) found.Add(a.ToString());
        })).ConfigureAwait(false);
        stop.ThrowIfCancellationRequested();
        return found;
    }

    static List<IPAddress> Neighbours()
    {
        var all = new HashSet<uint>();
        var mine = new HashSet<uint>();
        foreach (var nic in NetworkInterface.GetAllNetworkInterfaces())
        {
            // Networks without a gateway are hotspots, virtual machines and the like.
            if (nic.OperationalStatus != OperationalStatus.Up || nic.NetworkInterfaceType == NetworkInterfaceType.Loopback) continue;
            var p = nic.GetIPProperties();
            if (!p.GatewayAddresses.Any(g => g.Address.AddressFamily == AddressFamily.InterNetwork && !g.Address.Equals(IPAddress.Any))) continue;
            foreach (var u in p.UnicastAddresses.Where(u => u.Address.AddressFamily == AddressFamily.InterNetwork))
            {
                var ip = BinaryPrimitives.ReadUInt32BigEndian(u.Address.GetAddressBytes());
                mine.Add(ip);
                foreach (var a in Range(ip, u.PrefixLength)) all.Add(a);
            }
        }
        all.ExceptWith(mine);
        return all.Select(a => { var b = new byte[4]; BinaryPrimitives.WriteUInt32BigEndian(b, a); return new IPAddress(b); }).ToList();
    }

    /// <summary>The hosts of a network; of a large one only the 254 around the address.</summary>
    public static IEnumerable<uint> Range(uint ip, int prefix)
    {
        if (prefix is < 24 or > 30) prefix = 24;
        var size = 1u << (32 - prefix);
        var first = ip & ~(size - 1);
        for (var i = 1u; i < size - 1; i++) yield return first + i;
    }
}
