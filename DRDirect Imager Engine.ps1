# DRDirect Imager engine: compressed whole-drive images (read-only), verify, and restore.
# Dot-sourced by 'DRDirect Imager.ps1' and by the test script. Windows PowerShell 5.1.

$script:DRImgSource = @'
using System;
using System.Collections.Concurrent;
using System.Collections.Generic;
using System.IO;
using System.IO.Compression;
using System.Security.Cryptography;
using System.Text;
using System.Threading;
using System.Threading.Tasks;

// A frozen picture of the partitions of one drive, made by Windows itself (Volume Shadow Copy). It is taken for all
// of them at the same moment, it changes nothing on the drive, and Windows throws it away by itself when it is let go
// (or if the program ends), so no old picture is ever left behind and restore points are not touched.
[System.Runtime.InteropServices.ComImport, System.Runtime.InteropServices.Guid("507C37B4-CF5B-4e95-B0AF-14EB9767467E"), System.Runtime.InteropServices.InterfaceType(System.Runtime.InteropServices.ComInterfaceType.InterfaceIsIUnknown)]
interface IDRVssAsync
{
    [System.Runtime.InteropServices.PreserveSig] int Cancel();
    [System.Runtime.InteropServices.PreserveSig] int Wait(uint ms);
    [System.Runtime.InteropServices.PreserveSig] int QueryStatus(out int hr, IntPtr reserved);
}

[System.Runtime.InteropServices.StructLayout(System.Runtime.InteropServices.LayoutKind.Sequential)]
struct DRVssProp
{
    public Guid Id; public Guid SetId; public int Count;
    public IntPtr Device, Original, Machine, Service, ExposedName, ExposedPath;
    public Guid Provider; public int Attributes; public long Created; public int Status;
}

// Only the calls that are used have real parameters; the others just keep their place in the list.
[System.Runtime.InteropServices.ComImport, System.Runtime.InteropServices.Guid("665c1d5f-c218-414d-a05d-7fef5f9d5c86"), System.Runtime.InteropServices.InterfaceType(System.Runtime.InteropServices.ComInterfaceType.InterfaceIsIUnknown)]
interface IDRVssBackup
{
    void N01(); void N02();
    [System.Runtime.InteropServices.PreserveSig] int InitializeForBackup([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.BStr)] string xml);
    void N04(); void N05(); void N06(); void N07(); void N08(); void N09(); void N10(); void N11(); void N12();
    void N13(); void N14(); void N15(); void N16(); void N17(); void N18(); void N19(); void N20(); void N21(); void N22();
    void N23(); void N24(); void N25(); void N26(); void N27(); void N28(); void N29(); void N30(); void N31(); void N32();
    [System.Runtime.InteropServices.PreserveSig] int SetContext(int context);
    [System.Runtime.InteropServices.PreserveSig] int StartSnapshotSet(out Guid set);
    [System.Runtime.InteropServices.PreserveSig] int AddToSnapshotSet([System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string volume, Guid provider, out Guid id);
    [System.Runtime.InteropServices.PreserveSig] int DoSnapshotSet(out IDRVssAsync job);
    void N37(); void N38(); void N39();
    [System.Runtime.InteropServices.PreserveSig] int GetSnapshotProperties(Guid id, out DRVssProp prop);
    void N41();
    [System.Runtime.InteropServices.PreserveSig] int IsVolumeSupported(Guid provider, [System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.LPWStr)] string volume, out int yes);
}

public class DRFreeze
{
    public string[] Device = new string[0];  // where each picture can be read
    public long[] From = new long[0];        // where that partition starts and ends on the drive, in bytes
    public long[] To = new long[0];
    public string[] Volume = new string[0];
    public string Error;

    [System.Runtime.InteropServices.DllImport("vssapi.dll")]
    static extern int CreateVssBackupComponentsInternal(out IDRVssBackup b);
    [System.Runtime.InteropServices.DllImport("vssapi.dll")]
    static extern void VssFreeSnapshotPropertiesInternal(ref DRVssProp p);

    readonly ManualResetEvent ready = new ManualResetEvent(false);
    readonly ManualResetEvent letGo = new ManualResetEvent(false);
    Thread keeper;

    // The partition that holds this place on the drive, or -1. want is cut so that a read never crosses its edge.
    public int Locate(long pos, ref long want)
    {
        for (int i = 0; i < From.Length; i++)
        {
            if (pos >= From[i] && pos < To[i]) { want = Math.Min(want, To[i] - pos); return i; }
            if (pos < From[i]) want = Math.Min(want, From[i] - pos);
        }
        return -1;
    }

    // Freezes the volumes (\\?\Volume{...} names). need says which ones must work; the others are left out when Windows cannot freeze them.
    public static DRFreeze Take(string[] volumes, long[] from, long[] to, bool[] need)
    {
        DRFreeze f = new DRFreeze();
        f.keeper = new Thread(delegate() { f.Keep(volumes, from, to, need); });
        f.keeper.IsBackground = true;
        f.keeper.SetApartmentState(ApartmentState.MTA);
        f.keeper.Start();
        f.ready.WaitOne();
        if (f.Error != null) { f.letGo.Set(); f.keeper.Join(); }
        return f;
    }

    public void Release() { letGo.Set(); if (keeper != null) keeper.Join(30000); }

    static string Code(int hr)
    {
        uint u = unchecked((uint)hr);
        if (u == 0x8004231F) return "there is not enough free space on the drive";
        if (u == 0x80070005) return "it needs to run as administrator";
        return "code 0x" + u.ToString("X8");
    }

    void Keep(string[] volumes, long[] from, long[] to, bool[] need)
    {
        IDRVssBackup b = null;
        try
        {
            string why = null;
            // first everything together; if Windows refuses that, only the ones that must work
            for (int round = 0; round < 2 && Device.Length == 0; round++)
            {
                for (int again = 0; again < 20; again++)
                {
                    int hr = Try(ref b, volumes, from, to, need, round == 1);
                    if (hr == 0) { why = null; break; }
                    why = Code(hr);
                    if (b != null) { System.Runtime.InteropServices.Marshal.ReleaseComObject(b); b = null; }
                    // another backup is busy making its own picture, or the drive was too busy just now: wait a little
                    uint u = unchecked((uint)hr);
                    if (u == 0x80042316) Thread.Sleep(2000);
                    else if ((u == 0x80042313 || u == 0x80042314 || u == 0x8004230F) && again < 2) Thread.Sleep(3000);
                    else break;
                }
                if (why == null) break;
            }
            if (why != null) Error = why;
        }
        catch (Exception ex) { Error = ex.Message; }
        ready.Set();
        letGo.WaitOne();
        if (b != null) { try { System.Runtime.InteropServices.Marshal.ReleaseComObject(b); } catch (Exception) { } }
    }

    int Try(ref IDRVssBackup b, string[] volumes, long[] from, long[] to, bool[] need, bool onlyNeeded)
    {
        int hr = CreateVssBackupComponentsInternal(out b); if (hr != 0) return hr;
        hr = b.InitializeForBackup(null); if (hr != 0) return hr;
        hr = b.SetContext(0x10); if (hr != 0) return hr;   // a picture for copying files: gone again when released
        Guid set; hr = b.StartSnapshotSet(out set); if (hr != 0) return hr;
        List<Guid> ids = new List<Guid>(); List<int> idx = new List<int>();
        for (int i = 0; i < volumes.Length; i++)
        {
            if (onlyNeeded && !need[i]) continue;
            string v = volumes[i].TrimEnd('\\') + "\\";
            int yes = 0; Guid id = Guid.Empty;
            hr = b.IsVolumeSupported(Guid.Empty, v, out yes);
            if (hr == 0 && yes != 0) hr = b.AddToSnapshotSet(v, Guid.Empty, out id);
            else if (hr == 0) hr = unchecked((int)0x8004230C);   // this kind of drive cannot be frozen
            if (hr != 0) { if (need[i]) return hr; continue; }
            ids.Add(id); idx.Add(i);
        }
        if (ids.Count == 0) return 0;
        IDRVssAsync a; hr = b.DoSnapshotSet(out a); if (hr != 0) return hr;
        try
        {
            hr = a.Wait(0xFFFFFFFF); if (hr != 0) return hr;
            int done; hr = a.QueryStatus(out done, IntPtr.Zero); if (hr != 0) return hr;
            if (done != 0x0004230A) return done;   // VSS_S_ASYNC_FINISHED
        }
        finally { System.Runtime.InteropServices.Marshal.ReleaseComObject(a); }
        string[] dev = new string[ids.Count]; long[] f = new long[ids.Count]; long[] t = new long[ids.Count]; string[] vn = new string[ids.Count];
        for (int i = 0; i < ids.Count; i++)
        {
            DRVssProp p; hr = b.GetSnapshotProperties(ids[i], out p); if (hr != 0) return hr;
            dev[i] = System.Runtime.InteropServices.Marshal.PtrToStringUni(p.Device);
            VssFreeSnapshotPropertiesInternal(ref p);
            f[i] = from[idx[i]]; t[i] = to[idx[i]]; vn[i] = volumes[idx[i]];
        }
        From = f; To = t; Volume = vn; Device = dev;
        return 0;
    }
}

// Reads a whole drive in place, taking the frozen partitions from their picture and the rest from the drive.
public class DRFreezeReader : Stream
{
    readonly FileStream disk; readonly FileStream[] pic; readonly DRFreeze z; long pos;
    public DRFreezeReader(string path, DRFreeze frozen)
    {
        z = frozen;
        disk = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096);
        pic = new FileStream[z == null ? 0 : z.Device.Length];
        for (int i = 0; i < pic.Length; i++) pic[i] = Open(z.Device[i]);
    }
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle h, uint code, IntPtr i, int il, IntPtr o, int ol, out int ret, IntPtr ov);
    // The last piece of a partition (the spare start sector) lies just past the file system; Windows only lets it be read when asked.
    public static void ToTheEnd(Microsoft.Win32.SafeHandles.SafeFileHandle h) { int r; DeviceIoControl(h, 0x90083, IntPtr.Zero, 0, IntPtr.Zero, 0, out r, IntPtr.Zero); }
    // .NET refuses names like \\?\GLOBALROOT\..., so the picture is opened by Windows itself.
    public static FileStream Open(string dev)
    {
        Microsoft.Win32.SafeHandles.SafeFileHandle h = CreateFileW(dev, 0x80000000, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h.IsInvalid) throw new IOException("Could not open the frozen picture of the drive (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
        ToTheEnd(h);
        return new FileStream(h, FileAccess.Read, 4096);
    }
    public override int Read(byte[] b, int o, int n)
    {
        long want = n; FileStream f = disk; long at = pos;
        if (z != null) { int i = z.Locate(pos, ref want); if (i >= 0) { f = pic[i]; at = pos - z.From[i]; } }
        if (f.Position != at) f.Seek(at, SeekOrigin.Begin);
        int r = f.Read(b, o, (int)want); pos += r; return r;
    }
    public override long Seek(long o, SeekOrigin w) { if (w == SeekOrigin.Begin) pos = o; else if (w == SeekOrigin.Current) pos += o; else throw new NotSupportedException(); return pos; }
    protected override void Dispose(bool d) { if (d) { disk.Dispose(); foreach (FileStream f in pic) if (f != null) f.Dispose(); } base.Dispose(d); }
    public override void Flush() { }
    public override bool CanRead { get { return true; } }
    public override bool CanSeek { get { return true; } }
    public override bool CanWrite { get { return false; } }
    public override long Length { get { throw new NotSupportedException(); } }
    public override long Position { get { return pos; } set { pos = value; } }
    public override void SetLength(long v) { throw new NotSupportedException(); }
    public override void Write(byte[] b, int o, int c) { throw new NotSupportedException(); }
}

public class DRImgJob
{
    public long Done;
    public long Total;
    public string Status = "";
    public string Error;
    public bool Ok;
    public string Hash;
    public byte[] Key;
    public bool UsedDirectIO;
    public volatile bool Cancel;
    public volatile bool Finished;

    const string Magic = "DRIMG002";
    const string Magic3 = "DRIMG003";
    const string Magic4 = "DRIMG004";
    const int Chunk = 4 * 1024 * 1024;
    const int Batch = 32;

    delegate void Work();

    // The frozen picture of the drive (see DRFreeze). While it is set, everything inside a frozen partition is read
    // from the picture, so files that Windows changes during the copy cannot end up half old, half new in it.
    public DRFreeze Frozen;
    public void Unfreeze() { DRFreeze z = Frozen; Frozen = null; if (z != null) z.Release(); }

    void Go(Work w, string partialFile)
    {
        Thread t = new Thread(delegate() {
            try { w(); Ok = true; }
            catch (Exception ex) { Error = Cancel ? "Cancelled." : ex.Message; }
            if (!Ok && partialFile != null) { try { File.Delete(partialFile); } catch { } }
            Unfreeze();
            Finished = true;
        });
        t.IsBackground = true;
        t.Start();
    }

