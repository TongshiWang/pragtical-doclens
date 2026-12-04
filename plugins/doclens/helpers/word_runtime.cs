using System;
using System.Collections.Generic;
using System.ComponentModel;
using System.Diagnostics;
using System.IO;
using System.IO.Compression;
using System.Runtime.InteropServices;
using System.Text;
using System.Xml;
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

// Prove only a detached prefix. The caller separately verifies the physical
// boundary in Word, and must use the repaired preview for an unproven prefix.
public static class DocLensWordCover {
    private const int MaxPart = 16 * 1024 * 1024;
    private const string Word = "http://schemas.openxmlformats.org/wordprocessingml/2006/main";
    private const string Package = "http://schemas.openxmlformats.org/package/2006/relationships";
    private const string OfficeRel = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/officeDocument";
    private static readonly HashSet<string> Unsafe = new HashSet<string>(StringComparer.Ordinal) {
        "fldChar", "instrText", "delInstrText", "fldSimple", "altChunk", "subDoc", "dataBinding",
        "ins", "del", "delText", "moveFrom", "moveTo", "moveFromRangeStart", "moveFromRangeEnd",
        "moveToRangeStart", "moveToRangeEnd", "cellIns", "cellDel", "cellMerge", "conflictIns", "conflictDel",
        "footnoteReference", "endnoteReference", "commentReference", "commentRangeStart", "commentRangeEnd",
        "annotationRef", "headerReference", "footerReference"
    };

    private static ZipArchiveEntry UniquePart(ZipArchive zip, string name) {
        ZipArchiveEntry match = null;
        foreach (var entry in zip.Entries) {
            if (!String.Equals(entry.FullName, name, StringComparison.OrdinalIgnoreCase)) continue;
            if (match != null || entry.FullName != name || entry.Length > MaxPart) return null;
            match = entry;
        }
        return match;
    }

    private static bool HasMainRelationship(XmlReader reader) {
        if (reader.MoveToContent() != XmlNodeType.Element || reader.LocalName != "Relationships" || reader.NamespaceURI != Package)
            return false;
        bool found = false;
        while (reader.Read()) {
            if (reader.NodeType != XmlNodeType.Element) continue;
            if (reader.Depth != 1 || reader.LocalName != "Relationship" || reader.NamespaceURI != Package) return false;
            var type = reader.GetAttribute("Type");
            if (type == null || !type.EndsWith("/officeDocument", StringComparison.OrdinalIgnoreCase)) continue;
            var target = reader.GetAttribute("Target");
            var mode = reader.GetAttribute("TargetMode");
            if (found || type != OfficeRel || (target != "word/document.xml" && target != "/word/document.xml") ||
                    (!String.IsNullOrEmpty(mode) && mode != "Internal")) return false;
            found = true;
        }
        return found;
    }

    private static bool HasDetachedPrefix(XmlReader reader) {
        if (reader.MoveToContent() != XmlNodeType.Element || reader.LocalName != "document" || reader.NamespaceURI != Word)
            return false;
        bool body = false, paragraph = false, props = false, propsSeen = false;
        bool section = false, sectionOpen = false, typeSeen = false;
        while (reader.Read()) {
            int depth = reader.Depth;
            if (reader.NodeType == XmlNodeType.EndElement) {
                if (depth == 2 && body) {
                    // The closing paragraph can still contain runs after its
                    // pPr/sectPr: prove all of it, then never read the next one.
                    if (section) return true;
                    paragraph = props = propsSeen = false;
                } else if (depth == 4 && reader.LocalName == "sectPr") sectionOpen = false;
                else if (depth == 3) props = false;
                else if (depth <= 1 && body) return false;
                continue;
            }
            if (reader.NodeType != XmlNodeType.Element) continue;
            var local = reader.LocalName;
            bool word = reader.NamespaceURI == Word;
            if (local == "AlternateContent" || Unsafe.Contains(local) || (word &&
                    (local.EndsWith("Change", StringComparison.Ordinal) ||
                     local.StartsWith("customXmlInsRange", StringComparison.Ordinal) ||
                     local.StartsWith("customXmlDelRange", StringComparison.Ordinal) ||
                     local.StartsWith("customXmlMove", StringComparison.Ordinal)))) return false;
            if (depth == 1) {
                if (word && local == "body" && !reader.IsEmptyElement) body = true;
                else if (!word || local != "background") return false;
            } else if (body && depth == 2) {
                if (!word || (local != "p" && local != "tbl")) return false;
                paragraph = local == "p" && !reader.IsEmptyElement;
            } else if (body && word) {
                if (depth == 3 && paragraph && local == "pPr") {
                    if (propsSeen) return false;
                    propsSeen = true;
                    props = !reader.IsEmptyElement;
                } else if (local == "sectPr") {
                    if (depth != 4 || !props || section) return false;
                    section = true;
                    sectionOpen = !reader.IsEmptyElement;
                } else if (sectionOpen && local == "type") {
                    if (depth != 5 || typeSeen || reader.GetAttribute("val", Word) != "nextPage") return false;
                    typeSeen = true;
                }
            }
        }
        return false;
    }

    public static bool IsDetached(string path) {
        var settings = new XmlReaderSettings {
            DtdProcessing = DtdProcessing.Prohibit,
            XmlResolver = null,
            MaxCharactersInDocument = MaxPart,
            IgnoreWhitespace = true
        };
        using (var zip = ZipFile.OpenRead(path)) {
            var rel = UniquePart(zip, "_rels/.rels");
            var document = UniquePart(zip, "word/document.xml");
            if (rel == null || document == null) return false;
            using (var stream = rel.Open())
            using (var reader = XmlReader.Create(stream, settings)) {
                if (!HasMainRelationship(reader)) return false;
            }
            using (var stream = document.Open())
            using (var reader = XmlReader.Create(stream, settings)) return HasDetachedPrefix(reader);
        }
    }
}
