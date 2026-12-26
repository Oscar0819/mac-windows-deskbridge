using System.Runtime.InteropServices;

namespace DeskBridge;

/// <summary>A COM pointer called through its vtable, which keeps the app free of extra packages.</summary>
readonly unsafe struct Com(void* p)
{
    public readonly void* P = p;
    public bool IsNull => P == null;
    public void* this[int slot] => (*(void***)P)[slot];
    public static void Check(int hr, string what) { if (hr < 0) throw new COMException(what, hr); }

    public Com As(string iid, string what)
    {
        var id = new Guid(iid);
        void* o;
        Check(((delegate* unmanaged<void*, Guid*, void**, int>)this[0])(P, &id, &o), what);
        return new(o);
    }

    public void Release() { if (P != null) ((delegate* unmanaged<void*, uint>)this[2])(P); }

    // IMFAttributes
    public void Set(string key, uint v) { var k = new Guid(key); Check(((delegate* unmanaged<void*, Guid*, uint, int>)this[21])(P, &k, v), "SetUINT32"); }
    public void Set(string key, ulong v) { var k = new Guid(key); Check(((delegate* unmanaged<void*, Guid*, ulong, int>)this[22])(P, &k, v), "SetUINT64"); }
    public void Set(string key, Guid v) { var k = new Guid(key); Check(((delegate* unmanaged<void*, Guid*, Guid*, int>)this[24])(P, &k, &v), "SetGUID"); }
    public uint Get(string key) { var k = new Guid(key); uint v = 0; ((delegate* unmanaged<void*, Guid*, uint*, int>)this[7])(P, &k, &v); return v; }
}

/// <summary>Captures the main display and compresses it to H.264 on the graphics chip. Use from one thread.</summary>
sealed unsafe partial class ScreenEncoder : IDisposable
{
    const int AccessLost = unchecked((int)0x887A0026), WaitTimeout = unchecked((int)0x887A0027);
    const string Texture2D = "6f15aaf2-d208-4e89-9ab4-489535d34f9c";
    static readonly Guid Video = new("73646976-0000-0010-8000-00aa00389b71"), H264 = new("34363248-0000-0010-8000-00aa00389b71"),
        Nv12 = new("3231564e-0000-0010-8000-00aa00389b71");

    readonly Stack<Com> owned = new();
    readonly Com device, context, duplication, videoDevice, videoContext, enumerator, processor, encoder, events, codec;
    readonly Com[] nv12 = new Com[6], targets = new Com[6];
    readonly bool providesSamples;
    readonly uint outputSize;
    int next, canTake;
    bool hasPicture;
    readonly Com desktop;  // our copy of the last picture, for resending a still screen
    readonly Com desktopView;

    public int Width { get; }
    public int Height { get; }
    /// <summary>Where this display starts on the whole desktop.</summary>
    public int Left { get; }
    public int Top { get; }
    public string Name { get; }

    Com Own(void* p) { var c = new Com(p); owned.Push(c); return c; }
    Com Own(Com c) { owned.Push(c); return c; }

