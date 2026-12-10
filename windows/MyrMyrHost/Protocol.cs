using System.Buffers.Binary;

namespace MyrMyrHost;

/// Wire format shared with the Mac. See docs/DESKTOP-PROTOCOL.md.
static class Proto
{
    public static readonly byte[] Magic = "MYRD"u8.ToArray();
    public const byte Version = 1;
    public const int MaxIncoming = 64 * 1024;

    // Host -> Mac
    public const byte ScreenInfo = 0x20, Tile = 0x21, FrameEnd = 0x22, Status = 0x23;
    public const byte AuthChallenge = 0x40, AuthResult = 0x42;
    // Mac -> Host
    public const byte MouseMove = 0x30, MouseButton = 0x31, MouseWheel = 0x32, Key = 0x33, Text = 0x34,
        SecureAttention = 0x35, FrameAck = 0x36, Bye = 0x37, AuthResponse = 0x41;
}

readonly record struct Packet(byte Type, byte Flags, long Pts, byte[] Payload);

/// Reads and writes framed packets on a stream. Writes are serialized so the frame
/// sender and the reply sender can share the connection.
sealed class PacketStream(Stream stream)
{
    private readonly SemaphoreSlim _writeLock = new(1, 1);
    private readonly byte[] _header = new byte[14];

    public async Task WriteAsync(byte type, ReadOnlyMemory<byte> payload, CancellationToken ct = default)
    {
        var header = new byte[14];
        header[0] = type;
        BinaryPrimitives.WriteInt32BigEndian(header.AsSpan(2), payload.Length);
        await _writeLock.WaitAsync(ct);
        try
        {
            await stream.WriteAsync(header, ct);
            if (payload.Length > 0) await stream.WriteAsync(payload, ct);
            await stream.FlushAsync(ct);
        }
        finally { _writeLock.Release(); }
    }

    public async Task WriteRawAsync(byte[] bytes, CancellationToken ct = default)
    {
        await _writeLock.WaitAsync(ct);
        try { await stream.WriteAsync(bytes, ct); await stream.FlushAsync(ct); }
        finally { _writeLock.Release(); }
    }

    public async Task<Packet> ReadAsync(CancellationToken ct = default)
    {
        await stream.ReadExactlyAsync(_header, ct);
        var length = BinaryPrimitives.ReadInt32BigEndian(_header.AsSpan(2));
        if (length < 0 || length > Proto.MaxIncoming) throw new IOException($"Bad packet length {length}");
        var payload = new byte[length];
        if (length > 0) await stream.ReadExactlyAsync(payload, ct);
        return new Packet(_header[0], _header[1], BinaryPrimitives.ReadInt64BigEndian(_header.AsSpan(6)), payload);
    }
}
