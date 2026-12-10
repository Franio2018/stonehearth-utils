// Walks another process's address space with VirtualQueryEx and sums it up.
// Read-only: it only asks Windows how the memory is laid out, it never reads
// the memory itself.
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

public static class NativeMap
{
    [StructLayout(LayoutKind.Sequential)]
    struct MEMORY_BASIC_INFORMATION
    {
        public IntPtr BaseAddress;
        public IntPtr AllocationBase;
        public uint AllocationProtect;
        public IntPtr RegionSize;
        public uint State;
        public uint Protect;
        public uint Type;
    }

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr OpenProcess(uint access, bool inherit, int pid);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern bool CloseHandle(IntPtr handle);

    [DllImport("kernel32.dll", SetLastError = true)]
    static extern IntPtr VirtualQueryEx(IntPtr process, IntPtr address, out MEMORY_BASIC_INFORMATION info, IntPtr length);

    const uint PROCESS_QUERY_INFORMATION = 0x0400;
    const uint MEM_COMMIT = 0x1000, MEM_RESERVE = 0x2000;
    const uint MEM_PRIVATE = 0x20000, MEM_MAPPED = 0x40000, MEM_IMAGE = 0x1000000;
    const uint PAGE_EXECUTE_ANY = 0xF0, PAGE_GUARD = 0x100;

    public class Snapshot
    {
        public long PrivateCommit, MappedCommit, ImageCommit, Reserved, PrivateExec;
        public int PrivateAllocations;
        // committed private memory per allocation, by allocation size class
        public long[] ClassBytes = new long[5];
        public int[] ClassCount = new int[5];
        // allocation size (committed bytes, rounded to 64 KB) -> count
        public Dictionary<long, int> Sizes = new Dictionary<long, int>();
    }

    // <64 KB, 64 KB-1 MB, 1-16 MB, 16-256 MB, >=256 MB
    static int SizeClass(long bytes)
    {
        if (bytes < 64L << 10) return 0;
        if (bytes < 1L << 20) return 1;
        if (bytes < 16L << 20) return 2;
        if (bytes < 256L << 20) return 3;
        return 4;
    }

    public static Snapshot Take(int pid)
    {
        IntPtr h = OpenProcess(PROCESS_QUERY_INFORMATION, false, pid);
        if (h == IntPtr.Zero)
            throw new System.ComponentModel.Win32Exception(Marshal.GetLastWin32Error());
        try
        {
            var s = new Snapshot();
            // committed private bytes per allocation (AllocationBase)
            var perAllocation = new Dictionary<long, long>();
            long address = 0;
            long max = IntPtr.Size == 8 ? 0x7FFFFFFFFFFFL : 0x7FFFFFFFL;
            var size = (IntPtr)Marshal.SizeOf(typeof(MEMORY_BASIC_INFORMATION));
            while (address < max)
            {
                MEMORY_BASIC_INFORMATION mbi;
                if (VirtualQueryEx(h, (IntPtr)address, out mbi, size) == IntPtr.Zero)
                    break;
                long regionSize = mbi.RegionSize.ToInt64();
                if (regionSize <= 0)
                    break;
                if (mbi.State == MEM_COMMIT)
                {
                    if (mbi.Type == MEM_PRIVATE)
                    {
                        s.PrivateCommit += regionSize;
                        if ((mbi.Protect & PAGE_EXECUTE_ANY) != 0 && (mbi.Protect & PAGE_GUARD) == 0)
                            s.PrivateExec += regionSize;
                        long b = mbi.AllocationBase.ToInt64();
                        long sofar;
                        perAllocation.TryGetValue(b, out sofar);
                        perAllocation[b] = sofar + regionSize;
                    }
                    else if (mbi.Type == MEM_MAPPED) s.MappedCommit += regionSize;
                    else if (mbi.Type == MEM_IMAGE) s.ImageCommit += regionSize;
                }
                else if (mbi.State == MEM_RESERVE)
                {
                    s.Reserved += regionSize;
                }
                address = mbi.BaseAddress.ToInt64() + regionSize;
            }
            foreach (var bytes in perAllocation.Values)
            {
                s.PrivateAllocations++;
                int c = SizeClass(bytes);
                s.ClassBytes[c] += bytes;
                s.ClassCount[c]++;
                long rounded = ((bytes + 0xFFFF) >> 16) << 16;
                int n;
                s.Sizes.TryGetValue(rounded, out n);
                s.Sizes[rounded] = n + 1;
            }
            return s;
        }
        finally
        {
            CloseHandle(h);
        }
    }
}
