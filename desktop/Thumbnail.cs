// Decode in a hidden process so a stalled codec can be killed independently
// of the UI. One request per line, no shell, URLs, or Office automation.
using System;
using System.IO;
using System.Text;
using System.Threading;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using Windows.Data.Pdf;
using Windows.Foundation;
using Windows.Graphics.Imaging;
using Windows.Media.Editing;
using Windows.Storage;
using Windows.Storage.Streams;

internal static class Thumbnail
{
    // Wait on the worker's MTA thread. This allows compiling against the
    // WinMetadata shipped with Windows without installing a Windows SDK.
    private static T Complete<T>(IAsyncOperation<T> operation)
    {
        using (var done = new ManualResetEvent(false))
        {
            operation.Completed = (op, status) => done.Set();
            done.WaitOne();
            return operation.GetResults();
        }
    }

    private static void Complete(IAsyncAction operation)
    {
        using (var done = new ManualResetEvent(false))
        {
            operation.Completed = (op, status) => done.Set();
            done.WaitOne();
            operation.GetResults();
        }
    }

    private static void Fit(double width, double height, uint size, out uint w, out uint h)
    {
        if (!(width > 0 && height > 0) || double.IsInfinity(width + height))
            throw new InvalidDataException();
        var scale = size / Math.Max(width, height);
        w = Math.Max(1u, (uint)Math.Round(width * scale));
        h = Math.Max(1u, (uint)Math.Round(height * scale));
    }

    private static byte[] Picture(IRandomAccessStream input, uint size)
    {
        input.Seek(0);
        var decoder = Complete(BitmapDecoder.CreateAsync(input));
        if ((ulong)decoder.PixelWidth * decoder.PixelHeight > 100000000)
            throw new InvalidDataException();
        uint w, h;
        Fit(decoder.PixelWidth, decoder.PixelHeight, Math.Min(size,
            Math.Max(decoder.PixelWidth, decoder.PixelHeight)), out w, out h);
        var transform = new BitmapTransform {
            ScaledWidth = w, ScaledHeight = h,
            InterpolationMode = BitmapInterpolationMode.Fant
        };
        // The decoder exposes frame zero for animated images. Strip metadata,
        // preserving only oriented BGRA pixels and transparency.
        var pixels = Complete(decoder.GetPixelDataAsync(BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Straight, transform, ExifOrientationMode.RespectExifOrientation,
            ColorManagementMode.DoNotColorManage));
        if (decoder.OrientedPixelWidth != decoder.PixelWidth)
        {
            uint temp = w;
            w = h;
            h = temp;
        }
        using (var output = new InMemoryRandomAccessStream())
        {
            var encoder = Complete(BitmapEncoder.CreateAsync(BitmapEncoder.PngEncoderId, output));
            encoder.SetPixelData(BitmapPixelFormat.Bgra8, BitmapAlphaMode.Straight,
                w, h, 96, 96, pixels.DetachPixelData());
            Complete(encoder.FlushAsync());
            if (output.Size > 512 * 1024)
                throw new InvalidDataException();
            output.Seek(0);
            using (var reader = new DataReader(output))
            {
                var data = new byte[(int)output.Size];
                Complete(reader.LoadAsync((uint)data.Length));
                reader.ReadBytes(data);
                return data;
            }
        }
    }

    private static byte[] Decode(string kind, string path, uint size, out long durationMs)
    {
        durationMs = 0;
        var file = Complete(StorageFile.GetFileFromPathAsync(path));
        if (kind == "video")
        {
            var clip = Complete(MediaClip.CreateFromFileAsync(file));
            durationMs = clip.OriginalDuration.Ticks / TimeSpan.TicksPerMillisecond;
            var info = clip.GetVideoEncodingProperties();
            uint w, h;
            Fit(info.Width, info.Height, size, out w, out h);
            var movie = new MediaComposition();
            movie.Clips.Add(clip);
            var at = TimeSpan.FromTicks(Math.Min(TimeSpan.TicksPerSecond, clip.OriginalDuration.Ticks / 10));
            using (var frame = Complete(movie.GetThumbnailAsync(at, (int)w, (int)h, VideoFramePrecision.NearestFrame)))
                return Picture(frame, size);
        }
        using (var input = Complete(file.OpenReadAsync()))
        {
            if (kind == "image") return Picture(input, size);
            if (kind != "pdf") throw new InvalidDataException();
            var doc = Complete(PdfDocument.LoadFromStreamAsync(input));
            using (var page = doc.GetPage(0))
            using (var surface = new InMemoryRandomAccessStream())
            {
                uint w, h;
                Fit(page.Size.Width, page.Size.Height, size, out w, out h);
                Complete(page.RenderToStreamAsync(surface, new PdfPageRenderOptions {
                    DestinationWidth = w, DestinationHeight = h
                }));
                return Picture(surface, size);
            }
        }
    }

