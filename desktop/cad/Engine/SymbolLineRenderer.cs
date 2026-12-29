using SkiaSharp;

namespace CadRasterService;

internal static class SymbolLineRenderer
{
    private const double SpacingPixels = 20;

    // Append only marker strokes. The caller supplies the original curved baseline
    // and draws everything in one pass so translucent intersections stay translucent.
#pragma warning disable CS0618 // Append to the worker's reusable path.
    public static void AppendMarkers(SKPath path, IReadOnlyList<Point2> points, bool closed, bool star,
        Bounds2 bounds, double resolution, float strokeWidth, CancellationToken cancellationToken)
    {
        var padded = bounds.Expand((ObjectLineTypes.SymbolPaddingPixels + strokeWidth / 2) * resolution);
        var spacing = SpacingPixels * resolution;
        for (var first = 0; first < points.Count;)
        {
            cancellationToken.ThrowIfCancellationRequested();
            if (!Finite(points[first])) { first++; continue; }
            var end = first + 1;
            while (end < points.Count && Finite(points[end])) end++;
            var distance = 0d;
            var segments = end - first - (closed ? 0 : 1);
            for (var segment = 0; segment < segments; segment++)
            {
                if ((segment & 2047) == 0) cancellationToken.ThrowIfCancellationRequested();
                var a = points[first + segment];
                var b = points[first + segment + 1 < end ? first + segment + 1 : first];
                var dx = b.X - a.X;
                var dy = b.Y - a.Y;
                var length = Math.Sqrt(dx * dx + dy * dy);
                if (!(length > 0) || !double.IsFinite(length)) continue;
                var nextDistance = distance + length;
                if (TileRenderer.TryClip(a, b, padded, out var clippedStart, out var clippedEnd))
                {
                    var ux = dx / length;
                    var uy = dy / length;
                    var startOffset = Math.Clamp((clippedStart.X - a.X) * ux + (clippedStart.Y - a.Y) * uy, 0, length);
                    var endOffset = Math.Clamp((clippedEnd.X - a.X) * ux + (clippedEnd.Y - a.Y) * uy, 0, length);
                    // Measure from the uncut contour, never from a tile's clipped
                    // start. Skip offscreen repetitions arithmetically at high zoom.
                    var firstMark = Math.Ceiling((distance + startOffset) / spacing);
                    var lastMark = Math.Floor((distance + endOffset) / spacing);
                    for (var mark = firstMark; mark <= lastMark; mark++)
                    {
                        cancellationToken.ThrowIfCancellationRequested();
                        var at = mark * spacing;
                        if (at >= nextDistance && (closed || segment < segments - 1)) break;
                        var offset = at - distance;
                        var x = (float)((a.X - bounds.MinX + ux * offset) / resolution);
                        var y = (float)((bounds.MaxY - a.Y - uy * offset) / resolution);
                        var tx = (float)ux;
                        var ty = (float)-uy;
                        AddArm(path, x, y, -ty * 4, tx * 4);
                        if (star)
                        {
                            AddArm(path, x, y, (tx - ty) * 3, (ty + tx) * 3);
                            AddArm(path, x, y, (tx + ty) * 3, (ty - tx) * 3);
                        }
                    }
                }
                distance = nextDistance;
            }
            first = end;
        }
    }

    private static bool Finite(Point2 point) => double.IsFinite(point.X) && double.IsFinite(point.Y);

    private static void AddArm(SKPath path, float x, float y, float dx, float dy)
    {
        path.MoveTo(x - dx, y - dy);
        path.LineTo(x + dx, y + dy);
    }
#pragma warning restore CS0618
}