    public ScreenEncoder(int bitrate, int fps)
    {
        try
        {
            void* d, c;
            // Hardware device with BGRA and video support.
            Com.Check(D3D11CreateDevice(null, 1, 0, 0x20 | 0x800, null, 0, 7, &d, null, &c), "D3D11CreateDevice");
            device = Own(d); context = Own(c);
            var mt = device.As("9B7E4E00-342C-4106-A19F-4F2704F689F0", "multithread");
            ((delegate* unmanaged<void*, int, int>)mt[5])(mt.P, 1);
            mt.Release();

            var dxgi = Own(device.As("54ec77fa-1377-44e6-8c32-88fd5f44c84c", "IDXGIDevice"));
            void* p;
            Com.Check(((delegate* unmanaged<void*, void**, int>)dxgi[7])(dxgi.P, &p), "GetAdapter");
            var adapter = Own(p);
            Com.Check(((delegate* unmanaged<void*, uint, void**, int>)adapter[7])(adapter.P, 0, &p), "EnumOutputs");
            var output = Own(Own(p).As("00cddea8-939b-4b83-a340-a685226666cc", "IDXGIOutput1"));
            var od = stackalloc byte[128];  // DXGI_OUTPUT_DESC: a 64-byte name, then the desktop rectangle
            Com.Check(((delegate* unmanaged<void*, void*, int>)output[7])(output.P, od), "GetDesc");
            (Left, Top) = (*(int*)(od + 64), *(int*)(od + 68));
            Com.Check(((delegate* unmanaged<void*, void*, void**, int>)output[22])(output.P, device.P, &p), "DuplicateOutput");
            duplication = Own(p);
            DUPL_DESC dd;
            ((delegate* unmanaged<void*, DUPL_DESC*, void>)duplication[7])(duplication.P, &dd);
            Width = (int)dd.Width & ~1; Height = (int)dd.Height & ~1;

            videoDevice = Own(device.As("10EC4D5B-975A-4689-B9E4-D0AAC30FE333", "ID3D11VideoDevice"));
            videoContext = Own(context.As("61F21C45-3C0E-4a74-9CEA-67100D9AD5E4", "ID3D11VideoContext"));
            var content = new CONTENT_DESC { InNum = (uint)fps, InDen = 1, InW = (uint)Width, InH = (uint)Height, OutNum = (uint)fps, OutDen = 1, OutW = (uint)Width, OutH = (uint)Height, Usage = 1 };
            Com.Check(((delegate* unmanaged<void*, CONTENT_DESC*, void**, int>)videoDevice[10])(videoDevice.P, &content, &p), "processor enumerator");
            enumerator = Own(p);
            Com.Check(((delegate* unmanaged<void*, void*, uint, void**, int>)videoDevice[4])(videoDevice.P, enumerator.P, 0, &p), "video processor");
            processor = Own(p);
            // Full-range RGB in, BT.709 studio range out.
            uint rgb = 0, yuv = 1u << 2 | 1u << 4;
            ((delegate* unmanaged<void*, void*, uint, uint*, void>)videoContext[28])(videoContext.P, processor.P, 0, &rgb);
            ((delegate* unmanaged<void*, void*, uint*, void>)videoContext[15])(videoContext.P, processor.P, &yuv);
            ((delegate* unmanaged<void*, void*, uint, int, void>)videoContext[37])(videoContext.P, processor.P, 0, 0);

            desktop = Own(Texture(dd.Format, dd.Width, dd.Height, 0x20));
            var inView = new INPUT_VIEW { Dimension = 1 };
            Com.Check(((delegate* unmanaged<void*, void*, void*, INPUT_VIEW*, void**, int>)videoDevice[8])(videoDevice.P, desktop.P, enumerator.P, &inView, &p), "input view");
            desktopView = Own(p);
            for (var i = 0; i < nv12.Length; i++)
            {
                nv12[i] = Own(Texture(103, (uint)Width, (uint)Height, 0x20 | 0x400));
                var outView = new OUTPUT_VIEW { Dimension = 1 };
                Com.Check(((delegate* unmanaged<void*, void*, void*, OUTPUT_VIEW*, void**, int>)videoDevice[9])(videoDevice.P, nv12[i].P, enumerator.P, &outView, &p), "output view");
                targets[i] = Own(p);
            }

            Com.Check(MFStartup(0x20070, 1), "MFStartup");
            (encoder, Name) = OpenEncoder();
            owned.Push(encoder);
            Com.Check(((delegate* unmanaged<void*, void**, int>)encoder[8])(encoder.P, &p), "attributes");
            var attributes = Own(p);
            attributes.Set("e5666d6b-3422-4eb6-a421-da7db1f8e207", 1u);
            attributes.Set("9c27891a-ed7a-40e1-88e8-b22727a024ee", 1u);
            uint token;
            Com.Check(MFCreateDXGIDeviceManager(&token, &p), "device manager");
            var manager = Own(p);
            Com.Check(((delegate* unmanaged<void*, void*, uint, int>)manager[7])(manager.P, device.P, token), "ResetDevice");
            Com.Check(Message(2, (nuint)manager.P), "D3D manager");

            codec = Own(encoder.As("901db4c7-31ce-41a2-85dc-8fa0bf41b8da", "ICodecAPI"));
            Option("1c0608e9-370c-4710-8a58-cb6181c42423", 0);          // constant rate
            Option("f7222374-2144-4815-b550-a37f8e12ee52", (uint)bitrate);
            Option("9c27891a-ed7a-40e1-88e8-b22727a024ee", 1, isBool: true);
            Option("8d390aac-dc5c-4200-b57f-814d04babab2", 0);          // no B frames
            Option("95f31b26-95a4-41aa-9303-246a7fc6eef1", (uint)fps * 10);

            Com.Check(((delegate* unmanaged<void*, uint, void*, uint, int>)encoder[16])(encoder.P, 0, Type(H264, bitrate, fps).P, 0), "output type");
            Com.Check(((delegate* unmanaged<void*, uint, void*, uint, int>)encoder[15])(encoder.P, 0, Type(Nv12, 0, fps).P, 0), "input type");
            STREAM_INFO info;
            Com.Check(((delegate* unmanaged<void*, uint, STREAM_INFO*, int>)encoder[7])(encoder.P, 0, &info), "stream info");
            providesSamples = (info.Flags & 0x300) != 0;
            outputSize = Math.Max(info.Size, (uint)(Width * Height));
            events = Own(encoder.As("2cd0bd52-bcd5-4b89-b62c-eadc0c031e7d", "event generator"));
            Com.Check(Message(0x10000000, 0), "begin streaming");
            Com.Check(Message(0x10000003, 0), "start of stream");
        }
        catch { Dispose(); throw; }
    }

