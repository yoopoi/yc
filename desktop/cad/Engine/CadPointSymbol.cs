using ACadSharp;
using ACadSharp.Tables;
using CSMath;
using CadPoint = ACadSharp.Entities.Point;

namespace CadRasterService;

internal static class CadPointSymbol
{
    public static CadPointStyle FromCad(CadPoint point, CadDocument? document, string layer, Func<XYZ, Point2> project)
    {
        var mode = layer.Equals("Defpoints", StringComparison.OrdinalIgnoreCase) ? 0 : document?.Header.PointDisplayMode ?? 0;
        var size = document?.Header.PointDisplaySize ?? 0;
        if (!double.IsFinite(size)) size = 0;
        if (size <= 0)
        {
            var viewHeight = document is not null && document.VPorts.TryGetValue(VPort.DefaultName, out var viewport) ? viewport.ViewHeight : 10;
            if (!double.IsFinite(viewHeight) || viewHeight <= 0) viewHeight = 10;
            size = viewHeight * (size < 0 ? -size / 100 : .05);
        }
        var anchor = project(point.Location);
        var cos = Math.Cos(-point.Rotation); var sin = Math.Sin(-point.Rotation);
        var orientation = Matrix4.GetArbitraryAxis(point.Normal);
        return new(mode,
            project(point.Location + orientation * new XYZ(size * cos, size * sin, 0)) - anchor,
            project(point.Location + orientation * new XYZ(-size * sin, size * cos, 0)) - anchor);
    }

    public static Bounds2 Bounds(Point2 anchor, CadPointStyle? style)
    {
        var x = style is null || style.Mode is 0 or 1 ? 0 : Math.Abs(style.XAxis.X) + Math.Abs(style.YAxis.X);
        var y = style is null || style.Mode is 0 or 1 ? 0 : Math.Abs(style.XAxis.Y) + Math.Abs(style.YAxis.Y);
        return new(anchor.X - x, anchor.Y - y, anchor.X + x, anchor.Y + y);
    }

    // Share these strokes between rendering, hit testing and selection highlighting.
    public static IEnumerable<(Point2 Start, Point2 End)> Lines(Point2 anchor, CadPointStyle style)
    {
        Point2 At(double x, double y) => anchor + style.XAxis * x + style.YAxis * y;
        switch (style.Mode & 7)
        {
            case 2:
                yield return (At(-1, 0), At(1, 0));
                yield return (At(0, -1), At(0, 1));
                break;
            case 3:
                const double diagonal = 0.70710678f;
                yield return (At(-diagonal, -diagonal), At(diagonal, diagonal));
                yield return (At(-diagonal, diagonal), At(diagonal, -diagonal));
                break;
            case 4:
                yield return (anchor, At(0, 0.5));
                break;
        }
        if ((style.Mode & 64) != 0)
        {
            yield return (At(-0.5, -0.5), At(0.5, -0.5));
            yield return (At(0.5, -0.5), At(0.5, 0.5));
            yield return (At(0.5, 0.5), At(-0.5, 0.5));
            yield return (At(-0.5, 0.5), At(-0.5, -0.5));
        }
    }

    public static IReadOnlyList<IReadOnlyList<Point2>>? HighlightPaths(
        Point2? anchor, CadPointStyle? style)
    {
        if (anchor is null || style is null || style.Mode is 0 or 1) return null;
        var paths = new List<IReadOnlyList<Point2>>();
        foreach (var (start, end) in Lines(anchor.Value, style))
            paths.Add([start, end]);
        if ((style.Mode & 32) != 0)
        {
            const int segments = 128;
            var circle = new Point2[segments + 1];
            for (var index = 0; index < segments; index++)
            {
                var angle = Math.Tau * index / segments;
                circle[index] = anchor.Value + style.XAxis * (0.5 * Math.Cos(angle)) +
                                style.YAxis * (0.5 * Math.Sin(angle));
            }
            circle[segments] = circle[0];
            paths.Add(circle);
        }
        return paths;
    }
}
