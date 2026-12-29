using ACadSharp;
using ACadSharp.XData;

namespace CadRasterService;

internal static class CadVectorIconData
{
    public const string AppIdName = "YIMAP_ICON";

    public static void Attach(CadObject entity, string? iconId)
    {
        var value = NormalizeIconId(string.IsNullOrWhiteSpace(iconId) ? "4" : iconId);
        entity.ExtendedData.Add(
            AppIdName,
            new ExtendedData([new ExtendedDataString(value)]));
    }

    public static void Update(CadObject entity, string? iconId)
    {
        var value = NormalizeIconId(iconId);
        if (entity.ExtendedData.TryGet(AppIdName, out var data))
        {
            var record = data.Records.OfType<ExtendedDataString>().FirstOrDefault();
            if (record is null)
                data.Records.Add(new ExtendedDataString(value));
            else
                record.Value = value;
            return;
        }
        if (entity.ExtendedData.TryGet(CadKmlData.AppIdName, out var kmlData))
        {
            foreach (var record in kmlData.Records.OfType<ExtendedDataString>())
            {
                var fields = (record.Value ?? string.Empty)
                    .Split(";;", StringSplitOptions.None);
                var index = Array.FindIndex(
                    fields,
                    field => field.StartsWith("icon=", StringComparison.OrdinalIgnoreCase));
                if (index < 0) continue;
                fields[index] = "icon=" + value;
                record.Value = string.Join(";;", fields);
                return;
            }
        }
        throw new InvalidDataException("Only YIMAP vector icon entities can change their icon.");
    }

    public static bool TryGetIconId(CadObject entity, out string iconId)
    {
        iconId = string.Empty;
        if (entity.ExtendedData.TryGet(AppIdName, out var data))
        {
            var record = data.Records.OfType<ExtendedDataString>().FirstOrDefault();
            if (record is not null && !string.IsNullOrWhiteSpace(record.Value))
            {
                iconId = record.Value.Trim();
                return true;
            }
        }
        if (!entity.ExtendedData.TryGet(CadKmlData.AppIdName, out var kmlData)) return false;
        foreach (var value in kmlData.Records
                     .OfType<ExtendedDataString>()
                     .SelectMany(record => (record.Value ?? string.Empty).Split(";;", StringSplitOptions.None)))
        {
            if (!value.StartsWith("icon=", StringComparison.OrdinalIgnoreCase)) continue;
            var candidate = value[5..].Trim();
            if (candidate.Length == 0) continue;
            iconId = candidate;
            return true;
        }
        return false;
    }

    private static string NormalizeIconId(string? iconId)
    {
        var value = iconId?.Trim();
        if (string.IsNullOrWhiteSpace(value))
            throw new InvalidDataException("Vector icon ID cannot be empty.");
        if (value.Length > 64)
            throw new InvalidDataException("Vector icon ID is too long.");
        return value;
    }
}

internal static class CadVectorLabelData
{
    public const string AppIdName = "YIMAP_LABEL";

    public static void Attach(CadObject entity)
    {
        entity.ExtendedData.Add(
            AppIdName,
            new ExtendedData([new ExtendedDataString("1")]));
    }

    public static bool IsAttached(CadObject entity) =>
        entity.ExtendedData.TryGet(AppIdName, out _);
}
