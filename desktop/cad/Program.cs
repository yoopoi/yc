using System.Text;
using System.Text.Json;
using YiMap.NativeCad;

// A private stdin/stdout channel per document. No server and no command
// execution. The only request after the initial path is a tile coordinate.
Console.InputEncoding = Console.OutputEncoding = new UTF8Encoding(false);
try
{
    var path = Console.ReadLine();
    if (string.IsNullOrEmpty(path) || !Path.IsPathFullyQualified(path) || !char.IsAsciiLetter(path[0]))
        return 1;
    using var drawing = ReviewDrawing.Open(path);
    Console.WriteLine(JsonSerializer.Serialize(drawing, JsonSerializerOptions.Web));
    while (Console.ReadLine() is { } line)
    {
        var values = line.Split(' ');
        if (values.Length != 3 || !int.TryParse(values[0], out var x) ||
            !int.TryParse(values[1], out var y) || !int.TryParse(values[2], out var level))
            return 1;
        Console.WriteLine(Convert.ToBase64String(drawing.Tile(x, y, level)));
    }
    return 0;
}
catch (OutOfMemoryException) { return 3; }
catch (NotSupportedException) { return 2; }
catch { return 1; }
