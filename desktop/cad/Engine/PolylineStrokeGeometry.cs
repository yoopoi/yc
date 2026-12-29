namespace CadRasterService;

internal static class PolylineStrokeGeometry
{
    public static Point2[][] Outlines(IReadOnlyList<Point2> centers, IReadOnlyList<double> widths, bool closed)
    {
        if (centers.Count < 2) return [];
        // Two vertices form a stroke even when the CAD closure flag is set.
        // Treating them as a loop gives identical previous/next neighbors.
        var loop = closed && centers.Count > 2;
        var left = new Point2[centers.Count];
        var right = new Point2[centers.Count];
        for (var i = 0; i < centers.Count; i++)
        {
            var previous = centers[loop ? (i - 1 + centers.Count) % centers.Count : Math.Max(0, i - 1)];
            var next = centers[loop ? (i + 1) % centers.Count : Math.Min(centers.Count - 1, i + 1)];
            var tangent = next - previous;
            var length = Math.Sqrt(tangent.X * tangent.X + tangent.Y * tangent.Y);
            tangent = length <= 1e-12 ? new(1, 0) : tangent * (1 / length);
            var normal = new Point2(-tangent.Y, tangent.X) * (Math.Abs(widths[i]) * .5);
            left[i] = centers[i] + normal;
            right[centers.Count - 1 - i] = centers[i] - normal;
        }
        // Closed strokes have independent inner and outer rings. Bridging the
        // sides like an open stroke removes the last-to-first segment.
        return loop ? [left, right] : [[.. left, .. right]];
    }
}
