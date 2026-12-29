using System.Collections.Concurrent;
using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using SkiaSharp;

namespace CadRasterService;

internal sealed partial class TileRenderer : IDisposable
{
    private const float MinimumVertexDistanceSquared = 0.25f;
    private const float ContinuityToleranceSquared = 0.0001f;
    private const float LargeTextPathThresholdPixels = 256f;
    private readonly int _tileSize;
    private static readonly int ResourcePoolSize = Math.Clamp(Environment.ProcessorCount / 2, 1, 8);
    private readonly SemaphoreSlim _renderWorkers = new(ResourcePoolSize, ResourcePoolSize);
    private readonly object _resourceGate = new();
    private readonly Stack<RenderResources> _idleResources = new();
    private readonly ConditionalWeakTable<IReadOnlyList<Point2>, Lazy<PathSegmentIndex>> _segmentIndexes = new();
    private int _activeRenders;
    private int _cacheGeneration;
    private byte[]? _emptyPng;
    private bool _clearImagesPending;
    private volatile bool _disposed;

    public TileRenderer(int tileSize = 256)
    {
        _tileSize = tileSize;
    }

    public Task<byte[]> RenderAsync(
        IReadOnlyList<CadPrimitive> primitives,
        int z,
        int x,
        int y,
        CancellationToken cancellationToken) => RenderAsync(() => primitives, z, x, y, cancellationToken);

    // Browser platform scheduling adapter. The Worker already serializes calls;
    // desktop Render/RentResources and every drawing/encoding method stay intact.
    public Task<byte[]> RenderAsync(
        Func<IReadOnlyList<CadPrimitive>> prepare,
        int z, int x, int y, CancellationToken cancellationToken,
        RasterTileCache.Scope? scope = null, Bounds2? targetBounds = null)
    {
        ObjectDisposedException.ThrowIf(_disposed, this);
        cancellationToken.ThrowIfCancellationRequested();
        var primitives = prepare();
        if (primitives.Count == 0) { _ = TileMath.Bounds(z, x, y, _tileSize); return Task.FromResult(EmptyTile()); }
        using var lease = RentResources(_cacheGeneration, scope);
        return Task.FromResult(Render(primitives, z, x, y, lease.Resources, cancellationToken, targetBounds));
    }

    public void Dispose()
    {
        lock (_resourceGate)
        {
            if (_disposed) return;
            _disposed = true;
            ClearCache();
        }
    }

    private byte[] EmptyTile()
    {
        lock (_resourceGate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            if (_emptyPng is not null) return _emptyPng;
            using var bitmap = new SKBitmap(_tileSize, _tileSize, SKColorType.Rgba8888, SKAlphaType.Premul);
            bitmap.Erase(SKColors.Transparent);
            return _emptyPng = EncodePng(bitmap, filter: false);
        }
    }

    public void ClearCache()
    {
        lock (_resourceGate)
        {
            _cacheGeneration++;
            _emptyPng = null;
            _segmentIndexes.Clear();
            while (_idleResources.TryPop(out var resources)) resources.Dispose();
            if (_activeRenders == 0) ClearImages();
            else _clearImagesPending = true;
        }
    }

    private void ClearImages()
    {
        // A render already in progress when ClearCache ran may have published an
        // index afterwards. Drop those final managed resources once it finishes.
        _segmentIndexes.Clear();
        _clearImagesPending = false;
    }

    internal ResourceLease RentResources() => RentResources(null);

    private ResourceLease RentResources(int? generation, RasterTileCache.Scope? scope = null)
    {
        lock (_resourceGate)
        {
            ObjectDisposedException.ThrowIf(_disposed, this);
            // A request can be waiting for a worker or preparing primitives when
            // an edit invalidates the cache. Its old geometry must not re-enter
            // the current pool after it finally starts drawing.
            var stale = scope?.Retired == true || generation.HasValue && generation != _cacheGeneration;
            var resources = !stale && _idleResources.TryPop(out var cached) ? cached : new RenderResources(_tileSize);
            if (stale) _clearImagesPending = true;
            _activeRenders++;
            return new(this, resources, generation ?? _cacheGeneration, scope);
        }
    }

    private void ReturnResources(RenderResources resources, int generation, RasterTileCache.Scope? scope)
    {
        lock (_resourceGate)
        {
            _activeRenders--;
            if (scope?.Retired == true) _clearImagesPending = true;
            if (_disposed || scope?.Retired == true || generation != _cacheGeneration || !resources.CanReuse || _idleResources.Count >= ResourcePoolSize)
                resources.Dispose();
            else _idleResources.Push(resources);
            if (_activeRenders == 0 && _clearImagesPending) ClearImages();
        }
    }

