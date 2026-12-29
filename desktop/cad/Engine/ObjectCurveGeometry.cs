namespace CadRasterService;
internal static class ObjectCurveGeometry
{
    // At most five degrees per step and a 1 cm chord error. The half-angle
    // form remains stable for very shallow road curves with distant centers.
    public static int SampleCount(double radius, double sweep)
    {
        var step = radius > .01 ? Math.Min(Math.PI / 36, 4 * Math.Asin(Math.Sqrt(.005 / radius))) : Math.PI / 36;
        return (int)Math.Clamp(Math.Ceiling(Math.Abs(sweep) / Math.Max(step, 1e-6)), 2, 8192);
    }
}
