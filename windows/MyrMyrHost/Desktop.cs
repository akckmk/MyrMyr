using System.Buffers.Binary;
using System.Collections.Concurrent;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
using System.Text;
using static MyrMyrHost.Native;

namespace MyrMyrHost;

/// Keeps the calling thread attached to whichever desktop has input right now: the normal
/// desktop, or the login / lock / admin-prompt desktop ("Winlogon"). Only a process running
/// as SYSTEM in the console session (the service's agent) can attach to Winlogon.
sealed class InputDesktopTracker
{
    private IntPtr _current;
    public string Name { get; private set; } = "Default";

    public void Follow()
    {
        var desk = OpenInputDesktop(0, false, GENERIC_ALL);
        if (desk == IntPtr.Zero) return;
        if (SetThreadDesktop(desk))
        {
            if (_current != IntPtr.Zero) CloseDesktop(_current);
            _current = desk;
            var sb = new StringBuilder(64);
            if (GetUserObjectInformation(desk, UOI_NAME, sb, sb.Capacity * 2, out _)) Name = sb.ToString();
        }
        else
        {
            CloseDesktop(desk);
        }
    }
}

/// Captures the primary screen with GDI and turns the parts that changed since the last
/// frame into JPEG tiles. Runs on one dedicated thread (SetThreadDesktop needs that).
sealed class ScreenCapture : IDisposable
{
    public const int TileSize = 128;
    public sealed record Tile(int X, int Y, int W, int H, byte[] Jpeg);

    private readonly InputDesktopTracker _desktop = new();
    private IntPtr _memDC, _dib, _bits;
    private int _width, _height;
    private byte[] _previous = [];
    private readonly ImageCodecInfo _jpeg = ImageCodecInfo.GetImageEncoders().First(c => c.FormatID == ImageFormat.Jpeg.Guid);
    private readonly EncoderParameters _quality = new(1);

    // Desktop Duplication (preferred) with GDI as the fallback.
    private readonly DxgiDuplicator _dxgi = new();
    private byte[] _clean = [];          // latest desktop image from Desktop Duplication, without cursor
    private int _cleanW, _cleanH;
    private bool _haveClean;
    private long _lastGood;              // when Desktop Duplication last delivered or confirmed an image
    private string _dxgiDesktop = "";
    private long _nextDxgiTry;
    private int _dxgiFailures;
    /// Why GDI is being used, if it is (shown on the Mac).
    public string CaptureNote { get; private set; } = "";

    public int Width => _width;
    public int Height => _height;
    public string DesktopName => _desktop.Name;
    /// "Desktop Duplication" or "GDI" — whichever produced the last frame.
    public string Method { get; private set; } = "";
    public string AdapterName => _dxgi.AdapterName;

    public ScreenCapture(long jpegQuality = 70)
    {
        _quality.Param[0] = new EncoderParameter(System.Drawing.Imaging.Encoder.Quality, jpegQuality);
    }

    /// Grabs the screen. Returns the changed tiles (all of them when `full` or the size changed),
    /// and whether the size changed.
    public (List<Tile> tiles, bool resized) Capture(bool full)
    {
        _desktop.Follow();
        var useDxgi = TryDesktopDuplication();
        var w = useDxgi ? _cleanW : GetSystemMetrics(SM_CXSCREEN);
        var h = useDxgi ? _cleanH : GetSystemMetrics(SM_CYSCREEN);
        var resized = false;
        if (w != _width || h != _height || _memDC == IntPtr.Zero)
        {
            Allocate(w, h);
            resized = true;
            full = true;
        }

        if (useDxgi)
        {
            Marshal.Copy(_clean, 0, _bits, _width * _height * 4);
        }
        else
        {
            var screenDC = GetDC(IntPtr.Zero);
            try { BitBlt(_memDC, 0, 0, _width, _height, screenDC, 0, 0, SRCCOPY | CAPTUREBLT); }
            finally { ReleaseDC(IntPtr.Zero, screenDC); }
        }
        SetMethod(useDxgi ? "Desktop Duplication" : "GDI");
        DrawCursor(); // Desktop Duplication leaves the pointer out; GDI often does too.

        var stride = _width * 4;
        var size = stride * _height;
        var current = new byte[size];
        Marshal.Copy(_bits, current, 0, size);
        var tiles = new List<Tile>();
        if (full || _previous.Length != size) _previous = new byte[size];

        for (var ty = 0; ty < _height; ty += TileSize)
        {
            var th = Math.Min(TileSize, _height - ty);
            var runStart = -1;
            var columns = (_width + TileSize - 1) / TileSize;
            for (var col = 0; col <= columns; col++) // one extra step to flush the last run
            {
                var tx = col * TileSize;
                var changed = col < columns && (full || TileChanged(current, tx, ty, Math.Min(TileSize, _width - tx), th, stride));
                if (changed && runStart < 0) runStart = tx;
                if (!changed && runStart >= 0)
                {
                    // Neighbouring changed tiles in a row go out as one JPEG.
                    var rw = Math.Min(tx, _width) - runStart;
                    tiles.Add(new Tile(runStart, ty, rw, th, Encode(current, runStart, ty, rw, th, stride)));
                    runStart = -1;
                }
            }
        }
        _previous = current;
        return (tiles, resized);
    }

