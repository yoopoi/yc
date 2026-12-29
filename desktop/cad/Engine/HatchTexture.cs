using System.Text.Json;
using SkiaSharp;

namespace CadRasterService;

// Each CAD line family is a repeating texture clipped by the same even-odd polygon.
// No hatch segments are generated, indexed or stored as entities; holes and picking
// continue to use the original polygon, regardless of pattern density or zoom.
internal static class HatchTexture
{
    private static double Number(JsonElement value, string key, double fallback = 0) =>
        value.TryGetProperty(key, out var item) && item.TryGetDouble(out var number) && double.IsFinite(number) ? number : fallback;

    public static void Draw(SKCanvas canvas, SKPath path, CadPrimitive primitive, JsonElement fill, Bounds2 bounds, double resolution)
    {
        var alpha = (byte)(primitive.Color >> 24);
        if (fill.TryGetProperty("background", out var bg) && bg.TryGetUInt32(out var rgb))
        {
            using var background = new SKPaint { Color = new SKColor((rgb & 0xffffffu) | ((uint)alpha << 24)), IsAntialias = true };
            canvas.DrawPath(path, background);
        }
        if (!fill.TryGetProperty("lines", out var lines)) return;
        var scale = Math.Max(.001, Number(fill, "scale", 1));
        if (fill.TryGetProperty("scaleMode", out var mode) && mode.GetString() == "screen") scale *= resolution;
        var rotation = Number(fill, "rotation") * Math.PI / 180;
        var cos = Math.Cos(rotation); var sin = Math.Sin(rotation);
        var origin = fill.TryGetProperty("origin", out var originValue) ? originValue.GetString() : "world";
        var anchor = origin == "center" ? new Point2((primitive.Bounds.MinX+primitive.Bounds.MaxX)/2, (primitive.Bounds.MinY+primitive.Bounds.MaxY)/2)
            : origin == "bottomLeft" ? new Point2(primitive.Bounds.MinX, primitive.Bounds.MinY) : new Point2(0,0);
        var color = fill.TryGetProperty("color", out var colorValue) && colorValue.TryGetUInt32(out var custom) ? (custom & 0xffffffu) | ((uint)alpha << 24) : primitive.Color;
        foreach (var line in lines.EnumerateArray())
        {
            var angle = Number(line,"angle") + rotation;
            var c = Math.Cos(angle); var s = Math.Sin(angle);
            var dx = (Number(line,"dx")*cos-Number(line,"dy")*sin)*scale;
            var dy = (Number(line,"dx")*sin+Number(line,"dy")*cos)*scale;
            var gap = Math.Abs(dy*c-dx*s);
            if (gap < 1e-10) continue;
            var dashes = line.GetProperty("dashes").EnumerateArray().Select(v=>v.GetDouble()*scale).ToArray();
            var period = dashes.Sum(Math.Abs);
            if (period < 1e-10) period = Math.Max(gap, resolution*8);
            var width = Math.Clamp((int)Math.Min(1024, Math.Ceiling(period/resolution)), 2, 1024);
            var height = Math.Clamp((int)Math.Min(1024, Math.Ceiling(gap/resolution)), 2, 1024);
            using var bitmap = new SKBitmap(width, height);
            using (var tile = new SKCanvas(bitmap))
            using (var ink = new SKPaint { Color = new SKColor(color), IsAntialias = true, StrokeWidth = (float)Math.Clamp(height*resolution/gap, .5, height) })
            {
                tile.Clear(SKColors.Transparent);
                if (dashes.Length == 0) tile.DrawLine(0,height/2f,width,height/2f,ink);
                else
                {
                    double position = 0;
                    foreach (var dash in dashes)
                    {
                        var start = (float)(position/period*width);
                        if (dash >= 0) tile.DrawLine(start,height/2f,(float)((position+Math.Max(dash,resolution))/period*width),height/2f,ink);
                        position += Math.Abs(dash);
                    }
                }
            }
            var x = anchor.X+(Number(line,"x")*cos-Number(line,"y")*sin)*scale;
            var y = anchor.Y+(Number(line,"x")*sin+Number(line,"y")*cos)*scale;
            // Reduce coordinates in the pattern basis to prevent float precision loss
            // and ensure neighboring map tiles share exactly the same pattern phase.
            var offsetX = x-bounds.MinX; var offsetY = y-bounds.MaxY;
            var row = Math.Round((offsetY*c-offsetX*s)/(dy*c-dx*s));
            offsetX -= row*dx; offsetY -= row*dy;
            var column = Math.Round((offsetX*c+offsetY*s)/period);
            offsetX -= column*period*c; offsetY -= column*period*s;
            var matrix = new SKMatrix {
                ScaleX=(float)(period*c/width/resolution), SkewY=(float)(-period*s/width/resolution),
                SkewX=(float)(dx/height/resolution), ScaleY=(float)(-dy/height/resolution),
                TransX=(float)((offsetX-dx/2)/resolution), TransY=(float)(-(offsetY-dy/2)/resolution), Persp2=1
            };
            using var shader = SKShader.CreateBitmap(bitmap, SKShaderTileMode.Repeat, SKShaderTileMode.Repeat, matrix);
            using var paint = new SKPaint { Shader=shader, IsAntialias=true };
            canvas.DrawPath(path, paint);
        }
    }
}
