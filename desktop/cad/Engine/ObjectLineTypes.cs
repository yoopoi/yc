namespace CadRasterService;

internal static class ObjectLineTypes
{
    // Enclose the 4 px cross arm and the star's diagonal arms, plus antialiasing.
    internal const double SymbolPaddingPixels = 5;
    internal static bool IsSymbol(string? name) => name is "Cross" or "Star" or "YiMap:Cross" or "YiMap:Star";

    internal static string DesktopName(int code) => code switch
    {
        1 => "Dot", 2 => "Dash", 3 => "DashDot", 4 => "DashDotDot", 5 => "LongDash",
        6 => "LongDashDot", 7 => "LongDashDotDot", 8 => "Cross", 9 => "Star", _ => "Continuous"
    };

    // Desktop's edited-line lookup is case sensitive (e.g. Dash vs DASH).
    internal static int DesktopCode(string? name) => name switch
    {
        "Dot" or "DOT" or "DOT2" or "DOTX2" or "OV_DOT" or "ACAD_ISO07W100" => 1,
        "Dash" or "DASHED" or "DASHED2" or "HIDDEN" or "HIDDEN2" or "OV_HIDDEN" or "ACAD_ISO02W100"
            or "JIS_02_0.7" or "JIS_02_1.0" or "JIS_02_1.2" => 2,
        "DashDot" or "DASHDOT" or "DASHDOT2" or "BORDER" or "BORDER2" or "CENTER" or "CENTER2"
            or "OV_DASHDOT" or "JIS_08_11" or "ACAD_ISO04W100" or "ACAD_ISO10W100" => 3,
        "DashDotDot" or "DIVIDE" or "DIVIDE2" or "PHANTOM" or "PHANTOM2" or "OV_DASHDOTDOT"
            or "ACAD_ISO05W100" or "ACAD_ISO06W100" or "ACAD_ISO12W100" or "JIS_09_08" or "JIS_09_15" => 4,
        "LongDash" or "DASHEDX2" or "OV_HIDDENX2" or "ACAD_ISO03W100" or "ACAD_ISO08W100"
            or "ACAD_ISO09W100" or "JIS_02_2.0" or "JIS_02_4.0" => 5,
        "LongDashDot" or "DASHDOTX2" or "BORDERX2" or "CENTERX2" or "OV_DASHDOTX2"
            or "ACAD_ISO11W100" or "JIS_08_15" or "JIS_08_25" or "JIS_08_37" or "JIS_08_50" => 6,
        "LongDashDotDot" or "DIVIDEX2" or "PHANTOMX2" or "JIS_09_29" or "JIS_09_50"
            or "ACAD_ISO13W100" or "ACAD_ISO14W100" or "ACAD_ISO15W100" => 7,
        "Cross" or "TRACKS" => 8, "Star" => 9, _ => 0
    };

    internal static string Normalize(string? name) => name?.Trim().ToLowerInvariant() switch
    {
        "dot" => "Dot",
        "dash" or "dashed" or "hidden" or "acad_iso02w100" => "Dash",
        "dashdot" => "DashDot", "dashdotdot" => "DashDotDot",
        "longdash" or "acad_iso03w100" => "LongDash",
        "longdashdot" => "LongDashDot", "longdashdotdot" => "LongDashDotDot",
        "cross" => "Cross", "star" => "Star", _ => DesktopName(DesktopCode(name?.Trim().ToUpperInvariant()))
    };
    internal static double[] Pattern(string name) => Normalize(name) switch
    {
        "Dot" => [1, -5], "Dash" => [8, -5], "DashDot" => [8, -4, 1, -4],
        "DashDotDot" => [8, -4, 1, -4, 1, -4], "LongDash" => [18, -6],
        "LongDashDot" => [18, -4, 1, -4], "LongDashDotDot" => [18, -4, 1, -4, 1, -4], _ => []
    };
}
