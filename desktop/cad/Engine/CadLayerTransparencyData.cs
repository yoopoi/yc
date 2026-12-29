using ACadSharp;
using ACadSharp.Tables;
using ACadSharp.XData;

namespace CadRasterService;

internal static class CadLayerTransparencyData
{
    public const string AppIdName = "AcCmTransparency";

    public static void Set(Layer layer, short value)
    {
        var transparency = new Transparency(value);
        var encoded = Transparency.ToAlphaValue(transparency);
        if (layer.ExtendedData.TryGet(AppIdName, out var data))
        {
            data.Records.Clear();
            data.Records.Add(new ExtendedDataInteger32(encoded));
            return;
        }

        layer.ExtendedData.Add(
            AppIdName,
            new ExtendedData([new ExtendedDataInteger32(encoded)]));
    }

    public static bool TryGet(Layer layer, out Transparency transparency)
    {
        transparency = Transparency.Opaque;
        if (!layer.ExtendedData.TryGet(AppIdName, out var data)) return false;
        var record = data.Records.OfType<ExtendedDataInteger32>().FirstOrDefault();
        if (record is null) return false;
        transparency = Transparency.FromAlphaValue(record.Value);
        return true;
    }
}