    internal sealed class ResourceLease(TileRenderer owner, RenderResources resources, int generation, RasterTileCache.Scope? scope) : IDisposable
    {
        private TileRenderer? _owner = owner;
        public RenderResources Resources { get; } = resources;
        public void Dispose() => Interlocked.Exchange(ref _owner, null)?.ReturnResources(Resources, generation, scope);
    }

    private byte[] Render(
        IReadOnlyList<CadPrimitive> primitives,
        int z,
        int x,
        int y,
        RenderResources resources,
        CancellationToken cancellationToken,
        Bounds2? targetBounds = null)
    {
        var (tileBounds, resolution) = targetBounds is { } target ? (target, target.Width / _tileSize) : TileMath.Bounds(z, x, y, _tileSize);
        DrawLayer(primitives, resources, cancellationToken, tileBounds, resolution);
        return EncodePng(resources.Bitmap, false);
    }

    private void DrawLayer(IReadOnlyList<CadPrimitive> primitives, RenderResources resources,
        CancellationToken cancellationToken, Bounds2 tileBounds, double resolution)
    {
        var canvas = resources.Canvas;
        // A canceled draw may have left a saved clip/transform on this surface.
        canvas.RestoreToCount(1);
        canvas.SetMatrix(SKMatrix.Identity);
        canvas.Clear(SKColors.Transparent);

        foreach (var primitive in primitives)
        {
            cancellationToken.ThrowIfCancellationRequested();
            switch (primitive.Kind)
            {
                case PrimitiveKind.Path:
                    DrawPath(canvas, primitive, tileBounds, resolution, resources, cancellationToken);
                    break;
                case PrimitiveKind.Point:
                    DrawPoint(canvas, primitive, tileBounds, resolution, resources);
                    break;
                case PrimitiveKind.Text:
                    DrawText(canvas, primitive, tileBounds, resolution, resources);
                    break;
                case PrimitiveKind.Polygon:
                    DrawPolygon(canvas, primitive, tileBounds, resolution, resources, resources.Fill(primitive.Color, primitive.IsWidePolyline), cancellationToken);
                    break;
                case PrimitiveKind.Wipeout:
                    DrawPolygon(canvas, primitive, tileBounds, resolution, resources, resources.Clear, cancellationToken);
                    break;
                case PrimitiveKind.HatchPattern:
                    DrawHatchPattern(canvas, primitive, tileBounds, resolution, resources, cancellationToken);
                    break;
                case PrimitiveKind.VectorIcon:
                    // XData-backed icons are rendered as Cesium vectors by the client.
                    break;
            }
        }
    }