    /// Gets the newest image from Desktop Duplication into `_clean`. False means use GDI for this
    /// frame. To avoid flicker, a short hiccup (duplication lost and being restarted) keeps showing
    /// the last good image instead of switching to GDI; GDI is used only when duplication can't
    /// run on this desktop for more than a few seconds (e.g. some login/UAC screens).
    private bool TryDesktopDuplication()
    {
        var now = Environment.TickCount64;
        if (!_dxgi.Ready || _desktop.Name != _dxgiDesktop)
        {
            var desktopChanged = _desktop.Name != _dxgiDesktop;
            if (!desktopChanged && now < _nextDxgiTry) return StillShowingLastImage(now);
            if (desktopChanged) _haveClean = false; // a different desktop: the old picture is wrong
            _dxgiDesktop = _desktop.Name;
            if (!_dxgi.TryStart(out var error))
            {
                _nextDxgiTry = now + 1000;
                CaptureNote = error;
                if (_dxgiFailures++ % 30 == 0) Log.Write($"Desktop Duplication unavailable on '{_desktop.Name}' ({error}); using GDI");
                return StillShowingLastImage(now);
            }
            if (_dxgiFailures > 0 || CaptureNote.Length > 0) Log.Write($"Desktop Duplication started on {_dxgi.AdapterName}");
            _dxgiFailures = 0;
            CaptureNote = "";
            if (_cleanW != _dxgi.Width || _cleanH != _dxgi.Height)
            {
                _cleanW = _dxgi.Width;
                _cleanH = _dxgi.Height;
                _clean = new byte[_cleanW * _cleanH * 4];
                _haveClean = false;
            }
        }

        // Wait briefly for a change; this also paces the loop when nothing is happening.
        switch (_dxgi.Acquire(_clean, 25))
        {
            case 1: _haveClean = true; _lastGood = now; break;
            case 0: if (_haveClean) _lastGood = now; break;
            default:
                _dxgi.Dispose();       // lost (resolution change, full-screen app…): restart next frame
                _nextDxgiTry = now;
                return StillShowingLastImage(now);
        }
        return _haveClean;
    }

    private bool StillShowingLastImage(long now) => _haveClean && now - _lastGood < 3000;

    private void SetMethod(string method)
    {
        if (method == Method) return;
        Method = method;
        Log.Write($"Screen capture: {method} ({_width}x{_height}, desktop '{_desktop.Name}')");
    }

    private bool TileChanged(byte[] current, int x, int y, int w, int h, int stride)
    {
        for (var row = y; row < y + h; row++)
        {
            var offset = row * stride + x * 4;
            if (!current.AsSpan(offset, w * 4).SequenceEqual(_previous.AsSpan(offset, w * 4))) return true;
        }
        return false;
    }

    private byte[] Encode(byte[] pixels, int x, int y, int w, int h, int stride)
    {
        var handle = GCHandle.Alloc(pixels, GCHandleType.Pinned);
        try
        {
            var start = handle.AddrOfPinnedObject() + y * stride + x * 4;
            using var bmp = new Bitmap(w, h, stride, PixelFormat.Format32bppRgb, start);
            using var ms = new MemoryStream();
            bmp.Save(ms, _jpeg, _quality);
            return ms.ToArray();
        }
        finally { handle.Free(); }
    }

    private void DrawCursor()
    {
        var ci = new CURSORINFO { cbSize = Marshal.SizeOf<CURSORINFO>() };
        if (!GetCursorInfo(ref ci) || (ci.flags & CURSOR_SHOWING) == 0 || ci.hCursor == IntPtr.Zero) return;
        if (!GetIconInfo(ci.hCursor, out var info)) return;
        DrawIconEx(_memDC, ci.ptScreenPos.x - info.xHotspot, ci.ptScreenPos.y - info.yHotspot, ci.hCursor, 0, 0, 0, IntPtr.Zero, DI_NORMAL);
        if (info.hbmMask != IntPtr.Zero) DeleteObject(info.hbmMask);
        if (info.hbmColor != IntPtr.Zero) DeleteObject(info.hbmColor);
    }

    private void Allocate(int w, int h)
    {
        Release();
        _width = w; _height = h;
        var screenDC = GetDC(IntPtr.Zero);
        _memDC = CreateCompatibleDC(screenDC);
        ReleaseDC(IntPtr.Zero, screenDC);
        var bmi = new BITMAPINFO
        {
            bmiHeader = new BITMAPINFOHEADER
            {
                biSize = (uint)Marshal.SizeOf<BITMAPINFOHEADER>(), biWidth = w, biHeight = -h, // top-down rows
                biPlanes = 1, biBitCount = 32, biCompression = 0,
            },
        };
        _dib = CreateDIBSection(_memDC, ref bmi, DIB_RGB_COLORS, out _bits, IntPtr.Zero, 0);
        SelectObject(_memDC, _dib);
    }

