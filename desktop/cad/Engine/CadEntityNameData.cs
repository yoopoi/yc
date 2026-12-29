using ACadSharp;
using ACadSharp.Entities;
using ACadSharp.XData;

namespace CadRasterService;

internal static class CadEntityNameData
{
    public const string AppIdName = "YIMAP_NAME";

    public static bool CanName(Entity entity) => entity is not TextEntity and not MText;

    public static string? Read(CadObject entity)
    {
        if (!entity.HasExtendedData) return null;
        if (entity.ExtendedData.TryGet(AppIdName, out var data))
        {
            var value = string.Concat(data.Records.OfType<ExtendedDataString>().Select(record => record.Value));
            if (value.StartsWith("name=", StringComparison.Ordinal)) return value[5..];
        }
        return CadKmlData.ReadProperties(entity)
            .FirstOrDefault(property => property.Name.Equals("name", StringComparison.OrdinalIgnoreCase))?.Value;
    }

    public static string? Read(CadEntityProperties? properties) => properties?.Name ??
        properties?.DisplayProperties?.Groups
            .Where(group => group.GroupName.Equals("KML", StringComparison.OrdinalIgnoreCase))
            .SelectMany(group => group.Properties)
            .FirstOrDefault(property => property.Name.Equals("name", StringComparison.OrdinalIgnoreCase))?.Value;

    public static void Update(Entity entity, string name)
    {
        if (!CanName(entity)) throw new InvalidDataException("文本实体请修改文字内容。");
        var records = Encode(name.Trim()).Select(value => new ExtendedDataString(value)).ToArray();
        if (entity.ExtendedData.TryGet(AppIdName, out var data))
        {
            data.Records.Clear();
            foreach (var record in records) data.Records.Add(record);
        }
        else entity.ExtendedData.Add(AppIdName, new ExtendedData(records));
    }

    // Separate application data avoids interpreting punctuation in a name as
    // legacy YIMAP_DATA separators. Chunk strings without splitting a surrogate pair.
    public static IEnumerable<string> Encode(string name)
    {
        var value = "name=" + name;
        for (var start = 0; start < value.Length;)
        {
            var length = Math.Min(240, value.Length - start);
            if (char.IsHighSurrogate(value[start + length - 1])) length--;
            if (length == 0) length = 1;
            yield return value.Substring(start, length);
            start += length;
        }
    }
}