    private static byte[] EncodePng(SKBitmap bitmap, bool filter)
    {
        // Sparse CAD strokes compress quickly without row-filter searches. Embedded
        // raster imagery keeps adaptive filters. Both paths preserve every pixel.
        using var pixels = bitmap.PeekPixels();
        using var encoded = pixels.Encode(new SKPngEncoderOptions(
            filter ? SKPngEncoderFilterFlags.AllFilters : SKPngEncoderFilterFlags.None, 1))
            ?? throw new InvalidOperationException("Unable to encode the CAD tile as PNG.");
        return encoded.ToArray();
    }

#pragma warning disable CS0618 // Reusing one mutable SKPath avoids an SKPathBuilder snapshot allocation per entity.
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private void DrawPath(
        SKCanvas canvas,
        CadPrimitive primitive,
        Bounds2 bounds,
        double resolution,
        RenderResources resources,
        CancellationToken cancellationToken)
    {
        var source = primitive.Points;
        if (source is null || source.Count < 2) return;
        var paint = resources.Stroke(primitive.Color, primitive.Properties, resolution);
        if (primitive.Properties?.DesktopLineType is > 0 and <= 9)
        {
            DesktopTrackPattern.Draw(canvas, resources.Path, source, primitive.Closed,
                primitive.Properties.DesktopLineType.Value, paint, bounds, resolution, cancellationToken);
            return;
        }
        var symbol = ObjectLineTypes.IsSymbol(primitive.Properties?.LineType);
        var padding = resolution * (4 + paint.StrokeWidth / 2 + (symbol ? ObjectLineTypes.SymbolPaddingPixels : 0));
        // Patterned strokes retain every prepared point to preserve dash phase.
        var simplify = paint.PathEffect is null && !symbol;
        var cacheKey = new RenderResources.PathKey(source, primitive.Closed, bounds, resolution, padding, simplify);
        if (source.Count >= 8 && resources.TryPath(cacheKey, out var cachedPath))
        {
            DrawStroke(canvas, cachedPath, paint, primitive, bounds, resolution, resources, cancellationToken);
            return;
        }
        // Object drawings use immutable arrays. Read their coordinates directly
        // instead of dispatching IReadOnlyList indexers for every segment.
        ReadOnlySpan<Point2> points = source is Point2[] array ? array
            : source is List<Point2> list ? CollectionsMarshal.AsSpan(list) : source.ToArray();
        var path = resources.Path;
        path.Reset();
        var vertices = resources.PathVertices;
        vertices.Clear();
        var paddedBounds = new Bounds2(
            bounds.MinX - padding,
            bounds.MinY - padding,
            bounds.MaxX + padding,
            bounds.MaxY + padding);

        if (Contains(paddedBounds, primitive.Bounds))
        {
            var lastX = PixelX(points[0].X, bounds, resolution);
            var lastY = PixelY(points[0].Y, bounds, resolution);
            vertices.Add(new(lastX, lastY));
            for (var index = 1; index < points.Length; index++)
            {
                if ((index & 2047) == 0)
                    cancellationToken.ThrowIfCancellationRequested();
                var currentX = PixelX(points[index].X, bounds, resolution);
                var currentY = PixelY(points[index].Y, bounds, resolution);
                if (index < points.Length - 1 &&
                    DistanceSquared(lastX, lastY, currentX, currentY) < MinimumVertexDistanceSquared)
                    continue;
                vertices.Add(new(currentX, currentY));
                lastX = currentX;
                lastY = currentY;
            }
            AddPathContour(path, resources, primitive.Closed, simplify, cancellationToken);
            if (points.Length >= 8) resources.CachePath(cacheKey, path);
            DrawStroke(canvas, path, paint, primitive, bounds, resolution, resources, cancellationToken);
            return;
        }

        var hasSegments = false;
        var subpathOpen = false;
        var lastDrawX = 0f;
        var lastDrawY = 0f;
        var lastSegmentX = 0f;
        var lastSegmentY = 0f;
        var segments = primitive.Closed ? points.Length : points.Length - 1;
        var ranges = resources.SegmentRanges;
        ranges.Clear();
        if (points.Length >= 256)
            _segmentIndexes.GetValue(source, static p => new Lazy<PathSegmentIndex>(() => new(p),
                LazyThreadSafetyMode.ExecutionAndPublication)).Value.Query(paddedBounds, segments, ranges);
        else ranges.Add(new(0, segments));
        foreach (var range in ranges)
        for (var index = range.Start; index < range.End; index++)
        {
            if ((index & 2047) == 0)
                cancellationToken.ThrowIfCancellationRequested();
            if (!TryClip(
                    points[index],
                    points[index + 1 < points.Length ? index + 1 : 0],
                    paddedBounds,
                    out var start,
                    out var end))
                continue;
            var startX = PixelX(start.X, bounds, resolution);
            var startY = PixelY(start.Y, bounds, resolution);
            var endX = PixelX(end.X, bounds, resolution);
            var endY = PixelY(end.Y, bounds, resolution);
            var continuous = subpathOpen &&
                             DistanceSquared(startX, startY, lastSegmentX, lastSegmentY) <=
                             ContinuityToleranceSquared;
            if (!continuous)
            {
                if (subpathOpen &&
                    DistanceSquared(lastDrawX, lastDrawY, lastSegmentX, lastSegmentY) >
                    ContinuityToleranceSquared)
                {
                    vertices.Add(new(lastSegmentX, lastSegmentY));
                    hasSegments = true;
                }
                if (vertices.Count > 0) AddPathContour(path, resources, false, simplify, cancellationToken);
                vertices.Clear();
                vertices.Add(new(startX, startY));
                lastDrawX = startX;
                lastDrawY = startY;
                subpathOpen = true;
            }

            lastSegmentX = endX;
            lastSegmentY = endY;
            if (DistanceSquared(lastDrawX, lastDrawY, endX, endY) < MinimumVertexDistanceSquared)
                continue;
            vertices.Add(new(endX, endY));
            lastDrawX = endX;
            lastDrawY = endY;
            hasSegments = true;
        }
        if (subpathOpen &&
            DistanceSquared(lastDrawX, lastDrawY, lastSegmentX, lastSegmentY) >
            ContinuityToleranceSquared)
        {
            vertices.Add(new(lastSegmentX, lastSegmentY));
            hasSegments = true;
        }
        if (vertices.Count > 0) AddPathContour(path, resources, false, simplify, cancellationToken);
        if (hasSegments)
        {
            if (points.Length >= 8) resources.CachePath(cacheKey, path);
            DrawStroke(canvas, path, paint, primitive, bounds, resolution, resources, cancellationToken);
        }
    }

