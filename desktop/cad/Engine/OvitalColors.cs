namespace CadRasterService;

internal static class OvitalColors
{
    // DrawMapSignOne chooses a black/white outline from the sum of RGB channels.
    // Keep the source alpha: invisible text must not leave an opaque outline.
    public static uint TextOutline(uint color)
    {
        var sum = ((color >> 16) & 255) + ((color >> 8) & 255) + (color & 255);
        return (color & 0xff000000u) | (sum >= 255 ? 0u : 0xffffffu);
    }
}
