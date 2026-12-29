namespace CadRasterService;

internal static class TileMath
{
    public const double HalfWorld = 20_037_508.342789244;

    public static (Bounds2 Bounds, double Resolution) Bounds(int z, int x, int y, int tileSize = 256)
    {
        if (z is < 0 or > 24) throw new ArgumentOutOfRangeException(nameof(z));
        var count = 1 << z;
        if (x < 0 || y < 0 || x >= count || y >= count)
            throw new ArgumentOutOfRangeException(nameof(x), "Tile coordinate is outside this zoom level.");
        var span = HalfWorld * 2 / count;
        var minX = -HalfWorld + x * span;
        var maxY = HalfWorld - y * span;
        return (new Bounds2(minX, maxY - span, minX + span, maxY), span / tileSize);
    }
}