    int Message(uint m, nuint v) => ((delegate* unmanaged<void*, uint, nuint, int>)encoder[23])(encoder.P, m, v);

    /// <summary>Encoders ignore options they do not know, so failures are not fatal.</summary>
    void Option(string key, uint value, bool isBool = false)
    {
        var k = new Guid(key);
        var v = new VARIANT { Type = (ushort)(isBool ? 11 : 19), Value = isBool ? value == 0 ? 0u : 0xFFFFu : value };
        ((delegate* unmanaged<void*, Guid*, VARIANT*, int>)codec[9])(codec.P, &k, &v);
    }

    public void SetBitrate(int bitrate) => Option("f7222374-2144-4815-b550-a37f8e12ee52", (uint)bitrate);
    public void ForceKeyFrame() => Option("398c1b98-8353-475a-9ef2-8f265d260345", 1);

    Com Type(Guid subtype, int bitrate, int fps)
    {
        void* p;
        Com.Check(MFCreateMediaType(&p), "media type");
        var t = Own(p);
        t.Set("48eba18e-f8c9-4687-bf11-0a74c9f96a8f", Video);
        t.Set("f7e34c9a-42e8-4714-b74b-cb29d72c35e5", subtype);
        t.Set("1652c33d-d6b2-4012-b834-72030849a37d", (ulong)Width << 32 | (uint)Height);
        t.Set("c459a2e8-3d2c-4e44-b132-fee5156c7bb0", (ulong)fps << 32 | 1);
        t.Set("c6376a1e-8d0a-4027-be45-6d9a0ad39bb6", 1ul << 32 | 1);
        t.Set("e2724bb8-e676-4806-b4b2-a8d6efb44ccd", 2u);
        t.Set("3e23d450-2c75-4d25-a00e-b91670d12327", 1u);   // BT.709
        t.Set("c21b8ee5-b956-4071-8daf-325edf5cab11", 2u);   // 16-235
        if (bitrate > 0)
        {
            t.Set("20332624-fb0d-4d9e-bd0d-cbf6786c102e", (uint)bitrate);
            t.Set("ad76a80b-2d5c-4e0b-b375-64e520137036", 100u);
        }
        return t;
    }