    private static void DrawStroke(SKCanvas canvas, SKPath baseline, SKPaint paint, CadPrimitive primitive,
        Bounds2 bounds, double resolution, RenderResources resources, CancellationToken cancellationToken)
    {
        if (!ObjectLineTypes.IsSymbol(primitive.Properties?.LineType))
        {
            canvas.DrawPath(baseline, paint);
            return;
        }
        var path = resources.SymbolPath;
        path.Reset();
        path.AddPath(baseline);
        SymbolLineRenderer.AppendMarkers(path, primitive.Points!, primitive.Closed,
            primitive.Properties!.LineType is "Star" or "YiMap:Star", bounds, resolution, paint.StrokeWidth, cancellationToken);
        // Resolve overlapping stroke contours before rasterizing. Otherwise Skia's
        // antialias coverage at marker intersections can depend on tile clipping.
        using var outline = paint.GetFillPath(path);
        using var merged = outline.Simplify();
        canvas.DrawPath(merged ?? outline, resources.Fill((uint)paint.Color));
    }

    private static void AddPathContour(SKPath path, RenderResources resources, bool closed,
        bool simplify, CancellationToken cancellationToken)
    {
        var vertices = CollectionsMarshal.AsSpan(resources.PathVertices);
        var count = simplify ? resources.PathSimplifier.Simplify(vertices, closed, cancellationToken) : vertices.Length;
        path.AddPoly(vertices[..count], closed);
    }
#pragma warning restore CS0618

#pragma warning disable CS0618 // Reusing one mutable SKPath avoids allocations for every hatch segment.
    private void DrawHatchPattern(
        SKCanvas canvas,
        CadPrimitive primitive,
        Bounds2 bounds,
        double resolution,
        RenderResources resources,
        CancellationToken cancellationToken)
    {
        var points = primitive.Points;
        if (points is null || points.Count < 2) return;
        var path = resources.Path;
        path.Reset();
        var paint = resources.Stroke(primitive.Color, primitive.Properties, resolution);
        var paddedBounds = bounds.Expand(resolution * (4 + paint.StrokeWidth / 2));
        var hasSegments = false;
        for (var index = 0; index + 1 < points.Count; index += 2)
        {
            if ((index & 4095) == 0)
                cancellationToken.ThrowIfCancellationRequested();
            if (!TryClip(points[index], points[index + 1], paddedBounds, out var start, out var end))
                continue;
            var startX = PixelX(start.X, bounds, resolution);
            var startY = PixelY(start.Y, bounds, resolution);
            var endX = PixelX(end.X, bounds, resolution);
            var endY = PixelY(end.Y, bounds, resolution);
            path.MoveTo(startX, startY);
            if (DistanceSquared(startX, startY, endX, endY) < 0.01f)
                path.LineTo(startX + 0.5f, startY);
            else
                path.LineTo(endX, endY);
            hasSegments = true;
        }
        if (hasSegments)
            canvas.DrawPath(path, paint);
    }
#pragma warning restore CS0618

#pragma warning disable CS0618 // Reusing one mutable SKPath avoids a path allocation per polygon.
    [MethodImpl(MethodImplOptions.AggressiveOptimization)]
    private void DrawPolygon(
        SKCanvas canvas,
        CadPrimitive primitive,
        Bounds2 bounds,
        double resolution,
        RenderResources resources,
        SKPaint paint,
        CancellationToken cancellationToken)
    {
        var points = primitive.Points;
        if (points is null || points.Count < 3) return;
        var path = resources.Path;
        path.Reset();
        path.FillType = SKPathFillType.EvenOdd;
        var vertices = resources.PathVertices;
        vertices.Clear();
        foreach (var point in points)
        {
            if (!double.IsFinite(point.X) || !double.IsFinite(point.Y))
            {
                if (vertices.Count > 0) path.AddPoly(CollectionsMarshal.AsSpan(vertices), vertices.Count >= 3);
                vertices.Clear();
                continue;
            }

            var x = PixelX(point.X, bounds, resolution);
            var y = PixelY(point.Y, bounds, resolution);
            vertices.Add(new(x, y));
        }
        if (vertices.Count > 0) path.AddPoly(CollectionsMarshal.AsSpan(vertices), vertices.Count >= 3);
        if (!path.IsEmpty)
        {
            if (primitive.Fill is { } fill && fill.TryGetProperty("solid", out var solid) && !solid.GetBoolean())
                HatchTexture.Draw(canvas, path, primitive, fill, bounds, resolution);
            else if (primitive.Fill is { } solidFill && solidFill.TryGetProperty("color", out var fillColor) && fillColor.TryGetUInt32(out var fillRgb))
                canvas.DrawPath(path, resources.Fill((fillRgb & 0xffffffu) | (primitive.Color & 0xff000000u)));
            else canvas.DrawPath(path, paint);
            if (primitive.OutlineColor is { } outline)
                DrawStroke(canvas, path, resources.Stroke(outline, primitive.Properties, resolution), primitive,
                    bounds, resolution, resources, cancellationToken);
        }
    }
#pragma warning restore CS0618

