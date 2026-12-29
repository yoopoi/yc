using System.Text;
using System.Text.Json;

namespace YiMap.NativeCad;

// The existing Android JNI shim resolves this type and these method signatures
// by name. Keep its protocol restricted to one read-only model-space drawing.
public static class EntryPoints
{
    private static readonly object Gate = new();
    private static ReviewDrawing? _drawing;
    private static string? _id;

    public static string Execute(string json)
    {
        using var request = JsonDocument.Parse(json);
        var args = request.RootElement;
        lock (Gate)
        {
            switch (args.GetProperty("command").GetString())
            {
                case "configure":
                    // Model-space rendering needs no map projection.
                    return "{}";
                case "openReviewDrawing":
                    var path = args.GetProperty("path").GetString();
                    if (string.IsNullOrEmpty(path) || !Path.IsPathFullyQualified(path))
                        throw new InvalidDataException();
                    Close();
                    var drawing = ReviewDrawing.Open(path);
                    try
                    {
                        var id = Guid.NewGuid().ToString("N");
                        using var response = new MemoryStream();
                        using (var writer = new Utf8JsonWriter(response))
                        {
                            writer.WriteStartObject();
                            writer.WriteString("documentId", id);
                            writer.WriteNumber("widthRatio", drawing.WidthRatio);
                            writer.WriteNumber("heightRatio", drawing.HeightRatio);
                            writer.WriteNumber("centerX", drawing.CenterX);
                            writer.WriteNumber("centerY", drawing.CenterY);
                            writer.WriteBoolean("clusterFit", drawing.ClusterFit);
                            writer.WriteEndObject();
                        }
                        var result = Encoding.UTF8.GetString(response.GetBuffer(), 0, (int)response.Length);
                        _id = id;
                        _drawing = drawing;
                        return result;
                    }
                    catch
                    {
                        drawing.Dispose();
                        throw;
                    }
                case "close":
                    if (_id == args.GetProperty("documentId").GetString()) Close();
                    return "{}";
                default:
                    throw new NotSupportedException();
            }
        }
    }

    private static void Close()
    {
        var drawing = _drawing;
        _drawing = null;
        _id = null;
        drawing?.Dispose();
    }

    public static byte[] Tile(string id, int x, int y, int level)
    {
        lock (Gate)
        {
            if (_drawing is null || id != _id) throw new InvalidOperationException("图纸已关闭。");
            return _drawing.Tile(x, y, level);
        }
    }

    // Mandatory initialization hooks for the supplied JNI bridge. No editing,
    // progress callbacks or cancellable imports are exposed by this viewer.
    public static void SetProgress(nint callback) { }
    public static void Cancel() { }
    public static string ErrorMessage(Exception error) => error switch
    {
        OutOfMemoryException => "内存不足，无法显示此图纸。",
        InvalidDataException { Message: "图纸中没有可查看的模型空间内容。" } => error.Message,
        _ => "无法读取或显示图纸。"
    };
}