    Com Texture(uint format, uint w, uint h, uint bind)
    {
        var t = new TEXTURE_DESC { Width = w, Height = h, Mips = 1, Array = 1, Format = format, Samples = 1, Bind = bind };
        void* p;
        Com.Check(((delegate* unmanaged<void*, TEXTURE_DESC*, void*, void**, int>)device[5])(device.P, &t, null, &p), "CreateTexture2D");
        return new(p);
    }

    static (Com, string) OpenEncoder()
    {
        var want = new TYPE_INFO { Major = Video, Sub = H264 };
        void** list; uint n;
        Com.Check(MFTEnumEx(new Guid("f79eac7d-e545-4387-bdee-d647d7bde42a"), 0x4 | 0x40, null, &want, &list, &n), "MFTEnumEx");
        var found = new Com();
        var name = "";
        for (var i = 0; i < n; i++)
        {
            var a = new Com(list[i]);
            if (found.IsNull)
            {
                var iid = new Guid("bf94c121-5b05-4e6f-8000-ba598961414d");
                void* t;
                if (((delegate* unmanaged<void*, Guid*, void**, int>)a[33])(a.P, &iid, &t) >= 0)
                {
                    found = new(t);
                    var key = new Guid("314ffbae-5b41-4c95-9c19-4e7d586face3");
                    char* s; uint len;
                    if (((delegate* unmanaged<void*, Guid*, char**, uint*, int>)a[13])(a.P, &key, &s, &len) >= 0) { name = new string(s); Marshal.FreeCoTaskMem((nint)s); }
                }
            }
            a.Release();
        }
        Marshal.FreeCoTaskMem((nint)list);
        return found.IsNull ? throw new NotSupportedException("no hardware H.264 encoder") : (found, name);
    }

    /// <summary>Takes the newest picture if the screen changed. False when it did not within the wait.</summary>
    /// <exception cref="COMException">The capture must be opened again (resolution change, lock screen, UAC).</exception>
    public bool Capture(int waitMs)
    {
        FRAME_INFO info; void* resource;
        var hr = ((delegate* unmanaged<void*, uint, FRAME_INFO*, void**, int>)duplication[8])(duplication.P, (uint)waitMs, &info, &resource);
        if (hr == WaitTimeout) return false;
        Com.Check(hr, "AcquireNextFrame");
        var r = new Com(resource);
        try
        {
            if (info.LastPresent == 0 && hasPicture) return false;  // only the pointer moved
            var t = r.As(Texture2D, "frame texture");
            ((delegate* unmanaged<void*, void*, void*, void>)context[47])(context.P, desktop.P, t.P);
            t.Release();
            return hasPicture = true;
        }
        finally
        {
            r.Release();
            ((delegate* unmanaged<void*, int>)duplication[14])(duplication.P);
        }
    }

    /// <summary>Test aid: average colour of 6 by 4 fields of the captured picture, as the Mac's view check prints them.</summary>
    public string Grid()
    {
        var t = new TEXTURE_DESC();
        ((delegate* unmanaged<void*, TEXTURE_DESC*, void>)desktop[10])(desktop.P, &t);
        var what = $"format {t.Format} ";
        t.Usage = 3; t.Bind = 0; t.Cpu = 0x20000; t.Misc = 0;
        void* p;
        Com.Check(((delegate* unmanaged<void*, TEXTURE_DESC*, void*, void**, int>)device[5])(device.P, &t, null, &p), "staging");
        var copy = new Com(p);
        ((delegate* unmanaged<void*, void*, void*, void>)context[47])(context.P, copy.P, desktop.P);
        MAPPED m;
        Com.Check(((delegate* unmanaged<void*, void*, uint, uint, uint, MAPPED*, int>)context[14])(context.P, copy.P, 0, 1, 0, &m), "map");
        var text = Fields((byte*)m.Data, (int)m.Row, Width, Height);
        ((delegate* unmanaged<void*, void*, uint, void>)context[15])(context.P, copy.P, 0);
        copy.Release();
        return what + text;
    }

