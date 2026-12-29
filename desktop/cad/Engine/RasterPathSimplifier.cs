using SkiaSharp;

namespace CadRasterService;

// Operates only on a worker's tile-pixel scratch buffer, never on object geometry.
// Endpoints stay exact so separately clipped contours retain their boundaries.
internal sealed class RasterPathSimplifier
{
    internal const double TolerancePixels = 0.05;
    private const int MaximumPoints = 65_536;
    private bool[] _keep = [];
    private readonly Stack<(int Start, int End)> _pending = new();

    public int Simplify(Span<SKPoint> points, bool closed, CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (points.Length < 16 || points.Length > MaximumPoints) return points.Length;
        for (var i = 0; i < points.Length; i++)
            if (!float.IsFinite(points[i].X) || !float.IsFinite(points[i].Y)) return points.Length;

        if (_keep.Length < points.Length) _keep = new bool[Math.Min(MaximumPoints, points.Length * 2)];
        var keep = _keep.AsSpan(0, points.Length);
        keep.Clear();
        keep[0] = keep[^1] = true;
        var count = 2;
        _pending.Clear();
        _pending.Push((0, points.Length - 1));
        // Adversarial zigzags can make Douglas-Peucker quadratic. Fall back to
        // the unchanged contour before modifying it if this work limit is hit.
        var remaining = points.Length * 64;
        while (_pending.TryPop(out var range))
        {
            cancellationToken.ThrowIfCancellationRequested();
            var a = points[range.Start];
            var b = points[range.End];
            var dx = (double)b.X - a.X;
            var dy = (double)b.Y - a.Y;
            var length = dx * dx + dy * dy;
            var maximum = TolerancePixels * TolerancePixels;
            var furthest = -1;
            for (var i = range.Start + 1; i < range.End; i++)
            {
                if ((i & 2047) == 0) cancellationToken.ThrowIfCancellationRequested();
                if (--remaining < 0) return points.Length;
                var px = (double)points[i].X - a.X;
                var py = (double)points[i].Y - a.Y;
                var t = length == 0 ? 0 : Math.Clamp((px * dx + py * dy) / length, 0, 1);
                var x = px - t * dx;
                var y = py - t * dy;
                var distance = x * x + y * y;
                if (distance > maximum) { maximum = distance; furthest = i; }
            }
            if (furthest < 0) continue;
            keep[furthest] = true;
            count++;
            if (furthest - range.Start > 1) _pending.Push((range.Start, furthest));
            if (range.End - furthest > 1) _pending.Push((furthest, range.End));
        }
        if (closed && count < 3) return points.Length;
        var written = 0;
        for (var i = 0; i < points.Length; i++)
            if (keep[i]) points[written++] = points[i];
        return written;
    }
}
