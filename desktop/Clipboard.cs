// A short-lived, single-operation STA for the local desktop process.
// Read never accepts a path. Write uses only validated basenames in a new
// directory owned by this profile, outside the normal SyncDesk share.
using System;
using System.Collections.Generic;
using System.Drawing;
using System.Drawing.Imaging;
using System.IO;
using System.Net;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.RegularExpressions;
using System.Web.Script.Serialization;
using System.Windows.Forms;
using Microsoft.Win32.SafeHandles;

internal static class DeskClipboard {
    const int MaxBytes = 12 * 1024 * 1024;
    // A 16 MP RGBA image plus PNG filters and compression overhead.
    const int MaxChatBytes = 68 * 1024 * 1024;
    const int MaxText = 512 * 1024;
    const int MaxItems = 16;
    const string TooBig = "剪贴板图片或文件合计不能超过 12 MiB，请直接发送文件";
    const string BadPath = "仅支持剪贴板中的本地普通文件，文件夹或链接请使用文件管理器传输";
    const string BadImage = "无法识别剪贴板图片，请重新复制";
    const string TooManyPixels = "剪贴板图片过大，请选择边长不超过 8192、总像素不超过 16777216 的图片";
    const string BadData = "无法识别该剪贴板内容";
    static readonly UTF8Encoding Utf8 = new UTF8Encoding(false, true);
    internal static readonly JavaScriptSerializer Json = new JavaScriptSerializer {
        MaxJsonLength = 18 * 1024 * 1024, RecursionLimit = 8
    };
    public sealed class Item {
        public string name { get; set; }
        public string data { get; set; }
    }
    public sealed class Payload {
        public string kind { get; set; }
        public string text { get; set; }
        public string data { get; set; }
        public Item[] files { get; set; }
    }

    static void Check(bool condition, string message) {
        if (!condition) throw new InvalidDataException(message);
    }
    static string Text(string value) {
        Check(!String.IsNullOrEmpty(value) && value.IndexOf('\0') < 0, "剪贴板中没有可用的文字");
        Check(Utf8.GetByteCount(value) <= MaxText, "剪贴板文字超过 512 KiB，请保存为文件后发送");
        return value;
    }
    static string HtmlText(string html) {
        Check(!String.IsNullOrEmpty(html) && html.Length <= MaxText * 4, "剪贴板网页内容为空或过大");
        const string start = "<!--StartFragment-->", end = "<!--EndFragment-->";
        int a = html.IndexOf(start, StringComparison.OrdinalIgnoreCase);
        int b = html.IndexOf(end, StringComparison.OrdinalIgnoreCase);
        if (a >= 0 && b >= a + start.Length) html = html.Substring(a + start.Length, b - a - start.Length);
        // CF_HTML-only fallback. Never attach it to the DOM or load external data.
        var wait = TimeSpan.FromMilliseconds(250);
        var options = RegexOptions.IgnoreCase | RegexOptions.Singleline;
        html = Regex.Replace(html, @"<(style|script|head)\b.*?</\1\s*>", "", options, wait);
        html = Regex.Replace(html, @"<br\s*/?>|</(p|div|li|tr)\s*>", "\r\n", options, wait);
        return Text(WebUtility.HtmlDecode(Regex.Replace(html, "<[^>]*>", "", options, wait)).Trim());
    }
    static byte[] Decode(string value, int limit) {
        Check(value != null && value.Length % 4 == 0, BadData);
        Check(value.Length <= ((limit + 2) / 3) * 4, TooBig);
        byte[] bytes = Convert.FromBase64String(value);
        Check(bytes.Length <= limit, TooBig);
        Check(Convert.ToBase64String(bytes) == value, BadData);
        return bytes;
    }
    static void Dimensions(int width, int height) {
        Check(width > 0 && height > 0 && width <= 8192 && height <= 8192 &&
            (long)width * height <= 16777216, TooManyPixels);
    }
    static int BigInt(byte[] data, int i) {
        return (data[i] << 24) | (data[i+1] << 16) | (data[i+2] << 8) | data[i+3];
    }
    static Bitmap AsBitmap(byte[] png) {
        Check(png.Length >= 33 && BitConverter.ToUInt64(png, 0) == 0x0a1a0a0d474e5089UL &&
            BigInt(png, 8) == 13 && BigInt(png, 12) == 0x49484452, BadImage);
        int width = BigInt(png, 16), height = BigInt(png, 20);
        Dimensions(width, height);
        using (var stream = new MemoryStream(png, false))
        using (var image = Image.FromStream(stream, false, true)) {
            Check(image.Width == width && image.Height == height, BadImage);
            // Redrawing via new Bitmap(image) premultiplies alpha and can
            // round individual colour channels on every clipboard hop.
            return (Bitmap)image.Clone();
        }
    }

