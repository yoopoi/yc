using ACadSharp.Tables;
using CadRasterService;
using NetTopologySuite.Geometries;
using NetTopologySuite.Index.Strtree;

namespace YiMap.NativeCad;

// Local model-space coordinates remain in drawing units. Review sessions never
// join the map project, its projection, or its editing and synchronization state.
internal sealed class ReviewDrawing : IDisposable
{
    private readonly CadPrimitive[] _drawings;
    private readonly STRtree<int> _index = new();
    private readonly TileRenderer _renderer = new();
    private readonly RasterTileCache _tiles = new(maxTiles: 64, maxBytes: 6 * 1024 * 1024);
    private readonly RasterTileCache.Scope _scope = new();
    private readonly Bounds2 _square;
    private readonly double _longestPath;

    private ReviewDrawing(CadPrimitive[] drawings, Bounds2 square)
    {
        _drawings = drawings;
        _square = square;
        for (var i = 0; i < drawings.Length; i++)
        {
            _index.Insert(EnvelopeOf(drawings[i].Bounds), i);
            if (drawings[i].Kind == PrimitiveKind.Path)
                _longestPath = Math.Max(_longestPath, Span(drawings[i]));
        }
        _index.Build();
    }

    internal static ReviewDrawing Open(string path)
    {
        if (new FileInfo(path).Length == 0) throw new InvalidDataException("图纸文件为空。");
        var document = DrawingReader.Open(path);
        var parsed = new CadParser(forExport: true, modelPreview: true).Parse(document);
        var hiddenLayers = document.Layers.Where(layer => !layer.IsOn || layer.Flags.HasFlag(LayerFlags.Frozen))
            .Select(layer => layer.Name).ToHashSet(StringComparer.OrdinalIgnoreCase);
        var drawings = parsed.Primitives
            .Where(primitive => primitive.Bounds.IsFinite && primitive.Properties?.Visible != false &&
                !hiddenLayers.Contains(primitive.Layer))
            .Select(ForPreview)
            .ToArray();
        if (drawings.Length == 0) throw new InvalidDataException("图纸中没有可查看的模型空间内容。");

        // Keep all geometry in the tile pyramid. Fit the initial viewport to
        // visible features inside the parser's validated model extents so a
        // handful of stray construction marks cannot shrink the drawing.
        var declared = parsed.Bounds;
        var frame = declared.Expand(Math.Max(declared.Width, declared.Height) * .001);
        // DWG EXTMIN/EXTMAX sometimes include distant construction marks. Use
        // the importer's cluster only for fitting, never to remove geometry.
        var inlier = CadParser.SpatialInlierFilter(drawings.Select(p => p.Bounds).ToArray());
        var bounds = drawings[0].Bounds;
        var fit = default(Bounds2);
        var inside = 0;
        foreach (var drawing in drawings)
        {
            bounds = bounds.Union(drawing.Bounds);
            if (drawing.Bounds.Intersects(frame) && (inlier is null || inlier(drawing.Bounds)))
                fit = inside++ == 0 ? drawing.Bounds : fit.Union(drawing.Bounds);
        }
        if (inside < drawings.Length * .9 || Math.Max(fit.Width, fit.Height) <= 0)
            fit = bounds;
        else if (inlier is not null && inside >= 4096)
            fit = FitMainCluster(drawings, fit);
        var edge = Math.Max(Math.Max(bounds.Width, bounds.Height), 1e-8) * 1.12;
        if (!double.IsFinite(edge)) throw new InvalidDataException("图纸范围无效。");
        // Include enough numerical headroom even for isolated geometry with very large coordinates.
        var x = bounds.MinX + bounds.Width / 2;
        var y = bounds.MinY + bounds.Height / 2;
        edge = Math.Max(edge, Math.Max(Math.Abs(x), Math.Abs(y)) * 1e-10);
        var square = new Bounds2(x - edge / 2, y - edge / 2, x + edge / 2, y + edge / 2);
        if (!square.IsFinite) throw new InvalidDataException("图纸范围无效。");

        return new ReviewDrawing(drawings, square)
        {
            WidthRatio = fit.Width / edge, HeightRatio = fit.Height / edge,
            CenterX = (fit.MinX + fit.Width / 2 - square.MinX) / edge,
            CenterY = (square.MaxY - fit.MinY - fit.Height / 2) / edge,
            ClusterFit = inlier is not null && inside < drawings.Length && fit != bounds,
        };
    }

