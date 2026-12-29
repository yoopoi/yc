using SkiaSharp;

namespace CadRasterService;

// Measurement and rasterization must choose the same face. Android's embedded
// Mono host may report Linux and the default sans face can lack CJK glyphs.
internal static class MobileTypeface
{
    private static bool HasChinese(SKTypeface? face)
    {
        if (face is null) return false;
        using var font = new SKFont(face, 16);
        return font.ContainsGlyphs("中文A1");
    }

    public static SKTypeface FromFamilyName(string family)
    {
#if SYNCDESK_ANDROID
        // Standard Android Noto CJK collections place Simplified Chinese at 2.
        foreach (var file in new[] { "/system/fonts/NotoSansCJK-Regular.ttc",
            "/system/fonts/NotoSansCJK-VF.ttc", "/system/fonts/NotoSansSC-Regular.otf" })
        {
            if (!File.Exists(file)) continue;
            try
            {
                var face = SKTypeface.FromFile(file, file.EndsWith(".ttc", StringComparison.Ordinal) ? 2 : 0);
                if (face is not null && HasChinese(face)) return face;
                face?.Dispose();
            }
            catch (IOException) { }
        }
        family = "sans-serif";
#endif
        var candidate = SKTypeface.FromFamilyName(family);
        if (candidate is not null && HasChinese(candidate)) return candidate;
        var match = SKFontManager.Default.MatchCharacter(family, new[] { "zh-Hans" }, '中');
        if (match is null) return candidate ?? SKTypeface.Default;
        if (!ReferenceEquals(match, candidate)) candidate?.Dispose();
        return match;
    }
}
