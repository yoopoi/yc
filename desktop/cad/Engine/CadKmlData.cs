using ACadSharp;
using ACadSharp.XData;

namespace CadRasterService;

internal static class CadKmlData
{
    public const string AppIdName = "YIMAP_DATA";

    public static IReadOnlyList<CadEntityPropertyValue> ReadProperties(CadObject entity)
    {
        if (!entity.ExtendedData.TryGet(AppIdName, out var data)) return [];
        var properties = new List<CadEntityPropertyValue>();
        foreach (var record in data.Records.OfType<ExtendedDataString>())
        {
            foreach (var value in (record.Value ?? string.Empty).Split(";;", StringSplitOptions.None))
            {
                var separator = value.IndexOf('=');
                if (separator <= 0) continue;
                var name = value[..separator].Trim();
                if (name.Length == 0 || name.Equals("icon", StringComparison.OrdinalIgnoreCase)) continue;
                properties.Add(new CadEntityPropertyValue(
                    name,
                    "string",
                    value[(separator + 1)..]));
            }
        }
        return properties;
    }
}