    public double WidthRatio { get; init; }
    public double HeightRatio { get; init; }
    public double CenterX { get; init; }
    public double CenterY { get; init; }
    public bool ClusterFit { get; init; }

    // Even inside the kilometre-scale import cluster a stray detail block can
    // consume half of a tablet screen. Ignore an outer quarter for *fit only*
    // if fewer than one in a thousand primitives reach into it. Long paths
    // that cross the cut keep their full bounds.
    private static Bounds2 FitMainCluster(CadPrimitive[] drawings, Bounds2 fit)
    {
        var vertical = fit.Height >= fit.Width;
        var quarter = (vertical ? fit.Height : fit.Width) * .25;
        var low = (vertical ? fit.MinY : fit.MinX) + quarter;
        var high = (vertical ? fit.MaxY : fit.MaxX) - quarter;
        var below = 0;
        var above = 0;
        Bounds2? nearLow = null, nearHigh = null, middle = null;
        foreach (var item in drawings)
        {
            var b = item.Bounds;
            if (!b.Intersects(fit)) continue;
            if ((vertical ? b.MaxY : b.MaxX) < low)
            {
                below++;
                nearLow = nearLow?.Union(b) ?? b;
            }
            else if ((vertical ? b.MinY : b.MinX) > high)
            {
                above++;
                nearHigh = nearHigh?.Union(b) ?? b;
            }
            else middle = middle?.Union(b) ?? b;
        }
        // A far-off block can leave the middle half entirely empty.
        if (nearLow is { } l && below * 1000L >= drawings.Length) middle = middle?.Union(l) ?? l;
        if (nearHigh is { } h && above * 1000L >= drawings.Length) middle = middle?.Union(h) ?? h;
        return middle is { } core && SpanOf(core) > 0 ? core : fit;
    }

    internal byte[] Tile(int x, int y, int level)
    {
        if (level is < 0 or > 23) throw new ArgumentOutOfRangeException(nameof(level));
        var count = 1 << level;
        if ((uint)x >= (uint)count || (uint)y >= (uint)count)
            throw new ArgumentOutOfRangeException(nameof(x));

        var span = _square.Width / count;
        var minX = _square.MinX + x * span;
        var maxY = _square.MaxY - y * span;
        var bounds = new Bounds2(minX, maxY - span, minX + span, maxY);
        return _tiles.GetOrCreateAsync(_scope, new(level, x, y),
            token => _renderer.RenderAsync(() => Drawings(bounds, span / 256), level, x, y, token, _scope, bounds),
            default).GetAwaiter().GetResult();
    }

    private CadPrimitive[] Drawings(Bounds2 bounds, double resolution)
    {
        var matches = _index.Query(EnvelopeOf(bounds.Expand(resolution * 32))).ToArray();
        Array.Sort(matches); // Preserve the source order, including fills and wipeouts.
        // Dense survey crosses otherwise turn into a solid rectangle at fit.
        // Apply a uniform world-space cutoff across tiles, retaining small
        // drawings and drawings made exclusively of short strokes.
        var minimum = _drawings.Length >= 4096 && _longestPath > resolution * 4 ? resolution * .5 : 0;
        return matches.Select(index => _drawings[index])
            .Where(primitive => primitive.Kind switch
            {
                PrimitiveKind.Text => primitive.TextHeight >= resolution,
                PrimitiveKind.Path => Span(primitive) >= minimum,
                _ => true
            })
            .ToArray();
    }

    private static double Span(CadPrimitive primitive) => SpanOf(primitive.Bounds);
    private static double SpanOf(Bounds2 bounds) => Math.Max(bounds.Width, bounds.Height);

    private static Envelope EnvelopeOf(Bounds2 bounds) => new(bounds.MinX, bounds.MaxX, bounds.MinY, bounds.MaxY);

    private static CadPrimitive ForPreview(CadPrimitive primitive)
    {
        if (primitive.Kind == PrimitiveKind.VectorIcon)
            primitive = primitive with { Kind = string.IsNullOrWhiteSpace(primitive.Text) ? PrimitiveKind.Point : PrimitiveKind.Text };
        var color = primitive.Color;
        return (color & 0x00ffffff) == 0
            ? primitive with { Color = (color & 0xff000000) | 0x00e7edf5 }
            : primitive;
    }

    public void Dispose()
    {
        _tiles.Dispose();
        _renderer.Dispose();
    }
}
