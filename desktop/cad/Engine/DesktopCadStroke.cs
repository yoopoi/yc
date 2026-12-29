namespace CadRasterService;
internal static class DesktopCadStroke
{
    internal static int WidthCode(double meters) =>
        Math.Max(1, (int)((float)Math.Clamp(meters, 0, 655.35) * 100f + .5));

    public static int Pixels(double meters, double resolution, int? track)
    {
        var pixels = resolution > 0 ? (int)Math.Clamp(meters / resolution, 1, 10000) : 1;
        return track == 5 && pixels > 3 ? pixels | 1 : pixels;
    }
}
