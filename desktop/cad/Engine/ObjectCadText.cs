using System.Globalization;
using System.Text;
using System.Text.Json;

namespace CadRasterService;

internal static class ObjectCadText
{
    internal static double ImportHeight(double height, double styleHeight)
    {
        if (!double.IsFinite(height) || height > 0) return height;
        return double.IsFinite(styleHeight) && styleHeight > 0 ? styleHeight : 1d;
    }

    // Older projects stored MTEXT markup in text. New imports store only content.
    public static bool IsPlainText(IReadOnlyDictionary<string, JsonElement>? properties) =>
        properties?.TryGetValue("textFormat", out var format) == true &&
        format.ValueKind == JsonValueKind.String && format.GetString() == "plain";

    public static string? Read(IReadOnlyDictionary<string, JsonElement>? properties)
    {
        if (properties?.TryGetValue("text", out var text) != true || text.ValueKind != JsonValueKind.String) return null;
        var content = text.GetString()!;
        return !IsPlainText(properties) && properties.TryGetValue("cadType", out var type) &&
            type.ValueKind == JsonValueKind.String && string.Equals(type.GetString(), "MTEXT", StringComparison.OrdinalIgnoreCase)
            ? DecodeMText(content) : content;
    }

    public static string Name(string content, string fallback)
    {
        var name = content.Trim();
        if (name.Length == 0) return fallback;
        // The object model limits names to 512 UTF-16 units; text keeps the full content.
        if (name.Length <= 512) return name;
        return name[..(char.IsHighSurrogate(name[511]) ? 511 : 512)];
    }

    public static string EncodeMText(string content) => content
        .Replace("\\", "\\\\", StringComparison.Ordinal)
        .Replace("{", "\\{", StringComparison.Ordinal).Replace("}", "\\}", StringComparison.Ordinal)
        .Replace("%", @"\U+0025", StringComparison.Ordinal)
        .ReplaceLineEndings(@"\P");

    public static string DecodeMText(string? value)
    {
        if (string.IsNullOrEmpty(value)) return string.Empty;
        var result = new StringBuilder(value.Length);
        for (var i = 0; i < value.Length; i++)
        {
            var current = value[i];
            if (current is '{' or '}') continue;
            if (current == '%' && i + 2 < value.Length && value[i + 1] == '%')
            {
                var symbol = char.ToLowerInvariant(value[i + 2]) switch {
                    'd' => '°', 'p' => '±', 'c' => 'Ø', '%' => '%',
                    'u' or 'o' or 'k' => '\0', _ => (char?)null
                };
                if (symbol.HasValue)
                {
                    if (symbol.Value != '\0') result.Append(symbol.Value);
                    i += 2;
                    continue;
                }
            }
            if (current != '\\' || i + 1 == value.Length)
            {
                result.Append(current);
                continue;
            }
            var code = value[++i];
            switch (code)
            {
                case '\\': case '{': case '}':
                    result.Append(code); break;
                case 'P': case 'n': case 'X':
                    result.Append('\n'); break;
                case '~':
                    result.Append(' '); break;
                case 'L': case 'l': case 'O': case 'o': case 'K': case 'k':
                    break;
                case 'U' when i + 5 < value.Length && value[i + 1] == '+' &&
                    ushort.TryParse(value.AsSpan(i + 2, 4), NumberStyles.HexNumber, CultureInfo.InvariantCulture, out var unicode):
                    result.Append((char)unicode); i += 5; break;
                case 'S':
                {
                    // Flatten stacked fractions/tolerances without losing either operand.
                    for (i++; i < value.Length && value[i] != ';'; i++)
                    {
                        if (value[i] == '\\' && i + 1 < value.Length) result.Append(value[++i]);
                        else result.Append(value[i] switch { '#' => '/', '^' => ' ', _ => value[i] });
                    }
                    break;
                }
                case 'A': case 'C': case 'c': case 'F': case 'f': case 'H': case 'h':
                case 'Q': case 'q': case 'T': case 't': case 'W': case 'w': case 'p':
                    // Stop at the next command/group as well, so incomplete definitions
                    // cannot swallow later text or cause the parser to loop indefinitely.
                    while (i + 1 < value.Length && value[i + 1] is not (';' or '\\' or '{' or '}' or '\r' or '\n')) i++;
                    if (i + 1 < value.Length && value[i + 1] == ';') i++;
                    break;
                default:
                    result.Append('\\').Append(code); break;
            }
        }
        return result.ToString().ReplaceLineEndings("\n");
    }
}