    private void DrawPoint(
        SKCanvas canvas,
        CadPrimitive primitive,
        Bounds2 bounds,
        double resolution,
        RenderResources resources)
    {
        var point = primitive.Points?[0];
        if (point is null) return;
        var x = PixelX(point.Value.X, bounds, resolution);
        var y = PixelY(point.Value.Y, bounds, resolution);
        var style = primitive.Properties?.PointStyle;
        var mode = style?.Mode ?? 0;
        if (mode == 1) return;
        if ((mode & 7) == 0)
            canvas.DrawCircle(x, y, 2.2f, resources.Fill(primitive.Color));
        if (style is null || mode == 0) return;

        var axisX = new SKPoint((float)(style.XAxis.X / resolution), (float)(-style.XAxis.Y / resolution));
        var axisY = new SKPoint((float)(style.YAxis.X / resolution), (float)(-style.YAxis.Y / resolution));
        // POINT markers use continuous strokes, regardless of the layer's linetype.
        var paint = resources.Stroke(primitive.Color, primitive.Properties, resolution);
        foreach (var (start, end) in CadPointSymbol.Lines(point.Value, style))
        {
            canvas.DrawLine(PixelX(start.X, bounds, resolution), PixelY(start.Y, bounds, resolution),
                PixelX(end.X, bounds, resolution), PixelY(end.Y, bounds, resolution), paint);
        }
        using var outline = new SKPathBuilder();
        if ((mode & 32) != 0) outline.AddCircle(0, 0, 0.5f);
        using var path = outline.Detach();
#pragma warning disable CS0618
        path.Transform(new SKMatrix(axisX.X, axisY.X, x, axisX.Y, axisY.Y, y, 0, 0, 1));
#pragma warning restore CS0618
        canvas.DrawPath(path, paint);
    }

    private void DrawText(
        SKCanvas canvas,
        CadPrimitive primitive,
        Bounds2 bounds,
        double resolution,
        RenderResources resources)
    {
        var point = primitive.Points?[0];
        if (point is null || string.IsNullOrWhiteSpace(primitive.Text) || (primitive.Color >> 24) == 0) return;
        // No pixel clamp: text has a fixed world-space height, so its rasterized
        // size and selection bounds scale by exactly the same zoom factor.
        var fontSize = (float)(primitive.TextHeight / resolution);
        if (!float.IsFinite(fontSize) || fontSize <= 0) return;
        var x = PixelX(point.Value.X, bounds, resolution);
        var y = PixelY(point.Value.Y, bounds, resolution);
        canvas.Save();
        canvas.Translate(x, y);
        if (primitive.TextXAxis is { } textX && primitive.TextYAxis is { } textY)
        {
            var height = primitive.TextHeight;
            var transform = new SKMatrix((float)(textX.X/height), (float)(-textY.X/height), 0,
                (float)(-textX.Y/height), (float)(textY.Y/height), 0, 0, 0, 1);
            canvas.Concat(in transform);
        }
        else canvas.RotateRadians((float)-primitive.Rotation);
        var font = resources.Font(fontSize, primitive.Properties?.FontFamily);
        var alpha = (byte)(primitive.Color >> 24);
        // Compose fill and outline once before applying entity opacity, so the
        // outline under the glyph does not darken translucent text.
        if (alpha < 255)
        {
            resources.TextOpacity.Color = new SKColor(255, 255, 255, alpha);
            canvas.SaveLayer(resources.TextOpacity);
        }
        var fill = resources.Fill(primitive.Color | 0xff000000u);
        var outline = resources.TextOutline(primitive.Color);
        if (fontSize >= LargeTextPathThresholdPixels)
        {
            var path = resources.TextPath(font, primitive.Text);
            if (path is not null && !path.IsEmpty)
            {
                canvas.DrawPath(path, outline);
                canvas.DrawPath(path, fill);
            }
        }
        else
        {
            canvas.DrawText(primitive.Text, 0, 0, SKTextAlign.Left, font, outline);
            canvas.DrawText(primitive.Text, 0, 0, SKTextAlign.Left, font, fill);
        }
        if (alpha < 255) canvas.Restore();
        canvas.Restore();
    }