    public static string Fields(byte* data, int row, int w, int h)
    {
        var s = "";
        for (var gy = 0; gy < 4; gy++)
            for (var gx = 0; gx < 6; gx++)
            {
                long r = 0, g = 0, b = 0, n = 0;
                for (var y = gy * h / 4; y < (gy + 1) * h / 4; y += 8)
                    for (var x = gx * w / 6; x < (gx + 1) * w / 6; x += 8) { var q = data + y * row + x * 4; b += q[0]; g += q[1]; r += q[2]; n++; }
                s += $"{r / n:x2}{g / n:x2}{b / n:x2}" + (gx == 5 ? " | " : " ");
            }
        return s;
    }

    struct MAPPED { public void* Data; public uint Row, Depth; }

    /// <summary>Hands the last captured picture to the encoder, if it is ready for one.</summary>
    public bool Submit(long time100ns, int fps)
    {
        if (!hasPicture || canTake == 0) return false;
        var i = next;
        next = (next + 1) % nv12.Length;
        var stream = new STREAM { Enable = 1, Input = desktopView.P };
        Com.Check(((delegate* unmanaged<void*, void*, void*, uint, uint, STREAM*, int>)videoContext[53])(videoContext.P, processor.P, targets[i].P, 0, 1, &stream), "VideoProcessorBlt");
        void* b, s;
        var iid = new Guid(Texture2D);
        Com.Check(MFCreateDXGISurfaceBuffer(&iid, nv12[i].P, 0, 0, &b), "surface buffer");
        var buffer = new Com(b);
        ((delegate* unmanaged<void*, uint, int>)buffer[6])(buffer.P, (uint)(Width * Height * 3 / 2));
        Com.Check(MFCreateSample(&s), "sample");
        var sample = new Com(s);
        ((delegate* unmanaged<void*, void*, int>)sample[42])(sample.P, b);
        ((delegate* unmanaged<void*, long, int>)sample[36])(sample.P, time100ns);
        ((delegate* unmanaged<void*, long, int>)sample[38])(sample.P, 10_000_000 / fps);
        var hr = ((delegate* unmanaged<void*, uint, void*, uint, int>)encoder[24])(encoder.P, 0, s, 0);
        sample.Release();
        buffer.Release();
        Com.Check(hr, "ProcessInput");
        canTake--;
        return true;
    }

    /// <summary>Handles what the encoder has to say without waiting; passes on each finished picture.</summary>
    public void Pump(Action<byte[], bool> done)
    {
        while (true)
        {
            void* e;
            if (((delegate* unmanaged<void*, uint, void**, int>)events[3])(events.P, 1, &e) < 0) return;  // none waiting
            var ev = new Com(e);
            uint type; int status;
            ((delegate* unmanaged<void*, uint*, int>)ev[33])(ev.P, &type);
            ((delegate* unmanaged<void*, int*, int>)ev[35])(ev.P, &status);
            ev.Release();
            Com.Check(status, "encoder event");
            if (type == 601) canTake++;
            else if (type == 602) Collect(done);
        }
    }

    /// <summary>Whether the first slice is an IDR one. AMD's encoder does not mark key frames itself.</summary>
    static bool StartsKey(byte[] b)
    {
        for (var i = 0; i + 3 < b.Length; i++)
            if (b[i] == 0 && b[i + 1] == 0 && b[i + 2] == 1 && ((b[i + 3] & 31) is 1 or 5)) return (b[i + 3] & 31) == 5;
        return false;
    }

