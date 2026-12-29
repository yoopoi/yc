// Compiled for .NET Framework on Windows. This separate STA owns OLE's
// drag loop so neither Flutter nor Electron waits on a shell extension.
using System;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Text;
using System.Threading.Tasks;
using System.Windows.Forms;
using IDataObject = System.Runtime.InteropServices.ComTypes.IDataObject;

[ComVisible(true), Guid("00000121-0000-0000-C000-000000000046"),
 InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
public interface IDropSource {
    [PreserveSig] int QueryContinueDrag(bool escape, uint keys);
    [PreserveSig] int GiveFeedback(uint effect);
}

[ComVisible(true), ClassInterface(ClassInterfaceType.None)]
public sealed class FileDrag : IDataObject, IDropSource {
    [DllImport("ole32.dll")]
    static extern int DoDragDrop(IDataObject data, IDropSource source, uint allowed, out uint effect);
    [DllImport("user32.dll")] static extern short GetAsyncKeyState(int key);
    [DllImport("user32.dll")] static extern int GetSystemMetrics(int index);
    [DllImport("user32.dll")] static extern IntPtr GetForegroundWindow();
    [DllImport("user32.dll")] static extern uint GetWindowThreadProcessId(IntPtr hwnd, IntPtr pid);
    [DllImport("kernel32.dll")] static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] static extern bool AttachThreadInput(uint from, uint to, bool attach);
    [DllImport("user32.dll")] static extern IntPtr WindowFromPoint(System.Drawing.Point point);
    [DllImport("user32.dll")] static extern IntPtr GetAncestor(IntPtr hwnd, int flags);
    [DllImport("ole32.dll")] static extern void ReleaseStgMedium(ref STGMEDIUM medium);
    [DllImport("shell32.dll", PreserveSig = false)]
    static extern void SHCreateStdEnumFmtEtc(uint count, [In] FORMATETC[] items, out IEnumFORMATETC result);

    const int Drop = 0x40100, Cancel = 0x40101, DefaultCursors = 0x40102;
    const int BadFormat = unchecked((int)0x80040064);
    const int Unsupported = unchecked((int)0x80040003);
    readonly IntPtr source;
    uint linkedThread;
    IDataObject rendered;
    bool failed;
    public FileDrag(IntPtr owner) { source = owner; }
    public bool Released { get; private set; }

    // OLE supplies logical button flags. The helper did not receive the
    // original WM_LBUTTONDOWN, and joining queues resets thread key state.
    // Check the physical primary button as well, including left-handed mice.
    internal static int PrimaryKey(bool swapped) { return swapped ? 2 : 1; }
    static bool PrimaryDown() {
        return GetAsyncKeyState(PrimaryKey(GetSystemMetrics(23) != 0)) < 0;
    }
    internal static bool Held(uint keys, bool primary) { return (keys & 1) != 0 || primary; }

    bool JoinSource() {
        // A background thread alone cannot capture mouse input outside its
        // window. Join only our foreground BrowserWindow's input queue while
        // the button is down, after OleRequired has initialized this STA.
        if (source == IntPtr.Zero || GetForegroundWindow() != source || !PrimaryDown())
            return false;
        uint owner = GetWindowThreadProcessId(source, IntPtr.Zero);
        if (owner == 0 || !AttachThreadInput(GetCurrentThreadId(), owner, true))
            return false;
        linkedThread = owner;
        return GetForegroundWindow() == source && PrimaryDown();
    }
    bool LeaveSource() {
        if (linkedThread == 0) return true;
        if (!AttachThreadInput(GetCurrentThreadId(), linkedThread, false)) return false;
        linkedThread = 0;
        return true;
    }

    public int QueryContinueDrag(bool escape, uint keys) {
        if (escape || failed || (source != IntPtr.Zero && GetAsyncKeyState(27) < 0)) {
            LeaveSource();
            return Cancel;
        }
        if (Held(keys, source != IntPtr.Zero && PrimaryDown())) return 0;
        // Do not leave Electron sharing the helper's queue while a target
        // calls GetData, waits for a download or handles a name conflict.
        if (!LeaveSource()) return Cancel;
        if (source != IntPtr.Zero && GetAncestor(WindowFromPoint(Cursor.Position), 2) == source)
            return Cancel;
        Released = true;
        return Drop;
    }
    public int GiveFeedback(uint effect) { return DefaultCursors; }

    const short HDrop = 15;
    public int QueryGetData(ref FORMATETC format) {
        return format.cfFormat == HDrop && format.dwAspect == DVASPECT.DVASPECT_CONTENT &&
            (format.tymed & TYMED.TYMED_HGLOBAL) != 0 ? 0 : BadFormat;
    }
    public IEnumFORMATETC EnumFormatEtc(DATADIR direction) {
        if (direction != DATADIR.DATADIR_GET) throw new NotImplementedException();
        var format = new FORMATETC { cfFormat = HDrop, dwAspect = DVASPECT.DVASPECT_CONTENT,
            lindex = -1, tymed = TYMED.TYMED_HGLOBAL };
        IEnumFORMATETC result;
        SHCreateStdEnumFmtEtc(1, new [] {format}, out result);
        return result;
    }

    public void GetData(ref FORMATETC format, out STGMEDIUM medium) {
        if (QueryGetData(ref format) != 0) throw new COMException("format", BadFormat);
        // Shell extensions may probe formats during DragEnter. Never copy a
        // remote tree until a real release over the external drop target.
        if (!Released || failed) throw new COMException("cancelled", BadFormat);
        if (rendered == null) {
            Console.WriteLine("request");
            try {
                var pending = Task.Run(() => Console.ReadLine());
                while (!pending.Wait(100)) {
                    if (source != IntPtr.Zero && GetAsyncKeyState(27) < 0)
                        throw new OperationCanceledException();
                }
                var line = pending.Result;
                if (String.IsNullOrEmpty(line)) throw new OperationCanceledException();
                var paths = Encoding.UTF8.GetString(Convert.FromBase64String(line)).Split('\0');
                var data = new DataObject();
                data.SetData(DataFormats.FileDrop, false, paths);
                rendered = data;
            } catch {
                failed = true;
                throw new COMException("cancelled", BadFormat);
            }
        }
        rendered.GetData(ref format, out medium);
    }
    public void GetDataHere(ref FORMATETC f, ref STGMEDIUM m) { throw new NotImplementedException(); }
    public int GetCanonicalFormatEtc(ref FORMATETC input, out FORMATETC output) {
        output = new FORMATETC(); return 0x40130;
    }
    public void SetData(ref FORMATETC f, ref STGMEDIUM m, bool release) {
        if (release) ReleaseStgMedium(ref m);
    }
    public int DAdvise(ref FORMATETC f, ADVF a, IAdviseSink s, out int id) { id = 0; return Unsupported; }
    public void DUnadvise(int id) { throw new COMException("unsupported", Unsupported); }
    public int EnumDAdvise(out IEnumSTATDATA a) { a = null; return Unsupported; }

    internal int Finish(bool accepted) {
        Console.WriteLine(!accepted ? "cancelled" : failed || rendered == null ? "failed" : "done");
        return accepted && (failed || rendered == null) ? 1 : 0;
    }

    [STAThread]
    static int Main(string[] args) {
        try {
            Application.OleRequired();
            var drag = new FileDrag(new IntPtr(Int64.Parse(args[0])));
            if (Console.ReadLine() != "start") return drag.Finish(false);
            try {
                if (!drag.JoinSource()) return drag.Finish(false);
                Console.WriteLine("started");
                uint effect;
                var result = DoDragDrop(drag, drag, 1, out effect);
                if (result < 0) throw new COMException();
                return drag.Finish(result == Drop && effect == 1);
            } finally {
                drag.LeaveSource();
            }
        } catch { Console.WriteLine("failed"); return 1; }
    }
}
