namespace CadRasterService;

// Ordered ranges preserve CAD stroke continuity and dash phase while rejecting
// off-tile segments of long polylines before per-segment clipping.
internal sealed class PathSegmentIndex
{
    internal readonly record struct Range(int Start, int End);
    private sealed record Branch(Bounds2 Bounds, int Start, int End, Branch? Left, Branch? Right);
    private readonly Branch _root;

    public PathSegmentIndex(IReadOnlyList<Point2> source)
    {
        if (source.Count < 2) throw new ArgumentException("A path needs at least two points.", nameof(source));
        var points = source as Point2[] ?? source.ToArray();
        _root = Build(0, points.Length);
        Branch Build(int start, int end)
        {
            if (end-start > 64)
            {
                var middle = start+(end-start)/2;
                var left = Build(start, middle); var right = Build(middle, end);
                return new(left.Bounds.Union(right.Bounds), start, end, left, right);
            }
            var bounds = new Bounds2(double.PositiveInfinity, double.PositiveInfinity,
                double.NegativeInfinity, double.NegativeInfinity);
            for (var i = start; i <= end; i++)
            {
                var p = points[i < points.Length ? i : 0];
                if (!double.IsFinite(p.X) || !double.IsFinite(p.Y))
                    return new(new(double.MinValue, double.MinValue, double.MaxValue, double.MaxValue), start, end, null, null);
                bounds = new(Math.Min(bounds.MinX,p.X), Math.Min(bounds.MinY,p.Y), Math.Max(bounds.MaxX,p.X), Math.Max(bounds.MaxY,p.Y));
            }
            return new(bounds, start, end, null, null);
        }
    }

    public void Query(Bounds2 bounds, int segmentCount, List<Range> result)
    {
        Visit(_root);
        void Visit(Branch branch)
        {
            if (branch.Start >= segmentCount || !branch.Bounds.Intersects(bounds)) return;
            if (branch.Left is not null) { Visit(branch.Left); Visit(branch.Right!); }
            else result.Add(new(branch.Start, Math.Min(segmentCount, branch.End)));
        }
    }
}