    public static long ReadHeader(string file)
    {
        using (FileStream f = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (BinaryReader br = new BinaryReader(f))
        {
            string m = Encoding.ASCII.GetString(br.ReadBytes(8));
            if (m != Magic && m != Magic3 && m != Magic4) throw new InvalidDataException("This is not a DRDirect image file.");
            bool v3 = (m == Magic3 || m == Magic4); bool lz = (m == Magic4);
            return br.ReadInt64();
        }
    }

    public static string ReadLabel(string file)
    {
        using (FileStream f = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (BinaryReader br = new BinaryReader(f))
        {
            br.ReadBytes(8); br.ReadInt64(); br.ReadInt32(); br.ReadInt32();
            return br.ReadString();
        }
    }

    public void StartImage(string disk, string outFile, long size, string label)
    {
        Total = size; Status = "Imaging";
        Go(delegate() { DoImage(disk, outFile, size, label); }, outFile);
    }

    // Fast image: only the used parts of the drive (sel marks the 4 MB chunks that hold data) are read; everything
    // else is recorded as empty without being read. The checksum is over what is stored, so checking is fast too.
    public void StartSmartImage(string disk, string outFile, long size, string label, long[] data, long[] tail)
    {
        long nChunks = (size + Chunk - 1) / Chunk;
        bool[] sel = new bool[nChunks];
        for (int pass = 0; pass < 2; pass++)
        {
            long[] a = (pass == 0) ? data : tail;
            for (int i = 0; i + 1 < a.Length; i += 2)
            {
                long off = a[i], len = a[i + 1];
                if (len <= 0 || off >= size) continue;
                long end = Math.Min(off + len, size);
                for (long c = off / Chunk; c <= (end - 1) / Chunk; c++) sel[c] = true;
            }
        }
        long selBytes = 0;
        for (long c = 0; c < nChunks; c++) if (sel[c]) selBytes += Math.Min((long)Chunk, size - c * Chunk);
        Total = selBytes; Status = "Imaging";
        Go(delegate() { DoSmartImage(disk, outFile, size, label, sel); }, outFile);
    }

    class SmartItem { public long Idx; public int Len; public byte[] B; }

    static void WriteEmptyRecord(BinaryWriter bw, SHA256 outer, long idx, long size)
    {
        long pos = idx * Chunk;
        int len = (int)Math.Min((long)Chunk, size - pos);
        bw.Write(pos); bw.Write(len); bw.Write(0);
        byte[] z = new byte[32];
        outer.TransformBlock(BitConverter.GetBytes(pos), 0, 8, null, 0);
        outer.TransformBlock(BitConverter.GetBytes(len), 0, 4, null, 0);
        outer.TransformBlock(z, 0, 32, null, 0);
    }

    // Estimated bytes per second for the fast method with the given number of workers, from real used chunks of the drive.
    public static double MeasureQuick(string disk, long[] data, int workers, bool smallest = false)
    {
        long total = 0; for (int i = 1; i < data.Length; i += 2) total += data[i];
        if (total <= 0) return 500e6;
        int n = 32; byte[][] bufs = new byte[n][]; int got = 0; double readSec = 0;
        System.Diagnostics.Stopwatch sw = new System.Diagnostics.Stopwatch();
        using (FileStream src = new FileStream(disk, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096))
        {
            for (int s = 0; s < n; s++)
            {
                long target = (total / n) * s + (total / n) / 2;
                long off = 0, acc = 0;
                for (int i = 0; i + 1 < data.Length; i += 2) { if (acc + data[i + 1] > target) { off = data[i] + (target - acc); break; } acc += data[i + 1]; }
                off = (off / Chunk) * Chunk;
                byte[] b = new byte[Chunk];
                sw.Restart();
                try { src.Seek(off, SeekOrigin.Begin); ReadFull(src, b, Chunk); bufs[s] = b; got++; } catch (Exception) { }
                readSec += sw.Elapsed.TotalSeconds;
            }
        }
        if (got == 0) return 500e6;
        double readRate = (got * (double)Chunk) / Math.Max(readSec, 0.001);
        byte[] key = new byte[32];
        long done = 0;
        sw.Restart();
        ParallelOptions po = new ParallelOptions(); po.MaxDegreeOfParallelism = Math.Max(1, workers);
        Parallel.For(0, n, po, delegate(int i) {
            if (bufs[i] == null || IsZero(bufs[i], Chunk)) return;
            byte[] dst = new byte[Chunk + Chunk / 255 + 64];
            int cl;
            if (smallest) { byte[] dc = Deflate(bufs[i], Chunk, false); cl = dc.Length; Buffer.BlockCopy(dc, 0, dst, 0, Math.Min(cl, dst.Length)); }
            else cl = Lz4CompressInto(bufs[i], Chunk, dst);
            byte[] iv; byte[] ct = EncryptParts(key, dst, cl < Chunk ? cl : Chunk, out iv);
            using (SHA256CryptoServiceProvider hc = new SHA256CryptoServiceProvider()) { hc.ComputeHash(ct); }
            System.Threading.Interlocked.Add(ref done, (long)Chunk);
        });
        double compRate = done / Math.Max(sw.Elapsed.TotalSeconds, 0.001);
        if (done == 0) compRate = readRate * 4;
        return Math.Min(compRate, readRate * 2);
    }

    public int Workers = Environment.ProcessorCount;
    // MAX speed for Secure: blocks that do not shrink (photos, videos, zip files) are found from their first
    // 64 KB and stored as they are, and the search gives up sooner. Bigger file, same kind of image.
    public bool Lighter;
    public bool UsedDirectWrite;

    // Writes a file straight to the drive, past the Windows cache, in big aligned pieces. The last piece that is not a
    // whole 4 KB is added the normal way when the file is closed, so the file is byte for byte the same as before.
    // The image goes straight to the drive in 16 MB pieces. Filling a piece and writing one go on at the same time, so
    // the drive does not wait for the copying.
    class DirectOut : Stream
    {
        const int Pieces = 4;
        Microsoft.Win32.SafeHandles.SafeFileHandle h; IntPtr buf; int cap; int fill; int cur; long written; string path; bool done;
        readonly BlockingCollection<int[]> full = new BlockingCollection<int[]>(); readonly BlockingCollection<int> free = new BlockingCollection<int>();
        Thread t; volatile Exception err;
        public static DirectOut Open(string path, int cap)
        {
            Microsoft.Win32.SafeHandles.SafeFileHandle fh = CreateFileW(path, GENERIC_WRITE, 0, IntPtr.Zero, 2, NO_BUF, IntPtr.Zero);
            if (fh.IsInvalid) { fh.Dispose(); return null; }
            IntPtr b = VirtualAlloc(IntPtr.Zero, (UIntPtr)((ulong)cap * Pieces), 0x3000, 4);
            if (b == IntPtr.Zero) { fh.Dispose(); return null; }
            DirectOut d = new DirectOut(); d.h = fh; d.buf = b; d.cap = cap; d.path = path;
            for (int i = 1; i < Pieces; i++) d.free.Add(i);
            d.t = new Thread(d.Run); d.t.IsBackground = true; d.t.Start();
            return d;
        }
        IntPtr At(int piece) { return new IntPtr(buf.ToInt64() + (long)piece * cap); }
        // One thread, in order. After a problem the rest is thrown away, but the pieces still come back, so nothing hangs.
        void Run()
        {
            foreach (int[] p in full.GetConsumingEnumerable())
            {
                if (err == null)
                {
                    try
                    {
                        uint w;
                        if (!WriteFile(h, At(p[0]), (uint)p[1], out w, IntPtr.Zero) || w != (uint)p[1])
                            throw new IOException("Cannot write the image file (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                    }
                    catch (Exception ex) { err = ex; }
                }
                free.Add(p[0]);
            }
        }
        void Check() { if (err != null) throw new IOException(err.Message, err); }
        void Put(int n) { full.Add(new int[] { cur, n }); written += n; }
        public override void Write(byte[] a, int off, int n)
        {
            Check();
            while (n > 0)
            {
                int k = Math.Min(n, cap - fill);
                System.Runtime.InteropServices.Marshal.Copy(a, off, new IntPtr(At(cur).ToInt64() + fill), k);
                fill += k; off += k; n -= k;
                if (fill == cap) { Put(fill); cur = free.Take(); fill = 0; Check(); }
            }
        }
        protected override void Dispose(bool disposing)
        {
            if (done) { base.Dispose(disposing); return; }
            done = true;
            try
            {
                int aligned = fill & ~4095;
                int rest = fill - aligned;
                byte[] tail = new byte[rest];
                if (rest > 0) System.Runtime.InteropServices.Marshal.Copy(new IntPtr(At(cur).ToInt64() + aligned), tail, 0, rest);
                if (aligned > 0) Put(aligned);
                full.CompleteAdding(); t.Join();
                h.Dispose(); h = null;
                Check();   // a write that failed after the last piece was handed over must not be missed
                if (rest > 0)
                {
                    using (FileStream f = new FileStream(path, FileMode.Open, FileAccess.Write, FileShare.None, 4096))
                    { f.Seek(written, SeekOrigin.Begin); f.Write(tail, 0, rest); }
                }
            }
            finally
            {
                if (!full.IsAddingCompleted) full.CompleteAdding();
                t.Join();   // never free the memory while the drive may still be reading it
                if (h != null) h.Dispose();
                if (buf != IntPtr.Zero) { VirtualFree(buf, UIntPtr.Zero, 0x8000); buf = IntPtr.Zero; }
                base.Dispose(disposing);
            }
        }
        public override void Flush() { }
        public override bool CanRead { get { return false; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return true; } }
        public override long Length { get { return written + fill; } }
        public override long Position { get { return written + fill; } set { throw new NotSupportedException(); } }
        public override int Read(byte[] b, int o, int c) { throw new NotSupportedException(); }
        public override long Seek(long o, SeekOrigin r) { throw new NotSupportedException(); }
        public override void SetLength(long v) { throw new NotSupportedException(); }
    }
    // Reads the image file straight from the drive with several reads at once, and hands the bytes out in order.
    // One read at a time leaves a fast SSD mostly waiting. Null when the drive will not open that way (then it is read the normal way).
    class DirectIn : Stream
    {
        const int Piece = 8 << 20, Slots = 20, Readers = 6;
        readonly object gate = new object();
        readonly long[] have = new long[Slots]; readonly int[] size = new int[Slots], used = new int[Slots]; readonly bool[] busy = new bool[Slots];
        public Func<bool> Quit = delegate() { return false; };   // true: nobody will take the rest, so stop waiting
        IntPtr buf; long len, next, pos; bool stop; Exception err; long errAt = long.MaxValue;
        Thread[] ts; Microsoft.Win32.SafeHandles.SafeFileHandle[] hs;
        public static DirectIn Open(string path)
        {
            DirectIn d = new DirectIn(); d.hs = new Microsoft.Win32.SafeHandles.SafeFileHandle[Readers];
            try
            {
                d.len = new FileInfo(path).Length; if (d.len < (long)Piece * 4) return null;   // too small to matter
                for (int i = 0; i < Readers; i++) { d.hs[i] = CreateFileW(path, GENERIC_READ, 1, IntPtr.Zero, 3, NO_BUF, IntPtr.Zero); if (d.hs[i].IsInvalid) { d.Dispose(); return null; } }
                d.buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)((ulong)Piece * Slots), 0x3000, 4); if (d.buf == IntPtr.Zero) { d.Dispose(); return null; }
            }
            catch (IOException) { d.Dispose(); return null; }
            for (int i = 0; i < Slots; i++) d.have[i] = -1;
            d.ts = new Thread[Readers];
            for (int i = 0; i < Readers; i++) { Microsoft.Win32.SafeHandles.SafeFileHandle h = d.hs[i]; d.ts[i] = new Thread(delegate() { d.Run(h); }); d.ts[i].IsBackground = true; d.ts[i].Start(); }
            return d;
        }
        IntPtr At(int slot) { return new IntPtr(buf.ToInt64() + (long)slot * Piece); }
        void Run(Microsoft.Win32.SafeHandles.SafeFileHandle h)
        {
            while (true)
            {
                long c;
                lock (gate)
                {
                    // A slot is free again when every byte of the piece before it in the ring has been taken.
                    while (!stop && err == null && next * Piece < len && busy[next % Slots]) Monitor.Wait(gate);
                    if (stop || err != null || next * Piece >= len) return;
                    c = next++; busy[c % Slots] = true;
                }
                int slot = (int)(c % Slots), want = (int)Math.Min(Piece, len - c * Piece); Exception bad = null;
                for (int again = 0; again < 2; again++)
                {
                    uint got = 0; long np; bad = null;
                    if (!SetFilePointerEx(h, c * Piece, out np, 0) || !ReadFile(h, At(slot), (uint)Piece, out got, IntPtr.Zero)) bad = new IOException("Cannot read the image file (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                    else if (got < (uint)want) bad = new EndOfStreamException("The image file is cut short.");
                    if (bad == null) break;
                }
                lock (gate) { if (bad != null) { if (c < errAt) { err = bad; errAt = c; } } else { have[slot] = c; size[slot] = want; } Monitor.PulseAll(gate); }
            }
        }
        // Copies bytes out of one place in the file. Many threads may do this at once; every byte is taken exactly once.
        int Part(long from, byte[] a, int off, int n)
        {
            long c = from / Piece; int slot = (int)(c % Slots), at = (int)(from % Piece);
            lock (gate)
            {
                while (have[slot] != c)
                {
                    if (err != null && !(c < errAt && c < next)) throw new IOException(err.Message, err);
                    if (stop || Quit()) throw new OperationCanceledException();
                    Monitor.Wait(gate, 200);
                }
            }
            int k = Math.Min(n, size[slot] - at);
            System.Runtime.InteropServices.Marshal.Copy(new IntPtr(At(slot).ToInt64() + at), a, off, k);
            lock (gate) { used[slot] += k; if (used[slot] == size[slot]) { used[slot] = 0; have[slot] = -1; busy[slot] = false; Monitor.PulseAll(gate); } }
            return k;
        }
        public override int Read(byte[] a, int off, int n) { if (n <= 0 || pos >= len) return 0; int k = Part(pos, a, off, (int)Math.Min(n, len - pos)); pos += k; return k; }
        // The reader steps over a block, and the thread that unpacks it takes the bytes itself.
        public long Leave(int n) { if (pos + n > len) throw new InvalidDataException("The image file is cut short."); long at = pos; pos += n; return at; }
        public void Take(long from, byte[] a, int n) { int got = 0; while (got < n) got += Part(from + got, a, got, n - got); }
        protected override void Dispose(bool disposing)
        {
            lock (gate) { stop = true; Monitor.PulseAll(gate); }
            if (ts != null) foreach (Thread t in ts) if (t != null) t.Join();   // never free the memory while the drive may still fill it
            if (hs != null) foreach (Microsoft.Win32.SafeHandles.SafeFileHandle h in hs) if (h != null) h.Dispose();
            if (buf != IntPtr.Zero) { VirtualFree(buf, UIntPtr.Zero, 0x8000); buf = IntPtr.Zero; }
            base.Dispose(disposing);
        }
        public override void Flush() { }
        public override bool CanRead { get { return true; } }
        public override bool CanSeek { get { return false; } }
        public override bool CanWrite { get { return false; } }
        public override long Length { get { return len; } }
        public override long Position { get { return pos; } set { throw new NotSupportedException(); } }
        public override void Write(byte[] b, int o, int c) { throw new NotSupportedException(); }
        public override long Seek(long o, SeekOrigin r) { throw new NotSupportedException(); }
        public override void SetLength(long v) { throw new NotSupportedException(); }
    }
    public double SecWait, SecComp, SecRead, SecBlocked, SecWrite;
    // Processor time split up (added over all threads, so bigger than the clock time): compress, lock, checksum.
    long tkPack, tkLock, tkSum;
    public double SecPack { get { return tkPack / (double)System.Diagnostics.Stopwatch.Frequency; } }
    public double SecLock { get { return tkLock / (double)System.Diagnostics.Stopwatch.Frequency; } }
    public double SecSum { get { return tkSum / (double)System.Diagnostics.Stopwatch.Frequency; } }

    void DoSmartImage(string disk, string outFile, long size, string label, bool[] sel)
    {
        long nChunks = sel.LongLength;
        SHA256 outer = SHA256.Create();
        if (Key == null) throw new InvalidOperationException("No PC lock key.");
        int work = Math.Max(1, Workers);
        System.Runtime.GCLatencyMode oldMode = System.Runtime.GCSettings.LatencyMode;
        try { System.Runtime.GCSettings.LatencyMode = System.Runtime.GCLatencyMode.SustainedLowLatency; } catch (Exception) { }
        try
        {
        // MAX writes the image straight to the drive in 16 MB pieces (no Windows cache); if the drive will not
        // open that way, or for the other speeds, it is written the normal way.
        Stream oDirect = Lighter ? DirectOut.Open(outFile, 16 << 20) : null;
        if (oDirect != null) UsedDirectWrite = true;
        using (Stream o = oDirect ?? new FileStream(outFile, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
        using (BinaryWriter bw = new BinaryWriter(o))
        {
            bw.Write(Encoding.ASCII.GetBytes(Quick ? Magic4 : Magic3));
            bw.Write(size);
            bw.Write(512);
            bw.Write(Chunk);
            bw.Write(label == null ? "" : label);
            bw.Write(KeyCheck(Key));
            if (Quick) bw.Write(1);
            bw.Flush();
            BlockingCollection<SmartItem[]> q = new BlockingCollection<SmartItem[]>(4);
            BlockingCollection<List<ArraySegment<byte>>> wq = new BlockingCollection<List<ArraySegment<byte>>>(6);
            Exception readErr = null; Exception writeErr = null;
            Thread wt = new Thread(delegate() {
                System.Diagnostics.Stopwatch w = new System.Diagnostics.Stopwatch();
                foreach (List<ArraySegment<byte>> segs in wq.GetConsumingEnumerable())
                {
                    if (writeErr == null)
                    {
                        try { w.Restart(); foreach (ArraySegment<byte> r in segs) o.Write(r.Array, r.Offset, r.Count); SecWrite += w.Elapsed.TotalSeconds; } catch (Exception ex) { writeErr = ex; }
                    }
                    foreach (ArraySegment<byte> r in segs) if (r.Array.Length == Chunk + 64) encPool.Add(r.Array);
                }
            });
            wt.IsBackground = true; wt.Start();
            Thread rd = new Thread(delegate() {
                ThreadLocal<Stream> tls = null;
                try
                {
                    List<long> idxs = new List<long>();
                    for (long c = 0; c < nChunks; c++) if (sel[c]) idxs.Add(c);
                    tls = new ThreadLocal<Stream>(delegate() { return new DRFreezeReader(disk, Frozen); }, true);
                    ParallelOptions po = new ParallelOptions(); po.MaxDegreeOfParallelism = Math.Max(2, Math.Min(8, work));
                    System.Diagnostics.Stopwatch rs = new System.Diagnostics.Stopwatch();
                    for (int bi = 0; bi < idxs.Count; bi += Batch)
                    {
                        if (Cancel) break;
                        int cnt = Math.Min(Batch, idxs.Count - bi);
                        SmartItem[] items = new SmartItem[cnt];
                        int first = bi;
                        rs.Restart();
                        Parallel.For(0, cnt, po, delegate(int k) {
                            long c = idxs[first + k];
                            long off = c * Chunk;
                            int want = (int)Math.Min((long)Chunk, size - off);
                            Stream fs = tls.Value;
                            fs.Seek(off, SeekOrigin.Begin);
                            SmartItem it = new SmartItem(); it.Idx = c; it.Len = want; it.B = GetBuf();
                            ReadFull(fs, it.B, want);
                            items[k] = it;
                        });
                        SecRead += rs.Elapsed.TotalSeconds;
                        q.Add(items);
                    }
                }
                catch (Exception ex) { readErr = ex; }
                finally
                {
                    if (tls != null) { try { foreach (Stream f in tls.Values) f.Dispose(); tls.Dispose(); } catch (Exception) { } }
                    q.CompleteAdding();
                }
            });
            rd.IsBackground = true; rd.Start();
            try
            {
                long nextChunk = 0; long done = 0; byte[] key = Key;
                ParallelOptions pc = new ParallelOptions(); pc.MaxDegreeOfParallelism = work;
                System.Diagnostics.Stopwatch sw = new System.Diagnostics.Stopwatch();
                IEnumerator<SmartItem[]> en = q.GetConsumingEnumerable().GetEnumerator();
                while (true)
                {
                    sw.Restart();
                    bool has = en.MoveNext();
                    SecWait += sw.Elapsed.TotalSeconds;
                    if (!has) break;
                    SmartItem[] batch = en.Current;
                    if (Cancel) throw new OperationCanceledException();
                    if (writeErr != null) throw writeErr;
                    int n = batch.Length;
                    byte[][] ivs = new byte[n][]; byte[][] cts = new byte[n][]; int[] ctl = new int[n]; int[] clen = new int[n]; bool[] zero = new bool[n]; byte[][] ch = new byte[n][];
                    sw.Restart();
                    Parallel.For(0, n, pc, delegate(int i) {
                        SmartItem it = batch[i];
                        if (IsZero(it.B, it.Len)) { zero[i] = true; return; }
                        long t0 = System.Diagnostics.Stopwatch.GetTimestamp();
                        byte[] plain; int plainLen; bool packed;
                        if (Quick)
                        {
                            byte[] dst = lzDst; if (dst == null) { dst = new byte[Chunk + Chunk / 255 + 64]; lzDst = dst; }
                            bool skip = false;
                            if (Lighter && it.Len > 65536) { int probe = Lz4CompressInto(it.B, 65536, dst, 4); skip = probe > 65536 - 2048; }
                            if (skip) { packed = false; plain = it.B; plainLen = it.Len; }
                            else
                            {
                                int cl = Lz4CompressInto(it.B, it.Len, dst, Lighter ? 4 : 6);
                                packed = cl < it.Len; plain = packed ? dst : it.B; plainLen = packed ? cl : it.Len;
                            }
                        }
                        else
                        {
                            byte[] c = Deflate(it.B, it.Len, Fast);
                            packed = c.Length < it.Len; plain = packed ? c : it.B; plainLen = packed ? c.Length : it.Len;
                        }
                        clen[i] = plainLen;
                        long t1 = System.Diagnostics.Stopwatch.GetTimestamp();
                        byte[] iv; byte[] ct = GetEncBuf(); int ctLen = EncryptInto(key, plain, plainLen, ct, out iv);
                        ivs[i] = iv; cts[i] = ct; ctl[i] = ctLen;
                        long t2 = System.Diagnostics.Stopwatch.GetTimestamp();
                        SHA256CryptoServiceProvider hc = encSha; if (hc == null) { hc = new SHA256CryptoServiceProvider(); encSha = hc; }
                        if (Quick)
                        {
                            // fast images hash the stored (encrypted) bytes; older ones hash the raw chunk, as before
                            hc.Initialize(); hc.TransformBlock(iv, 0, iv.Length, null, 0); hc.TransformFinalBlock(ct, 0, ctLen); ch[i] = (byte[])hc.Hash.Clone();
                        }
                        else { hc.Initialize(); ch[i] = hc.ComputeHash(it.B, 0, it.Len); }
                        long t3 = System.Diagnostics.Stopwatch.GetTimestamp();
                        Interlocked.Add(ref tkPack, t1 - t0); Interlocked.Add(ref tkLock, t2 - t1); Interlocked.Add(ref tkSum, t3 - t2);
                    });
                    SecComp += sw.Elapsed.TotalSeconds;
                    List<ArraySegment<byte>> segs = new List<ArraySegment<byte>>();
                    MemoryStream hs = new MemoryStream(4096);
                    BinaryWriter hw = new BinaryWriter(hs);
                    for (int i = 0; i < n; i++)
                    {
                        while (nextChunk < batch[i].Idx) { WriteEmptyRecord(hw, outer, nextChunk, size); nextChunk++; }
                        long pos = batch[i].Idx * Chunk; int len = batch[i].Len;
                        if (zero[i]) { WriteEmptyRecord(hw, outer, batch[i].Idx, size); }
                        else
                        {
                            hw.Write(pos); hw.Write(len);
                            hw.Write(clen[i]); hw.Write(ivs[i].Length + ctl[i]);
                            hw.Flush(); segs.Add(new ArraySegment<byte>(hs.ToArray())); hs.SetLength(0);
                            segs.Add(new ArraySegment<byte>(ivs[i])); segs.Add(new ArraySegment<byte>(cts[i], 0, ctl[i]));
                            outer.TransformBlock(BitConverter.GetBytes(pos), 0, 8, null, 0);
                            outer.TransformBlock(BitConverter.GetBytes(len), 0, 4, null, 0);
                            outer.TransformBlock(ch[i], 0, 32, null, 0);
                        }
                        nextChunk = batch[i].Idx + 1;
                        done += len;
                        bufPool.Add(batch[i].B); batch[i].B = null;
                    }
                    hw.Flush(); if (hs.Length > 0) { segs.Add(new ArraySegment<byte>(hs.ToArray())); }
                    sw.Restart();
                    wq.Add(segs);
                    SecBlocked += sw.Elapsed.TotalSeconds;
                    Done = done;
                }
                if (readErr != null) throw readErr;
                if (Cancel) throw new OperationCanceledException();
                MemoryStream tail = new MemoryStream();
                BinaryWriter tw = new BinaryWriter(tail);
                while (nextChunk < nChunks) { WriteEmptyRecord(tw, outer, nextChunk, size); nextChunk++; }
                outer.TransformFinalBlock(new byte[0], 0, 0);
                tw.Write(-1L);
                tw.Write(outer.Hash);
                tw.Flush();
                List<ArraySegment<byte>> last = new List<ArraySegment<byte>>(); last.Add(new ArraySegment<byte>(tail.ToArray()));
                wq.Add(last);
                Hash = Hex(outer.Hash);
            }
            finally
            {
                wq.CompleteAdding();
                wt.Join();
            }
            if (writeErr != null) throw writeErr;
            o.Flush();
        }
        }
        finally { try { System.Runtime.GCSettings.LatencyMode = oldMode; } catch (Exception) { } }
    }
    // The first block of a backup file, unlocked (it holds the drive's partition table).
    public byte[] ReadFirstBlock(string file)
    {
        using (FileStream f = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read))
        using (BinaryReader br = new BinaryReader(f))
        {
            string m = Encoding.ASCII.GetString(br.ReadBytes(8));
            if (m != Magic3 && m != Magic4) throw new InvalidDataException("This backup was made by an older version and cannot be put on a smaller drive.");
            bool lz = (m == Magic4);
            br.ReadInt64(); br.ReadInt32(); int chunk = br.ReadInt32(); br.ReadString();
            byte[] kc = br.ReadBytes(32);
            if (lz) br.ReadInt32();
            byte[] mine = Key == null ? null : KeyCheck(Key);
            for (int q = 0; q < 32; q++) if (mine == null || kc.Length != 32 || mine[q] != kc[q]) throw new InvalidDataException("This image is locked to the PC that made it. It can only be opened on that PC.");
            long off = br.ReadInt64(); int raw = br.ReadInt32(); int comp = br.ReadInt32();
            if (off != 0 || raw <= 0 || raw > chunk || comp < 0 || comp > raw) throw new InvalidDataException("The image file is damaged (bad block at 0).");
            byte[] outb = new byte[raw];
            if (comp == 0) return outb;
            int encLen = br.ReadInt32();
            if (encLen <= 0 || encLen > raw + 64) throw new InvalidDataException("The image file is damaged (bad block at 0).");
            byte[] enc = br.ReadBytes(encLen);
            byte[] plain = new byte[chunk + 64];
            using (Aes aes = Aes.Create())
            {
                aes.KeySize = 256; aes.Mode = CipherMode.CBC; aes.Padding = PaddingMode.None; aes.Key = Key;
                int cl = DecryptInto(aes, enc, encLen, plain);
                if (cl != comp) throw new InvalidDataException("The image file is damaged (bad block at 0).");
                if (comp == raw) Buffer.BlockCopy(plain, 0, outb, 0, raw); else if (lz) Lz4Decode(plain, comp, outb, raw); else Inflate(plain, comp, outb, raw);
            }
            return outb;
        }
    }

    // Restore onto a smaller drive: map holds [start, end, move] for each partition; only bytes inside them are
    // written, each moved by its amount. The new partition table (from the first block) is written last.
    public long[] RestoreMap;
    public void StartRestoreMapped(string file, string disk, long[] map, byte[] gptHead, byte[] gptTail, long tailOff)
    {
        RestoreMap = map;
        Total = ReadHeader(file); Status = "Restoring";
        Go(delegate() {
            ReplayParallel(file, disk);
            using (FileStream dst = new FileStream(disk, FileMode.Open, FileAccess.Write, FileShare.ReadWrite, 4096))
            {
                dst.Seek(tailOff, SeekOrigin.Begin); dst.Write(gptTail, 0, gptTail.Length);
                dst.Seek(0, SeekOrigin.Begin); dst.Write(gptHead, 0, gptHead.Length);
                dst.Flush();
            }
        }, null);
    }

    public void StartVerify(string file)
    {
        Total = ReadHeader(file); Status = "Checking";
        Go(delegate() { ReplayParallel(file, null); }, null);
    }

    public void StartRestore(string file, string disk)
    {
        Total = ReadHeader(file); Status = "Restoring";
        Go(delegate() { ReplayParallel(file, disk); }, null);
    }

    // Quick speed test (about 128 MB read, plus compressing it when compress is true), in bytes per second.
    public static double MeasureSpeed(string disk, long diskSize, bool compress)
    {
        int n = 32;
        byte[][] bufs = new byte[n][];
        long off = diskSize > (1L << 30) ? ((diskSize / 2) & ~4095L) : 0;
        int got = 0;
        System.Diagnostics.Stopwatch sw = System.Diagnostics.Stopwatch.StartNew();
        using (FileStream src = new FileStream(disk, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096))
        {
            src.Seek(off, SeekOrigin.Begin);
            for (int i = 0; i < n; i++)
            {
                bufs[i] = new byte[Chunk];
                try { ReadFull(src, bufs[i], Chunk); got++; } catch (Exception) { break; }
            }
        }
        double readSec = sw.Elapsed.TotalSeconds;
        if (got == 0) return 500e6;
        double rate = ((double)got * Chunk) / Math.Max(readSec, 0.001);
        if (compress)
        {
            long nz = 0;
            int g = got;
            sw.Restart();
            Parallel.For(0, g, delegate(int i) {
                if (!IsZero(bufs[i], Chunk)) { Deflate(bufs[i], Chunk, false); System.Threading.Interlocked.Add(ref nz, (long)Chunk); }
            });
            double cs = sw.Elapsed.TotalSeconds;
            if (nz > 0) rate = Math.Min(rate, nz / Math.Max(cs, 0.001));
        }
        return rate;
    }

    class Item { public byte[] B; public int N; public long Off; }

    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool DeviceIoControl(Microsoft.Win32.SafeHandles.SafeFileHandle h, uint code, ref long inBuf, int inSize, byte[] outBuf, int outSize, out int ret, IntPtr ov);

    // Files whose contents Windows rebuilds by itself, so an image leaves them out (about 14 GB on a typical PC).
    public static string[] SkipNames = new string[] { "hiberfil.sys", "pagefile.sys", "swapfile.sys" };

    // The clusters of one file as [first cluster, count] pairs; empty when the file does not exist or cannot be queried.
    static List<long[]> FileClusters(string path)
    {
        List<long[]> res = new List<long[]>();
        Microsoft.Win32.SafeHandles.SafeFileHandle h = CreateFileW(path, 0, 7, IntPtr.Zero, 3, 0x02000000, IntPtr.Zero);
        if (h.IsInvalid) return res;
        using (h)
        {
            byte[] buf = new byte[64 * 1024];
            long start = 0;
            while (true)
            {
                int ret;
                bool ok = DeviceIoControl(h, 0x90073, ref start, 8, buf, buf.Length, out ret, IntPtr.Zero);
                int err = ok ? 0 : System.Runtime.InteropServices.Marshal.GetLastWin32Error();
                if (!ok && err != 234) break;
                int n = BitConverter.ToInt32(buf, 0);
                long prev = BitConverter.ToInt64(buf, 8);
                for (int i = 0; i < n; i++)
                {
                    long next = BitConverter.ToInt64(buf, 16 + i * 16);
                    long lcn = BitConverter.ToInt64(buf, 24 + i * 16);
                    if (lcn != -1) res.Add(new long[] { lcn, next - prev });
                    prev = next;
                }
                if (ok) break;
                start = prev;
            }
        }
        return res;
    }

    // Takes the excluded byte ranges [start, end) out of flat [offset, length, ...] used runs.
    static long[] SubtractRuns(List<long> runs, List<long[]> ex)
    {
        ex.Sort(delegate(long[] x, long[] y) { return x[0].CompareTo(y[0]); });
        List<long> o = new List<long>();
        for (int i = 0; i + 1 < runs.Count; i += 2)
        {
            long s = runs[i], e = s + runs[i + 1];
            foreach (long[] x in ex)
            {
                if (x[1] <= s || x[0] >= e) continue;
                if (x[0] > s) { o.Add(s); o.Add(x[0] - s); }
                if (x[1] > s) s = x[1];
                if (s >= e) break;
            }
            if (s < e) { o.Add(s); o.Add(e - s); }
        }
        return o.ToArray();
    }

    // After a copy or restore: blanks the first 4 KB of the hibernation file so Windows never tries to resume from a file whose contents were left out.
    // volDev is a volume path such as \\.\E: or \\?\Volume{...}. Returns true when the header was zeroed or there is no such file.
    public static bool ZeroFileHead(string volDev, string name)
    {
        volDev = volDev.TrimEnd('\\');
        List<long[]> cl = FileClusters(volDev + "\\" + name);
        if (cl.Count == 0) return true;
        long cluster;
        using (FileStream f = new FileStream(volDev, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096))
        {
            byte[] boot = new byte[512];
            ReadFull(f, boot, 512);
            int bps = BitConverter.ToUInt16(boot, 11);
            int spcB = boot[13];
            cluster = bps * (spcB <= 128 ? (long)spcB : (1L << (256 - spcB)));
        }
        Microsoft.Win32.SafeHandles.SafeFileHandle h = CreateFileW(volDev, GENERIC_READ | GENERIC_WRITE, 3, IntPtr.Zero, 3, 0, IntPtr.Zero);
        if (h.IsInvalid) return false;
        using (h)
        {
            long dummy = 0; int ret;
            DeviceIoControl(h, 0x90018, ref dummy, 0, null, 0, out ret, IntPtr.Zero);   // lock the volume
            IntPtr mem = System.Runtime.InteropServices.Marshal.AllocHGlobal(4096);
            try
            {
                byte[] z = new byte[4096];
                System.Runtime.InteropServices.Marshal.Copy(z, 0, mem, 4096);
                long np; uint w;
                if (!SetFilePointerEx(h, cl[0][0] * cluster, out np, 0)) return false;
                if (!WriteFile(h, mem, 4096, out w, IntPtr.Zero) || w != 4096) return false;
                FlushFileBuffers(h);
                return true;
            }
            finally { System.Runtime.InteropServices.Marshal.FreeHGlobal(mem); DeviceIoControl(h, 0x9001C, ref dummy, 0, null, 0, out ret, IntPtr.Zero); }
        }
    }

    // Used areas of an NTFS volume as flat [offset, length, offset, length, ...] pairs, in bytes from the start of the disk.
    public static long[] GetUsedExtents(string volPath, long partOffset)
    {
        using (FileStream f = DRFreezeReader.Open(volPath))
        {
            byte[] boot = new byte[512];
            ReadFull(f, boot, 512);
            if (boot[3] != 'N' || boot[4] != 'T' || boot[5] != 'F' || boot[6] != 'S') throw new InvalidDataException("Not NTFS.");
            int bps = BitConverter.ToUInt16(boot, 11);
            int spcB = boot[13];
            long spc = spcB <= 128 ? spcB : (1L << (256 - spcB));
            long cluster = bps * spc;
            if (cluster <= 0) throw new InvalidDataException("Bad cluster size.");
            long clusters = BitConverter.ToInt64(boot, 40) * bps / cluster;
            List<long> runs = new List<long>();
            long lcn = 0;
            long runStart = -1;
            byte[] buf = new byte[16 + 4 * 1024 * 1024];
            while (lcn < clusters)
            {
                long start = lcn;
                int ret;
                bool ok = DeviceIoControl(f.SafeFileHandle, 0x9006F, ref start, 8, buf, buf.Length, out ret, IntPtr.Zero);
                int err = ok ? 0 : System.Runtime.InteropServices.Marshal.GetLastWin32Error();
                if (!ok && err != 234) throw new IOException("Cannot read the used-space map (error " + err + ").");
                long gotStart = BitConverter.ToInt64(buf, 0);
                long bits = (long)(ret - 16) * 8;
                long remaining = BitConverter.ToInt64(buf, 8);
                if (bits > remaining) bits = remaining;
                if (bits <= 0) break;
                long i = 0;
                while (i < bits)
                {
                    long c = gotStart + i;
                    if (c >= clusters) { i = bits; break; }
                    if ((i & 7) == 0 && i + 8 <= bits)
                    {
                        byte bt = buf[16 + (i >> 3)];
                        if (bt == 0xFF && runStart >= 0) { i += 8; continue; }
                        if (bt == 0x00 && runStart < 0) { i += 8; continue; }
                    }
                    bool used = (buf[16 + (i >> 3)] & (1 << (int)(i & 7))) != 0;
                    if (used) { if (runStart < 0) runStart = c; }
                    else if (runStart >= 0) { runs.Add(partOffset + runStart * cluster); runs.Add((c - runStart) * cluster); runStart = -1; }
                    i++;
                }
                lcn = gotStart + bits;
            }
            if (runStart >= 0) { runs.Add(partOffset + runStart * cluster); runs.Add((Math.Min(lcn, clusters) - runStart) * cluster); }
            // leave out the hibernation, page and swap files (Windows makes them again); if they cannot be found, nothing is left out
            List<long[]> ex = new List<long[]>();
            foreach (string nm in SkipNames)
                foreach (long[] c in FileClusters(volPath.TrimEnd('\\') + "\\" + nm))
                    ex.Add(new long[] { partOffset + c[0] * cluster, partOffset + (c[0] + c[1]) * cluster });
            if (ex.Count > 0) return SubtractRuns(runs, ex);
            return runs.ToArray();
        }
    }

    static List<long[]> Normalize(long[] flat, long diskSize)
    {
        List<long[]> v = new List<long[]>();
        for (int i = 0; i + 1 < flat.Length; i += 2)
        {
            long st = flat[i] & ~4095L;
            long en = (flat[i] + flat[i + 1] + 4095) & ~4095L;
            if (en > diskSize) en = diskSize;
            if (en > st) v.Add(new long[] { st, en });
        }
        v.Sort(delegate(long[] x, long[] y) { return x[0].CompareTo(y[0]); });
        List<long[]> m = new List<long[]>();
        foreach (long[] e in v)
        {
            if (m.Count > 0 && e[0] <= m[m.Count - 1][1] + (1 << 20)) { if (e[1] > m[m.Count - 1][1]) m[m.Count - 1][1] = e[1]; }
            else m.Add(new long[] { e[0], e[1] });
        }
        return m;
    }

    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true, CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern Microsoft.Win32.SafeHandles.SafeFileHandle CreateFileW(string name, uint access, uint share, IntPtr sec, uint disp, uint flags, IntPtr tmpl);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool SetFilePointerEx(Microsoft.Win32.SafeHandles.SafeFileHandle h, long dist, out long newPos, uint method);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool ReadFile(Microsoft.Win32.SafeHandles.SafeFileHandle h, IntPtr buf, uint n, out uint read, IntPtr ov);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool WriteFile(Microsoft.Win32.SafeHandles.SafeFileHandle h, IntPtr buf, uint n, out uint written, IntPtr ov);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualAlloc(IntPtr addr, UIntPtr size, uint type, uint prot);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool VirtualFree(IntPtr addr, UIntPtr size, uint type);
    [System.Runtime.InteropServices.DllImport("kernel32.dll", SetLastError = true)]
    static extern bool FlushFileBuffers(Microsoft.Win32.SafeHandles.SafeFileHandle h);

    const uint GENERIC_READ = 0x80000000, GENERIC_WRITE = 0x40000000, NO_BUF = 0x20000000, SEQ = 0x08000000;

    // Direct, unbuffered copy with several workers at once, each on its own handles (like Miray-style tools).
    // Returns false if the fast path cannot be used (nothing was written); throws if it fails part way.
    bool FastCopy(string src, string dst, List<long[]> data, List<long[]> tail)
    {
        Microsoft.Win32.SafeHandles.SafeFileHandle t1 = CreateFileW(src, GENERIC_READ, 3, IntPtr.Zero, 3, NO_BUF | SEQ, IntPtr.Zero);
        Microsoft.Win32.SafeHandles.SafeFileHandle t2 = CreateFileW(dst, GENERIC_WRITE, 3, IntPtr.Zero, 3, NO_BUF, IntPtr.Zero);
        bool ok = !t1.IsInvalid && !t2.IsInvalid;
        t1.Dispose(); t2.Dispose();
        if (!ok) return false;
        const long PIECE = 16L * 1024 * 1024;
        RunPhase(src, dst, data, PIECE, Math.Max(4, Math.Min(12, Environment.ProcessorCount)));
        RunPhase(src, dst, tail, PIECE, 1);
        UsedDirectIO = true;
        return true;
    }

    void RunPhase(string src, string dst, List<long[]> extents, long piece, int workers)
    {
        List<long[]> tasks = new List<long[]>();
        foreach (long[] e in extents)
            for (long o = e[0]; o < e[1]; o += piece) tasks.Add(new long[] { o, Math.Min(piece, e[1] - o), o });
        RunTasks(src, dst, tasks, piece, workers);
    }

    // Each task is [source offset, length, target offset].
    void RunTasks(string src, string dst, List<long[]> tasks, long piece, int workers)
    {
        if (tasks.Count == 0) return;
        int[] next = new int[] { -1 };
        Exception[] fail = new Exception[1];
        Thread[] ts = new Thread[workers];
        for (int w = 0; w < workers; w++)
        {
            ts[w] = new Thread(delegate() {
                Microsoft.Win32.SafeHandles.SafeFileHandle hs = null, hd = null;
                DRFreeze fz = Frozen;
                Microsoft.Win32.SafeHandles.SafeFileHandle[] hz = new Microsoft.Win32.SafeHandles.SafeFileHandle[fz == null ? 0 : fz.Device.Length];
                IntPtr buf = IntPtr.Zero;
                try
                {
                    hs = CreateFileW(src, GENERIC_READ, 3, IntPtr.Zero, 3, NO_BUF | SEQ, IntPtr.Zero);
                    hd = CreateFileW(dst, GENERIC_WRITE, 3, IntPtr.Zero, 3, NO_BUF, IntPtr.Zero);
                    if (hs.IsInvalid || hd.IsInvalid) throw new IOException("Could not open the drive for direct copying.");
                    for (int z = 0; z < hz.Length; z++)
                    {
                        hz[z] = CreateFileW(fz.Device[z], GENERIC_READ, 3, IntPtr.Zero, 3, NO_BUF | SEQ, IntPtr.Zero);
                        if (hz[z].IsInvalid) throw new IOException("Could not open the frozen picture of the drive.");
                        DRFreezeReader.ToTheEnd(hz[z]);
                    }
                    buf = VirtualAlloc(IntPtr.Zero, (UIntPtr)(ulong)piece, 0x3000, 4);
                    if (buf == IntPtr.Zero) throw new OutOfMemoryException("No memory for the copy buffer.");
                    while (true)
                    {
                        if (Cancel || fail[0] != null) break;
                        int i = System.Threading.Interlocked.Increment(ref next[0]);
                        if (i >= tasks.Count) break;
                        long off = tasks[i][0];
                        long len = tasks[i][1];
                        long np;
                        long got = 0;
                        while (got < len)
                        {
                            uint r;
                            long here = off + got, run = len - got, at = here;
                            Microsoft.Win32.SafeHandles.SafeFileHandle hr = hs;
                            if (fz != null) { int z = fz.Locate(here, ref run); if (z >= 0) { hr = hz[z]; at = here - fz.From[z]; } }
                            if (!SetFilePointerEx(hr, at, out np, 0)) throw new IOException("Cannot move on the source drive (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                            if (!ReadFile(hr, (IntPtr)(buf.ToInt64() + got), (uint)run, out r, IntPtr.Zero))
                                throw new IOException("Cannot read the source drive at " + (off + got) + " (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                            if (r == 0) throw new EndOfStreamException("The source drive ended earlier than expected.");
                            got += r;
                        }
                        long dOff = tasks[i][2];
                        if (!SetFilePointerEx(hd, dOff, out np, 0)) throw new IOException("Cannot move on the target drive (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                        long put = 0;
                        while (put < len)
                        {
                            uint wr;
                            if (!WriteFile(hd, (IntPtr)(buf.ToInt64() + put), (uint)(len - put), out wr, IntPtr.Zero))
                                throw new IOException("Cannot write the target drive at " + (dOff + put) + " (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                            if (wr == 0) throw new IOException("The target drive stopped accepting data.");
                            put += wr;
                        }
                        System.Threading.Interlocked.Add(ref Done, len);
                    }
                    if (hd != null && !hd.IsInvalid) FlushFileBuffers(hd);
                }
                catch (Exception ex) { fail[0] = ex; }
                finally
                {
                    if (buf != IntPtr.Zero) VirtualFree(buf, UIntPtr.Zero, 0x8000);
                    if (hs != null) hs.Dispose();
                    if (hd != null) hd.Dispose();
                    foreach (Microsoft.Win32.SafeHandles.SafeFileHandle z in hz) if (z != null) z.Dispose();
                }
            });
            ts[w].IsBackground = true;
            ts[w].Start();
        }
        foreach (Thread t in ts) t.Join();
        if (fail[0] != null) throw new IOException(fail[0].Message);
        if (Cancel) throw new OperationCanceledException();
    }

    // Fit to a smaller drive. trip holds [source offset, target offset, length] for every used area, so the data can go to a
    // new place on the target (a partition that moved). Nothing blank is copied. The new partition table is written last:
    // gptHead at the start of the target and gptTail at tailOff, so a stopped copy never looks like a finished drive.
    public void StartMappedClone(string srcDisk, string dstDisk, long[] trip, byte[] gptHead, byte[] gptTail, long tailOff)
    {
        List<long[]> v = new List<long[]>();
        for (int i = 0; i + 2 < trip.Length; i += 3)
        {
            long s = trip[i] & ~4095L;
            long d = trip[i + 1] - (trip[i] - s);
            long e = (trip[i] + trip[i + 2] + 4095) & ~4095L;
            if (e > s) v.Add(new long[] { s, e, d - s });
        }
        v.Sort(delegate(long[] x, long[] y) { return x[0].CompareTo(y[0]); });
        // join areas that are close together and move by the same amount (fewer, bigger reads)
        List<long[]> m = new List<long[]>();
        foreach (long[] e in v)
        {
            if (m.Count > 0 && m[m.Count - 1][2] == e[2] && e[0] <= m[m.Count - 1][1] + (1 << 20)) { if (e[1] > m[m.Count - 1][1]) m[m.Count - 1][1] = e[1]; }
            else m.Add(new long[] { e[0], e[1], e[2] });
        }
        const long PIECE = 16L * 1024 * 1024;
        List<long[]> tasks = new List<long[]>();
        long total = 0;
        foreach (long[] e in m)
        {
            if (((e[0] + e[2]) & 4095L) != 0) throw new InvalidDataException("A partition would land on an uneven place on the target, so nothing was copied.");
            for (long o = e[0]; o < e[1]; o += PIECE) { long len = Math.Min(PIECE, e[1] - o); tasks.Add(new long[] { o, len, o + e[2] }); total += len; }
        }
        Total = total + gptHead.Length + gptTail.Length; Status = "Copying";
        Go(delegate() {
            RunTasks(srcDisk, dstDisk, tasks, PIECE, Math.Max(4, Math.Min(12, Environment.ProcessorCount)));
            UsedDirectIO = true;
            using (FileStream dst = new FileStream(dstDisk, FileMode.Open, FileAccess.Write, FileShare.ReadWrite, 4096))
            {
                dst.Seek(tailOff, SeekOrigin.Begin); dst.Write(gptTail, 0, gptTail.Length);
                dst.Seek(0, SeekOrigin.Begin); dst.Write(gptHead, 0, gptHead.Length);
                dst.Flush();
            }
            Done = Total;
        }, null);
    }

    static uint[] crcTable;
    public static uint Crc32(byte[] b, int off, int len)
    {
        if (crcTable == null)
        {
            uint[] tb = new uint[256];
            for (uint n = 0; n < 256; n++) { uint c = n; for (int k = 0; k < 8; k++) c = ((c & 1) != 0) ? (0xEDB88320u ^ (c >> 1)) : (c >> 1); tb[n] = c; }
            crcTable = tb;
        }
        uint r = 0xFFFFFFFFu;
        for (int i = off; i < off + len; i++) r = crcTable[(r ^ b[i]) & 0xFF] ^ (r >> 8);
        return r ^ 0xFFFFFFFFu;
    }

    // The source drive's GPT partition table, rewritten for a target of dstSize bytes. moves holds
    // [old first sector, new first sector] pairs for partitions that move; every partition keeps its own IDs,
    // so Windows' start-up settings still find them. Returns { head, tail, tail offset as 8 bytes }.
    public static byte[][] BuildFitGpt(string srcDisk, int ss, long dstSize, long[] moves)
    {
        byte[] first = new byte[1 << 20];
        using (FileStream f = new FileStream(srcDisk, FileMode.Open, FileAccess.Read, FileShare.ReadWrite, 4096)) { ReadFull(f, first, first.Length); }
        return BuildGptFromBlock(first, ss, dstSize, moves);
    }

    // The partitions in a GPT partition table held in the first bytes of a drive (or of a backup): [first sector, last sector, ...].
    public static long[] ReadGptParts(byte[] first, int ss)
    {
        if (first.Length < 2 * ss || Encoding.ASCII.GetString(first, ss, 8) != "EFI PART") throw new InvalidDataException("No GPT partition table was found.");
        long entLba = BitConverter.ToInt64(first, ss + 72);
        int num = BitConverter.ToInt32(first, ss + 80), esz = BitConverter.ToInt32(first, ss + 84);
        if (num <= 0 || num > 1024 || esz < 128 || esz > 4096 || entLba * ss + (long)num * esz > first.Length) throw new InvalidDataException("The partition table is not normal.");
        List<long> r = new List<long>();
        for (int i = 0; i < num; i++)
        {
            int o = (int)(entLba * ss) + i * esz;
            bool used = false;
            for (int k = 0; k < 16; k++) if (first[o + k] != 0) { used = true; break; }
            if (!used) continue;
            r.Add(BitConverter.ToInt64(first, o + 32)); r.Add(BitConverter.ToInt64(first, o + 40));
        }
        return r.ToArray();
    }

    public static byte[][] BuildGptFromBlock(byte[] blk, int ss, long dstSize, long[] moves)
    {
        byte[] lba0 = new byte[ss], hdr = new byte[ss], ent;
        int num, esz;
        if (blk.Length < 2 * ss) throw new InvalidDataException("No GPT partition table was found.");
        Array.Copy(blk, 0, lba0, 0, ss);
        Array.Copy(blk, ss, hdr, 0, ss);
        if (Encoding.ASCII.GetString(hdr, 0, 8) != "EFI PART") throw new InvalidDataException("No GPT partition table was found.");
        {
            long entLba = BitConverter.ToInt64(hdr, 72);
            num = BitConverter.ToInt32(hdr, 80); esz = BitConverter.ToInt32(hdr, 84);
            if (num <= 0 || num > 1024 || esz < 128 || esz > 4096) throw new InvalidDataException("The partition table is not normal.");
            int entBytes = num * esz;
            ent = new byte[((entBytes + ss - 1) / ss) * ss];
            if (entLba * ss + ent.Length > blk.Length) throw new InvalidDataException("The partition table is not normal.");
            Array.Copy(blk, (int)(entLba * ss), ent, 0, ent.Length);
        }
        int entSecs = ent.Length / ss;
        long dstSecs = dstSize / ss;
        long firstUsable = BitConverter.ToInt64(hdr, 40);
        if (firstUsable < 2 + entSecs) throw new InvalidDataException("The source drive's partition table is not normal.");
        long lastUsable = dstSecs - 2 - entSecs;
        for (int i = 0; i < num; i++)
        {
            int o = i * esz;
            bool used = false;
            for (int k = 0; k < 16; k++) if (ent[o + k] != 0) { used = true; break; }
            if (!used) continue;
            long first = BitConverter.ToInt64(ent, o + 32), last = BitConverter.ToInt64(ent, o + 40);
            for (int k = 0; k + 1 < moves.Length; k += 2)
                if (moves[k] == first) { long nf = moves[k + 1]; last = nf + (last - first); first = nf; break; }
            if (first < firstUsable || last > lastUsable || last < first) throw new InvalidDataException("A partition does not fit on the target drive, so nothing was copied.");
            Array.Copy(BitConverter.GetBytes(first), 0, ent, o + 32, 8);
            Array.Copy(BitConverter.GetBytes(last), 0, ent, o + 40, 8);
        }
        uint entCrc = Crc32(ent, 0, num * esz);
        int hsz = BitConverter.ToInt32(hdr, 12);
        if (hsz < 92 || hsz > ss) hsz = 92;
        byte[] h1 = (byte[])hdr.Clone(), h2 = (byte[])hdr.Clone();
        long tailLba = dstSecs - 1 - entSecs;
        foreach (byte[] h in new byte[][] { h1, h2 })
        {
            bool prim = (h == h1);
            Array.Copy(BitConverter.GetBytes(prim ? 1L : dstSecs - 1), 0, h, 24, 8);
            Array.Copy(BitConverter.GetBytes(prim ? dstSecs - 1 : 1L), 0, h, 32, 8);
            Array.Copy(BitConverter.GetBytes(lastUsable), 0, h, 48, 8);
            Array.Copy(BitConverter.GetBytes(prim ? 2L : tailLba), 0, h, 72, 8);
            Array.Copy(BitConverter.GetBytes(entCrc), 0, h, 88, 4);
            Array.Clear(h, 16, 4);
            Array.Copy(BitConverter.GetBytes(Crc32(h, 0, hsz)), 0, h, 16, 4);
        }
        // protective MBR: its one partition covers the whole (new) drive
        if (lba0[510] == 0x55 && lba0[511] == 0xAA && lba0[446 + 4] == 0xEE)
            Array.Copy(BitConverter.GetBytes((uint)Math.Min(dstSecs - 1, 0xFFFFFFFFL)), 0, lba0, 446 + 12, 4);
        byte[] head = new byte[ss * (2 + entSecs)];
        Array.Copy(lba0, 0, head, 0, ss); Array.Copy(h1, 0, head, ss, ss); Array.Copy(ent, 0, head, 2 * ss, ent.Length);
        byte[] tail = new byte[ss * (entSecs + 1)];
        Array.Copy(ent, 0, tail, 0, ent.Length); Array.Copy(h2, 0, tail, ent.Length, ss);
        return new byte[][] { head, tail, BitConverter.GetBytes(tailLba * ss) };
    }

    public void StartClone(string srcDisk, string dstDisk, long size)
    {
        StartSmartClone(srcDisk, dstDisk, size, new long[] { 0, size }, new long[0]);
    }

    // Copies only the given areas (data first, then the partition layout last).
    // Reads and writes at the same time: a reader thread fills big buffers while this thread writes them out.
    public void StartSmartClone(string srcDisk, string dstDisk, long diskSize, long[] data, long[] tail)
    {
        List<long[]> ext = Normalize(data, diskSize);
        List<long[]> tl = Normalize(tail, diskSize);
        List<long[]> dataOnly = new List<long[]>(ext);
        ext.AddRange(tl);
        long total = 0;
        foreach (long[] e in ext) total += e[1] - e[0];
        Total = total; Status = "Copying";
        Go(delegate() {
            if (diskSize % 4096 == 0 && FastCopy(srcDisk, dstDisk, dataOnly, tl)) return;
            const int CC = 16 * 1024 * 1024;
            const int N = 6;
            BlockingCollection<byte[]> free = new BlockingCollection<byte[]>(N);
            BlockingCollection<Item> full = new BlockingCollection<Item>(N);
            for (int i = 0; i < N; i++) free.Add(new byte[CC]);
            Exception readErr = null;
            Thread rd = new Thread(delegate() {
                try
                {
                    using (Stream src = new DRFreezeReader(srcDisk, Frozen))
                    {
                        long at = -1;
                        foreach (long[] e in ext)
                        {
                            long pos = e[0];
                            while (pos < e[1] && !Cancel)
                            {
                                byte[] b = null;
                                while (!free.TryTake(out b, 200)) { if (Cancel) break; }
                                if (b == null) return;
                                int want = (int)Math.Min((long)CC, e[1] - pos);
                                if (at != pos) { src.Seek(pos, SeekOrigin.Begin); }
                                ReadFull(src, b, want);
                                full.Add(new Item { B = b, N = want, Off = pos });
                                pos += want;
                                at = pos;
                            }
                            if (Cancel) return;
                        }
                    }
                }
                catch (Exception ex) { readErr = ex; }
                finally { full.CompleteAdding(); }
            });
            rd.IsBackground = true;
            rd.Start();
            using (FileStream dst = new FileStream(dstDisk, FileMode.Open, FileAccess.Write, FileShare.ReadWrite, 4096))
            {
                long done = 0;
                long wat = -1;
                foreach (Item it in full.GetConsumingEnumerable())
                {
                    if (Cancel) break;
                    if (wat != it.Off) { dst.Seek(it.Off, SeekOrigin.Begin); }
                    dst.Write(it.B, 0, it.N);
                    wat = it.Off + it.N;
                    done += it.N;
                    Done = done;
                    free.Add(it.B);
                }
                if (readErr == null && !Cancel) dst.Flush();
            }
            rd.Join();
            if (readErr != null) throw new IOException(readErr.Message);
            if (Cancel) throw new OperationCanceledException();
        }, null);
    }

    static bool IsZero(byte[] b, int len)
    {
        for (int i = 0; i < len; i++) { if (b[i] != 0) return false; }
        return true;
    }

    // Smallest image by default; Fast trades size for speed.
    public bool Fast;
    public bool Quick;

    static byte[] Deflate(byte[] b, int len, bool fast)
    {
        MemoryStream ms = new MemoryStream(len);
        using (DeflateStream ds = new DeflateStream(ms, fast ? CompressionLevel.Fastest : CompressionLevel.Optimal, true)) { ds.Write(b, 0, len); }
        return ms.ToArray();
    }

    static void ReadFull(Stream s, byte[] buf, int want)
    {
        int got = 0;
        while (got < want)
        {
            int r = s.Read(buf, got, want - got);
            if (r <= 0) throw new EndOfStreamException("The drive or image ended earlier than expected.");
            got += r;
        }
    }

    [ThreadStatic] static int[] lzTable;

    static uint LzRead32(byte[] b, int i) { return (uint)(b[i] | (b[i + 1] << 8) | (b[i + 2] << 16) | (b[i + 3] << 24)); }
    static int LzHash(uint v) { return (int)((v * 2654435761u) >> 16); }

    // Fast block compressor (LZ4 style): quick to run, and still shrinks typical Windows data to about half.
    static int Lz4CompressInto(byte[] src, int n, byte[] dst) { return Lz4CompressInto(src, n, dst, 6); }

    // skipShift 6 is the normal search. 4 gives up four times sooner on data that does not repeat (MAX speed);
    // the output is still ordinary blocks that Check and Restore read the same way.
    static int Lz4CompressInto(byte[] src, int n, byte[] dst, int skipShift)
    {
        int[] table = lzTable;
        if (table == null) { table = new int[1 << 16]; lzTable = table; }
        Array.Clear(table, 0, table.Length);
        int ip = 0, anchor = 0, op = 0;
        int mfLimit = n - 12, matchLimit = n - 5;
        if (n >= 13)
        {
            int searchNb = 1 << 6;
            table[LzHash(LzRead32(src, 0))] = 1;
            ip = 1;
            while (ip < mfLimit)
            {
                int h = LzHash(LzRead32(src, ip));
                int refp1 = table[h]; table[h] = ip + 1;
                int step = searchNb >> skipShift;
                if (refp1 != 0 && ip - (refp1 - 1) <= 65535 && LzRead32(src, refp1 - 1) == LzRead32(src, ip))
                {
                    int refp = refp1 - 1;
                    while (ip > anchor && refp > 0 && src[ip - 1] == src[refp - 1]) { ip--; refp--; }
                    int litLen = ip - anchor;
                    int token = op++;
                    if (litLen >= 15) { dst[token] = 15 << 4; int rem = litLen - 15; while (rem >= 255) { dst[op++] = 255; rem -= 255; } dst[op++] = (byte)rem; }
                    else dst[token] = (byte)(litLen << 4);
                    Buffer.BlockCopy(src, anchor, dst, op, litLen); op += litLen;
                    int offset = ip - refp; dst[op++] = (byte)offset; dst[op++] = (byte)(offset >> 8);
                    int mp = ip + 4, rp = refp + 4;
                    while (mp < matchLimit && src[mp] == src[rp]) { mp++; rp++; }
                    int mlen = mp - ip - 4;
                    if (mlen >= 15) { dst[token] |= 15; int rem = mlen - 15; while (rem >= 255) { dst[op++] = 255; rem -= 255; } dst[op++] = (byte)rem; }
                    else dst[token] |= (byte)mlen;
                    ip = mp; anchor = ip; searchNb = 1 << 6;
                    if (ip - 2 >= 0 && ip - 2 < mfLimit) table[LzHash(LzRead32(src, ip - 2))] = ip - 1;
                    continue;
                }
                ip += step; searchNb++;
            }
        }
        int last = n - anchor;
        if (last >= 15) { dst[op++] = 15 << 4; int rem = last - 15; while (rem >= 255) { dst[op++] = 255; rem -= 255; } dst[op++] = (byte)rem; }
        else dst[op++] = (byte)(last << 4);
        Buffer.BlockCopy(src, anchor, dst, op, last); op += last;
        return op;
    }

    static byte[] Lz4Block(byte[] src, int n)
    {
        byte[] dst = new byte[n + n / 255 + 32];
        int len = Lz4CompressInto(src, n, dst);
        byte[] r = new byte[len]; Buffer.BlockCopy(dst, 0, r, 0, len);
        return r;
    }

    [ThreadStatic] static byte[] lzDst;
    static readonly ConcurrentBag<byte[]> bufPool = new ConcurrentBag<byte[]>();
    static byte[] GetBuf() { byte[] b; if (bufPool.TryTake(out b)) return b; return new byte[Chunk]; }

    // AES-256-CBC, returning the IV and the cipher text separately (no extra copies).
    // Image saving: locks one block into a reused buffer (no new memory per block). Same bytes as EncryptParts.
    [ThreadStatic] static Aes encAes;
    [ThreadStatic] static SHA256CryptoServiceProvider encSha;
    static readonly ConcurrentBag<byte[]> encPool = new ConcurrentBag<byte[]>();
    static byte[] GetEncBuf() { byte[] b; if (encPool.TryTake(out b)) return b; return new byte[Chunk + 64]; }
    static int EncryptInto(byte[] key, byte[] data, int len, byte[] dst, out byte[] iv)
    {
        Aes a = encAes;
        if (a == null) { a = Aes.Create(); a.KeySize = 256; a.Mode = CipherMode.CBC; a.Padding = PaddingMode.None; encAes = a; }
        a.Key = key; a.GenerateIV(); iv = a.IV;
        int full = len - (len % 16);
        int pad = 16 - (len % 16);
        byte[] last = new byte[16];
        Buffer.BlockCopy(data, full, last, 0, len - full);
        for (int i = len - full; i < 16; i++) last[i] = (byte)pad;
        using (ICryptoTransform t = a.CreateEncryptor(key, iv))
        {
            int w = 0;
            if (full > 0) w = t.TransformBlock(data, 0, full, dst, 0);
            w += t.TransformBlock(last, 0, 16, dst, full);
            return w;
        }
    }

    static byte[] EncryptParts(byte[] key, byte[] data, int len, out byte[] iv)
    {
        using (Aes a = Aes.Create())
        {
            a.KeySize = 256; a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7;
            a.Key = key; a.GenerateIV(); iv = a.IV;
            using (ICryptoTransform t = a.CreateEncryptor()) { return t.TransformFinalBlock(data, 0, len); }
        }
    }

    static void Lz4Decode(byte[] c, int cLen, byte[] dst, int rawLen)
    {
        int ip = 0, op = 0;
        while (ip < cLen)
        {
            int token = c[ip++];
            int lit = token >> 4;
            if (lit == 15) { int s; do { s = c[ip++]; lit += s; } while (s == 255); }
            if (op + lit > rawLen || ip + lit > cLen) throw new InvalidDataException("The image file is damaged.");
            Buffer.BlockCopy(c, ip, dst, op, lit); ip += lit; op += lit;
            if (ip >= cLen) break;
            int offset = c[ip] | (c[ip + 1] << 8); ip += 2;
            int ml = token & 15;
            if (ml == 15) { int s; do { s = c[ip++]; ml += s; } while (s == 255); }
            ml += 4;
            int mp = op - offset;
            if (offset == 0 || mp < 0 || op + ml > rawLen) throw new InvalidDataException("The image file is damaged.");
            if (offset >= ml) { Buffer.BlockCopy(dst, mp, dst, op, ml); op += ml; }
            else { for (int k = 0; k < ml; k++) dst[op++] = dst[mp++]; }
        }
        if (op != rawLen) throw new InvalidDataException("The image file is damaged.");
    }

    // For tests only.
    public static byte[] TestLz4(byte[] src) { return Lz4Block(src, src.Length); }
    public static byte[] TestUnLz4(byte[] c, int rawLen) { byte[] dd = new byte[rawLen]; Lz4Decode(c, c.Length, dd, rawLen); return dd; }
    static void Inflate(byte[] c, byte[] dst, int rawLen) { Inflate(c, c.Length, dst, rawLen); }
    static void Inflate(byte[] c, int cLen, byte[] dst, int rawLen)
    {
        using (DeflateStream ds = new DeflateStream(new MemoryStream(c, 0, cLen), CompressionMode.Decompress)) { ReadFull(ds, dst, rawLen); }
    }

    // Restore: unlocks one block into a buffer that is reused (no new memory per block, so no stalls for memory clean-up). Returns the length.
    static int DecryptInto(Aes a, byte[] data, int len, byte[] dst)
    {
        if (len < 32 || ((len - 16) % 16) != 0) throw new InvalidDataException("The image file is damaged.");
        byte[] iv = new byte[16];
        Buffer.BlockCopy(data, 0, iv, 0, 16);
        int n;
        using (ICryptoTransform t = a.CreateDecryptor(a.Key, iv)) { n = t.TransformBlock(data, 16, len - 16, dst, 0); }
        if (n != len - 16) throw new InvalidDataException("The image file is damaged.");
        int pad = dst[n - 1];
        if (pad < 1 || pad > 16) throw new InvalidDataException("The image file is damaged.");
        for (int i = n - pad; i < n; i++) if (dst[i] != pad) throw new InvalidDataException("The image file is damaged.");
        return n - pad;
    }

    // The same unlocking as DecryptInto, asked straight from Windows (CNG). The .NET way makes copies, and those hold back a fast SSD.
    [System.Runtime.InteropServices.DllImport("bcrypt.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern int BCryptOpenAlgorithmProvider(out IntPtr h, string name, string provider, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll", CharSet = System.Runtime.InteropServices.CharSet.Unicode)]
    static extern int BCryptSetProperty(IntPtr h, string name, byte[] value, int size, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptGenerateSymmetricKey(IntPtr alg, out IntPtr key, IntPtr obj, int objSize, byte[] secret, int secretSize, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptDecrypt(IntPtr key, IntPtr src, int n, IntPtr info, byte[] iv, int ivSize, IntPtr dst, int dstSize, out int done, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptDestroyKey(IntPtr key);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptCloseAlgorithmProvider(IntPtr h, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptCreateHash(IntPtr alg, out IntPtr hash, IntPtr obj, int objSize, IntPtr secret, int secretSize, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptHashData(IntPtr hash, byte[] data, int n, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptFinishHash(IntPtr hash, byte[] answer, int n, uint flags);
    [System.Runtime.InteropServices.DllImport("bcrypt.dll")]
    static extern int BCryptDestroyHash(IntPtr hash);
    class Unlocker : IDisposable
    {
        const int Bite = 128 * 1024; IntPtr sum; byte[] bite; System.Runtime.InteropServices.GCHandle held;
        // Takes a block from the file, adds up its checksum and unlocks it, all in small bites. A bite stays in the
        // processor's own fast memory; whole blocks went through the slower main memory several times.
        public int Bites(DirectIn from, long place, int len, IntPtr dst, int room, byte[] answer)
        {
            if (len < 32 || (len % 16) != 0 || len - 16 > room) throw new InvalidDataException("The image file is damaged.");
            if (bite == null) { bite = new byte[Bite]; held = System.Runtime.InteropServices.GCHandle.Alloc(bite, System.Runtime.InteropServices.GCHandleType.Pinned); }
            IntPtr h; if (BCryptCreateHash(sum, out h, IntPtr.Zero, 0, IntPtr.Zero, 0, 0) != 0) throw new CryptographicException("The checksum could not be started.");
            int got = 0, made = 0;
            try
            {
                while (got < len)
                {
                    int k = Math.Min(Bite, len - got), skip = got == 0 ? 16 : 0, n;
                    from.Take(place + got, bite, k);
                    if (BCryptHashData(h, bite, k, 0) != 0) throw new CryptographicException("The checksum could not be made.");
                    if (skip > 0) Buffer.BlockCopy(bite, 0, iv, 0, 16);
                    // Windows keeps the chain between two bites in iv.
                    if (BCryptDecrypt(key, new IntPtr(held.AddrOfPinnedObject().ToInt64() + skip), k - skip, IntPtr.Zero, iv, 16, new IntPtr(dst.ToInt64() + made), room - made, out n, 0) != 0 || n != k - skip) throw new CryptographicException("Unlocking failed.");
                    got += k; made += n;
                }
                if (BCryptFinishHash(h, answer, 32, 0) != 0) throw new CryptographicException("The checksum could not be made.");
            }
            finally { BCryptDestroyHash(h); }
            return Filling(dst, made);
        }
        int Filling(IntPtr dst, int n)
        {
            System.Runtime.InteropServices.Marshal.Copy(new IntPtr(dst.ToInt64() + n - 16), end, 0, 16);
            int pad = end[15]; if (pad < 1 || pad > 16) throw new InvalidDataException("The image file is damaged.");
            for (int i = 16 - pad; i < 16; i++) if (end[i] != pad) throw new InvalidDataException("The image file is damaged.");
            return n - pad;
        }
        IntPtr alg, key; readonly byte[] iv = new byte[16], end = new byte[16];
        public static Unlocker Make(byte[] secret)   // null when this Windows cannot do it: then the .NET way is used
        {
            Unlocker u = new Unlocker();
            try
            {
                byte[] cbc = Encoding.Unicode.GetBytes("ChainingModeCBC\0");
                if (BCryptOpenAlgorithmProvider(out u.alg, "AES", null, 0) == 0 && BCryptSetProperty(u.alg, "ChainingMode", cbc, cbc.Length, 0) == 0 && BCryptGenerateSymmetricKey(u.alg, out u.key, IntPtr.Zero, 0, secret, secret.Length, 0) == 0 && BCryptOpenAlgorithmProvider(out u.sum, "SHA256", null, 0) == 0) return u;
            }
            catch (EntryPointNotFoundException) { } catch (DllNotFoundException) { }
            u.Dispose(); return null;
        }
        // dst needs room for the filling at the end too (up to 16 bytes more than the answer).
        public int Into(byte[] data, int len, IntPtr dst, int room)
        {
            if (len < 32 || (len % 16) != 0 || len - 16 > room) throw new InvalidDataException("The image file is damaged.");
            Buffer.BlockCopy(data, 0, iv, 0, 16); int n, code;
            System.Runtime.InteropServices.GCHandle g = System.Runtime.InteropServices.GCHandle.Alloc(data, System.Runtime.InteropServices.GCHandleType.Pinned);
            try { code = BCryptDecrypt(key, new IntPtr(g.AddrOfPinnedObject().ToInt64() + 16), len - 16, IntPtr.Zero, iv, 16, dst, room, out n, 0); } finally { g.Free(); }
            if (code != 0 || n != len - 16) throw new CryptographicException("Unlocking failed.");
            return Filling(dst, n);
        }
        public void Dispose() { if (bite != null) { held.Free(); bite = null; } if (sum != IntPtr.Zero) BCryptCloseAlgorithmProvider(sum, 0); sum = IntPtr.Zero; if (key != IntPtr.Zero) BCryptDestroyKey(key); if (alg != IntPtr.Zero) BCryptCloseAlgorithmProvider(alg, 0); key = alg = IntPtr.Zero; }
    }

    static byte[] KeyCheck(byte[] key)
    {
        byte[] tag = Encoding.ASCII.GetBytes("DRDirect Imager key check");
        byte[] all = new byte[key.Length + tag.Length];
        Buffer.BlockCopy(key, 0, all, 0, key.Length);
        Buffer.BlockCopy(tag, 0, all, key.Length, tag.Length);
        using (SHA256 h = SHA256.Create()) { return h.ComputeHash(all); }
    }

    static byte[] Encrypt(byte[] key, byte[] data, int len)
    {
        using (Aes a = Aes.Create())
        {
            a.KeySize = 256; a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7;
            a.Key = key; a.GenerateIV();
            using (ICryptoTransform t = a.CreateEncryptor())
            {
                byte[] c = t.TransformFinalBlock(data, 0, len);
                byte[] r = new byte[16 + c.Length];
                Buffer.BlockCopy(a.IV, 0, r, 0, 16);
                Buffer.BlockCopy(c, 0, r, 16, c.Length);
                return r;
            }
        }
    }

    static byte[] Decrypt(byte[] key, byte[] data)
    {
        if (data.Length < 32) throw new InvalidDataException("The image file is damaged.");
        using (Aes a = Aes.Create())
        {
            a.KeySize = 256; a.Mode = CipherMode.CBC; a.Padding = PaddingMode.PKCS7;
            a.Key = key;
            byte[] iv = new byte[16];
            Buffer.BlockCopy(data, 0, iv, 0, 16);
            a.IV = iv;
            using (ICryptoTransform t = a.CreateDecryptor()) { return t.TransformFinalBlock(data, 16, data.Length - 16); }
        }
    }

    static string Hex(byte[] h)
    {
        StringBuilder sb = new StringBuilder();
        foreach (byte x in h) sb.Append(x.ToString("x2"));
        return sb.ToString();
    }

    void DoImage(string disk, string outFile, long size, string label)
    {
        byte[][] bufs = new byte[Batch][];
        int[] lens = new int[Batch];
        SHA256 sha = SHA256.Create();
        using (Stream src = new DRFreezeReader(disk, Frozen))
        using (FileStream o = new FileStream(outFile, FileMode.Create, FileAccess.Write, FileShare.None, 1 << 20))
        using (BinaryWriter bw = new BinaryWriter(o))
        {
            bw.Write(Encoding.ASCII.GetBytes(Magic));
            bw.Write(size);
            bw.Write(512);
            bw.Write(Chunk);
            bw.Write(label == null ? "" : label);
            if (Key == null) throw new InvalidOperationException("No PC lock key.");
            bw.Write(KeyCheck(Key));
            long pos = 0;
            while (pos < size)
            {
                if (Cancel) throw new OperationCanceledException();
                int n = 0;
                long p = pos;
                while (n < Batch && p < size)
                {
                    int want = (int)Math.Min((long)Chunk, size - p);
                    if (bufs[n] == null) bufs[n] = new byte[Chunk];
                    ReadFull(src, bufs[n], want);
                    lens[n] = want;
                    sha.TransformBlock(bufs[n], 0, want, null, 0);
                    p += want; n++;
                }
                byte[][] comp = new byte[n][];
                byte[][] enc = new byte[n][];
                bool[] zero = new bool[n];
                byte[] key = Key;
                Parallel.For(0, n, delegate(int i) {
                    if (IsZero(bufs[i], lens[i])) { zero[i] = true; }
                    else { byte[] c = Deflate(bufs[i], lens[i], Fast); comp[i] = (c.Length < lens[i]) ? c : null; enc[i] = (comp[i] == null) ? Encrypt(key, bufs[i], lens[i]) : Encrypt(key, comp[i], comp[i].Length); }
                });
                for (int i = 0; i < n; i++)
                {
                    bw.Write(pos);
                    bw.Write(lens[i]);
                    if (zero[i]) { bw.Write(0); }
                    else if (comp[i] == null) { bw.Write(lens[i]); bw.Write(enc[i].Length); bw.Write(enc[i]); }
                    else { bw.Write(comp[i].Length); bw.Write(enc[i].Length); bw.Write(enc[i]); }
                    pos += lens[i];
                }
                Done = pos;
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            bw.Write(-1L);
            bw.Write(sha.Hash);
            bw.Flush();
            Hash = Hex(sha.Hash);
        }
    }

    // How far through the image file a restore or check has read, so the time left can be worked out from the
    // part of the image still to read. Empty parts of the drive cost almost nothing, so counting the whole drive
    // made the time left look hours longer than it was.
    public long FileDone;
    public long FileTotal;

    class RBlock { public long Place = -1; public long Seq; public long Off; public int Raw; public int Comp; public byte[] Enc; public int EncLen; public byte[] Hash; }

    // Restore and check using every processor thread: one thread reads the image in order, all the others
    // decrypt, unpack and write their blocks at the same time, each on its own handle to the drive, and the
    // checksum is still added up in the original order so a damaged image is caught exactly as before.
    void ReplayParallel(string file, string disk)
    {
        FileTotal = new FileInfo(file).Length; FileDone = 0;
        using (Stream f = (Stream)DirectIn.Open(file) ?? new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20, FileOptions.SequentialScan))
        using (BinaryReader br = new BinaryReader(f))
        {
            string m = Encoding.ASCII.GetString(br.ReadBytes(8));
            if (m != Magic && m != Magic3 && m != Magic4) throw new InvalidDataException("This is not a DRDirect image file.");
            bool v3 = (m == Magic3 || m == Magic4); bool lz = (m == Magic4);
            if (!v3) { br.Dispose(); f.Dispose(); ReplayClassic(file, disk); return; }
            long size = br.ReadInt64();
            br.ReadInt32();
            int chunk = br.ReadInt32();
            br.ReadString();
            byte[] kc = br.ReadBytes(32);
            if (lz) br.ReadInt32();
            bool same = Key != null && kc.Length == 32;
            if (same) { byte[] mine = KeyCheck(Key); for (int q = 0; q < 32; q++) if (mine[q] != kc[q]) same = false; }
            if (!same) throw new InvalidDataException("This image is locked to the PC that made it. It can only be opened on that PC.");

            int workers = Math.Max(2, Environment.ProcessorCount);
            BlockingCollection<RBlock> todo = new BlockingCollection<RBlock>(workers * 3);
            BlockingCollection<RBlock> finished = new BlockingCollection<RBlock>();
            // Reused buffers for the locked blocks read from the image file.
            BlockingCollection<byte[]> pool = new BlockingCollection<byte[]>();
            if (!(f is DirectIn)) for (int q = 0; q < workers * 4 + 4; q++) pool.Add(new byte[chunk + 64]);
            Exception[] fail = new Exception[1];
            DirectIn many = f as DirectIn; if (many != null) many.Quit = delegate() { return Cancel || fail[0] != null; };
            Thread[] ts = new Thread[workers];
            for (int w = 0; w < workers; w++)
            {
                ts[w] = new Thread(delegate() {
                    byte[] mine = many == null ? null : new byte[chunk + 64];
                    FileStream d = null;
                    Microsoft.Win32.SafeHandles.SafeFileHandle hd = null;
                    IntPtr nbuf = IntPtr.Zero;
                    byte[] raw = new byte[chunk];
                    byte[] plain = new byte[chunk + 64];
                    Aes aes = Aes.Create(); aes.KeySize = 256; aes.Mode = CipherMode.CBC; aes.Padding = PaddingMode.None; aes.Key = Key;
                    Unlocker fast = Unlocker.Make(Key);
                    System.Runtime.InteropServices.GCHandle gp = System.Runtime.InteropServices.GCHandle.Alloc(plain, System.Runtime.InteropServices.GCHandleType.Pinned);
                    try
                    {
                        // Direct (unbuffered) writes straight to the drive, like the copy engine; falls back to a normal stream if the drive will not open that way.
                        if (disk != null)
                        {
                            hd = CreateFileW(disk, GENERIC_WRITE, 3, IntPtr.Zero, 3, NO_BUF, IntPtr.Zero);
                            if (!hd.IsInvalid) nbuf = VirtualAlloc(IntPtr.Zero, (UIntPtr)(ulong)(chunk + 4096), 0x3000, 4);
                            if (hd.IsInvalid || nbuf == IntPtr.Zero) { hd.Dispose(); hd = null; nbuf = IntPtr.Zero; d = new FileStream(disk, FileMode.Open, FileAccess.Write, FileShare.ReadWrite, 1); }
                        }
                        using (SHA256CryptoServiceProvider hc = new SHA256CryptoServiceProvider())
                        foreach (RBlock b in todo.GetConsumingEnumerable())
                        {
                            if (Cancel || fail[0] != null) { if (b.Enc != null) { pool.Add(b.Enc); b.Enc = null; } continue; }
                            b.Hash = new byte[32];
                            if (b.Comp != 0)
                            {
                                int cl; bool bites = b.Place >= 0 && fast != null && lz; if (b.Place >= 0 && !bites) { many.Take(b.Place, mine, b.EncLen); b.Enc = mine; }
                                // A block that was not packed is unlocked straight into the memory it is written from.
                                bool there = fast != null && hd != null && lz && b.Comp == b.Raw;
                                try { cl = bites ? fast.Bites(many, b.Place, b.EncLen, there ? nbuf : gp.AddrOfPinnedObject(), there ? chunk + 4096 : plain.Length, b.Hash) : there ? fast.Into(b.Enc, b.EncLen, nbuf, chunk + 4096) : fast != null ? fast.Into(b.Enc, b.EncLen, gp.AddrOfPinnedObject(), plain.Length) : DecryptInto(aes, b.Enc, b.EncLen, plain); }
                                catch (CryptographicException) { throw new InvalidDataException("The image file is damaged (bad block at " + b.Off + ")."); }
                                if (cl != b.Comp) throw new InvalidDataException("The image file is damaged (bad block at " + b.Off + ").");
                                byte[] src = raw;
                                if (there) src = null; else if (b.Comp == b.Raw) src = plain; else if (lz) Lz4Decode(plain, b.Comp, raw, b.Raw); else Inflate(plain, b.Comp, raw, b.Raw);
                                if (!bites) b.Hash = lz ? hc.ComputeHash(b.Enc, 0, b.EncLen) : hc.ComputeHash(src, 0, b.Raw);
                                if (b.Place < 0) pool.Add(b.Enc); b.Enc = null;
                                long wt0 = System.Diagnostics.Stopwatch.GetTimestamp();
                                // pieces to write: [offset in this block, length, place on the target]
                                List<long[]> pieces = new List<long[]>();
                                long[] rmap = RestoreMap;
                                if (rmap == null) pieces.Add(new long[] { 0, b.Raw, b.Off });
                                else
                                {
                                    for (int mi = 0; mi + 2 < rmap.Length; mi += 3)
                                    {
                                        long lo = Math.Max(rmap[mi], b.Off), hi = Math.Min(rmap[mi + 1], b.Off + b.Raw);
                                        if (lo < hi) pieces.Add(new long[] { lo - b.Off, hi - lo, lo + rmap[mi + 2] });
                                    }
                                }
                                foreach (long[] pc in pieces)
                                {
                                int pOff = (int)pc[0], pLen = (int)pc[1]; long pAt = pc[2];
                                if (disk == null) continue;
                                if (there && ((pLen % 4096) != 0 || (pAt % 4096) != 0 || (pOff % 4096) != 0) && src == null) { System.Runtime.InteropServices.Marshal.Copy(nbuf, raw, 0, b.Raw); src = raw; }
                                if (hd != null && (pLen % 4096) == 0 && (pAt % 4096) == 0)
                                {
                                    long from = nbuf.ToInt64();
                                    if (src == null) from += pOff; else System.Runtime.InteropServices.Marshal.Copy(src, pOff, nbuf, pLen);
                                    long np;
                                    if (!SetFilePointerEx(hd, pAt, out np, 0)) throw new IOException("Cannot move on the target drive (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                                    int put = 0;
                                    while (put < pLen)
                                    {
                                        uint wr;
                                        if (!WriteFile(hd, (IntPtr)(from + put), (uint)(pLen - put), out wr, IntPtr.Zero))
                                            throw new IOException("Cannot write the target drive at " + (pAt + put) + " (error " + System.Runtime.InteropServices.Marshal.GetLastWin32Error() + ").");
                                        if (wr == 0) throw new IOException("The target drive stopped accepting data.");
                                        put += (int)wr;
                                    }
                                }
                                else
                                {
                                    if (d == null) d = new FileStream(disk, FileMode.Open, FileAccess.Write, FileShare.ReadWrite, 1);
                                    d.Seek(pAt, SeekOrigin.Begin); d.Write(src, pOff, pLen);
                                }
                                }
                                lock (this) { SecWrite += (System.Diagnostics.Stopwatch.GetTimestamp() - wt0) / (double)System.Diagnostics.Stopwatch.Frequency; }
                            }
                            b.Enc = null;
                            System.Threading.Interlocked.Add(ref Done, (long)b.Raw);
                            finished.Add(b);
                        }
                        if (d != null) d.Flush(true);
                        if (hd != null) FlushFileBuffers(hd);
                    }
                    catch (Exception ex) { if (fail[0] == null) fail[0] = ex; }
                    finally
                    {
                        aes.Dispose(); gp.Free(); if (fast != null) fast.Dispose();
                        if (d != null) d.Dispose();
                        if (nbuf != IntPtr.Zero) VirtualFree(nbuf, UIntPtr.Zero, 0x8000);
                        if (hd != null) hd.Dispose();
                    }
                });
                ts[w].IsBackground = true;
                ts[w].Start();
            }

            // The checksum, in the image's own order, on its own thread.
            SHA256 sha = SHA256.Create();
            long hashed = 0;
            Thread hasher = new Thread(delegate() {
                try
                {
                    Dictionary<long, RBlock> early = new Dictionary<long, RBlock>();
                    long want = 0;
                    foreach (RBlock b in finished.GetConsumingEnumerable())
                    {
                        early[b.Seq] = b;
                        RBlock nb;
                        while (early.TryGetValue(want, out nb))
                        {
                            early.Remove(want);
                            sha.TransformBlock(BitConverter.GetBytes(nb.Off), 0, 8, null, 0);
                            sha.TransformBlock(BitConverter.GetBytes(nb.Raw), 0, 4, null, 0);
                            sha.TransformBlock(nb.Hash, 0, 32, null, 0);
                            hashed++; want++;
                        }
                    }
                }
                catch (Exception ex) { if (fail[0] == null) fail[0] = ex; }
            });
            hasher.IsBackground = true;
            hasher.Start();

            long pos = 0, seq = 0;
            byte[] stored = null;
            try
            {
                while (true)
                {
                    if (Cancel) throw new OperationCanceledException();
                    if (fail[0] != null) break;
                    long rt0 = System.Diagnostics.Stopwatch.GetTimestamp();
                    long off = br.ReadInt64();
                    if (off == -1) break;
                    int rawLen = br.ReadInt32();
                    int compLen = br.ReadInt32();
                    if (off != pos || rawLen <= 0 || rawLen > chunk || compLen < 0 || compLen > rawLen)
                        throw new InvalidDataException("The image file is damaged (bad block at " + pos + ").");
                    RBlock b = new RBlock { Seq = seq++, Off = off, Raw = rawLen, Comp = compLen };
                    if (compLen != 0)
                    {
                        int encLen = br.ReadInt32();
                        if (encLen <= 0 || encLen > rawLen + 64) throw new InvalidDataException("The image file is damaged (bad block at " + pos + ").");
                        if (many != null) { b.EncLen = encLen; b.Place = many.Leave(encLen); }
                        else
                        {
                        byte[] eb = null;
                        while (eb == null) { if (fail[0] != null || Cancel) break; pool.TryTake(out eb, 200); }
                        if (eb == null) break;
                        int got = 0;
                        while (got < encLen) { int r = f.Read(eb, got, encLen - got); if (r <= 0) break; got += r; }
                        if (got != encLen) { pool.Add(eb); throw new InvalidDataException("The image file is cut short."); }
                        b.Enc = eb; b.EncLen = encLen;
                        }
                    }
                    long rt1 = System.Diagnostics.Stopwatch.GetTimestamp();
                    while (!todo.TryAdd(b, 200)) { if (fail[0] != null || Cancel) break; }
                    long rt2 = System.Diagnostics.Stopwatch.GetTimestamp();
                    SecRead += (rt1 - rt0) / (double)System.Diagnostics.Stopwatch.Frequency;
                    SecBlocked += (rt2 - rt1) / (double)System.Diagnostics.Stopwatch.Frequency;
                    pos += rawLen;
                    FileDone = f.Position;
                }
                if (fail[0] == null && !Cancel) stored = br.ReadBytes(32);
            }
            catch (OperationCanceledException) { if (fail[0] == null) throw; }   // stopped because another thread failed: its reason is the one to show
            finally
            {
                todo.CompleteAdding();
                foreach (Thread t in ts) t.Join();
                finished.CompleteAdding();
                hasher.Join();
            }
            if (fail[0] != null) throw new IOException(fail[0].Message);
            if (Cancel) throw new OperationCanceledException();
            FileDone = FileTotal;
            sha.TransformFinalBlock(new byte[0], 0, 0);
            if (pos != size || hashed != seq) throw new InvalidDataException("The image file is damaged (size does not match).");
            for (int i = 0; i < 32; i++)
                if (stored == null || stored.Length != 32 || stored[i] != sha.Hash[i])
                    throw new InvalidDataException("The image file is damaged (checksum does not match).");
            Hash = Hex(sha.Hash);
        }
    }

    // Older images (DRIMG002) hash every raw byte in order, so they keep the one-thread path.
    void ReplayClassic(string file, string disk)
    {
        if (disk == null) { Replay(file, null); return; }
        using (FileStream d = new FileStream(disk, FileMode.Open, FileAccess.Write, FileShare.ReadWrite, 4096, FileOptions.WriteThrough))
        { Replay(file, d); }
    }

    // Reads the whole image, checks every block and the final checksum.
    // With a target stream it also writes the data there (restore).
    void Replay(string file, Stream target)
    {
        using (FileStream f = new FileStream(file, FileMode.Open, FileAccess.Read, FileShare.Read, 1 << 20))
        using (BinaryReader br = new BinaryReader(f))
        {
            string m = Encoding.ASCII.GetString(br.ReadBytes(8));
            if (m != Magic && m != Magic3 && m != Magic4) throw new InvalidDataException("This is not a DRDirect image file.");
            bool v3 = (m == Magic3 || m == Magic4); bool lz = (m == Magic4);
            long size = br.ReadInt64();
            br.ReadInt32();
            int chunk = br.ReadInt32();
            br.ReadString();
            byte[] kc = br.ReadBytes(32);
            int method = lz ? br.ReadInt32() : 0;
            bool same = Key != null && kc.Length == 32;
            if (same) { byte[] mine = KeyCheck(Key); for (int q = 0; q < 32; q++) if (mine[q] != kc[q]) same = false; }
            if (!same) throw new InvalidDataException("This image is locked to the PC that made it. It can only be opened on that PC.");
            SHA256 sha = SHA256.Create();
            byte[] raw = new byte[chunk];
            byte[] zero = new byte[chunk];
            long pos = 0;
            while (true)
            {
                if (Cancel) throw new OperationCanceledException();
                long off = br.ReadInt64();
                if (off == -1) break;
                int rawLen = br.ReadInt32();
                int compLen = br.ReadInt32();
                if (off != pos || rawLen <= 0 || rawLen > chunk || compLen < 0 || compLen > rawLen)
                    throw new InvalidDataException("The image file is damaged (bad block at " + pos + ").");
                byte[] data; byte[] encBytes = null;
                if (compLen == 0) { data = zero; }
                else
                {
                    int encLen = br.ReadInt32();
                    if (encLen <= 0 || encLen > rawLen + 64) throw new InvalidDataException("The image file is damaged (bad block at " + pos + ").");
                    byte[] e = br.ReadBytes(encLen); encBytes = e;
                    if (e.Length != encLen) throw new InvalidDataException("The image file is cut short.");
                    byte[] c;
                    try { c = Decrypt(Key, e); }
                    catch (CryptographicException) { throw new InvalidDataException("The image file is damaged (bad block at " + pos + ")."); }
                    if (c.Length != compLen) throw new InvalidDataException("The image file is damaged (bad block at " + pos + ").");
                    if (compLen == rawLen) Buffer.BlockCopy(c, 0, raw, 0, rawLen); else if (lz) Lz4Decode(c, compLen, raw, rawLen); else Inflate(c, raw, rawLen);
                    data = raw;
                }
                if (v3)
                {
                    sha.TransformBlock(BitConverter.GetBytes(off), 0, 8, null, 0);
                    sha.TransformBlock(BitConverter.GetBytes(rawLen), 0, 4, null, 0);
                    byte[] chh = new byte[32];
                    if (compLen != 0) { if (lz) { using (SHA256CryptoServiceProvider hc = new SHA256CryptoServiceProvider()) chh = hc.ComputeHash(encBytes); } else { chh = SHA256.Create().ComputeHash(data, 0, rawLen); } }
                    sha.TransformBlock(chh, 0, 32, null, 0);
                    if (target != null) { if (compLen == 0) target.Seek(rawLen, SeekOrigin.Current); else target.Write(data, 0, rawLen); }
                }
                else
                {
                    sha.TransformBlock(data, 0, rawLen, null, 0);
                    if (target != null) target.Write(data, 0, rawLen);
                }
                pos += rawLen;
                Done = pos;
            }
            sha.TransformFinalBlock(new byte[0], 0, 0);
            byte[] stored = br.ReadBytes(32);
            if (pos != size) throw new InvalidDataException("The image file is damaged (size does not match).");
            for (int i = 0; i < 32; i++)
                if (stored.Length != 32 || stored[i] != sha.Hash[i])
                    throw new InvalidDataException("The image file is damaged (checksum does not match).");
            Hash = Hex(sha.Hash);
            if (target != null) target.Flush();
        }
    }
}
'@
if (-not ('DRImgJob' -as [type])) {
    # WinPE has no compiler, so the rescue USB carries this precompiled copy
    $dll = Join-Path $PSScriptRoot 'DRImgEngine.dll'
    if ($env:SystemDrive -eq 'X:' -and (Test-Path -LiteralPath $dll)) { Add-Type -Path $dll } else { Add-Type -Language CSharp -TypeDefinition $script:DRImgSource }
}

# Plain words for a drive, for messages: "your Windows drive (C:) - name, size" or "drive 1 (F:) - name, size".
function Get-DriveWords($d, [switch]$Cap) {
    $who = if ($d.IsWindows) { 'your Windows drive' } else { "drive $($d.Number)" }
    $ltr = if ($d.Letters) { " ($($d.Letters))" } else { '' }
    $t = "$who$ltr - $($d.Name), $(Format-ImgSize $d.Size)"
    if ($Cap) { $t = $t.Substring(0, 1).ToUpper() + $t.Substring(1) }
    $t
}

# The same PC ID the Cleaner uses: motherboard UUID + board serial (falls back like Get-PCID.ps1).
function Get-ImagerPcId {
    $placeholders = @('', 'none', 'unknown', 'invalid', 'n/a', 'na', 'not applicable', 'not specified', 'default string', 'to be filled by o.e.m.', 'to be filled by oem', 'filled by oem', 'system serial number', 'serial number', 'base board serial number')
    $clean = {
        param($v)
        if ($null -eq $v) { return '' }
        $c = ([string]$v).Trim().ToLowerInvariant()
        if ($placeholders -contains $c) { return '' }
        $cc = $c -replace '[-. ]', ''
        if ($cc -eq '' -or $cc -match '^f+$' -or $cc -match '^0+$') { return '' }
        $c
    }
    $uuid = & $clean (Get-CimInstance Win32_ComputerSystemProduct -ErrorAction SilentlyContinue).UUID
    $board = & $clean (Get-CimInstance Win32_BaseBoard -ErrorAction SilentlyContinue).SerialNumber
    $bios = & $clean (Get-CimInstance Win32_BIOS -ErrorAction SilentlyContinue).SerialNumber
    if ($uuid -and $board) { return "$uuid-$board" }
    if ($uuid) { return $uuid }
    if ($board) { return $board }
    if ($bios) { return $bios }
    try {
        $key = [Microsoft.Win32.RegistryKey]::OpenBaseKey('LocalMachine', 'Registry64')
        $g = & $clean $key.OpenSubKey('SOFTWARE\Microsoft\Cryptography').GetValue('MachineGuid')
        if ($g) { return $g }
    } catch { }
    throw 'This PC does not report any usable ID, so images cannot be locked to it.'
}

# The lock key for images made on (and only openable on) this PC.
function Get-ImagerKey {
    $sha = [Security.Cryptography.SHA256]::Create()
    $sha.ComputeHash([Text.Encoding]::UTF8.GetBytes('DRDirect Imager lock v1|' + (Get-ImagerPcId)))
}

function New-ImagerJob {
    $j = New-Object DRImgJob
    $j.Key = Get-ImagerKey
    $j
}

function Format-Duration([double]$Seconds) {
    if ($Seconds -lt 60) { return ('{0:N0} sec' -f [Math]::Max($Seconds, 1)) }
    $t = [TimeSpan]::FromSeconds($Seconds)
    if ($t.TotalHours -ge 1) { return ('{0} h {1} min' -f [int][Math]::Floor($t.TotalHours), $t.Minutes) }
    '{0} min' -f [int][Math]::Ceiling($t.TotalMinutes)
}

function Format-ImgSize([double]$Bytes) {
    if ($Bytes -ge 1TB) { return ('{0:N2} TB' -f ($Bytes / 1TB)) }
    if ($Bytes -ge 1GB) { return ('{0:N1} GB' -f ($Bytes / 1GB)) }
    if ($Bytes -ge 1MB) { return ('{0:N0} MB' -f ($Bytes / 1MB)) }
    return ('{0:N0} KB' -f ($Bytes / 1KB))
}

function Get-ImagerDisks {
    foreach ($d in (Get-Disk | Sort-Object Number)) {
        $letters = @(Get-Partition -DiskNumber $d.Number -ErrorAction SilentlyContinue |
            Where-Object { $_.DriveLetter } | ForEach-Object { "$($_.DriveLetter):" })
        [pscustomobject]@{
            Number   = [int]$d.Number
            Name     = [string]$d.FriendlyName
            Size     = [int64]$d.Size
            IsWindows = [bool]($d.IsBoot -or $d.IsSystem)
            Letters  = ($letters -join ' ')
            Path     = '\\.\PhysicalDrive' + $d.Number
        }
    }
}

function Get-DiskLetters([int]$DiskNumber) {
    @(Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue |
        Where-Object { $_.DriveLetter } | ForEach-Object { "$($_.DriveLetter)" })
}

# Flushes cached writes so an image of a drive in use is as consistent as it can be.
function Sync-DiskVolumes([int]$DiskNumber) {
    foreach ($l in (Get-DiskLetters $DiskNumber)) { try { Write-VolumeCache -DriveLetter $l -ErrorAction Stop } catch { } }
}

# Returns a reason to refuse, or $null when the image can go ahead.
function Get-ImageBlockReason([int]$DiskNumber, [string]$OutFile) {
    if (-not (Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue)) { return 'That drive is no longer there.' }
    if ([string]::IsNullOrWhiteSpace($OutFile)) { return 'Choose where to save the image.' }
    $root = [IO.Path]::GetPathRoot($OutFile)
    if (-not $root -or $root.StartsWith('\\')) { return 'Save the image on a drive with a letter, such as D:.' }
    if ((Get-DiskLetters $DiskNumber) -contains $root.Substring(0, 1)) {
        return 'The image cannot be saved on the drive you are copying. Choose a different drive.'
    }
    if ($OutFile -notmatch '\.drimg$') { return 'The file name must end in .drimg' }
    $null
}

# Freezes the drive for a job: Windows makes one picture of all its NTFS partitions at the same moment, and the job
# reads that picture instead of the drive in use. Without it, a file Windows changes during the copy ends up half old,
# half new, and drive C needs a repair after it is restored (found on 2026-12-25). Inside the rescue system nothing is
# running from the drive, so it is not needed (and does not exist) there. For the Windows drive it must work, or the
# copy stops before anything is written. The picture is let go by itself when the job ends.
function Set-DiskFreeze([int]$DiskNumber, $Job) {
    if (-not $Job -or $env:SystemDrive -eq 'X:') { return }
    $d = Get-Disk -Number $DiskNumber -ErrorAction Stop
    $win = [bool]($d.IsBoot -or $d.IsSystem)
    $vols = New-Object 'System.Collections.Generic.List[string]'
    $from = New-Object 'System.Collections.Generic.List[long]'; $to = New-Object 'System.Collections.Generic.List[long]'
    $need = New-Object 'System.Collections.Generic.List[bool]'
    foreach ($p in (Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop | Sort-Object Offset)) {
        $vol = $p.AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1
        if (-not $vol) { continue }
        $fs = $null; try { $fs = (Get-Volume -Path $vol -ErrorAction Stop).FileSystem } catch { }
        if ($fs -ne 'NTFS') { continue }
        $vols.Add($vol); $from.Add([int64]$p.Offset); $to.Add([int64]$p.Offset + [int64]$p.Size)
        $need.Add([bool]($win -and $p.DriveLetter))
    }
    if (-not $vols.Count) { return }
    $z = [DRFreeze]::Take($vols.ToArray(), $from.ToArray(), $to.ToArray(), $need.ToArray())
    if ($z.Error) {
        if ($win) { throw ("Windows could not hold this drive still for the copy, so nothing was copied and nothing was changed. Restart the PC and try again, or make the copy from the Rescue USB. ({0})" -f $z.Error) }
        return
    }
    $Job.Frozen = $z
}

# A note for the question before a copy: the frozen picture of a BitLocker partition holds the readable data, so the
# copy is not locked any more. Empty when nothing on the drive is locked.
function Get-BitLockerNote([int]$DiskNumber) {
    if ($env:SystemDrive -eq 'X:') { return '' }
    try {
        $f = New-Object IO.FileStream(('\\.\PhysicalDrive' + $DiskNumber), [IO.FileMode]::Open, [IO.FileAccess]::Read, [IO.FileShare]::ReadWrite, 4096)
        try {
            $b = New-Object byte[] 4096
            foreach ($p in (Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop)) {
                [void]$f.Seek([int64]$p.Offset, [IO.SeekOrigin]::Begin); [void]$f.Read($b, 0, 4096)
                if ([Text.Encoding]::ASCII.GetString($b, 3, 8) -eq '-FVE-FS-') { return "`n`nThis drive is locked with BitLocker. The copy will not be locked: turn BitLocker on again after you use it." }
            }
        } finally { $f.Dispose() }
    } catch { }
    ''
}

# Where to read a partition: its frozen picture when the job has one, else the volume itself.
function Get-FrozenPath([string]$Volume, $Job) {
    if ($Job -and $Job.Frozen) { for ($i = 0; $i -lt $Job.Frozen.Volume.Count; $i++) { if ($Job.Frozen.Volume[$i] -eq $Volume) { return $Job.Frozen.Device[$i] } } }
    $Volume.TrimEnd('\')
}

# The used areas of a drive, so SmartCopy can skip empty space. When it cannot tell which parts are used it STOPS with a message:
# it never falls back to copying the empty space. Result.Whole lists any partition that has to be copied whole (not NTFS).
# With a job, the drive is frozen first and the job copies that picture.
function Get-SmartExtents([int]$DiskNumber, [int64]$DiskSize, $Job = $null) {
    Set-DiskFreeze $DiskNumber $Job
    try {
        $wholeParts = New-Object 'System.Collections.Generic.List[string]'
        $data = New-Object 'System.Collections.Generic.List[long]'
        $tail = New-Object 'System.Collections.Generic.List[long]'
        $mb = 1MB
        $tail.Add(0); $tail.Add($mb)
        $tail.Add($DiskSize - $mb); $tail.Add($mb)
        foreach ($p in (Get-Partition -DiskNumber $DiskNumber -ErrorAction Stop)) {
            $whole = $true
            $fs = $null
            $vol = $p.AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1
            if ($vol) {
                try { $fs = (Get-Volume -Path $vol -ErrorAction Stop).FileSystem } catch { }
                # An unknown file system (Get-Volume failed, as it can inside the rescue system) is treated as NTFS: if the used-space map
                # cannot be read, the copy stops. It never quietly copies the whole partition.
                if ($fs -eq 'NTFS' -or -not $fs) {
                    try {
                        $runs = [DRImgJob]::GetUsedExtents((Get-FrozenPath $vol $Job), [int64]$p.Offset)
                        foreach ($r in $runs) { $data.Add($r) }
                        $data.Add([int64]$p.Offset + [int64]$p.Size - $mb); $data.Add($mb)   # backup boot sector
                        $whole = $false
                    } catch { throw ('Could not read which parts of partition {0} hold data, so nothing was copied. Open the Imager as administrator and try again. ({1})' -f $p.PartitionNumber, $_.Exception.Message) }
                }
            }
            if ($whole) {
                $data.Add([int64]$p.Offset); $data.Add([int64]$p.Size)
                $wholeParts.Add(('partition {0} ({1}, {2})' -f $p.PartitionNumber, $(if ($fs) { $fs } else { 'no file system' }), (Format-ImgSize $p.Size)))
            }
        }
        [pscustomobject]@{ Data = [long[]]$data.ToArray(); Tail = [long[]]$tail.ToArray(); Whole = [string[]]$wholeParts.ToArray() }
    }
    catch {
        if ($Job) { $Job.Unfreeze() }
        if ($_.Exception.Message -like 'Could not read*') { throw }
        throw ('Could not read which parts of the drive hold data, so nothing was copied. ({0})' -f $_.Exception.Message)
    }
}

# After an image is saved: a small text file next to it says where the time went, so a slow run can be diagnosed.
# The exact time a job really took on this PC, measured by its stopwatch from start to finish. Never an estimate.
function Format-TookTime([double]$Seconds) {
    $t = [TimeSpan]::FromSeconds([Math]::Round([Math]::Max($Seconds, 0)))
    $h = [int][Math]::Floor($t.TotalHours)
    if ($h -ge 1) { return ('{0} h {1:00} min {2:00} sec' -f $h, $t.Minutes, $t.Seconds) }
    if ($t.Minutes -ge 1) { return ('{0} min {1:00} sec' -f $t.Minutes, $t.Seconds) }
    '{0} sec' -f $t.Seconds
}

function Write-ImagerTiming($Job, [double]$Seconds, [string]$ImageFile) {
    try {
        $sec = [Math]::Max($Seconds, 0.5)
        $done = [double]$Job.Done
        $rows = @(
            @('Reading the drive', [double]$Job.SecRead),
            @('Compressing and locking', [double]$Job.SecComp),
            @('Writing the image file', [double]$Job.SecWrite),
            @('Waiting for the drive to be read', [double]$Job.SecWait),
            @('Waiting for the file to be written', [double]$Job.SecBlocked)
        )
        $worst = $rows | Sort-Object { $_[1] } -Descending | Select-Object -First 1
        $verdict = switch ($worst[0]) {
            'Reading the drive' { 'The drive being copied is the slowest part.' }
            'Compressing and locking' { 'The processor is the slowest part (compressing and locking the data).' }
            'Writing the image file' { 'The drive the image is saved on is the slowest part.' }
            'Waiting for the file to be written' { 'The drive the image is saved on is the slowest part.' }
            default { 'Reading is the slowest part: the processor waits for the drive to deliver the data.' }
        }
        $size = 0; try { $size = (Get-Item -LiteralPath $ImageFile -ErrorAction Stop).Length } catch { }
        $lines = @(
            'DRDirect Imager - timing of this image',
            ('When:            {0}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')),
            ('Data read:       {0} (empty space is skipped)' -f (Format-ImgSize $done)),
            ('Image file:      {0}' -f (Format-ImgSize $size)),
            ('Total time:      {0:N0} seconds' -f $sec),
            ('Average speed:   {0}/s' -f (Format-ImgSize ($done / $sec))),
            ('Processor:       {0} threads, {1} used for compressing' -f [Environment]::ProcessorCount, $Job.Workers),
            '',
            'Seconds spent (the threads overlap, so these do not add up to the total):'
        ) + ($rows | ForEach-Object { '  {0,-38} {1,8:N1}' -f $_[0], $_[1] }) + @('', ('Slowest part: ' + $verdict))
        try {
            $lines += @('', 'Processor work, added up over all threads:',
                ('  {0,-38} {1,8:N1}' -f 'Compressing', [double]$Job.SecPack),
                ('  {0,-38} {1,8:N1}' -f 'Locking (encryption)', [double]$Job.SecLock),
                ('  {0,-38} {1,8:N1}' -f 'Checksum', [double]$Job.SecSum))
        } catch { }
        Set-Content -LiteralPath ($ImageFile + '.timing.txt') -Value $lines -Encoding UTF8
    } catch { }
}

# Returns a reason to refuse, or $null when the drive-to-drive copy can go ahead.
function Get-CloneBlockReason([int]$SrcNumber, [int]$DstNumber, [switch]$AllowSmaller) {
    $a = Get-Disk -Number $SrcNumber -ErrorAction SilentlyContinue
    $b = Get-Disk -Number $DstNumber -ErrorAction SilentlyContinue
    if (-not $a -or -not $b) { return 'A chosen drive is no longer there.' }
    if ($SrcNumber -eq $DstNumber) { return 'Choose two different drives.' }
    if ($b.IsBoot -or $b.IsSystem) { return 'Windows is running from the drive you chose to copy onto, so it cannot be overwritten from inside Windows.' }
    if ($b.Size -lt $a.Size -and -not $AllowSmaller) {
        return ("The target is too small. The source is {0} and the target is {1}." -f (Format-ImgSize $a.Size), (Format-ImgSize $b.Size))
    }
    $null
}

# ---------- Copy onto a smaller drive (only the data) ----------
# The biggest NTFS partition (normally C:) is made smaller by Windows itself (nothing is deleted, Windows moves
# files down if it has to), only the used parts of every partition are copied, the partitions after it move up,
# and the source partition is put back to its full size afterwards. Allowed only when the data fits.
# Returns an object with Reason (why it cannot be done) or the plan.
function Get-CloneFitPlan([int]$SrcNumber, [int]$DstNumber) {
    $a = Get-Disk -Number $SrcNumber -ErrorAction SilentlyContinue
    $b = Get-Disk -Number $DstNumber -ErrorAction SilentlyContinue
    $no = { param($r) [pscustomobject]@{ Reason = $r } }
    if (-not $a -or -not $b) { return (& $no 'A chosen drive is no longer there.') }
    if ([string]$a.PartitionStyle -ne 'GPT') { return (& $no 'Copying onto a smaller drive works only for drives with a GPT partition table (all Windows 11 PCs). This drive uses MBR.') }
    $ss = [int]$a.LogicalSectorSize
    if ($ss -ne [int]$b.LogicalSectorSize) { return (& $no 'The two drives use different sector sizes, so the copy cannot be made smaller. Use a target as big as the source.') }
    $parts = @(Get-Partition -DiskNumber $SrcNumber -ErrorAction SilentlyContinue | Sort-Object Offset)
    if (-not $parts.Count) { return (& $no 'The source drive has no partitions.') }
    $mb = [int64]1MB
    # the partition to make smaller: the biggest one with NTFS (normally C:)
    $fit = $null; $fitVol = $null
    foreach ($p in ($parts | Sort-Object Size -Descending)) {
        $v = $null; try { $v = $p | Get-Volume -ErrorAction Stop } catch { }
        if ($v -and $v.FileSystem -eq 'NTFS') { $fit = $p; $fitVol = $v; break }
    }
    if (-not $fit) { return (& $no 'No NTFS partition was found on the source drive to make smaller.') }
    $fitName = if ($fit.DriveLetter) { "$($fit.DriveLetter):" } else { "partition $($fit.PartitionNumber)" }
    $used = [int64]($fitVol.Size - $fitVol.SizeRemaining)
    $layout = New-Object System.Collections.Generic.List[object]
    $after = [int64]0
    foreach ($p in $parts) {
        if ($p.Offset -gt $fit.Offset) { $after += [int64]([Math]::Ceiling($p.Size / $mb) * $mb) }
    }
    $end = [int64]([Math]::Floor(($b.Size - $mb) / $mb) * $mb)    # the last 1 MB is kept for the backup partition table
    $newSize = [int64]([Math]::Floor(($end - $fit.Offset - $after) / $mb) * $mb)
    if ($newSize -gt $fit.Size) { $newSize = [int64]$fit.Size }
    $other = [int64]0; foreach ($p in $parts) { if ($p.PartitionNumber -ne $fit.PartitionNumber) { $other += [int64]$p.Size } }
    # spare room for Windows to keep working after the copy: 5% of the data, at least 50 MB (about 9 GB for 177 GB)
    $margin = [int64][Math]::Max(50MB, $used * 0.05)
    if ($newSize -lt $used + $margin) {
        return (& $no ("The data does not fit. {0} holds {1} of data (plus {2} in the other partitions), and the target only has room for {3} on {0}. Use a bigger target drive." -f $fitName, (Format-ImgSize $used), (Format-ImgSize $other), (Format-ImgSize ([Math]::Max(0, $newSize)))))
    }
    $cursor = [int64]0
    foreach ($p in $parts) {
        if ($p.Offset -lt $fit.Offset) { $no2 = [int64]$p.Offset; $sz = [int64]$p.Size }
        elseif ($p.PartitionNumber -eq $fit.PartitionNumber) { $no2 = [int64]$p.Offset; $sz = $newSize }
        else { $no2 = [int64]([Math]::Ceiling($cursor / $mb) * $mb); $sz = [int64]$p.Size }
        $layout.Add([pscustomobject]@{ Number = [int]$p.PartitionNumber; OldOffset = [int64]$p.Offset; NewOffset = $no2; Size = $sz; FullSize = [int64]$p.Size })
        $cursor = $no2 + $sz
    }
    [pscustomobject]@{
        Reason = $null; Src = $SrcNumber; Dst = $DstNumber; SrcPath = '\\.\PhysicalDrive' + $SrcNumber; DstSize = [int64]$b.Size; SectorSize = $ss
        FitNumber = [int]$fit.PartitionNumber; FitName = $fitName; FitFullSize = [int64]$fit.Size; FitNewSize = $newSize
        Used = $used; Other = $other; Layout = $layout.ToArray(); Shrunk = $false
    }
}

# Makes the source partition smaller (Windows does it, and refuses if it cannot), then works out what to copy where.
# Returns @{ Trip; Head; Tail; TailOff; Bytes }. Call Restore-CloneFitSource afterwards, whatever happens.
function Invoke-CloneFitPrepare($Plan, $Job = $null) {
    $p = Get-Partition -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -ErrorAction Stop
    if ([int64]$p.Size -gt $Plan.FitNewSize) {
        $sup = Get-PartitionSupportedSize -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -ErrorAction Stop
        if ([int64]$sup.SizeMin -gt $Plan.FitNewSize) {
            throw ("Windows cannot make {0} small enough for the target. The smallest it allows now is {1}, and the target has room for {2}. Some Windows files that cannot be moved (often the page file or hibernation file) sit far into the drive. Nothing was copied and nothing was changed." -f $Plan.FitName, (Format-ImgSize $sup.SizeMin), (Format-ImgSize $Plan.FitNewSize))
        }
        $Plan.Shrunk = $true
        Resize-Partition -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -Size $Plan.FitNewSize -ErrorAction Stop
        $p = Get-Partition -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -ErrorAction Stop
        if ([int64]$p.Size -gt $Plan.FitNewSize) { throw "Windows did not make $($Plan.FitName) small enough. Nothing was copied." }
    }
    foreach ($l in $Plan.Layout) { if ($l.Number -eq $Plan.FitNumber) { $l.Size = [int64]$p.Size } }
    # Windows moved files when it made the partition smaller and may still hold their new places in memory: write
    # everything to the drive now, because the copy reads the drive directly.
    Sync-DiskVolumes $Plan.Src
    foreach ($pp in (Get-Partition -DiskNumber $Plan.Src -ErrorAction SilentlyContinue)) {
        $vp = $pp.AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1
        if ($vp -and -not $pp.DriveLetter) { try { Write-VolumeCache -Path $vp -ErrorAction Stop } catch { } }
    }
    Start-Sleep -Seconds 1
    Set-DiskFreeze $Plan.Src $Job
    $mb = [int64]1MB
    $trip = New-Object System.Collections.Generic.List[long]
    $moves = New-Object System.Collections.Generic.List[long]
    $bytes = [double]0
    foreach ($l in $Plan.Layout) {
        $part = Get-Partition -DiskNumber $Plan.Src -PartitionNumber $l.Number -ErrorAction Stop
        $delta = [int64]($l.NewOffset - $part.Offset)
        if ($delta -ne 0) { $moves.Add([int64]($part.Offset / $Plan.SectorSize)); $moves.Add([int64]($l.NewOffset / $Plan.SectorSize)) }
        $runs = $null
        $vol = $part.AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1
        $fs = $null; if ($vol) { try { $fs = (Get-Volume -Path $vol -ErrorAction Stop).FileSystem } catch { } }
        if ($vol -and ($fs -eq 'NTFS' -or -not $fs)) {
            try { $runs = @([DRImgJob]::GetUsedExtents((Get-FrozenPath $vol $Job), [int64]$part.Offset)) + @(([int64]$part.Offset + [int64]$part.Size - $mb), $mb) }
            catch { if ($fs -eq 'NTFS' -or $l.Number -eq $Plan.FitNumber) { throw ('Could not read which parts of partition {0} hold data, so nothing was copied. ({1})' -f $l.Number, $_.Exception.Message) } }
        }
        if (-not $runs) { $runs = @([int64]$part.Offset, [int64]$part.Size) }
        for ($i = 0; $i + 1 -lt $runs.Count; $i += 2) {
            $o = [int64]$runs[$i]; $n = [int64]$runs[$i + 1]
            $pe = [int64]$part.Offset + [int64]$part.Size
            if ($o + $n -gt $pe) { $n = $pe - $o }
            if ($n -le 0) { continue }
            $trip.Add($o); $trip.Add($o + $delta); $trip.Add($n); $bytes += $n
        }
    }
    $g = [DRImgJob]::BuildFitGpt($Plan.SrcPath, $Plan.SectorSize, $Plan.DstSize, [long[]]$moves.ToArray())
    [pscustomobject]@{ Trip = [long[]]$trip.ToArray(); Head = $g[0]; Tail = $g[1]; TailOff = [BitConverter]::ToInt64($g[2], 0); Bytes = $bytes }
}

# Puts the source partition back to its full size after a copy onto a smaller drive (or after one that stopped).
function Restore-CloneFitSource($Plan) {
    if (-not $Plan -or -not $Plan.Shrunk) { return $null }
    try {
        $sup = Get-PartitionSupportedSize -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -ErrorAction Stop
        $to = [int64][Math]::Min([int64]$sup.SizeMax, $Plan.FitFullSize)
        $p = Get-Partition -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -ErrorAction Stop
        if ([int64]$p.Size -lt $to) { Resize-Partition -DiskNumber $Plan.Src -PartitionNumber $Plan.FitNumber -Size $to -ErrorAction Stop }
        $Plan.Shrunk = $false
        return $null
    } catch {
        return ("{0} on the source drive is still smaller than before. To give it its space back: Disk Management, right-click {0}, Extend Volume. ({1})" -f $Plan.FitName, $_.Exception.Message)
    }
}

# ---------- Secure that fits a smaller drive, and Restore onto a smaller drive ----------
# Secure: the biggest NTFS partition (normally C:) is made smaller by Windows just for the backup, so the backup
# holds a C: that fits a smaller drive. Afterwards it is put back to its full size (Restore-CloneFitSource).
# Returns $null when nothing needs doing, else a plan to hand to Restore-CloneFitSource.
function Get-SecureFitInfo([int]$DiskNumber) {
    $d = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    if (-not $d -or [string]$d.PartitionStyle -ne 'GPT') { return $null }
    $fit = $null; $vol = $null
    foreach ($p in (Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue | Sort-Object Size -Descending)) {
        $v = $null; try { $v = $p | Get-Volume -ErrorAction Stop } catch { }
        if ($v -and $v.FileSystem -eq 'NTFS') { $fit = $p; $vol = $v; break }
    }
    if (-not $fit) { return $null }
    $used = [int64]($vol.Size - $vol.SizeRemaining)
    [pscustomobject]@{ Src = $DiskNumber; FitNumber = [int]$fit.PartitionNumber; FitName = $(if ($fit.DriveLetter) { "$($fit.DriveLetter):" } else { "partition $($fit.PartitionNumber)" }); FitFullSize = [int64]$fit.Size; Used = $used; Shrunk = $false; FitNewSize = [int64]0 }
}

function Invoke-SecureFitPrepare($Info) {
    $sup = Get-PartitionSupportedSize -DiskNumber $Info.Src -PartitionNumber $Info.FitNumber -ErrorAction Stop
    # as small as Windows allows, keeping 5% of the data (plus 64 MB) as spare room; rounded up to a whole GB on big drives
    $want = [int64]([Math]::Max([double]$sup.SizeMin, [double]$Info.Used * 1.05 + 64MB))
    $unit = if ($want -gt 16GB) { [int64]1GB } else { [int64]1MB }
    $want = [int64]([Math]::Ceiling($want / $unit) * $unit)
    if ($want -ge $Info.FitFullSize) { return $Info }
    $Info.FitNewSize = $want
    $Info.Shrunk = $true
    Resize-Partition -DiskNumber $Info.Src -PartitionNumber $Info.FitNumber -Size $want -ErrorAction Stop
    Sync-DiskVolumes $Info.Src
    foreach ($pp in (Get-Partition -DiskNumber $Info.Src -ErrorAction SilentlyContinue)) {
        $vp = $pp.AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1
        if ($vp -and -not $pp.DriveLetter) { try { Write-VolumeCache -Path $vp -ErrorAction Stop } catch { } }
    }
    Start-Sleep -Seconds 1
    $Info
}

# Restore onto a smaller drive: the partitions that fit stay where they are; the ones after them (normally Recovery)
# move to the end of the drive. Afterwards the partition before them (normally C:) is grown to fill the drive.
# Returns an object with Reason, or the plan.
function Get-RestoreFitPlan([string]$ImageFile, [int]$DiskNumber) {
    $no = { param($r) [pscustomobject]@{ Reason = $r } }
    $d = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    if (-not $d) { return (& $no 'That drive is no longer there.') }
    $ss = [int]$d.LogicalSectorSize
    $job = New-ImagerJob
    try { $first = $job.ReadFirstBlock($ImageFile) } catch { return (& $no $_.Exception.Message) }
    try { $raw = [DRImgJob]::ReadGptParts($first, $ss) } catch {
        return (& $no "This backup cannot be put on a smaller drive: $($_.Exception.Message) Use a drive as big as the one it was made from.")
    }
    $mb = [int64]1MB
    $parts = New-Object System.Collections.Generic.List[object]
    for ($i = 0; $i + 1 -lt $raw.Count; $i += 2) { $parts.Add([pscustomobject]@{ Start = [int64]$raw[$i] * $ss; End = ([int64]$raw[$i + 1] + 1) * $ss }) }
    $parts = @($parts | Sort-Object Start)
    if (-not $parts.Count) { return (& $no 'The backup has no partitions.') }
    $n = $parts.Count
    $limit = [int64]([Math]::Floor(($d.Size - $mb) / $mb) * $mb)
    $best = -1; $newStarts = $null
    for ($k = $n; $k -ge 0; $k--) {
        $cursor = $limit; $ns = @{}
        for ($i = $n - 1; $i -ge $k; $i--) {
            $sz = $parts[$i].End - $parts[$i].Start
            $cursor = [int64]([Math]::Floor(($cursor - $sz) / $mb) * $mb); $ns[$i] = $cursor
        }
        $ok = if ($k -eq 0) { $cursor -ge $mb } else { $parts[$k - 1].End -le $cursor }
        if ($ok) { $best = $k; $newStarts = $ns; break }
    }
    if ($best -lt 0) {
        $big = ($parts | Sort-Object { $_.End - $_.Start } -Descending | Select-Object -First 1)
        return (& $no ("This backup does not fit on this drive. Its biggest partition is {0} and the drive is {1}. Make the backup again with Secure and answer Yes to `"fit a smaller drive`", or use a bigger drive." -f (Format-ImgSize ($big.End - $big.Start)), (Format-ImgSize $d.Size)))
    }
    $map = New-Object System.Collections.Generic.List[long]
    $moves = New-Object System.Collections.Generic.List[long]
    for ($i = 0; $i -lt $n; $i++) {
        $delta = if ($newStarts.ContainsKey($i)) { [int64]$newStarts[$i] - $parts[$i].Start } else { [int64]0 }
        $map.Add($parts[$i].Start); $map.Add($parts[$i].End); $map.Add($delta)
        if ($delta -ne 0) { $moves.Add([int64]($parts[$i].Start / $ss)); $moves.Add([int64](($parts[$i].Start + $delta) / $ss)) }
    }
    try { $g = [DRImgJob]::BuildGptFromBlock($first, $ss, [int64]$d.Size, [long[]]$moves.ToArray()) } catch { return (& $no $_.Exception.Message) }
    [pscustomobject]@{
        Reason = $null; Map = [long[]]$map.ToArray(); Head = $g[0]; Tail = $g[1]; TailOff = [BitConverter]::ToInt64($g[2], 0)
        GrowOffset = $(if ($best -gt 0 -and $best -lt $n) { $parts[$best - 1].Start } else { [int64]-1 }); Disk = $DiskNumber
    }
}

# After a restore onto a smaller drive: grow the partition before the moved ones (normally C:) to fill the drive.
function Expand-RestoreFitTarget($Plan) {
    if (-not $Plan -or $Plan.GrowOffset -lt 0) { return }
    try {
        Update-Disk -Number $Plan.Disk -ErrorAction SilentlyContinue
        $p = Get-Partition -DiskNumber $Plan.Disk -ErrorAction Stop | Where-Object { [int64]$_.Offset -eq $Plan.GrowOffset } | Select-Object -First 1
        if (-not $p) { return }
        $sup = Get-PartitionSupportedSize -DiskNumber $Plan.Disk -PartitionNumber $p.PartitionNumber -ErrorAction Stop
        if ([int64]$sup.SizeMax -gt [int64]$p.Size + 16MB) { Resize-Partition -DiskNumber $Plan.Disk -PartitionNumber $p.PartitionNumber -Size $sup.SizeMax -ErrorAction Stop }
    } catch { }
}

# Returns a reason to refuse, or $null when the restore can go ahead.
function Get-RestoreBlockReason([int]$DiskNumber, [string]$ImageFile, [switch]$AllowSmaller) {
    $d = Get-Disk -Number $DiskNumber -ErrorAction SilentlyContinue
    if (-not $d) { return 'That drive is no longer there.' }
    if ($d.IsBoot -or $d.IsSystem) {
        return 'Windows is running from this drive, so it cannot be overwritten from inside Windows. Restore it from the rescue USB instead.'
    }
    if (-not (Test-Path -LiteralPath $ImageFile -PathType Leaf)) { return 'Choose the image file to restore.' }
    try { $need = [DRImgJob]::ReadHeader($ImageFile) } catch { return $_.Exception.Message }
    if ($d.Size -lt $need -and -not $AllowSmaller) {
        return ("This drive is too small. The image needs {0} and the drive is {1}." -f (Format-ImgSize $need), (Format-ImgSize $d.Size))
    }
    $root = [IO.Path]::GetPathRoot((Resolve-Path -LiteralPath $ImageFile).Path)
    if ($root -and (Get-DiskLetters $DiskNumber) -contains $root.Substring(0, 1)) {
        return 'The image file is stored on the drive you are restoring to. Copy it to another drive first.'
    }
    $null
}

# Wipes the partition table of a non-Windows drive so raw writes are not blocked by mounted volumes.
function Initialize-RestoreTarget([int]$DiskNumber) {
    $d = Get-Disk -Number $DiskNumber
    if ($d.IsBoot -or $d.IsSystem) { throw 'Refusing to wipe the Windows drive.' }
    if ($d.IsOffline) { Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction Stop }
    if ($d.IsReadOnly) { Set-Disk -Number $DiskNumber -IsReadOnly $false -ErrorAction Stop }
    if ($d.PartitionStyle -ne 'RAW') {
        Clear-Disk -Number $DiskNumber -RemoveData -RemoveOEM -Confirm:$false -ErrorAction Stop
    }
}

function Complete-RestoreTarget([int]$DiskNumber) {
    try { Update-Disk -Number $DiskNumber -ErrorAction Stop } catch { }
    try { Set-Disk -Number $DiskNumber -IsOffline $false -ErrorAction Stop } catch { }
    Start-Sleep -Seconds 2
    # The hibernation file is left out of images, so blank its header: Windows then starts normally instead of trying to resume.
    foreach ($p in (Get-Partition -DiskNumber $DiskNumber -ErrorAction SilentlyContinue)) {
        $vol = $p.AccessPaths | Where-Object { $_ -match '^\\\\\?\\Volume\{' } | Select-Object -First 1
        if ($vol) { try { [void][DRImgJob]::ZeroFileHead($vol.TrimEnd('\'), 'hiberfil.sys') } catch { } }
    }
}

# ---------- Rescue stick locks: stick serial number and owner (master) password ----------
function Get-StickSerialHash([string]$DriveLetter) {
    # SHA-256 of the USB stick's own serial number; empty when the stick does not report one.
    try {
        $part = Get-Partition -DriveLetter $DriveLetter -ErrorAction Stop
        $disk = Get-Disk -Number $part.DiskNumber -ErrorAction Stop
        $s = ([string]$disk.SerialNumber).Trim()
        if (-not $s) { return '' }
        return (([Security.Cryptography.SHA256]::Create().ComputeHash([Text.Encoding]::UTF8.GetBytes($s.ToLowerInvariant())) | ForEach-Object { $_.ToString('X2') }) -join '')
    } catch { return '' }
}

function Test-StickSerial([string]$DriveLetter, [string]$UsbIdFile) {
    # False only when the stick is clearly a copy: it reports a serial and that serial is not the one recorded when it was made.
    if (-not (Test-Path -LiteralPath $UsbIdFile)) { return $true }
    $want = ([string](Get-Content -LiteralPath $UsbIdFile -ErrorAction SilentlyContinue | Select-Object -First 1)).Trim().ToUpperInvariant()
    if (-not $want) { return $true }
    $have = Get-StickSerialHash $DriveLetter
    if (-not $have) { return $true }
    return ($have.ToUpperInvariant() -eq $want)
}

function New-OwnerRecord([string]$Password) {
    $salt = New-Object byte[] 16
    $rng = [Security.Cryptography.RandomNumberGenerator]::Create(); $rng.GetBytes($salt); $rng.Dispose()
    $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 100000)
    $hash = $kdf.GetBytes(32); $kdf.Dispose()
    return ((($salt | ForEach-Object { $_.ToString('X2') }) -join '') + ':' + (($hash | ForEach-Object { $_.ToString('X2') }) -join ''))
}

function Test-OwnerRecord([string]$Password, [string]$Record) {
    try {
        $parts = $Record.Trim().Split(':')
        if ($parts.Count -ne 2) { return $false }
        $salt = New-Object byte[] 16
        for ($i = 0; $i -lt 16; $i++) { $salt[$i] = [Convert]::ToByte($parts[0].Substring($i * 2, 2), 16) }
        $kdf = New-Object Security.Cryptography.Rfc2898DeriveBytes($Password, $salt, 100000)
        $hash = $kdf.GetBytes(32); $kdf.Dispose()
        $mine = (($hash | ForEach-Object { $_.ToString('X2') }) -join '')
        return ($mine -eq $parts[1].ToUpperInvariant())
    } catch { return $false }
}
