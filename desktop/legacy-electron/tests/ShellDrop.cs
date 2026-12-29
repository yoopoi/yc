// Test-only entry point, deliberately omitted from the product executable.
// Uses the actual Windows shell IDropTarget for a scratch directory.
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Runtime.InteropServices.ComTypes;
using System.Windows.Forms;
using IDataObject = System.Runtime.InteropServices.ComTypes.IDataObject;

internal static class ShellDropTest {
    [ComImport, Guid("43826D1E-E718-42EE-BC55-A1E261C37BFE"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItem {
        void BindToHandler(IntPtr bc, ref Guid handler, ref Guid iid, out IDropTarget target);
    }
    [ComImport, Guid("00000122-0000-0000-C000-000000000046"),
     InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IDropTarget {
        void DragEnter(IDataObject data, uint keys, long position, ref uint effect);
        void DragOver(uint keys, long position, ref uint effect);
        void DragLeave();
        void Drop(IDataObject data, uint keys, long position, ref uint effect);
    }
    [DllImport("shell32.dll", CharSet=CharSet.Unicode, PreserveSig=false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr bc, ref Guid iid, out IShellItem item);

    [STAThread]
    static int Main() {
        try {
            Application.OleRequired();
            var destination = Environment.GetEnvironmentVariable("SYNCDESK_TEST_DROP_TARGET");
            if (Console.ReadLine() != "start" || !Directory.Exists(destination)) return 2;
            // Model the first OLE callback after attaching a new input queue,
            // plus cancellation, normal release, and swapped mouse buttons.
            if (FileDrag.PrimaryKey(false) != 1 || FileDrag.PrimaryKey(true) != 2 ||
                !FileDrag.Held(0, true) || !FileDrag.Held(1, false) ||
                FileDrag.Held(0, false)) return 3;
            var cancel = new FileDrag(IntPtr.Zero);
            if (cancel.QueryContinueDrag(false, 1) != 0 ||
                cancel.QueryContinueDrag(true, 1) != 0x40101 || cancel.Released) return 4;
            var data = new FileDrag(IntPtr.Zero);
            var shellId = typeof(IShellItem).GUID;
            var targetId = typeof(IDropTarget).GUID;
            var handler = new Guid("3981E225-F559-11D3-8E3A-00C04F6837D5");
            IShellItem item;
            SHCreateItemFromParsingName(destination, IntPtr.Zero, ref shellId, out item);
            IDropTarget target;
            item.BindToHandler(IntPtr.Zero, ref handler, ref targetId, out target);
            uint effect = 1;
            Console.WriteLine("started");
            target.DragEnter(data, 1, 0, ref effect);
            Console.Error.WriteLine("DragEnter = " + effect);
            target.DragOver(1, 0, ref effect);
            Console.Error.WriteLine("DragOver = " + effect);
            if (data.QueryContinueDrag(false, 0) != 0x40100 || !data.Released) return 5;
            target.Drop(data, 0, 0, ref effect);
            Console.Error.WriteLine("Drop = " + effect);
            return data.Finish(effect == 1);
        } catch (Exception e) {
            Console.Error.WriteLine(e);
            Console.WriteLine("failed");
            return 1;
        }
    }
}
