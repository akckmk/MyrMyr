using System.Runtime.InteropServices;

namespace MyrMyrHost;

/// Screen capture with DXGI Desktop Duplication: Windows hands over the finished, composited
/// image it sends to the monitor. Unlike GDI BitBlt this captures GPU-drawn apps (Chromium/
/// Electron, video, games) correctly instead of half-drawn — the cause of flicker in 0.1.0.
/// Plain COM calls through vtable slots, so no extra libraries are needed.
unsafe sealed class DxgiDuplicator : IDisposable
{
    private const int WaitTimeout = unchecked((int)0x887A0027);
    private const uint FormatB8G8R8A8 = 87, UsageStaging = 3, CpuAccessRead = 0x20000, MapRead = 1;

    private static readonly Guid IidDxgiOutput1 = new("00cddea8-939b-4b83-a340-a685226666cc");
    private static readonly Guid IidTexture2D = new("6f15aaf2-d208-4e89-9ab4-489535d34f9c");
    private static readonly Guid IidDxgiFactory1 = new("770aae78-f26f-4dba-a829-253c83d1b387");

    [DllImport("dxgi.dll")]
    private static extern int CreateDXGIFactory1(ref Guid riid, out IntPtr factory);

    [DllImport("d3d11.dll")]
    private static extern int D3D11CreateDevice(IntPtr adapter, int driverType, IntPtr software, uint flags,
        IntPtr featureLevels, uint featureLevelCount, uint sdkVersion, out IntPtr device, out int featureLevel, out IntPtr context);

    [StructLayout(LayoutKind.Sequential)]
    private struct Texture2DDesc
    {
        public uint Width, Height, MipLevels, ArraySize, Format, SampleCount, SampleQuality, Usage, BindFlags, CpuAccessFlags, MiscFlags;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MappedSubresource { public IntPtr Data; public uint RowPitch; public uint DepthPitch; }

    private IntPtr _device, _context, _duplication, _staging;
    public int Width { get; private set; }
    public int Height { get; private set; }
    public bool Ready => _duplication != IntPtr.Zero;
    /// The graphics chip driving the primary screen, e.g. "Intel(R) Iris(R) Xe Graphics".
    public string AdapterName { get; private set; } = "";

    // ---- COM helpers ----
    private static IntPtr* Vtbl(IntPtr obj) => *(IntPtr**)obj;
    private static void Release(ref IntPtr obj)
    {
        if (obj == IntPtr.Zero) return;
        ((delegate* unmanaged[Stdcall]<IntPtr, uint>)Vtbl(obj)[2])(obj);
        obj = IntPtr.Zero;
    }
    private static int QueryInterface(IntPtr obj, Guid iid, out IntPtr result)
    {
        IntPtr r;
        var hr = ((delegate* unmanaged[Stdcall]<IntPtr, Guid*, IntPtr*, int>)Vtbl(obj)[0])(obj, &iid, &r);
        result = r;
        return hr;
    }

    /// Sets up duplication of the primary monitor (the one at 0,0). The calling thread must
    /// already be attached to the input desktop. Returns false if Windows refuses (then use GDI).
    public bool TryStart(out string error)
    {
        Stop();
        error = "";
        IntPtr factory = 0, adapter = 0, output = 0, output1 = 0;
        try
        {
            // Laptops often have two graphics chips; the screen hangs off one of them. Search them
            // all for the output at desktop position 0,0 (the primary screen), then use that chip.
            var iid = IidDxgiFactory1;
            var hr = CreateDXGIFactory1(ref iid, out factory);
            if (hr < 0) { error = $"CreateDXGIFactory1 0x{hr:X8}"; return false; }
            var desc = stackalloc byte[512]; // DXGI_OUTPUT_DESC / DXGI_ADAPTER_DESC
            for (uint ai = 0; output == 0; ai++)
            {
                IntPtr ad;
                if (((delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr*, int>)Vtbl(factory)[7])(factory, ai, &ad) < 0) break; // EnumAdapters
                for (uint oi = 0; ; oi++)
                {
                    IntPtr o;
                    if (((delegate* unmanaged[Stdcall]<IntPtr, uint, IntPtr*, int>)Vtbl(ad)[7])(ad, oi, &o) < 0) break; // EnumOutputs
                    ((delegate* unmanaged[Stdcall]<IntPtr, byte*, int>)Vtbl(o)[7])(o, desc); // GetDesc
                    int left = *(int*)(desc + 64), top = *(int*)(desc + 68);
                    if (left == 0 && top == 0) { output = o; break; }
                    Release(ref o);
                }
                if (output != 0)
                {
                    adapter = ad;
                    ((delegate* unmanaged[Stdcall]<IntPtr, byte*, int>)Vtbl(adapter)[8])(adapter, desc); // GetDesc
                    AdapterName = new string((char*)desc).Trim();
                }
                else Release(ref ad);
            }
            if (output == 0) { error = "no graphics adapter reports the primary screen"; return false; }

            // driver type 0 (unknown) is required when a specific adapter is given
            hr = D3D11CreateDevice(adapter, 0, 0, 0x20 /* BGRA support */, 0, 0, 7, out _device, out _, out _context);
            if (hr < 0) { error = $"D3D11CreateDevice on {AdapterName} 0x{hr:X8}"; return false; }
            if ((hr = QueryInterface(output, IidDxgiOutput1, out output1)) < 0) { error = $"IDXGIOutput1 0x{hr:X8}"; return false; }

            IntPtr dup;
            hr = ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, IntPtr*, int>)Vtbl(output1)[22])(output1, _device, &dup); // DuplicateOutput
            if (hr < 0) { error = $"DuplicateOutput 0x{hr:X8}"; return false; }
            _duplication = dup;