    // The reader runs in a separate process per document. Keep its stream
    // open across page requests, and return PNG bytes without a text copy.
    private static double DisplayScale(PdfPage page)
    {
        // The WinRT renderer takes DIPs and applies Windows' resolution
        // scale even in a headless process. Measure it once on a tiny render.
        using (var sample = new InMemoryRandomAccessStream())
        {
            Complete(page.RenderToStreamAsync(sample, new PdfPageRenderOptions {
                DestinationWidth = 100, DestinationHeight = 100
            }));
            sample.Seek(0);
            var decoder = Complete(BitmapDecoder.CreateAsync(sample));
            return Math.Max(1, Math.Max(decoder.PixelWidth, decoder.PixelHeight) / 100.0);
        }
    }

    private static void PdfPageImage(PdfPage page, uint width, double dpi, BinaryWriter output)
    {
        double x = page.Size.Width, y = page.Size.Height;
        if (!(x > 0 && y > 0) || double.IsInfinity(x + y))
            throw new InvalidDataException();
        var scale = Math.Min(width / x, Math.Min(4096 / y, Math.Sqrt(8000000 / (x * y))));
        uint w = Math.Max(1u, Math.Min(width, (uint)Math.Round(x * scale)));
        uint h = Math.Max(1u, Math.Min(8000000u / w, Math.Min(4096u, (uint)Math.Round(y * scale))));
        using (var surface = new InMemoryRandomAccessStream())
        {
            Complete(page.RenderToStreamAsync(surface, new PdfPageRenderOptions {
                DestinationWidth = Math.Max(1u, (uint)(w / dpi)),
                DestinationHeight = Math.Max(1u, (uint)(h / dpi)),
                BackgroundColor = Windows.UI.Colors.White,
                IsIgnoringHighContrast = true,
                BitmapEncoderId = BitmapEncoder.PngEncoderId
            }));
            if (surface.Size < 24 || surface.Size > 32 * 1024 * 1024)
                throw new InvalidDataException();
            surface.Seek(0);
            using (var reader = new DataReader(surface))
            {
                var data = new byte[(int)surface.Size];
                Complete(reader.LoadAsync((uint)data.Length));
                reader.ReadBytes(data);
                output.Write(data.Length);
                output.Write(data);
            }
        }
    }

    private static void ReadPdf(StreamReader input, BinaryWriter output)
    {
        var file = Complete(StorageFile.GetFileFromPathAsync(input.ReadLine()));
        using (var source = Complete(file.OpenReadAsync()))
        {
            var doc = Complete(PdfDocument.LoadFromStreamAsync(source));
            output.Write(doc.PageCount);
            output.Flush();
            string line;
            double dpi = 0;
            while ((line = input.ReadLine()) != null)
            {
                var fields = line.Split('\t');
                uint index, width;
                if (fields.Length != 2 || !uint.TryParse(fields[0], out index) ||
                    index >= doc.PageCount || !uint.TryParse(fields[1], out width) ||
                    width < 240 || width > 3000) return;
                using (var page = doc.GetPage(index))
                {
                    if (dpi == 0) dpi = DisplayScale(page);
                    PdfPageImage(page, width, dpi, output);
                }
                output.Flush();
            }
        }
    }

    [DllImport("kernel32.dll")]
    private static extern IntPtr GetStdHandle(int id);

    // Framework's ConsoleStream waits for console input on subsequent reads
    // from Dart's redirected pipe. Read the pipe itself, without owning stdin.
    private static StreamReader Input()
    {
        var handle = new SafeFileHandle(GetStdHandle(-10), false);
        return new StreamReader(new FileStream(handle, FileAccess.Read), Encoding.UTF8);
    }

    [MTAThread]
    private static int Main(string[] args)
    {
        if (args.Length == 1 && args[0] == "--pdf")
        {
            try
            {
                using (var reader = Input())
                using (var writer = new BinaryWriter(Console.OpenStandardOutput()))
                    ReadPdf(reader, writer);
                return 0;
            }
            catch (Exception e)
            {
                // ERROR_WRONG_PASSWORD / ERROR_INVALID_PASSWORD.
                int code = e.HResult & 65535;
                return code == 1323 || code == 86 ? 2 : 1;
            }
        }
        using (var input = Input())
        using (var output = new StreamWriter(Console.OpenStandardOutput(), Encoding.ASCII))
        {
            output.AutoFlush = true;
            string line;
            while ((line = input.ReadLine()) != null)
            {
                var fields = line.Split('\t');
                uint size;
                if (fields.Length != 3 || !uint.TryParse(fields[1], out size) || size < 1 || size > 256)
                    return 1;
                var metadata = fields[0] == "videoInfo";
                long durationMs = 0;
                string encoded;
                try
                {
                    var image = Decode(metadata ? "video" : fields[0], fields[2], size, out durationMs);
                    encoded = Convert.ToBase64String(image);
                }
                catch (Exception)
                {
                    // A missing codec, corrupt file or locked PDF is a cache miss.
                    encoded = "";
                }
                if (metadata) output.Write(durationMs.ToString(System.Globalization.CultureInfo.InvariantCulture) + "\t");
                output.WriteLine(encoded);
            }
        }
        return 0;
    }
}