    private void Release()
    {
        if (_dib != IntPtr.Zero) { DeleteObject(_dib); _dib = IntPtr.Zero; }
        if (_memDC != IntPtr.Zero) { DeleteDC(_memDC); _memDC = IntPtr.Zero; }
    }

    public void Dispose() { Release(); _dxgi.Dispose(); _quality.Dispose(); }
}

/// Applies the Mac's mouse and keyboard on one dedicated thread that follows the input desktop.
sealed class InputInjector : IDisposable
{
    private readonly BlockingCollection<Packet> _queue = new();
    private readonly Thread _thread;
    private readonly InputDesktopTracker _desktop = new();

    public InputInjector()
    {
        _thread = new Thread(Run) { IsBackground = true, Name = "input" };
        _thread.Start();
    }

    public void Enqueue(Packet p) => _queue.Add(p);

    private void Run()
    {
        foreach (var p in _queue.GetConsumingEnumerable())
        {
            try
            {
                _desktop.Follow();
                Apply(p);
            }
            catch (Exception e) { Log.Write($"Input failed: {e.Message}"); }
        }
    }

    private static void Apply(Packet p)
    {
        var data = p.Payload;
        switch (p.Type)
        {
            case Proto.MouseMove when data.Length >= 8:
                Mouse(MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, F(data, 0), F(data, 4), 0);
                break;
            case Proto.MouseButton when data.Length >= 10:
            {
                var down = data[1] != 0;
                var flag = data[0] switch
                {
                    1 => down ? MOUSEEVENTF_RIGHTDOWN : MOUSEEVENTF_RIGHTUP,
                    2 => down ? MOUSEEVENTF_MIDDLEDOWN : MOUSEEVENTF_MIDDLEUP,
                    _ => down ? MOUSEEVENTF_LEFTDOWN : MOUSEEVENTF_LEFTUP,
                };
                Mouse(flag | MOUSEEVENTF_MOVE | MOUSEEVENTF_ABSOLUTE, F(data, 2), F(data, 6), 0);
                break;
            }
            case Proto.MouseWheel when data.Length >= 4:
            {
                var dx = BinaryPrimitives.ReadInt16BigEndian(data);
                var dy = BinaryPrimitives.ReadInt16BigEndian(data.AsSpan(2));
                if (dy != 0) Send(MouseInput(MOUSEEVENTF_WHEEL, 0, 0, (uint)(int)dy));
                if (dx != 0) Send(MouseInput(MOUSEEVENTF_HWHEEL, 0, 0, (uint)(int)dx));
                break;
            }
            case Proto.Key when data.Length >= 3:
            {
                var scan = BinaryPrimitives.ReadUInt16BigEndian(data);
                var flags = KEYEVENTF_SCANCODE;
                if ((data[2] & 1) != 0) flags |= KEYEVENTF_KEYUP;
                if ((data[2] & 2) != 0) flags |= KEYEVENTF_EXTENDEDKEY;
                Send(new INPUT { type = INPUT_KEYBOARD, U = new InputUnion { ki = new KEYBDINPUT { wScan = scan, dwFlags = flags } } });
                break;
            }
            case Proto.Text:
                foreach (var ch in Encoding.UTF8.GetString(data))
                {
                    Send(new INPUT { type = INPUT_KEYBOARD, U = new InputUnion { ki = new KEYBDINPUT { wScan = ch, dwFlags = KEYEVENTF_UNICODE } } });
                    Send(new INPUT { type = INPUT_KEYBOARD, U = new InputUnion { ki = new KEYBDINPUT { wScan = ch, dwFlags = KEYEVENTF_UNICODE | KEYEVENTF_KEYUP } } });
                }
                break;
            case Proto.SecureAttention:
                try { SendSAS(false); } catch (Exception e) { Log.Write($"Ctrl+Alt+Del failed: {e.Message}"); }
                break;
        }
    }

    private static float F(byte[] d, int offset) => BinaryPrimitives.ReadSingleBigEndian(d.AsSpan(offset));

    private static void Mouse(uint flags, float fx, float fy, uint data)
    {
        // Absolute coordinates are 0…65535 across the primary screen.
        var x = (int)Math.Round(Math.Clamp(fx, 0f, 1f) * 65535);
        var y = (int)Math.Round(Math.Clamp(fy, 0f, 1f) * 65535);
        Send(MouseInput(flags, x, y, data));
    }

    private static INPUT MouseInput(uint flags, int x, int y, uint data) =>
        new() { type = INPUT_MOUSE, U = new InputUnion { mi = new MOUSEINPUT { dx = x, dy = y, mouseData = data, dwFlags = flags } } };

    private static void Send(INPUT input) => SendInput(1, [input], Marshal.SizeOf<INPUT>());

    public void Dispose() => _queue.CompleteAdding();
}
