using System.Buffers.Binary;
using System.Diagnostics;
using System.Net;
using System.Net.Security;
using System.Net.Sockets;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;

namespace MyrMyrHost;

/// The agent runs in the console session (started by the service as SYSTEM). It listens for
/// Macs, checks the password proof, then streams the screen and applies input.
static class Agent
{
    private static RemoteSession? _current;

    public static int Run()
    {
        Log.Write("Agent starting");
        var config = HostConfig.Load();
        if (config is null || !config.HasPassword)
        {
            Log.Write("No password set; run MyrMyrHost.exe to set up.");
            return 1;
        }
        X509Certificate2 cert;
        try { cert = Certs.LoadOrCreate(); }
        catch (Exception e) { Log.Write($"Certificate failed: {e}"); return 2; }
        var fingerprint = Certs.Fingerprint(cert);

        Discovery.Start(config.DiscoveryPort);
        var lockouts = new Lockouts();
        var listener = new TcpListener(IPAddress.IPv6Any, config.Port);
        listener.Server.DualMode = true;
        listener.Start();
        Log.Write($"Listening on port {config.Port}");

        while (true)
        {
            var client = listener.AcceptTcpClient();
            client.NoDelay = true;
            _ = Task.Run(async () =>
            {
                try
                {
                    var session = await Handshake(client, cert, fingerprint, lockouts);
                    if (session is null) return;
                    Interlocked.Exchange(ref _current, session)?.Stop("another Mac connected");
                    await session.RunAsync();
                }
                catch (Exception e)
                {
                    Log.Write($"Connection ended: {e.Message}");
                    client.Close();
                }
            });
        }
    }

    private static async Task<RemoteSession?> Handshake(TcpClient client, X509Certificate2 cert, byte[] fingerprint, Lockouts lockouts)
    {
        var remote = ((IPEndPoint)client.Client.RemoteEndPoint!).Address;
        if (remote.IsIPv4MappedToIPv6) remote = remote.MapToIPv4();
        if (lockouts.IsLocked(remote))
        {
            Log.Write($"Refused {remote}: too many wrong passwords");
            client.Close();
            return null;
        }

        using var timeout = new CancellationTokenSource(TimeSpan.FromSeconds(30));
        var ssl = new SslStream(client.GetStream(), false);
        await ssl.AuthenticateAsServerAsync(new SslServerAuthenticationOptions
        {
            ServerCertificate = cert,
            EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
            ClientCertificateRequired = false,
        }, timeout.Token);

        var stream = new PacketStream(ssl);
        await stream.WriteRawAsync([.. Proto.Magic, Proto.Version], timeout.Token);

        // Re-read settings each time so a password change applies without a restart.
        var config = HostConfig.Load() ?? throw new IOException("Settings missing");
        var nonce = RandomNumberGenerator.GetBytes(32);
        await stream.WriteAsync(Proto.AuthChallenge, Json(new JsonObject
        {
            ["name"] = config.Name, ["salt"] = config.Salt, ["iterations"] = config.Iterations,
            ["nonce"] = Convert.ToBase64String(nonce),
        }), timeout.Token);

        var reply = await stream.ReadAsync(timeout.Token);
        var json = reply.Type == Proto.AuthResponse ? JsonNode.Parse(reply.Payload) : null;
        var proof = Convert.FromBase64String(json?["proof"]?.GetValue<string>() ?? "");
        var clientName = json?["client"]?.GetValue<string>() ?? "a Mac";

        // proof = HMAC(PBKDF2(password), nonce || certificate hash). The certificate hash ties the
        // proof to this TLS connection, so it can't be relayed through an impostor.
        byte[] message = [.. nonce, .. fingerprint];
        var expected = HMACSHA256.HashData(Convert.FromBase64String(config.Verifier), message);
        if (proof.Length != expected.Length || !CryptographicOperations.FixedTimeEquals(proof, expected))
        {
            lockouts.Failed(remote);
            Log.Write($"Wrong password from {remote} ({clientName})");
            await stream.WriteAsync(Proto.AuthResult, Json(new JsonObject { ["ok"] = false, ["reason"] = "Wrong password" }));
            ssl.Dispose();
            client.Close();
            return null;
        }
        lockouts.Succeeded(remote);

        var nets = NetInfo.Interfaces();
        var macs = new JsonArray();
        foreach (var m in nets.Select(n => n.Mac).Distinct()) macs.Add(m);
        await stream.WriteAsync(Proto.AuthResult, Json(new JsonObject
        {
            ["ok"] = true, ["name"] = config.Name, ["macs"] = macs,
            ["ip"] = nets.FirstOrDefault()?.Ip, ["broadcast"] = nets.FirstOrDefault()?.Broadcast,
        }));
        Log.Write($"{clientName} connected from {remote}");
        return new RemoteSession(client, ssl, stream, clientName);
    }

    public static byte[] Json(JsonNode node) => Encoding.UTF8.GetBytes(node.ToJsonString());
}

/// One connected Mac: a capture thread sends frames, the read loop applies input.
sealed class RemoteSession(TcpClient client, SslStream ssl, PacketStream stream, string clientName)
{
    private readonly CancellationTokenSource _cts = new();
    private readonly AutoResetEvent _acked = new(true);
    private volatile bool _stopped;
    private InputInjector? _input;