            var dupDesc = stackalloc byte[64];
            ((delegate* unmanaged[Stdcall]<IntPtr, byte*, void>)Vtbl(_duplication)[7])(_duplication, dupDesc); // GetDesc
            Width = *(int*)dupDesc;
            Height = *(int*)(dupDesc + 4);

            var td = new Texture2DDesc
            {
                Width = (uint)Width, Height = (uint)Height, MipLevels = 1, ArraySize = 1, Format = FormatB8G8R8A8,
                SampleCount = 1, Usage = UsageStaging, CpuAccessFlags = CpuAccessRead,
            };
            IntPtr staging;
            hr = ((delegate* unmanaged[Stdcall]<IntPtr, Texture2DDesc*, IntPtr, IntPtr*, int>)Vtbl(_device)[5])(_device, &td, 0, &staging); // CreateTexture2D
            if (hr < 0) { error = $"CreateTexture2D 0x{hr:X8}"; Stop(); return false; }
            _staging = staging;
            return true;
        }
        catch (Exception e)
        {
            error = e.Message;
            Stop();
            return false;
        }
        finally
        {
            Release(ref output1);
            Release(ref output);
            Release(ref adapter);
            Release(ref factory);
            if (_duplication == IntPtr.Zero) Stop();
        }
    }

    /// Waits up to `timeoutMs` for a new desktop image and copies it into `dest` (Width*Height*4,
    /// top-down BGRA rows). Returns 1 = new image, 0 = nothing changed, -1 = duplication lost
    /// (desktop switch, resolution change, full-screen app…): call TryStart again.
    public int Acquire(byte[] dest, int timeoutMs)
    {
        if (_duplication == IntPtr.Zero) return -1;
        var info = stackalloc byte[64]; // DXGI_OUTDUPL_FRAME_INFO
        IntPtr resource;
        var hr = ((delegate* unmanaged[Stdcall]<IntPtr, uint, byte*, IntPtr*, int>)Vtbl(_duplication)[8])(_duplication, (uint)timeoutMs, info, &resource);
        if (hr == WaitTimeout) return 0;
        if (hr < 0) return -1;

        var gotImage = false;
        try
        {
            // LastPresentTime == 0 means only the mouse moved; the image is unchanged.
            if (*(long*)info != 0 && QueryInterface(resource, IidTexture2D, out var texture) >= 0)
            {
                ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, IntPtr, void>)Vtbl(_context)[47])(_context, _staging, texture); // CopyResource
                Release(ref texture);
                gotImage = true;
            }
        }
        finally
        {
            Release(ref resource);
            ((delegate* unmanaged[Stdcall]<IntPtr, int>)Vtbl(_duplication)[14])(_duplication); // ReleaseFrame
        }
        if (!gotImage) return 0;

        MappedSubresource mapped;
        hr = ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, uint, uint, uint, MappedSubresource*, int>)Vtbl(_context)[14])(_context, _staging, 0, MapRead, 0, &mapped); // Map
        if (hr < 0) return -1;
        try
        {
            var rowBytes = Width * 4;
            fixed (byte* d = dest)
            {
                for (var y = 0; y < Height; y++)
                    Buffer.MemoryCopy((byte*)mapped.Data + (long)y * mapped.RowPitch, d + (long)y * rowBytes, rowBytes, rowBytes);
            }
        }
        finally
        {
            ((delegate* unmanaged[Stdcall]<IntPtr, IntPtr, uint, void>)Vtbl(_context)[15])(_context, _staging, 0); // Unmap
        }
        return 1;
    }

    private void Stop()
    {
        Release(ref _staging);
        Release(ref _duplication);
        Release(ref _context);
        Release(ref _device);
        Width = Height = 0;
    }

    public void Dispose() => Stop();
}
