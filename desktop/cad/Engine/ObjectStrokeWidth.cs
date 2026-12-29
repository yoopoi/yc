namespace CadRasterService;

internal static class ObjectStrokeWidth
{
    public const double MinimumPixels = 1.5;
    public const double FilterPaddingPixels = 1;
    public const double TilePaddingPixels = 4;
    public const double CadHairlinePixels = 1;

    public static double RenderPixels(double meters, double resolution) =>
        Math.Max(MinimumPixels, (resolution > 0 ? meters / resolution : 0) + FilterPaddingPixels);
}