    public async Task RunAsync()
    {
        _input = new InputInjector();
        var capture = new Thread(CaptureLoop) { IsBackground = true, Name = "capture" };
        capture.Start();
        try
        {
            while (!_stopped)
            {
                var p = await stream.ReadAsync(_cts.Token);
                switch (p.Type)
                {
                    case Proto.FrameAck: _acked.Set(); break;
                    case Proto.Bye: Stop("the Mac disconnected"); break;
                    case Proto.MouseMove or Proto.MouseButton or Proto.MouseWheel or Proto.Key or Proto.Text or Proto.SecureAttention:
                        _input.Enqueue(p);
                        break;
                }
            }
        }
        catch (Exception e) when (!_stopped) { Stop(e.Message); }
    }

    private void CaptureLoop()
    {
        const int frameMs = 33; // at most ~30 frames a second
        using var screen = new ScreenCapture();
        var full = true;
        var lastStatus = "";
        var clock = Stopwatch.StartNew();
        try
        {
            while (!_stopped)
            {
                // At most one frame in flight: a slow link gets fewer, fresher frames.
                _acked.WaitOne(TimeSpan.FromSeconds(3));
                if (_stopped) break;
                clock.Restart();

                var (tiles, resized) = screen.Capture(full);
                full = false;
                if (resized)
                    Send(Proto.ScreenInfo, Agent.Json(new JsonObject { ["width"] = screen.Width, ["height"] = screen.Height }));
                // Tell the Mac which screen it's seeing and how it's captured (shown in its title bar).
                var status = $"{screen.DesktopName}|{screen.Method}|{screen.CaptureNote}";
                if (status != lastStatus)
                {
                    lastStatus = status;
                    Send(Proto.Status, Agent.Json(new JsonObject
                    {
                        ["desktop"] = screen.DesktopName, ["capture"] = screen.Method,
                        ["note"] = screen.CaptureNote, ["adapter"] = screen.AdapterName,
                        ["host"] = typeof(Agent).Assembly.GetName().Version?.ToString(3),
                    }));
                }

                if (tiles.Count == 0)
                {
                    _acked.Set(); // nothing sent, so nothing to wait for
                }
                else
                {
                    foreach (var t in tiles)
                    {
                        var payload = new byte[8 + t.Jpeg.Length];
                        BinaryPrimitives.WriteUInt16BigEndian(payload, (ushort)t.X);
                        BinaryPrimitives.WriteUInt16BigEndian(payload.AsSpan(2), (ushort)t.Y);
                        BinaryPrimitives.WriteUInt16BigEndian(payload.AsSpan(4), (ushort)t.W);
                        BinaryPrimitives.WriteUInt16BigEndian(payload.AsSpan(6), (ushort)t.H);
                        t.Jpeg.CopyTo(payload, 8);
                        Send(Proto.Tile, payload);
                    }
                    Send(Proto.FrameEnd, ReadOnlyMemory<byte>.Empty);
                }

                var wait = frameMs - (int)clock.ElapsedMilliseconds;
                if (wait > 0) Thread.Sleep(wait);
            }
        }
        catch (Exception e) when (!_stopped) { Stop($"capture failed: {e.Message}"); }
    }

    private void Send(byte type, ReadOnlyMemory<byte> payload) => stream.WriteAsync(type, payload, _cts.Token).GetAwaiter().GetResult();

    public void Stop(string reason)
    {
        if (_stopped) return;
        _stopped = true;
        Log.Write($"{clientName} disconnected: {reason}");
        _cts.Cancel();
        _acked.Set();
        _input?.Dispose();
        try { ssl.Dispose(); } catch { }
        client.Close();
    }
}

/// After 5 wrong passwords within 10 minutes, an address is refused for 10 minutes.
sealed class Lockouts
{
    private readonly Dictionary<IPAddress, List<DateTime>> _failures = new();

    public bool IsLocked(IPAddress ip)
    {
        lock (_failures)
        {
            if (!_failures.TryGetValue(ip, out var list)) return false;
            list.RemoveAll(t => DateTime.UtcNow - t > TimeSpan.FromMinutes(10));
            return list.Count >= 5;
        }
    }

    public void Failed(IPAddress ip)
    {
        lock (_failures)
        {
            if (!_failures.TryGetValue(ip, out var list)) _failures[ip] = list = [];
            list.Add(DateTime.UtcNow);
        }
    }

    public void Succeeded(IPAddress ip) { lock (_failures) _failures.Remove(ip); }
}

/// Answers the Mac's "who's there?" broadcast on the local network.
static class Discovery
{
    public static void Start(int port)
    {
        new Thread(() =>
        {
            try
            {
                using var udp = new UdpClient();
                udp.Client.SetSocketOption(SocketOptionLevel.Socket, SocketOptionName.ReuseAddress, true);
                udp.Client.Bind(new IPEndPoint(IPAddress.Any, port));
                while (true)
                {
                    var from = new IPEndPoint(IPAddress.Any, 0);
                    var data = udp.Receive(ref from);
                    if (!Encoding.ASCII.GetString(data).StartsWith("MYRMYR-DISCOVER")) continue;
                    var config = HostConfig.Load();
                    var nets = NetInfo.Interfaces();
                    var macs = new JsonArray();
                    foreach (var m in nets.Select(n => n.Mac).Distinct()) macs.Add(m);
                    var reply = Agent.Json(new JsonObject
                    {
                        ["myrmyr"] = "host", ["version"] = 1, ["name"] = config?.Name ?? Environment.MachineName,
                        ["port"] = config?.Port ?? 7381, ["macs"] = macs,
                        ["ip"] = nets.FirstOrDefault()?.Ip, ["broadcast"] = nets.FirstOrDefault()?.Broadcast,
                    });
                    udp.Send(reply, reply.Length, from);
                }
            }
            catch (Exception e) { Log.Write($"Discovery stopped: {e.Message}"); }
        }) { IsBackground = true, Name = "discovery" }.Start();
    }
}