    private float PixelX(double x, Bounds2 bounds, double resolution) => (float)((x - bounds.MinX) / resolution);
    private float PixelY(double y, Bounds2 bounds, double resolution) => (float)((bounds.MaxY - y) / resolution);

    private static bool Contains(Bounds2 outer, Bounds2 inner) =>
        inner.MinX >= outer.MinX &&
        inner.MinY >= outer.MinY &&
        inner.MaxX <= outer.MaxX &&
        inner.MaxY <= outer.MaxY;

    private static float DistanceSquared(float ax, float ay, float bx, float by)
    {
        var dx = bx - ax;
        var dy = by - ay;
        return dx * dx + dy * dy;
    }

    [MethodImpl(MethodImplOptions.AggressiveInlining)]
    internal static bool TryClip(
        Point2 a,
        Point2 b,
        Bounds2 bounds,
        out Point2 clippedStart,
        out Point2 clippedEnd)
    {
        // Most candidate segments are wholly inside or outside the tile. Avoid
        // four divisions per segment unless it actually crosses a clipping edge.
        static int Side(Point2 p, Bounds2 b) =>
            (p.X < b.MinX ? 1 : p.X > b.MaxX ? 2 : 0) |
            (p.Y < b.MinY ? 4 : p.Y > b.MaxY ? 8 : 0);
        var aSide = Side(a, bounds);
        var bSide = Side(b, bounds);
        if ((aSide & bSide) != 0)
        {
            clippedStart = default;
            clippedEnd = default;
            return false;
        }
        var dx = b.X - a.X;
        var dy = b.Y - a.Y;
        if ((aSide | bSide) == 0 && double.IsFinite(dx) && double.IsFinite(dy))
        {
            clippedStart = a;
            // Keep the same endpoint arithmetic as the general clipping path.
            clippedEnd = new(a.X + dx, a.Y + dy);
            return true;
        }
        var start = 0d;
        var end = 1d;
        if (!ClipEdge(-dx, a.X - bounds.MinX, ref start, ref end) ||
            !ClipEdge(dx, bounds.MaxX - a.X, ref start, ref end) ||
            !ClipEdge(-dy, a.Y - bounds.MinY, ref start, ref end) ||
            !ClipEdge(dy, bounds.MaxY - a.Y, ref start, ref end))
        {
            clippedStart = default;
            clippedEnd = default;
            return false;
        }
        clippedStart = new Point2(a.X + start * dx, a.Y + start * dy);
        clippedEnd = new Point2(a.X + end * dx, a.Y + end * dy);
        return true;
    }

    private static bool ClipEdge(double direction, double distance, ref double start, ref double end)
    {
        if (Math.Abs(direction) < double.Epsilon)
            return distance >= 0;
        var ratio = distance / direction;
        if (direction < 0) start = Math.Max(start, ratio);
        else end = Math.Min(end, ratio);
        return start <= end;
    }

    internal sealed class RenderResources : IDisposable
    {
        private SKTypeface? _textTypeface;
        private readonly Dictionary<(uint Color, float Width, string Style), SKPaint> _strokePaints = [];
        private readonly Dictionary<(uint Color, bool MinimumStroke), SKPaint> _fillPaints = [];
        private readonly Dictionary<(int, string), SKFont> _fonts = [];
        private readonly Dictionary<string, SKTypeface> _typefaces = [];
        private readonly Dictionary<(SKFont Font, string Text), SKPath> _textPaths = [];
        private long _textPathPoints;
        internal readonly record struct PathKey(IReadOnlyList<Point2> Points, bool Closed, Bounds2 Bounds, double Resolution, double Padding,
            bool Simplify = true);
        private sealed record PreparedPath(PathKey Key, SKPath Path, long Bytes);
        private readonly Dictionary<PathKey, LinkedListNode<PreparedPath>> _paths = [];
        private readonly LinkedList<PreparedPath> _pathLru = new();
        private const long PathBudget = 4 * 1024 * 1024;
        internal const int MaximumCachedPaths = 4096;
        private long _pathBytes;

        public bool TryPath(PathKey key, out SKPath path)
        {
            if (_paths.TryGetValue(key, out var node))
            {
                _pathLru.Remove(node); _pathLru.AddFirst(node);
                path = node.Value.Path;
                return true;
            }
            path = null!;
            return false;
        }

