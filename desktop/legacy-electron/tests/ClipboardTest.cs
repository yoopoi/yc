// Test-only entry point. WinForms DataObject holds the clipboard in memory.
// No system clipboard read/write is made, even when a test fails.
using System;
using System.Drawing;
using System.IO;
using System.Text;
using System.Windows.Forms;

internal static class ClipboardTest {
    static string PathFor(string file) {
        return Path.Combine(Path.GetDirectoryName(typeof(ClipboardTest).Assembly.Location), file);
    }
    static object Read() {
        var clip = new DataObject();
        var input = File.ReadAllLines(PathFor("sample.txt"), Encoding.UTF8);
        switch (input[0]) {
            case "empty": break;
            case "html":
                clip.SetText("Version:1.0\r\n<html><head>Ignore me</head><!--StartFragment-->" +
                    "<p>跨设备 &amp; 文字<br>保留换行</p><script>ignored()</script>" +
                    "<!--EndFragment--></html>", TextDataFormat.Html);
                break;
            case "rich":
                clip.SetText("<p>网页格式</p>", TextDataFormat.Html);
                clip.SetText("中文 #1\n中文 #2", TextDataFormat.UnicodeText);
                break;
            case "files":
                clip.SetData(DataFormats.FileDrop, false, Slice(input));
                break;
            case "bitmap":
                using (var image = new Bitmap(4, 5)) {
                    image.SetPixel(0, 0, Color.FromArgb(120, 44, 111, 82));
                    clip.SetImage(image);
                    return DeskClipboard.Read(clip, () => null);
                }
            case "other": clip.SetData("unsupported", false, new byte[1]); break;
            default: throw new InvalidOperationException();
        }
        return DeskClipboard.Read(clip, () => null);
    }
    static string[] Slice(string[] input) {
        var result = new string[input.Length-1];
        Array.Copy(input, 1, result, 0, result.Length);
        return result;
    }
    static void Write(DataObject clip) {
        if (File.Exists(PathFor("busy"))) throw new InvalidOperationException();
        if (clip.GetDataPresent("PNG", false)) {
            var image = (Bitmap)clip.GetImage();
            if (image.GetPixel(0, 0).ToArgb() != Color.FromArgb(120, 44, 111, 82).ToArgb())
                throw new InvalidOperationException();
        }
        if (clip.GetDataPresent(DataFormats.FileDrop, false))
            File.WriteAllLines(PathFor("paths.txt"), (string[])clip.GetData(DataFormats.FileDrop), Encoding.UTF8);
        var result = DeskClipboard.Read(clip, () => ((MemoryStream)clip.GetData("PNG", false)).ToArray());
        File.WriteAllText(PathFor("received.json"), DeskClipboard.Json.Serialize(result), new UTF8Encoding(false));
    }
    [STAThread]
    public static int Main(string[] args) {
        return DeskClipboard.Execute(args, Read, Write);
    }
}
