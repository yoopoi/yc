using System.Text.Json.Serialization;

namespace YiMap.Geospatial;

// Geometry uses NaN vertices to separate rings/paths. Preserve those markers
// as JSON strings instead of aborting a streamed hit-test response. Finite
// coordinates remain numbers; the renderer skips non-finite coordinates.
public readonly record struct Point2(
    [property: JsonNumberHandling(JsonNumberHandling.AllowNamedFloatingPointLiterals)] double X,
    [property: JsonNumberHandling(JsonNumberHandling.AllowNamedFloatingPointLiterals)] double Y)
{
    public static Point2 operator +(Point2 a, Point2 b) => new(a.X + b.X, a.Y + b.Y);
    public static Point2 operator -(Point2 a, Point2 b) => new(a.X - b.X, a.Y - b.Y);
    public static Point2 operator *(Point2 p, double scale) => new(p.X * scale, p.Y * scale);
}

public readonly record struct Bounds2(double MinX, double MinY, double MaxX, double MaxY)
{
    public double Width => MaxX - MinX;
    public double Height => MaxY - MinY;
    public bool IsFinite => double.IsFinite(MinX) && double.IsFinite(MinY) &&
                            double.IsFinite(MaxX) && double.IsFinite(MaxY);

    public bool Intersects(Bounds2 other) =>
        MinX <= other.MaxX && MaxX >= other.MinX && MinY <= other.MaxY && MaxY >= other.MinY;

    public Bounds2 Expand(double distance) => new(MinX-distance, MinY-distance, MaxX+distance, MaxY+distance);

    public Bounds2 Union(Bounds2 other) => new(
        Math.Min(MinX, other.MinX),
        Math.Min(MinY, other.MinY),
        Math.Max(MaxX, other.MaxX),
        Math.Max(MaxY, other.MaxY));

    public static Bounds2 FromPoints(IReadOnlyList<Point2> points)
    {
        var minX = double.PositiveInfinity;
        var minY = double.PositiveInfinity;
        var maxX = double.NegativeInfinity;
        var maxY = double.NegativeInfinity;
        foreach (var point in points)
        {
            minX = Math.Min(minX, point.X);
            minY = Math.Min(minY, point.Y);
            maxX = Math.Max(maxX, point.X);
            maxY = Math.Max(maxY, point.Y);
        }
        return new Bounds2(minX, minY, maxX, maxY);
    }
}


public readonly record struct Affine2(double A, double B, double C, double D, double Tx, double Ty)
{
    public static Affine2 Identity => new(1, 0, 0, 1, 0, 0);

    public Point2 Apply(Point2 point) =>
        new(A * point.X + C * point.Y + Tx, B * point.X + D * point.Y + Ty);

    public Point2 ApplyInverse(Point2 point)
    {
        var determinant = A * D - B * C;
        if (Math.Abs(determinant) < 1e-20)
            throw new InvalidOperationException("Affine projection is not invertible.");
        var x = point.X - Tx;
        var y = point.Y - Ty;
        return new Point2((D * x - C * y) / determinant, (-B * x + A * y) / determinant);
    }

    public Affine2 Then(Affine2 next) => new(
        next.A * A + next.C * B,
        next.B * A + next.D * B,
        next.A * C + next.C * D,
        next.B * C + next.D * D,
        next.A * Tx + next.C * Ty + next.Tx,
        next.B * Tx + next.D * Ty + next.Ty);

    public static Affine2 Insert(Point2 point, double xScale, double yScale, double rotationRadians)
    {
        var cos = Math.Cos(rotationRadians);
        var sin = Math.Sin(rotationRadians);
        return new Affine2(cos * xScale, sin * xScale, -sin * yScale, cos * yScale, point.X, point.Y);
    }
}

