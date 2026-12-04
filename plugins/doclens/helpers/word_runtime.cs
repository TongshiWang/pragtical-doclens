using System;
using System.ComponentModel;
using System.Diagnostics;
using System.Runtime.InteropServices;
using System.Text;
using Microsoft.Win32.SafeHandles;

// No ROT/active-object lookup. Bind only to a window of the exact process we started.
public sealed class DocLensWordRuntime : IDisposable {
    private const uint KillOnJobClose = 0x2000;
    private const int ExtendedLimitInformation = 9;
    private SafeFileHandle job;
    public Process Process { get; private set; }

    [StructLayout(LayoutKind.Sequential)] private struct BasicLimits {
        public long PerProcessUserTimeLimit, PerJobUserTimeLimit;
        public uint LimitFlags;
        public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize;
        public uint ActiveProcessLimit;
        public UIntPtr Affinity;
        public uint PriorityClass, SchedulingClass;
    }
    [StructLayout(LayoutKind.Sequential)] private struct ExtendedLimits {
        public BasicLimits Basic;
        public ulong ReadOperationCount, WriteOperationCount, OtherOperationCount;
        public ulong ReadTransferCount, WriteTransferCount, OtherTransferCount;
        public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed;
    }
    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)] private struct StartupInfo {
        public int cb;
        public string lpReserved, lpDesktop, lpTitle;
        public int dwX, dwY, dwXSize, dwYSize, dwXCountChars, dwYCountChars, dwFillAttribute, dwFlags;
        public short wShowWindow, cbReserved2;
        public IntPtr lpReserved2, hStdInput, hStdOutput, hStdError;
    }
    [StructLayout(LayoutKind.Sequential)] private struct ProcessInfo {
        public IntPtr process, thread;
        public int pid, tid;
    }
    [DllImport("kernel32.dll", SetLastError = true)] private static extern SafeFileHandle CreateJobObject(IntPtr attributes, string name);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool SetInformationJobObject(SafeFileHandle job, int kind, ref ExtendedLimits info, uint length);
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode, SetLastError = true)] private static extern bool CreateProcess(string app, StringBuilder command, IntPtr proc, IntPtr thread, bool inherit, uint flags, IntPtr env, string directory, ref StartupInfo info, out ProcessInfo child);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern bool AssignProcessToJobObject(SafeFileHandle job, IntPtr proc);
    [DllImport("kernel32.dll", SetLastError = true)] private static extern uint ResumeThread(IntPtr thread);
    [DllImport("kernel32.dll")] private static extern bool TerminateProcess(IntPtr proc, uint code);
    [DllImport("kernel32.dll")] private static extern bool CloseHandle(IntPtr handle);

    private delegate bool EnumCallback(IntPtr hwnd, IntPtr arg);
    [DllImport("user32.dll")] private static extern bool EnumWindows(EnumCallback callback, IntPtr arg);
    [DllImport("user32.dll")] private static extern bool EnumChildWindows(IntPtr hwnd, EnumCallback callback, IntPtr arg);
    [DllImport("user32.dll")] private static extern uint GetWindowThreadProcessId(IntPtr hwnd, out uint pid);
    [DllImport("user32.dll", CharSet = CharSet.Unicode)] private static extern int GetClassName(IntPtr hwnd, StringBuilder name, int max);
    [DllImport("user32.dll")] private static extern bool ShowWindowAsync(IntPtr hwnd, int show);
    [DllImport("oleacc.dll")] private static extern int AccessibleObjectFromWindow(IntPtr hwnd, uint objectId, ref Guid iid, [MarshalAs(UnmanagedType.IDispatch)] out object value);

    public DocLensWordRuntime(string exe) {
        job = CreateJobObject(IntPtr.Zero, null);
        try {
            if (job.IsInvalid) throw new Win32Exception();
            var limits = new ExtendedLimits();
            limits.Basic.LimitFlags = KillOnJobClose;
            if (!SetInformationJobObject(job, ExtendedLimitInformation, ref limits, (uint)Marshal.SizeOf(limits))) throw new Win32Exception();
            var startup = new StartupInfo { cb = Marshal.SizeOf(typeof(StartupInfo)), dwFlags = 1, wShowWindow = 0 };
            ProcessInfo child;
            // /w: new instance with a blank document for NativeOM. /a: no user's template/add-ins.
            if (!CreateProcess(exe, new StringBuilder("\"" + exe + "\" /w /a /q"), IntPtr.Zero, IntPtr.Zero,
                    false, 4, IntPtr.Zero, null, ref startup, out child)) throw new Win32Exception();
            try {
                if (!AssignProcessToJobObject(job, child.process)) throw new Win32Exception();
                Process = System.Diagnostics.Process.GetProcessById(child.pid);
                // Hold a real process handle, so this identity cannot recycle during HWND lookup.
                if (Process.Handle == IntPtr.Zero) throw new Win32Exception();
                if (ResumeThread(child.thread) == UInt32.MaxValue) throw new Win32Exception();
            } catch {
                TerminateProcess(child.process, 1);
                throw;
            } finally {
                CloseHandle(child.thread);
                CloseHandle(child.process);
            }
        } catch {
            Dispose();
            throw;
        }
    }

    public object FindWindow() {
        if (Process.HasExited) throw new InvalidOperationException("Private Word exited before binding");
        uint pid = (uint)Process.Id;
        object result = null;
        var name = new StringBuilder(64);
        EnumWindows((root, _) => {
            uint owner;
            GetWindowThreadProcessId(root, out owner);
            if (owner != pid) return true;
            GetClassName(root, name, name.Capacity);
            if (name.ToString() != "OpusApp") return true;
            ShowWindowAsync(root, 0);
            EnumChildWindows(root, (hwnd, arg) => {
                GetWindowThreadProcessId(hwnd, out owner);
                if (owner != pid) return true;
                GetClassName(hwnd, name, name.Capacity);
                if (name.ToString() != "_WwG") return true;
                var iid = new Guid("00020400-0000-0000-C000-000000000046");
                var hr = AccessibleObjectFromWindow(hwnd, 0xFFFFFFF0, ref iid, out result);
                if (hr != 0) result = null;
                return result == null;
            }, IntPtr.Zero);
            return result == null;
        }, IntPtr.Zero);
        return result;
    }

    public void Dispose() {
        if (job != null) { job.Dispose(); job = null; }
        if (Process != null) {
            try { Process.WaitForExit(2000); }
            finally { Process.Dispose(); Process = null; }
        }
    }
}