    // A mapped network drive or any reparse point in the chain is unsuitable
    // even when the selected leaf looks ordinary. Check again on the handle.
    [StructLayout(LayoutKind.Sequential)]
    struct Info {
        internal uint attributes;
        internal System.Runtime.InteropServices.ComTypes.FILETIME created, accessed, modified;
        internal uint volume, sizeHigh, sizeLow, links, indexHigh, indexLow;
    }
    [DllImport("kernel32.dll", CharSet = CharSet.Unicode)]
    static extern uint GetFinalPathNameByHandle(SafeFileHandle handle, StringBuilder buffer, uint size, uint flags);
    [DllImport("kernel32.dll")]
    static extern bool GetFileInformationByHandle(SafeFileHandle handle, out Info info);
    static void ValidateName(string name) {
        Check(!String.IsNullOrEmpty(name) && name.Length <= 245 &&
            !name.StartsWith(".syncdesk-", StringComparison.OrdinalIgnoreCase) &&
            !Regex.IsMatch(name, @"[<>:""/\\|?*\x00-\x1f\u202a-\u202e\u2066-\u2069]|[. ]$") &&
            !Regex.IsMatch(name, @"^(con|prn|aux|nul|conin\$|conout\$|com[\d¹²³]|lpt[\d¹²³]) *(?:\.|$)",
                RegexOptions.IgnoreCase | RegexOptions.CultureInvariant), "剪贴板中的文件名无效");
    }
    static void CheckPath(string full, bool directory) {
        Check(full != null && Regex.IsMatch(full, @"^[A-Za-z]:\\") && full.Length < 260, BadPath);
        string current = full.Substring(0, 3);
        var type = new DriveInfo(current).DriveType;
        Check(type == DriveType.Fixed || type == DriveType.Removable ||
            type == DriveType.Ram || type == DriveType.CDRom, BadPath);
        foreach (string part in full.Substring(3).Split('\\')) {
            ValidateName(part);
            current = Path.Combine(current, part);
            var attr = File.GetAttributes(current);
            Check((attr & (FileAttributes.ReparsePoint | FileAttributes.Device | FileAttributes.Offline)) == 0
                && attr.HasFlag(FileAttributes.Directory) == (directory || current != full), BadPath);
        }
    }
    static void CheckHandle(FileStream file, string full) {
        var resolved = new StringBuilder(512);
        Info info;
        var handle = file.SafeFileHandle;
        uint count = GetFinalPathNameByHandle(handle, resolved, (uint)resolved.Capacity, 0);
        Check(count > 0 && count < resolved.Capacity &&
            String.Equals(resolved.ToString(), @"\\?\" + full, StringComparison.OrdinalIgnoreCase)
            && GetFileInformationByHandle(handle, out info) && info.links == 1 &&
            (info.attributes & (uint)FileAttributes.ReparsePoint) == 0, BadPath);
    }
    static void AddName(HashSet<string> names, string name) {
        ValidateName(name);
        Check(!Regex.IsMatch(name, @"\.(lnk|url|scf)$", RegexOptions.IgnoreCase), BadPath);
        Check(names.Add(name), "剪贴板中有同名文件，请分开复制");
    }
    static Item[] ReadFiles(string[] paths) {
        Check(paths != null && paths.Length > 0 && paths.Length <= MaxItems, "剪贴板一次支持 1 至 16 个文件");
        var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var items = new List<Item>();
        int remaining = MaxBytes;
        foreach (string path in paths) {
            CheckPath(path, false);
            string name = Path.GetFileName(path);
            AddName(names, name);
            using (var file = File.Open(path, FileMode.Open, FileAccess.Read, FileShare.Read)) {
                CheckHandle(file, path);
                Check(file.Length <= remaining, TooBig);
                byte[] bytes = new byte[(int)file.Length];
                int n = 0;
                while (n < bytes.Length) {
                    int read = file.Read(bytes, n, bytes.Length - n);
                    Check(read > 0, "剪贴板文件已发生变化，请重新复制");
                    n += read;
                }
                remaining -= n;
                items.Add(new Item { name = name, data = Convert.ToBase64String(bytes) });
            }
        }
        return items.ToArray();
    }

    static void RemoveCache(string path) {
        // Only unlink individual regular files. Never follow links or descend
        // into subdirectories introduced by another application.
        try {
            CheckPath(path, true);
            foreach (var entry in Directory.EnumerateFiles(path)) {
                CheckPath(entry, false);
                File.Delete(entry);
            }
            Directory.Delete(path, false);
        } catch (IOException) { } catch (UnauthorizedAccessException) { } catch (InvalidDataException) { }
    }
    static void Cleanup(string root) {
        CheckPath(root, true);
        foreach (var old in Directory.EnumerateDirectories(root)) {
            Guid id;
            if (Guid.TryParseExact(Path.GetFileName(old), "N", out id) &&
                !File.GetAttributes(old).HasFlag(FileAttributes.ReparsePoint) &&
                Directory.GetLastWriteTimeUtc(old) < DateTime.UtcNow.AddDays(-1)) RemoveCache(old);
        }
    }
    static string Stage(string profile, Item[] items) {
        Check(items != null && items.Length > 0 && items.Length <= MaxItems, "剪贴板一次支持 1 至 16 个文件");
        CheckPath(profile, true);
        string root = Path.Combine(profile, "ClipboardFiles");
        if (!Directory.Exists(root)) Directory.CreateDirectory(root);
        Cleanup(root);
        string folder = Path.Combine(root, Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(folder);
        try {
            CheckPath(folder, true);
            var names = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
            int remaining = MaxBytes;
            foreach (var item in items) {
                Check(item != null, BadData);
                AddName(names, item.name);
                byte[] bytes = Decode(item.data, remaining);
                remaining -= bytes.Length;
                string file = Path.Combine(folder, item.name);
                Check(file.Length < 260, "剪贴板文件名过长，请直接发送文件");
                using (var output = File.Open(file, FileMode.CreateNew, FileAccess.Write, FileShare.None)) {
                    CheckHandle(output, file);
                    output.Write(bytes, 0, bytes.Length);
                }
            }
            return folder;
        } catch { RemoveCache(folder); throw; }
    }

    // PNG is a custom Win32 clipboard format. Read its bytes directly rather
    // than asking WinForms to deserialize an arbitrary managed object.
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern uint RegisterClipboardFormat(string format);
    [DllImport("user32.dll")] static extern bool OpenClipboard(IntPtr owner);
    [DllImport("user32.dll")] static extern bool CloseClipboard();
    [DllImport("user32.dll")] static extern IntPtr GetClipboardData(uint format);
    [DllImport("user32.dll")] static extern uint GetClipboardSequenceNumber();
    [DllImport("kernel32.dll")] static extern UIntPtr GlobalSize(IntPtr handle);
    [DllImport("kernel32.dll")] static extern IntPtr GlobalLock(IntPtr handle);
    [DllImport("kernel32.dll")] static extern bool GlobalUnlock(IntPtr handle);
    static byte[] NativeBytes(uint format, int limit) {
        if (format == 0 || !OpenClipboard(IntPtr.Zero)) return null;
        try {
            var handle = GetClipboardData(format);
            if (handle == IntPtr.Zero) return null;
            ulong size = GlobalSize(handle).ToUInt64();
            Check(size <= (ulong)limit, TooBig);
            var ptr = GlobalLock(handle);
            if (ptr == IntPtr.Zero) return null;
            try {
                byte[] bytes = new byte[(int)size];
                Marshal.Copy(ptr, bytes, 0, bytes.Length);
                return bytes;
            } finally { GlobalUnlock(handle); }
        } finally { CloseClipboard(); }
    }
    static byte[] NativePng() {
        return NativeBytes(RegisterClipboardFormat("PNG"), MaxBytes);
    }
    static byte[] Encode(Image image, int limit = MaxBytes) {
        Dimensions(image.Width, image.Height);
        using (var stream = new MemoryStream()) {
            image.Save(stream, ImageFormat.Png);
            Check(stream.Length <= limit, TooBig);
            return stream.ToArray();
        }
    }

    // Local paste stays in the short-lived helper. Prefer PNG, then an
    // explicit RGBA DIBV5, before GDI can discard the alpha channel.
    internal static byte[] ChatPng(byte[] png) {
        Check(png.Length <= MaxChatBytes, TooBig);
        using (var image = AsBitmap(png)) return Encode(image, MaxChatBytes);
    }
    internal static byte[] ChatDib(byte[] dib) {
        Check(dib != null && dib.Length >= 40 && dib.Length <= MaxChatBytes, BadImage);
        int header = BitConverter.ToInt32(dib, 0);
        int width = BitConverter.ToInt32(dib, 4), height = BitConverter.ToInt32(dib, 8);
        Check(header >= 40 && header <= dib.Length && height != Int32.MinValue, BadImage);
        int rows = Math.Abs(height);
        Dimensions(width, rows);
        // Only read direct, unpaletted BGR/BGRA arrays. Classic BI_RGB has an
        // unused high byte that must not silently make the image transparent.
        if ((header != 40 && header != 124) || BitConverter.ToUInt16(dib, 12) != 1 ||
            BitConverter.ToUInt32(dib, 32) != 0 ||
            (header == 124 && BitConverter.ToUInt32(dib, 116) != 0))
            return null;
        int bits = BitConverter.ToUInt16(dib, 14);
        uint compression = BitConverter.ToUInt32(dib, 16);
        PixelFormat format;
        if (bits == 32 && compression == 3 && header == 124 &&
            BitConverter.ToUInt32(dib, 40) == 0xff0000 &&
            BitConverter.ToUInt32(dib, 44) == 0xff00 &&
            BitConverter.ToUInt32(dib, 48) == 0xff &&
            BitConverter.ToUInt32(dib, 52) == 0xff000000)
            format = PixelFormat.Format32bppArgb;
        else if (bits == 32 && compression == 0) format = PixelFormat.Format32bppRgb;
        else if (bits == 24 && compression == 0) format = PixelFormat.Format24bppRgb;
        else return null;
        int stride = (width * bits + 31) / 32 * 4;
        Check(dib.Length >= header + stride * rows, BadImage);
        var pinned = GCHandle.Alloc(dib, GCHandleType.Pinned);
        try {
            int first = header + (height > 0 ? stride * (rows - 1) : 0);
            using (var image = new Bitmap(width, rows, height > 0 ? -stride : stride,
                format, IntPtr.Add(pinned.AddrOfPinnedObject(), first)))
                return Encode(image, MaxChatBytes);
        } finally { pinned.Free(); }
    }
    static int ChatImage(string sequence) {
        uint expected;
        if (!UInt32.TryParse(sequence, out expected) || expected != GetClipboardSequenceNumber())
            return 3;
        try {
            var png = NativeBytes(RegisterClipboardFormat("PNG"), MaxChatBytes)
                ?? NativeBytes(RegisterClipboardFormat("image/png"), MaxChatBytes);
            byte[] bytes;
            if (png != null) bytes = ChatPng(png);
            else {
                // CF_DIBV5 and CF_DIB are synthesized by Windows for CF_BITMAP.
                // Bound the dimensions before asking GDI+ for an opaque bitmap.
                bytes = ChatDib(NativeBytes(17, MaxChatBytes) ?? NativeBytes(8, MaxChatBytes));
                if (bytes == null) {
                    if (expected != GetClipboardSequenceNumber()) return 3;
                    using (var image = Clipboard.GetImage()) {
                        Check(image != null, BadImage);
                        bytes = Encode(image, MaxChatBytes);
                    }
                }
            }
            if (expected != GetClipboardSequenceNumber()) return 3;
            using (var output = Console.OpenStandardOutput())
                output.Write(bytes, 0, bytes.Length);
            return 0;
        } catch (InvalidDataException error) {
            return error.Message == TooBig || error.Message == TooManyPixels ? 2 : 1;
        } catch (Exception) { return 1; }
    }
    internal static object Read(IDataObject clip, Func<byte[]> png) {
        if (clip == null || clip.GetFormats(false).Length == 0)
            throw new InvalidDataException("对方剪贴板为空");
        if (clip.GetDataPresent(DataFormats.FileDrop, false))
            return new { kind = "files", files = ReadFiles(clip.GetData(DataFormats.FileDrop, false) as string[]) };
        if (clip.GetDataPresent("PNG", false)) {
            byte[] raw = png();
            if (raw != null) {
                using (var image = AsBitmap(raw))
                    return new { kind = "image", data = Convert.ToBase64String(Encode(image)) };
            }
        }
        if (clip.GetDataPresent(DataFormats.UnicodeText)) {
            var text = clip.GetData(DataFormats.UnicodeText) as string;
            if (!String.IsNullOrEmpty(text)) return new { kind = "text", text = Text(text) };
        }
        if (clip.GetDataPresent(DataFormats.Bitmap)) {
            var image = clip.GetData(DataFormats.Bitmap) as Image;
            if (image != null) return new { kind = "image", data = Convert.ToBase64String(Encode(image)) };
        }
        if (clip.GetDataPresent(DataFormats.Html, false))
            return new { kind = "text", text = HtmlText(clip.GetData(DataFormats.Html, false) as string) };
        throw new InvalidDataException("对方剪贴板中没有支持的文字、图片或文件");
    }
    internal static void Write(string profile, Payload payload, Action<DataObject> publish) {
        Check(payload != null, BadData);
        var data = new DataObject();
        switch (payload.kind) {
            case "text":
                data.SetText(Text(payload.text), TextDataFormat.UnicodeText);
                publish(data);
                break;
            case "image":
                byte[] png = Decode(payload.data, MaxBytes);
                using (var image = AsBitmap(png))
                using (var stream = new MemoryStream(png, false)) {
                    data.SetData("PNG", false, stream);
                    data.SetImage(image);
                    publish(data);
                }
                break;
            case "files":
                string folder = Stage(profile, payload.files);
                try {
                    var paths = Array.ConvertAll(payload.files, f => Path.Combine(folder, f.name));
                    data.SetData(DataFormats.FileDrop, false, paths);
                    publish(data);
                } catch { RemoveCache(folder); throw; }
                break;
            default: throw new InvalidDataException(BadData);
        }
    }
    [DllImport("kernel32.dll")]
    private static extern IntPtr GetStdHandle(int id);

    private static string ReadPayload() {
        // Read the redirected Windows pipe directly. Console.In can stall
        // after the first block of a large image or file sent by Dart.
        var handle = new SafeFileHandle(GetStdHandle(-10), false);
        using (var input = new StreamReader(new FileStream(handle, FileAccess.Read), Utf8))
            return input.ReadToEnd();
    }

    internal static int Execute(string[] args, Func<object> read, Action<DataObject> publish) {
        Console.InputEncoding = Console.OutputEncoding = Utf8;
        try {
            if (args.Length == 1 && args[0] == "read") {
                Console.Write(Json.Serialize(read()));
            } else if (args.Length == 2 && args[0] == "write") {
                Write(args[1], Json.Deserialize<Payload>(ReadPayload()), publish);
                Console.Write("null");
            } else if (args.Length == 2 && args[0] == "cleanup") {
                Cleanup(Path.Combine(args[1], "ClipboardFiles"));
                Console.Write("null");
            } else return 1;
        } catch (InvalidDataException error) {
            Console.Write(Json.Serialize(new { error = error.Message }));
        } catch (Exception) {
            // Avoid sending paths or clipboard contents in platform errors.
            Console.Write(Json.Serialize(new { error = "无法处理 Windows 剪贴板，请重新复制后再试" }));
        }
        return 0;
    }
    [STAThread]
    public static int Main(string[] args) {
        if (args.Length == 2 && args[0] == "chat-image") return ChatImage(args[1]);
        return Execute(args, () => {
            uint before = GetClipboardSequenceNumber();
            var result = Read(Clipboard.GetDataObject(), NativePng);
            Check(before == GetClipboardSequenceNumber(), "对方剪贴板刚刚改变，请重试");
            return result;
        }, data => Clipboard.SetDataObject(data, true, 8, 40));
    }
}