        public void CachePath(PathKey key, SKPath path)
        {
            // Cache vector drawing resources, never encoded or rasterized tiles.
            // Geometry identity and tile transform prevent reuse after edits or zooms.
            var bytes = 128L + path.PointCount * 16L;
            if (bytes > PathBudget) return;
            var cached = new SKPath(path);
            _paths.Add(key, _pathLru.AddFirst(new PreparedPath(key, cached, bytes)));
            _pathBytes += bytes;
            while (_paths.Count > MaximumCachedPaths || _pathBytes > PathBudget)
            {
                var oldest = _pathLru.Last!;
                _pathBytes -= oldest.Value.Bytes;
                _paths.Remove(oldest.Value.Key);
                oldest.Value.Path.Dispose();
                _pathLru.RemoveLast();
            }
        }

        public RenderResources(int tileSize)
        {
            Bitmap = new SKBitmap(tileSize, tileSize, SKColorType.Rgba8888, SKAlphaType.Premul);
            Canvas = new SKCanvas(Bitmap);
        }

        public SKBitmap Bitmap { get; }
        public SKCanvas Canvas { get; }
        // Bound retained native resources across long sessions and many zoom levels.
        public bool CanReuse => _strokePaints.Count + _fillPaints.Count <= 512 && _fonts.Count <= 256 &&
            _typefaces.Count <= 32 && _textPaths.Count <= 128 && _textPathPoints <= 500_000;
        public SKPaint Halo { get; } = new()
        {
            Color = SKColors.Black, Style = SKPaintStyle.Stroke, StrokeWidth = 3, IsAntialias = true
        };

        // Skia centers its stroke on the glyph boundary; filling over the inner
        // half leaves a 1px outer outline for ordinary CAD text.
        private readonly SKPaint _textOutline = new()
        {
            Style = SKPaintStyle.Stroke, StrokeWidth = 2, StrokeJoin = SKStrokeJoin.Round, IsAntialias = true
        };
        public SKPaint TextOpacity { get; } = new();
        public SKPaint TextOutline(uint color)
        {
            _textOutline.Color = ToColor(OvitalColors.TextOutline(color) | 0xff000000u);
            return _textOutline;
        }

        public SKPath TextPath(SKFont font, string text)
        {
            var key = (font, text);
            if (_textPaths.TryGetValue(key, out var path)) return path;
            path = font.GetTextPath(text, SKPoint.Empty);
            _textPaths.Add(key, path);
            _textPathPoints += path.PointCount;
            return path;
        }

        public SKPath Path { get; } = new();
        public SKPath SymbolPath { get; } = new();
        public List<SKPoint> PathVertices { get; } = [];
        public RasterPathSimplifier PathSimplifier { get; } = new();
        public List<PathSegmentIndex.Range> SegmentRanges { get; } = [];
        public SKPaint Clear { get; } = new()
        {
            IsAntialias = true,
            Style = SKPaintStyle.Fill,
            BlendMode = SKBlendMode.Clear
        };

        public SKPaint Stroke(
            uint color,
            CadEntityProperties? properties = null,
            double resolution = 0)
        {
            var (style, intervals) = StrokeStyle(properties, resolution);
            var strokeWidth = StrokeWidth(properties, resolution);
            var key = (color, strokeWidth, style);
            if (_strokePaints.TryGetValue(key, out var paint)) return paint;
            paint = new SKPaint
            {
                Color = properties?.StrokeWidthPixels == 0 ? SKColors.Transparent : ToColor(color),
                IsAntialias = true,
                Style = SKPaintStyle.Stroke,
                StrokeWidth = strokeWidth,
                StrokeCap = SKStrokeCap.Round,
                StrokeJoin = SKStrokeJoin.Round
            };
            if (intervals is not null)
            {
                using var effect = SKPathEffect.CreateDash(intervals, 0);
                paint.PathEffect = effect;
            }
            _strokePaints[key] = paint;
            return paint;
        }

        private static float StrokeWidth(CadEntityProperties? properties, double resolution)
        {
            if (properties?.StrokeWidthPixels is { } pixels) return (float)pixels;
            if (properties?.DesktopLineType is not null)
                return DesktopCadStroke.Pixels(properties.StrokeWidthMeters, resolution, properties.TrackStyle);
            if (properties?.IsCadLine == true && resolution > 0)
                return (float)Math.Max(ObjectStrokeWidth.CadHairlinePixels, properties.StrokeWidthMeters / resolution);
            return (float)ObjectStrokeWidth.RenderPixels(properties?.StrokeWidthMeters ?? 0, resolution);
        }

