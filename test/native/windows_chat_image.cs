// From the repository root in PowerShell
// New-Item -ItemType Directory -Force .tmp | Out-Null; & "$env:WINDIR\Microsoft.NET\Framework64\v4.0.30319\csc.exe" /nologo /platform:x64 /codepage:65001 /r:System.Web.Extensions.dll /main:ChatImageTest /out:.tmp\windows_chat_image.exe desktop\Clipboard.cs test\native\windows_chat_image.cs; if ($LASTEXITCODE -eq 0) { & .\.tmp\windows_chat_image.exe }
// In-memory fixtures only. No calls to the Windows clipboard.
using System;
using System.Drawing;
using System.IO;

internal static class ChatImageTest {
    static void Put(byte[] dib, int offset, int value) {
        Buffer.BlockCopy(BitConverter.GetBytes(value), 0, dib, offset, 4);
    }
    static byte[] Dib(int w, int h) {
        var dib = new byte[124 + w * Math.Abs(h) * 4];
        Put(dib, 0, 124);
        Put(dib, 4, w);
        Put(dib, 8, h);
        Put(dib, 12, 32 << 16 | 1);
        Put(dib, 16, 3);
        Put(dib, 40, 0xff0000);
        Put(dib, 44, 0xff00);
        Put(dib, 48, 0xff);
        Put(dib, 52, unchecked((int)0xff000000));
        return dib;
    }
    static void Reject(Action run) {
        try { run(); } catch (InvalidDataException) { return; }
        throw new Exception("Expected invalid bitmap to be rejected");
    }
    static void Check(bool ok) { if (!ok) throw new Exception("Unexpected image"); }
    public static void Main() {
        int argb = Color.FromArgb(120, 44, 111, 82).ToArgb();
        foreach (int height in new int[] { 2, -2 }) {
            var dib = Dib(3, height);
            Put(dib, height > 0 ? 136 : 124, argb);
            var png = DeskClipboard.ChatDib(dib);
            using (var stream = new MemoryStream(DeskClipboard.ChatPng(png)))
            using (var bitmap = new Bitmap(stream)) {
                Check(bitmap.Width == 3 && bitmap.Height == 2);
                Check(bitmap.GetPixel(0, 0).ToArgb() == argb);
                Check(bitmap.GetPixel(0, 1).A == 0);
            }
            Put(dib, 4, 8193);
            Reject(() => DeskClipboard.ChatDib(dib));
            Put(dib, 4, 4);
            Reject(() => DeskClipboard.ChatDib(dib));
            Put(png, 16, 255);
            Reject(() => DeskClipboard.ChatPng(png));
        }
        foreach (int bits in new int[] { 24, 32 }) {
            var rgb = Dib(3, -2);
            Put(rgb, 12, bits << 16 | 1);
            Put(rgb, 16, 0);
            Put(rgb, 136, 0x112233);
            using (var stream = new MemoryStream(DeskClipboard.ChatDib(rgb)))
            using (var bitmap = new Bitmap(stream))
                Check(bitmap.GetPixel(0, 1).ToArgb() == Color.FromArgb(17, 34, 51).ToArgb());
        }
        var data = Dib(1900, 1800);
        var noise = new byte[data.Length - 124];
        new Random(42).NextBytes(noise);
        Buffer.BlockCopy(noise, 0, data, 124, noise.Length);
        var large = DeskClipboard.ChatDib(data);
        Check(large.Length > 12 << 20);
        Check(DeskClipboard.ChatPng(large).Length > 12 << 20);
        Console.WriteLine("Chat PNG, DIBV5 alpha, bounds and >12 MiB fixture passed.");
    }
}