    void Collect(Action<byte[], bool> done)
    {
        var o = new OUTPUT();
        void* p;
        if (!providesSamples)
        {
            Com.Check(MFCreateSample(&p), "sample");
            o.Sample = p;
            Com.Check(MFCreateMemoryBuffer(outputSize, &p), "buffer");
            ((delegate* unmanaged<void*, void*, int>)new Com(o.Sample)[42])(o.Sample, p);
            new Com(p).Release();
        }
        uint status;
        var hr = ((delegate* unmanaged<void*, uint, uint, OUTPUT*, uint*, int>)encoder[25])(encoder.P, 0, 1, &o, &status);
        new Com(o.Events).Release();
        var sample = new Com(o.Sample);
        try
        {
            if (hr == unchecked((int)0xC00D6D61))  // the encoder settled its output format
            {
                Com.Check(((delegate* unmanaged<void*, uint, uint, void**, int>)encoder[14])(encoder.P, 0, 0, &p), "new output type");
                Com.Check(((delegate* unmanaged<void*, uint, void*, uint, int>)encoder[16])(encoder.P, 0, p, 0), "set new output type");
                new Com(p).Release();
                return;
            }
            Com.Check(hr, "ProcessOutput");
            Com.Check(((delegate* unmanaged<void*, void**, int>)sample[41])(sample.P, &p), "contiguous");
            var buffer = new Com(p);
            byte* data; uint max, length;
            Com.Check(((delegate* unmanaged<void*, byte**, uint*, uint*, int>)buffer[3])(buffer.P, &data, &max, &length), "lock");
            var bytes = new ReadOnlySpan<byte>(data, (int)length).ToArray();
            ((delegate* unmanaged<void*, int>)buffer[4])(buffer.P);
            buffer.Release();
            done(bytes, StartsKey(bytes));
        }
        finally { sample.Release(); }
    }

    public void Dispose()
    {
        if (!encoder.IsNull) Message(0, 0);
        while (owned.TryPop(out var c)) c.Release();
    }

    struct RATIONAL_MODE { public uint Num, Den, Format, Scanline, Scaling; }
    struct DUPL_DESC { public uint Width, Height; public RATIONAL_MODE Mode; public uint Rotation; public int InMemory; public readonly uint Format => Mode.Format; }
    struct FRAME_INFO { public long LastPresent, LastMouse; public uint Accumulated; public int Coalesced, Masked, X, Y, Visible; public uint MetaSize, ShapeSize; }
    struct TEXTURE_DESC { public uint Width, Height, Mips, Array, Format, Samples, Quality, Usage, Bind, Cpu, Misc; }
    struct CONTENT_DESC { public uint Format, InNum, InDen, InW, InH, OutNum, OutDen, OutW, OutH, Usage; }
    struct INPUT_VIEW { public uint FourCC, Dimension, Mip, Slice; }
    struct OUTPUT_VIEW { public uint Dimension, Mip, First, Size; }
    struct STREAM { public int Enable; public uint OutputIndex, InputFrame, Past, Future; public void** PastS; public void* Input; public void** FutureS, PastR; public void* InputR; public void** FutureR; }
    struct TYPE_INFO { public Guid Major, Sub; }
    struct STREAM_INFO { public uint Flags, Size, Alignment; }
    struct OUTPUT { public uint Id; public void* Sample; public uint Status; public void* Events; }
    struct VARIANT { public ushort Type, R1, R2, R3; public ulong Value, More; }

    [LibraryImport("d3d11.dll")] private static partial int D3D11CreateDevice(void* adapter, uint type, nint module, uint flags, uint* levels, uint count, uint sdk, void** device, uint* level, void** context);
    [LibraryImport("mfplat.dll")] private static partial int MFStartup(uint version, uint flags);
    [LibraryImport("mfplat.dll")] private static partial int MFCreateDXGIDeviceManager(uint* token, void** manager);
    [LibraryImport("mfplat.dll")] private static partial int MFCreateMediaType(void** type);
    [LibraryImport("mfplat.dll")] private static partial int MFCreateSample(void** sample);
    [LibraryImport("mfplat.dll")] private static partial int MFCreateMemoryBuffer(uint size, void** buffer);
    [LibraryImport("mfplat.dll")] private static partial int MFCreateDXGISurfaceBuffer(Guid* iid, void* surface, uint index, int bottomUp, void** buffer);
    [LibraryImport("mfplat.dll")] private static partial int MFTEnumEx(Guid category, uint flags, TYPE_INFO* input, TYPE_INFO* output, void*** list, uint* count);
}
