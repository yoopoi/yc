using SkiaSharp;

namespace CadRasterService;

// Desktop gap lengths are measured in units of (display width + 1) pixels.
// Measure from the uncut stroke so adjacent tiles share one dash phase.
internal static class DesktopTrackPattern
{
    private static ReadOnlySpan<byte> InkStarts(int type) => type switch
    {
        1 => [0, 1], 2 => [0, 3], 3 => [0, 3, 5, 6], 4 => [0, 3, 5, 6, 8, 9],
        6 => [0, 7, 9, 10], 7 => [0, 7, 9, 10, 12, 13], _ => [0, 7]
    };

#pragma warning disable CS0618 // Reuse the worker's SKPath like TileRenderer.
    internal static void Draw(SKCanvas canvas, SKPath path, IReadOnlyList<Point2> points,
        bool closed, int type, SKPaint paint, Bounds2 bounds, double resolution, CancellationToken token)
    {
        if (paint.Color.Alpha == 0 || !(resolution > 0)) return;
        path.Reset();
        var intervals = InkStarts(type);
        var width = paint.StrokeWidth;
        var unit = (width + 1) * resolution;
        var cycle = (intervals[^1] + 2) * unit;
        if (!(cycle > 0) || !double.IsFinite(cycle)) return;
        var padded = bounds.Expand((4 + (type >= 8 ? 4 * width : width / 2)) * resolution);
        var phase = 0d;
        var count = closed ? points.Count : points.Count - 1;
        for (var i = 0; i < count; i++)
        {
            if ((i & 255) == 0) token.ThrowIfCancellationRequested();
            var a = points[i];
            var b = points[i + 1 < points.Count ? i + 1 : 0];
            var delta = b - a;
            var length = double.Hypot(delta.X, delta.Y);
            if (!(length > 0) || !double.IsFinite(length)) continue;
            var origin = phase;
            phase = (phase + length) % cycle;
            if (!TileRenderer.TryClip(a, b, padded, out var from, out var to)) continue;
            var ux = delta.X / length;
            var uy = delta.Y / length;
            var lo = Math.Clamp((from.X - a.X) * ux + (from.Y - a.Y) * uy, 0, length);
            var hi = Math.Clamp((to.X - a.X) * ux + (to.Y - a.Y) * uy, 0, length);
            SKPoint Pixel(double d) => new((float)((a.X - bounds.MinX + ux * d) / resolution),
                (float)((bounds.MaxY - a.Y - uy * d) / resolution));
            // Skip complete off-screen cycles, even at maximum zoom.
            var startPhase = (origin + lo) % cycle;
            // Work relative to the clipped start so a very distant origin
            // cannot round the step to zero and stall a tile worker.
            var extent = hi - lo;
            for (var at = -startPhase; at < extent; at += cycle)
            {
                for (var j = 0; j < intervals.Length; j += 2)
                {
                    var start = Math.Max(0, at + intervals[j] * unit);
                    var end = Math.Min(extent, at + intervals[j + 1] * unit);
                    if (end <= start) continue;
                    path.MoveTo(Pixel(lo + start));
                    path.LineTo(Pixel(lo + end));
                }
                var marker = at + 3 * unit;
                if (type < 8 || marker < 0 || marker >= extent) continue;
                var p = Pixel(lo + marker);
                void Arm(double x, double y)
                {
                    var dx = (float)(x * 3 * width);
                    var dy = (float)(y * 3 * width);
                    path.MoveTo(p.X - dx, p.Y - dy);
                    path.LineTo(p.X + dx, p.Y + dy);
                }
                if (type == 8) Arm(uy, ux);
                else
                {
                    Arm((ux + uy) / Math.Sqrt(2), (ux - uy) / Math.Sqrt(2));
                    Arm((ux - uy) / Math.Sqrt(2), -(ux + uy) / Math.Sqrt(2));
                }
            }
        }
        if (!path.IsEmpty) canvas.DrawPath(path, paint);
    }
#pragma warning restore CS0618
}