        private static (string Style, float[]? Intervals) StrokeStyle(
            CadEntityProperties? properties,
            double resolution)
        {
            if (ObjectLineTypes.IsSymbol(properties?.LineType)) return (properties!.LineType!, null);
            var pattern = properties?.LinePattern;
            if (pattern is null || pattern.Count == 0)
                return ("solid", null);
            if (properties?.LineType?.StartsWith("YiMap:", StringComparison.Ordinal) == true)
            {
                var pixels = pattern is { Count: > 0 } ? pattern.Select(v => (float)Math.Abs(v)).ToArray() : null;
                // The same named line type can be edited while the project remains open.
                var signature = pixels is null ? "" : string.Join(",", pixels.Select(v => v.ToString("R", System.Globalization.CultureInfo.InvariantCulture)));
                return ($"{properties.LineType}:{signature}", pixels);
            }
            if (pattern is null || pattern.Count == 0 || resolution <= 0)
                return ("solid", null);

            // CAD linetype lengths are drawing units. Parsed geometry is in Web
            // Mercator metres, so convert the pattern to the tile's pixel space.
            var scale = Math.Max(properties!.LineTypeScale, 1e-6) / resolution;
            var dotLength = StrokeWidth(properties, resolution);
            // Skia requires an even number of dash intervals. CAD linetypes may
            // legally contain an odd number of segments; repeating the pattern
            // preserves its phase across repetitions while satisfying Skia.
            var intervalCount = pattern.Count % 2 == 0
                ? pattern.Count
                : pattern.Count * 2;
            var intervals = new float[intervalCount];
            for (var index = 0; index < intervalCount; index++)
            {
                var length = Math.Abs(pattern[index % pattern.Count]) * scale;
                intervals[index] = (float)Math.Max(length, dotLength);
            }
            var style = string.Join(",", intervals.Select(value =>
                value.ToString("R", System.Globalization.CultureInfo.InvariantCulture)));
            return (style, intervals);
        }

        public SKPaint Fill(uint color, bool minimumStroke = false)
        {
            var key = (color, minimumStroke);
            if (_fillPaints.TryGetValue(key, out var paint)) return paint;
            // A CAD polyline's width can be only micrometres. Keep its true
            // outline for editing/hit tests, but give its raster footprint the
            // same minimum coverage as a zero-width line. Stroke and fill in
            // one pass so translucent lines do not accumulate extra opacity.
            paint = new SKPaint
            {
                Color = ToColor(color),
                IsAntialias = true,
                Style = minimumStroke ? SKPaintStyle.StrokeAndFill : SKPaintStyle.Fill,
                StrokeWidth = (float)ObjectStrokeWidth.CadHairlinePixels,
                StrokeCap = SKStrokeCap.Round,
                StrokeJoin = SKStrokeJoin.Round
            };
            _fillPaints[key] = paint;
            return paint;
        }

        public SKFont Font(float size, string? family = null)
        {
            var key = (BitConverter.SingleToInt32Bits(size), family ?? "");
            if (_fonts.TryGetValue(key, out var font)) return font;
            var typeface = _textTypeface ??= MobileTypeface.FromFamilyName("Microsoft YaHei");
            if (!string.IsNullOrWhiteSpace(family)) {
                if (!_typefaces.TryGetValue(family, out typeface)) _typefaces[family] = typeface = MobileTypeface.FromFamilyName(family);
            }
            font = new SKFont(typeface, size);
            _fonts[key] = font;
            return font;
        }

        public void Dispose()
        {
            Canvas.Dispose();
            Bitmap.Dispose();
            Path.Dispose();
            SymbolPath.Dispose();
            Clear.Dispose();
            Halo.Dispose();
            _textOutline.Dispose();
            TextOpacity.Dispose();
            foreach (var path in _textPaths.Values) path.Dispose();
            foreach (var path in _pathLru) path.Path.Dispose();
            _paths.Clear();
            _pathLru.Clear();
            foreach (var paint in _strokePaints.Values) paint.Dispose();
            foreach (var paint in _fillPaints.Values) paint.Dispose();
            foreach (var font in _fonts.Values) font.Dispose();
            foreach (var typeface in _typefaces.Values) typeface.Dispose();
            _textTypeface?.Dispose();
        }

        private static SKColor ToColor(uint color) => new(
            (byte)(color >> 16),
            (byte)(color >> 8),
            (byte)color,
            (byte)(color >> 24));
    }
}
