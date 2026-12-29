using System.Text;
using System.Text.RegularExpressions;
using System.Runtime.InteropServices;
using System.Collections;
using System.Globalization;
using System.Reflection;
using ACadSharp;
using ACadSharp.Entities;
using ACadSharp.Entities.ProxyGraphics;
using ACadSharp.Extensions;
using ACadSharp.IO;
using ACadSharp.Tables;
using CSMath;
using SkiaSharp;
using CadPoint = ACadSharp.Entities.Point;

namespace CadRasterService;

internal sealed class CadParser(bool forExport = false, bool modelPreview = false)
{
    private const double MinimumHatchLineDistance = 1e-4;
    private const int MaximumHatchSegments = 500_000;
    private const int MaximumProjectionWarnings = 50;
    private const int MinimumOutlierFilterPrimitives = 50;
    private const double SuspiciousProjectSpanMeters = 2_000_000;
    private const double OutlierClusterGridMeters = 250_000;
    private const double OutlierClusterKeepRadiusMeters = 1_000_000;
    private const double MaximumPrimitiveSpanMeters = 1_000_000;
    private const double MinimumTextQueryPixels = 2;
    private const double TextBoundsPaddingFactor = 1;
    private static readonly Point2 InvalidPoint = new(double.NaN, double.NaN);
    private static readonly SKTypeface TextTypeface =
        MobileTypeface.FromFamilyName("Microsoft YaHei");
    private readonly List<CadPrimitive> _primitives = [];
    private readonly CadEntityTraversal _traversal = new();
    private readonly Dictionary<string, int> _unsupported = new(StringComparer.OrdinalIgnoreCase);
    private int _missingHandleSequence;
    private CadEntityProperties? _activeProperties;
    // Only parse model-space geometry. The viewer never follows linked files.
    internal (Bounds2 Bounds, List<CadPrimitive> Primitives) Parse(CadDocument document)
    {
        foreach (var entity in _traversal.Ordered(document.ModelSpace))
            AppendEntity(entity, Affine2.Identity, null, null, 0);
        ApplyGroupSelectionBounds();
        if (_primitives.Count == 0) return (default, _primitives);
        var bounds = _primitives[0].Bounds;
        foreach (var primitive in _primitives.Skip(1)) bounds = bounds.Union(primitive.Bounds);
        return (ResolveProjectBounds(document, bounds), _primitives);
    }
    private void AppendEntity(
        Entity entity,
        Affine2 transform,
        string? inheritedLayer,
        uint? inheritedColor,
        int depth,
        IReadOnlyList<CadGroupPath>? groupPath = null)
    {
        if (depth > 16 || CadEntityTraversal.IsHiddenAttribute(entity)) return;
        var layer = entity.Layer?.Name is null or "0" ? inheritedLayer ?? "0" : entity.Layer.Name;
        var color = ResolveColor(entity, inheritedColor);
        var previousProperties = _activeProperties;
        _activeProperties = CreateProperties(entity, groupPath ?? [], layer, color);

        if (entity is TextEntity vectorIconText &&
            CadVectorIconData.TryGetIconId(vectorIconText, out var vectorIconId))
        {
            AddVectorIcon(vectorIconText, vectorIconId, transform, layer, color);
            _activeProperties = previousProperties;
            return;
        }
        if (entity is TextEntity vectorLabelText &&
            CadVectorLabelData.IsAttached(vectorLabelText))
        {
            AddVectorIcon(vectorLabelText, null, transform, layer, color);
            _activeProperties = previousProperties;
            return;
        }

        switch (entity)
        {
            case XLine xline:
                AddInfiniteLine(xline.FirstPoint, xline.Direction, true, transform, layer, color);
                break;
            case Ray ray:
                AddInfiniteLine(ray.StartPoint, ray.Direction, false, transform, layer, color);
                break;
            case Line line:
                AddPath(
                    [Source(line.StartPoint, transform), Source(line.EndPoint, transform)],
                    false,
                    layer,
                    color,
                    pointsAlreadyProjected: true);
                break;
            case LwPolyline polyline:
                AddLwPolyline(polyline, transform, layer, color);
                break;
            case Polyline2D polyline:
                AddPolyline2D(polyline, transform, layer, color);
                break;
            case PolyfaceMesh polyface:
                AddPolyfaceMesh(polyface, transform, layer, color);
                break;
            case Polyline3D polyline:
                AddPath(
                    Polyline3DPoints(polyline, transform),
                    polyline.IsClosed,
                    layer,
                    color,
                    pointsAlreadyProjected: true);
                break;
            case Arc arc:
                var arcEnd = arc.EndAngle;
                while (arcEnd <= arc.StartAngle) arcEnd += Math.PI * 2;
                AddFlattenedCurve(
                    arc.Center,
                    new Point2(arc.Radius, 0),
                    new Point2(0, arc.Radius),
                    arc.StartAngle,
                    arcEnd - arc.StartAngle,
                    transform,
                    layer,
                    color);
                break;
            case Circle circle:
                AddFlattenedCurve(
                    circle.Center,
                    new Point2(circle.Radius, 0),
                    new Point2(0, circle.Radius),
                    0,
                    Math.PI * 2,
                    transform,
                    layer,
                    color);
                break;
            case Ellipse ellipse:
                AddFlattenedEllipse(ellipse, transform, layer, color);
                break;
            case Solid solid:
                AddPolygon(
                    [[
                        transform.Apply(new Point2(solid.FirstCorner.X, solid.FirstCorner.Y)),
                        transform.Apply(new Point2(solid.SecondCorner.X, solid.SecondCorner.Y)),
                        transform.Apply(new Point2(solid.FourthCorner.X, solid.FourthCorner.Y)),
                        transform.Apply(new Point2(solid.ThirdCorner.X, solid.ThirdCorner.Y))
                    ]],
                    PrimitiveKind.Polygon,
                    layer,
                    color);
                break;
            case Face3D face:
                AddFace3D(face, transform, layer, color);
                break;
            case Mesh mesh:
                AddMesh(mesh, transform, layer, color);
                break;
            case Spline spline:
                AddSpline(spline, transform, layer, color);
                break;
            case Hatch hatch:
                AddHatch(hatch, transform, layer, color);
                break;
            case Wipeout wipeout:
                AddWipeout(wipeout, transform, layer, color);
                break;
            case RasterImage: // External references are never opened.
                break;
            case Ole2Frame ole:
                AddOleFrame(ole, transform, layer);
                break;
            case Leader leader:
                AddLeader(leader, transform, layer, color);
                break;
            case MLine multiline:
                AddMLine(multiline, transform, layer, color);
                break;
            case MultiLeader multiLeader:
                AddMultiLeader(multiLeader, transform, layer, color);
                break;
            case Tolerance tolerance:
                AddTolerance(tolerance, transform, layer, color);
                break;
            case Solid3D solid3D:
                AddEntityBounds(solid3D, transform, layer, color);
                break;
            case CadBody body:
                AddEntityBounds(body, transform, layer, color);
                break;
            case Region region:
                AddEntityBounds(region, transform, layer, color);
                break;
            case Shape shape:
                AddEntityBounds(shape, transform, layer, color);
                break;
            case TableEntity table:
                if (!AddProxyGeometries(table, transform, layer, color))
                    AddEntityBounds(table, transform, layer, color);
                break;
            case PdfUnderlay underlay:
                if (!AddProxyGeometries(underlay, transform, layer, color))
                    AddEntityBounds(underlay, transform, layer, color);
                break;
            case Dimension dimension:
                AppendDimension(
                    dimension, transform, layer, color, depth,
                    groupPath ?? []);
                break;
            case CadPoint point:
                AddPoint(point, transform, layer, color);
                break;
            case AttributeDefinition attributeDefinition:
                AddText(
                    depth == 0 ? ResolveAttributeDefinitionValue(attributeDefinition) : attributeDefinition.Value,
                    attributeDefinition.InsertPoint,
                    attributeDefinition.Height,
                    attributeDefinition.Rotation,
                    transform,
                    layer,
                    color);
                break;
            case TextEntity text:
                AddText(text.Value, text.InsertPoint, ObjectCadText.ImportHeight(text.Height, text.Style.Height), text.Rotation, transform, layer, color);
                break;
            case MText text:
                AddMText(text, transform, layer, color);
                break;
            case Insert insert:
                AppendInsert(
                    insert, transform, layer, color, depth,
                    groupPath ?? []);
                break;
            default:
                if (AddProxyGeometries(entity, transform, layer, color)) break;
                _unsupported[entity.ObjectName] = _unsupported.GetValueOrDefault(entity.ObjectName) + 1;
                break;
        }

        _activeProperties = previousProperties;

    }

    private Bounds2 ResolveProjectBounds(CadDocument document, Bounds2 entityBounds)
    {

        var minimum = document.Header.ModelSpaceExtMin;
        var maximum = document.Header.ModelSpaceExtMax;
        if (!double.IsFinite(minimum.X) || !double.IsFinite(minimum.Y) ||
            !double.IsFinite(maximum.X) || !double.IsFinite(maximum.Y) ||
            maximum.X <= minimum.X || maximum.Y <= minimum.Y)
            return entityBounds;

        var projected = new List<Point2>(9);
        for (var y = 0; y < 3; y++)
        for (var x = 0; x < 3; x++)
        {
            projected.Add(ProjectSource(new Point2(
                minimum.X + (maximum.X - minimum.X) * x / 2,
                minimum.Y + (maximum.Y - minimum.Y) * y / 2)));
        }

        var declaredBounds = Bounds2.FromPoints(projected);
        if (!declaredBounds.IsFinite) return entityBounds;

        var margin = Math.Max(declaredBounds.Width, declaredBounds.Height) * 0.001;
        var validationBounds = new Bounds2(
            declaredBounds.MinX - margin,
            declaredBounds.MinY - margin,
            declaredBounds.MaxX + margin,
            declaredBounds.MaxY + margin);
        var insideCount = _primitives.Count(primitive => primitive.Bounds.Intersects(validationBounds));
        if (insideCount < _primitives.Count * 0.9) return entityBounds;

        var outsideCount = _primitives.Count - insideCount;
        if (outsideCount > 0)
            Console.Error.WriteLine(
                $"Ignored {outsideCount} model-space entities outside the declared DXF extents when calculating project bounds.");
        return declaredBounds;
    }

    internal static Func<Bounds2, bool>? SpatialInlierFilter(IReadOnlyList<Bounds2> bounds)
    {
        if (bounds.Count < MinimumOutlierFilterPrimitives) return null;
        var allBounds = bounds[0];
        foreach (var bound in bounds.Skip(1))
            allBounds = allBounds.Union(bound);
        if (!allBounds.IsFinite ||
            Math.Max(allBounds.Width, allBounds.Height) < SuspiciousProjectSpanMeters)
            return null;

        var buckets = new Dictionary<(long X, long Y), int>();
        foreach (var bound in bounds)
        {
            if (!IsUsableForOutlierSeed(bound)) continue;
            var center = BoundsCenter(bound);
            var key = (
                (long)Math.Floor(center.X / OutlierClusterGridMeters),
                (long)Math.Floor(center.Y / OutlierClusterGridMeters));
            buckets[key] = buckets.GetValueOrDefault(key) + 1;
        }
        if (buckets.Count == 0) return null;

        var seed = buckets
            .OrderByDescending(pair => pair.Value)
            .ThenBy(pair => pair.Key.X)
            .ThenBy(pair => pair.Key.Y)
            .First().Key;
        var seedCenter = new Point2(
            (seed.X + 0.5) * OutlierClusterGridMeters,
            (seed.Y + 0.5) * OutlierClusterGridMeters);

        return bounds.Any(bound => IsSpatialInlier(bound, seedCenter)) ? bound => IsSpatialInlier(bound, seedCenter) : null;
    }

    private static bool IsUsableForOutlierSeed(Bounds2 bounds) =>
        bounds.IsFinite &&
        bounds.Width >= 0 &&
        bounds.Height >= 0 &&
        bounds.Width <= MaximumPrimitiveSpanMeters &&
        bounds.Height <= MaximumPrimitiveSpanMeters;

    private static bool IsSpatialInlier(Bounds2 bounds, Point2 seedCenter)
    {
        if (!IsUsableForOutlierSeed(bounds)) return false;
        var center = BoundsCenter(bounds);
        var dx = center.X - seedCenter.X;
        var dy = center.Y - seedCenter.Y;
        return Math.Sqrt(dx * dx + dy * dy) <= OutlierClusterKeepRadiusMeters;
    }

    private static Point2 BoundsCenter(Bounds2 bounds) => new(
        (bounds.MinX + bounds.MaxX) / 2,
        (bounds.MinY + bounds.MaxY) / 2);

    private string EntityHandle(Entity entity)
    {
        if (entity.Handle != 0) return entity.Handle.ToString("X");
        return $"UNASSIGNED-{++_missingHandleSequence:X}";
    }

    private void AppendInsert(
        Insert insert,
        Affine2 parent,
        string layer,
        uint color,
        int depth,
        IReadOnlyList<CadGroupPath> groupPath)
    {
        if (insert.Block is null) return;
        var childGroupPath = groupPath
            .Append(new CadGroupPath(EntityHandle(insert), insert.Block.Name, CadEntityNameData.Read(insert)))
            .ToArray();
        var basePoint = insert.Block.BlockEntity?.BasePoint ?? new XYZ();
        var rows = Math.Max(1, (int)insert.RowCount);
        var columns = Math.Max(1, (int)insert.ColumnCount);
        for (var row = 0; row < rows; row++)
        for (var column = 0; column < columns; column++)
        {
            var insertion = new Point2(
                insert.InsertPoint.X + column * insert.ColumnSpacing,
                insert.InsertPoint.Y + row * insert.RowSpacing);
            var removeBase = new Affine2(1, 0, 0, 1, -basePoint.X, -basePoint.Y);
            var local = removeBase
                .Then(Affine2.Insert(insertion, insert.XScale, insert.YScale, insert.Rotation))
                .Then(parent);
            foreach (var child in _traversal.Ordered(insert.Block))
                if (CadEntityTraversal.IncludeInsertChild(insert, child))
                    AppendEntity(child, local, layer, color, depth + 1, childGroupPath);
        }
        foreach (var attribute in insert.Attributes)
            AppendEntity(attribute, parent, layer, color, depth + 1, childGroupPath);
    }

    private void AppendDimension(
        Dimension dimension,
        Affine2 transform,
        string layer,
        uint color,
        int depth,
        IReadOnlyList<CadGroupPath> groupPath)
    {
        if (dimension.Block is null) return;
        var childGroupPath = groupPath
            .Append(new CadGroupPath(EntityHandle(dimension), dimension.Block.Name, CadEntityNameData.Read(dimension)))
            .ToArray();
        var basePoint = dimension.Block.BlockEntity?.BasePoint ?? new XYZ();
        var local = new Affine2(1, 0, 0, 1, -basePoint.X, -basePoint.Y).Then(transform);
        foreach (var child in _traversal.Ordered(dimension.Block))
            AppendEntity(child, local, layer, color, depth + 1, childGroupPath);
    }

    private void AddSpline(Spline spline, Affine2 transform, string layer, uint color)
    {
        var controlPoints = spline.ControlPoints
            .Select(point => new Point2(point.X, point.Y))
            .ToArray();
        var sampled = SampleNurbs(
            controlPoints,
            spline.Degree,
            spline.Knots,
            spline.Weights,
            point => ProjectSource(transform.Apply(point)));
        if (sampled.Count < 2)
        {
            sampled = spline.FitPoints
                .Select(point => Source(point, transform))
                .ToList();
        }
        AddPath(sampled, spline.IsClosed, layer, color, pointsAlreadyProjected: true);
    }

    private void AddHatch(Hatch hatch, Affine2 transform, string layer, uint color)
    {
        var rings = BuildHatchRings(hatch, transform);
        if (rings.Count == 0) return;

        // This mirrors ezdxf's NORMAL hatch policy: SOLID hatches are filled,
        // patterned hatches are rendered as clipped pattern lines.
        var pattern = hatch.Pattern;
        if (hatch.IsSolid || pattern is null || pattern.Lines.Count == 0)
        {
            AddPolygon(rings, PrimitiveKind.Polygon, layer, color);
            return;
        }

        if (!TryAddHatchPattern(rings, pattern, transform, layer, color))
        {
            // ezdxf falls back to a solid fill for pathologically dense hatch
            // definitions instead of spending unbounded time generating lines.
            AddPolygon(rings, PrimitiveKind.Polygon, layer, color);
        }
    }

    private void AddInfiniteLine(
        XYZ anchor,
        XYZ vector,
        bool bothDirections,
        Affine2 transform,
        string layer,
        uint color)
    {
        const double length = 20d; // ezdxf Configuration.infinite_line_length
        var magnitude = Math.Sqrt(vector.X * vector.X + vector.Y * vector.Y);
        if (!double.IsFinite(magnitude) || magnitude <= 1e-12) return;
        var direction = new Point2(vector.X / magnitude, vector.Y / magnitude) * length;
        var start = new Point2(anchor.X, anchor.Y);
        var end = start + direction;
        if (bothDirections)
        {
            start -= direction * 0.5;
            end = new Point2(anchor.X, anchor.Y) + direction * 0.5;
        }
        AddPath([transform.Apply(start), transform.Apply(end)], false, layer, color);
    }

    private void AddFace3D(Face3D face, Affine2 transform, string layer, uint color)
    {
        var corners = new[]
        {
            face.FirstCorner,
            face.SecondCorner,
            face.ThirdCorner,
            face.FourthCorner
        };
        var flags = face.Flags;
        var invisible = new[]
        {
            InvisibleEdgeFlags.First,
            InvisibleEdgeFlags.Second,
            InvisibleEdgeFlags.Third,
            InvisibleEdgeFlags.Fourth
        };
        for (var index = 0; index < 4; index++)
        {
            if ((flags & invisible[index]) != 0) continue;
            AddPath(
                [
                    transform.Apply(new Point2(corners[index].X, corners[index].Y)),
                    transform.Apply(new Point2(corners[(index + 1) % 4].X, corners[(index + 1) % 4].Y))
                ],
                false,
                layer,
                color);
        }
    }

    private void AddMesh(Mesh mesh, Affine2 transform, string layer, uint color)
    {
        var vertices = mesh.Vertices.ToArray();
        foreach (var edge in mesh.Edges)
        {
            if (edge.Start < 0 || edge.End < 0 || edge.Start >= vertices.Length || edge.End >= vertices.Length)
                continue;
            AddPath(
                [
                    transform.Apply(new Point2(vertices[edge.Start].X, vertices[edge.Start].Y)),
                    transform.Apply(new Point2(vertices[edge.End].X, vertices[edge.End].Y))
                ],
                false,
                layer,
                color);
        }
    }

    private void AddPolyfaceMesh(PolyfaceMesh mesh, Affine2 transform, string layer, uint color)
    {
        var vertices = mesh.Vertices.ToArray();
        foreach (var face in mesh.Faces)
        {
            var indices = new[] { face.Index1, face.Index2, face.Index3, face.Index4 }
                .Where(index => index != 0)
                .ToArray();
            if (indices.Length < 2) continue;
            for (var index = 0; index < indices.Length; index++)
            {
                // A negative index means the edge starting at this vertex is hidden.
                if (indices[index] < 0) continue;
                var startIndex = Math.Abs(indices[index]) - 1;
                var endIndex = Math.Abs(indices[(index + 1) % indices.Length]) - 1;
                if (startIndex < 0 || endIndex < 0 ||
                    startIndex >= vertices.Length || endIndex >= vertices.Length)
                    continue;
                AddPath(
                    [
                        transform.Apply(new Point2(vertices[startIndex].Location.X, vertices[startIndex].Location.Y)),
                        transform.Apply(new Point2(vertices[endIndex].Location.X, vertices[endIndex].Location.Y))
                    ],
                    false,
                    layer,
                    color);
            }
        }
    }

    private void AddLwPolyline(LwPolyline polyline, Affine2 transform, string layer, uint color)
    {
        if (modelPreview && _activeProperties is { } pen && polyline.Vertices.Count > 0)
        {
            // The unprojected review viewer works directly in model units.
            var width = polyline.ConstantWidth > 0 ? polyline.ConstantWidth : polyline.Vertices[0].StartWidth;
            var code = DesktopCadStroke.WidthCode(width * double.Hypot(transform.C, transform.D));
            var pattern = ObjectLineTypes.DesktopCode(pen.LineType);
            _activeProperties = pen with
            {
                DesktopLineType = pattern, TrackStyle = 5, StrokeWidthMeters = code > 1 ? code / 100d : 0,
                LinePattern = pattern == 0 ? pen.LinePattern : null
            };
        }
        var vertices = polyline.Vertices.Select(vertex => (
            Point: transform.Apply(new Point2(vertex.Location.X, vertex.Location.Y)),
            vertex.Bulge,
            StartWidth: vertex.StartWidth != 0 ? vertex.StartWidth : polyline.ConstantWidth,
            EndWidth: vertex.EndWidth != 0 ? vertex.EndWidth : polyline.ConstantWidth)).ToArray();
        AddWidthAwarePolyline(vertices, polyline.IsClosed, transform, layer, color);
    }

    private void AddPolyline2D(Polyline2D polyline, Affine2 transform, string layer, uint color)
    {
        var vertices = new (Point2 Point, double Bulge, double StartWidth, double EndWidth)[polyline.VertexCount];
        var index = 0;
        // Spline-fit POLYLINE records interleave the control frame with the fitted
        // path. CAD draws only the path; connecting frame vertices creates spikes
        // and overlapping strokes. Keep curve-fit/tangent vertices and their bulges.
        foreach (var vertex in polyline.CompactVertices)
        {
            if ((vertex.Flags & VertexFlags.SplineFrameControlPoint) != 0) continue;
            vertices[index++] = (
                transform.Apply(new Point2(vertex.Location.X, vertex.Location.Y)),
                vertex.Bulge,
                vertex.StartWidth != 0 ? vertex.StartWidth : polyline.StartWidth,
                vertex.EndWidth != 0 ? vertex.EndWidth : polyline.EndWidth);
        }
        foreach (var vertex in polyline.Vertices)
        {
            if ((vertex.Flags & VertexFlags.SplineFrameControlPoint) != 0) continue;
            vertices[index++] = (
                transform.Apply(new Point2(vertex.Location.X, vertex.Location.Y)),
                vertex.Bulge,
                vertex.StartWidth != 0 ? vertex.StartWidth : polyline.StartWidth,
                vertex.EndWidth != 0 ? vertex.EndWidth : polyline.EndWidth);
        }
        if (index != vertices.Length) Array.Resize(ref vertices, index);
        AddWidthAwarePolyline(vertices, polyline.IsClosed, transform, layer, color);
    }

    private Point2[] Polyline3DPoints(Polyline3D polyline, Affine2 transform)
    {
        var points = new Point2[polyline.VertexCount];
        var index = 0;
        foreach (var vertex in polyline.CompactVertices)
            points[index++] = Source(vertex.Location, transform);
        foreach (var vertex in polyline.Vertices)
            points[index++] = Source(vertex.Location, transform);
        return points;
    }

    private void AddWidthAwarePolyline(
        IReadOnlyList<(Point2 Point, double Bulge, double StartWidth, double EndWidth)> vertices,
        bool closed,
        Affine2 transform,
        string layer,
        uint color)
    {
        if (vertices.Count < 2) return;
        // GIS line geometry follows the centerline, including closed/wide polylines.
        if (forExport || vertices.All(vertex => Math.Abs(vertex.StartWidth) < 1e-12 && Math.Abs(vertex.EndWidth) < 1e-12))
        {
            AddBulgePath(vertices.Select(vertex => (vertex.Point, vertex.Bulge)).ToArray(), closed, layer, color);
            return;
        }

        var widthScale = Math.Sqrt(Math.Abs(transform.A * transform.D - transform.B * transform.C));
        if (!double.IsFinite(widthScale) || widthScale <= 1e-12) widthScale = 1;
        var centers = new List<Point2>();
        var widths = new List<double>();
        var segmentCount = closed ? vertices.Count : vertices.Count - 1;
        for (var index = 0; index < segmentCount; index++)
        {
            var current = vertices[index];
            var next = vertices[(index + 1) % vertices.Count];
            var sampled = new List<Point2> { current.Point };
            if (Math.Abs(current.Bulge) < 1e-10)
                sampled.Add(next.Point);
            else
                TessellateBulge(current.Point, next.Point, current.Bulge, sampled);
            for (var sampleIndex = index == 0 ? 0 : 1; sampleIndex < sampled.Count; sampleIndex++)
            {
                var factor = sampleIndex / (double)(sampled.Count - 1);
                centers.Add(sampled[sampleIndex]);
                widths.Add((current.StartWidth + (current.EndWidth - current.StartWidth) * factor) * widthScale);
            }
        }
        if (closed && centers.Count > 1)
        {
            var delta = centers[^1] - centers[0];
            if (Dot(delta, delta) <= 1e-20)
            {
                centers.RemoveAt(centers.Count - 1);
                widths.RemoveAt(widths.Count - 1);
            }
        }
        AddPolygon(PolylineStrokeGeometry.Outlines(centers, widths, closed), PrimitiveKind.Polygon, layer, color);
    }

    private void AddLeader(Leader leader, Affine2 transform, string layer, uint color)
    {
        var points = leader.Vertices
            .Select(vertex => transform.Apply(new Point2(vertex.X, vertex.Y)))
            .ToArray();
        AddPath(points, false, layer, color);
    }

    private void AddMLine(MLine multiline, Affine2 transform, string layer, uint color)
    {
        var centers = multiline.Vertices
            .Select(vertex => transform.Apply(new Point2(vertex.Position.X, vertex.Position.Y)))
            .ToArray();
        if (centers.Length < 2) return;
        var elements = multiline.Style?.Elements;
        if (elements is null || !elements.Any())
        {
            AddPath(centers, multiline.Flags.HasFlag(MLineFlags.Closed), layer, color);
            return;
        }
        var transformScale = Math.Sqrt(Math.Abs(transform.A * transform.D - transform.B * transform.C));
        foreach (var element in elements!)
        {
            var offset = element.Offset * multiline.ScaleFactor * transformScale;
            AddPath(OffsetPolyline(centers, offset, multiline.Flags.HasFlag(MLineFlags.Closed)),
                multiline.Flags.HasFlag(MLineFlags.Closed), layer, color);
        }
    }

    private static Point2[] OffsetPolyline(IReadOnlyList<Point2> points, double offset, bool closed)
    {
        var result = new Point2[points.Count];
        for (var index = 0; index < points.Count; index++)
        {
            var previous = points[closed ? (index - 1 + points.Count) % points.Count : Math.Max(0, index - 1)];
            var next = points[closed ? (index + 1) % points.Count : Math.Min(points.Count - 1, index + 1)];
            var tangent = next - previous;
            var length = Math.Sqrt(Dot(tangent, tangent));
            var normal = length <= 1e-12 ? new Point2(0, 0) : new Point2(-tangent.Y / length, tangent.X / length);
            result[index] = points[index] + normal * offset;
        }
        return result;
    }

    private void AddTolerance(Tolerance tolerance, Affine2 transform, string layer, uint color)
    {
        var direction = tolerance.Direction;
        AddText(
            tolerance.Text,
            tolerance.InsertionPoint,
            tolerance.Style?.TextHeight ?? 1d,
            Math.Atan2(direction.Y, direction.X),
            transform,
            layer,
            color);
    }

    private void AddMultiLeader(MultiLeader leader, Affine2 transform, string layer, uint color)
    {
        var context = leader.ContextData;
        if (context is null)
        {
            if (!AddProxyGeometries(leader, transform, layer, color))
                _unsupported[leader.ObjectName] = _unsupported.GetValueOrDefault(leader.ObjectName) + 1;
            return;
        }

        foreach (var part in CadEntityTraversal.LeaderParts(leader))
        {
            var partColor = part.Color.IsByBlock || part.Color.IsByLayer ? color : ResolveColor(part, color);
            if (part is Leader line) AddLeader(line, transform, layer, partColor);
            else if (part is MText text) AddMText(text, transform, layer, partColor);
        }

        if (leader.BlockContent is not null)
        {
            var location = context.BlockContentLocation;
            var scale = context.BlockContentScale;
            var local = Affine2.Insert(
                    new Point2(location.X, location.Y),
                    scale.X,
                    scale.Y,
                    context.BlockContentRotation)
                .Then(transform);
            foreach (var child in _traversal.Ordered(leader.BlockContent))
                AppendEntity(child, local, layer, color, 1);
        }
    }

    private void AddEntityBounds(Entity entity, Affine2 transform, string layer, uint color)
    {
        var box = entity.GetBoundingBox();
        if (box.Extent != BoundingBoxExtent.Finite) return;
        var min = box.Min;
        var max = box.Max;
        AddPath(
            [
                transform.Apply(new Point2(min.X, min.Y)),
                transform.Apply(new Point2(max.X, min.Y)),
                transform.Apply(new Point2(max.X, max.Y)),
                transform.Apply(new Point2(min.X, max.Y))
            ],
            true,
            layer,
            color);
    }

    private bool AddProxyGeometries(
        Entity entity,
        Affine2 transform,
        string layer,
        uint color)
    {
        var initialCount = _primitives.Count;
        foreach (var geometry in entity.ProxyGeometries)
        {
            switch (geometry)
            {
                case ProxyCircle circle:
                    AddFlattenedCurve(
                        circle.Center,
                        new Point2(circle.Radius, 0),
                        new Point2(0, circle.Radius),
                        0,
                        Math.PI * 2,
                        transform,
                        layer,
                        color);
                    break;
                case ProxyCircularArc arc:
                {
                    var start = Math.Atan2(arc.StartVectorDirection.Y, arc.StartVectorDirection.X);
                    AddFlattenedCurve(
                        arc.Center,
                        new Point2(arc.Radius, 0),
                        new Point2(0, arc.Radius),
                        start,
                        arc.SweepAngle,
                        transform,
                        layer,
                        color);
                    break;
                }
                case ProxyPolygon polygon:
                    AddPolygon(
                        [polygon.Points.Select(point => transform.Apply(new Point2(point.X, point.Y))).ToArray()],
                        PrimitiveKind.Polygon,
                        layer,
                        color);
                    break;
                case ProxyPolyline polyline:
                    AddPath(
                        polyline.Points.Select(point => transform.Apply(new Point2(point.X, point.Y))).ToArray(),
                        false,
                        layer,
                        color);
                    break;
                case ProxyLwPolyine lightweight:
                    AddLwPolyline(lightweight.Entity, transform, layer, color);
                    break;
                case ProxyMesh mesh:
                    AddProxyMesh(mesh, transform, layer, color);
                    break;
                case ProxyShell shell:
                    AddProxyShell(shell, transform, layer, color);
                    break;
                case ProxyRay ray:
                {
                    var vector = ray.Point2 - ray.ConstructionLinePoint;
                    AddInfiniteLine(ray.ConstructionLinePoint, vector, false, transform, layer, color);
                    break;
                }
                case ProxyXLine xline:
                {
                    var vector = xline.Point2 - xline.Point1;
                    AddInfiniteLine(xline.Point1, vector, true, transform, layer, color);
                    break;
                }
                case ProxyText text:
                    AddText(text.Text, text.StartPoint, text.Height,
                        Math.Atan2(text.TextDirection.Y, text.TextDirection.X), transform, layer, color);
                    break;
                case ProxyText2 text:
                    AddText(text.Text, text.StartPoint, text.Height,
                        Math.Atan2(text.TextDirection.Y, text.TextDirection.X), transform, layer, color);
                    break;
                case ProxyUnicodeText text:
                    AddText(text.Text, text.StartPoint, text.Height,
                        Math.Atan2(text.TextDirection.Y, text.TextDirection.X), transform, layer, color);
                    break;
                case ProxyUnicodeText2 text:
                    AddText(text.Text, text.StartPoint, text.Height,
                        Math.Atan2(text.TextDirection.Y, text.TextDirection.X), transform, layer, color);
                    break;
            }
        }
        return _primitives.Count > initialCount;
    }

    private void AddProxyMesh(ProxyMesh mesh, Affine2 transform, string layer, uint color)
    {
        if (mesh.RowCount < 1 || mesh.ColumnCount < 1) return;
        var vertices = mesh.Vertices.ToArray();
        for (var row = 0; row < mesh.RowCount; row++)
        for (var column = 0; column < mesh.ColumnCount; column++)
        {
            var index = row * mesh.ColumnCount + column;
            if (index >= vertices.Length) continue;
            if (column + 1 < mesh.ColumnCount && index + 1 < vertices.Length)
                AddPath([
                    transform.Apply(new Point2(vertices[index].X, vertices[index].Y)),
                    transform.Apply(new Point2(vertices[index + 1].X, vertices[index + 1].Y))], false, layer, color);
            if (row + 1 < mesh.RowCount && index + mesh.ColumnCount < vertices.Length)
                AddPath([
                    transform.Apply(new Point2(vertices[index].X, vertices[index].Y)),
                    transform.Apply(new Point2(vertices[index + mesh.ColumnCount].X, vertices[index + mesh.ColumnCount].Y))], false, layer, color);
        }
    }

    private void AddProxyShell(ProxyShell shell, Affine2 transform, string layer, uint color)
    {
        var vertices = shell.Vertices.ToArray();
        foreach (var face in shell.Faces)
        {
            var points = face
                .Select(index => Math.Abs(index))
                .Where(index => index < vertices.Length)
                .Select(index => transform.Apply(new Point2(vertices[index].X, vertices[index].Y)))
                .ToArray();
            AddPath(points, true, layer, color);
        }
    }

    private void AddOleFrame(Ole2Frame ole, Affine2 transform, string layer)
    {
        var upperLeft = transform.Apply(new Point2(ole.UpperLeftCorner.X, ole.UpperLeftCorner.Y));
        var lowerRight = transform.Apply(new Point2(ole.LowerRightCorner.X, ole.LowerRightCorner.Y));
        AddPolygon(
            [[upperLeft, new Point2(lowerRight.X, upperLeft.Y), lowerRight, new Point2(upperLeft.X, lowerRight.Y)]],
            PrimitiveKind.Polygon,
            layer,
            0xffc0c0c0);
    }

    private List<IReadOnlyList<Point2>> BuildHatchRings(Hatch hatch, Affine2 transform)
    {
        var rings = new List<IReadOnlyList<Point2>>();
        for (var pathIndex = 0; pathIndex < hatch.Paths.Count; pathIndex++)
        {
            var boundary = hatch.Paths[pathIndex];
            List<Point2> ring;
            try
            {
                if (boundary.IsPolyline)
                {
                    // ACadSharp creates an Arc from every non-zero bulge. Some
                    // real-world files contain a non-zero bulge on two identical
                    // consecutive vertices, which produces an illegal radius of
                    // zero. Flatten polyline boundaries locally so degenerate
                    // segments can be ignored without rejecting the whole file.
                    var polyline = boundary.Edges
                        .OfType<Hatch.BoundaryPath.Polyline>()
                        .FirstOrDefault();
                    if (polyline is null) continue;
                    var bulges = polyline.Bulges.ToArray();
                    var vertices = polyline.Vertices
                        .Select((point, index) => (
                            new Point2(point.X, point.Y),
                            index < bulges.Length ? bulges[index] : 0d))
                        .ToArray();
                    ring = SampleBulgePath(vertices, polyline.IsClosed)
                        .Select(transform.Apply)
                        .ToList();
                }
                else
                {
                    // ACadSharp owns the subtle edge rules for clockwise arcs,
                    // ellipse parameter ranges, spline knots and edge ordering.
                    ring = boundary.GetPoints(64)
                        .Select(point => transform.Apply(new Point2(point.X, point.Y)))
                        .ToList();
                }
            }
            catch (ArgumentException error)
            {
                Console.Error.WriteLine(
                    $"Skipped invalid HATCH {EntityHandle(hatch)} boundary {pathIndex}: {error.Message}");
                continue;
            }
            RemoveRepeatedEndPoint(ring);
            if (ring.Count >= 3) rings.Add(ring);
        }
        return rings;
    }

    private bool TryAddHatchPattern(
        IReadOnlyList<IReadOnlyList<Point2>> rings,
        HatchPattern pattern,
        Affine2 transform,
        string layer,
        uint color)
    {
        var sourceBounds = Bounds2.FromPoints(rings.SelectMany(ring => ring).ToArray());
        if (!sourceBounds.IsFinite) return true;

        var segments = new List<Point2>();
        foreach (var definition in pattern.Lines)
        {
            var rawOrigin = new Point2(definition.BasePoint.X, definition.BasePoint.Y);
            var rawDirection = new Point2(definition.Direction.X, definition.Direction.Y);
            var rawDirectionLength = Math.Sqrt(
                rawDirection.X * rawDirection.X + rawDirection.Y * rawDirection.Y);
            if (!double.IsFinite(rawDirectionLength) || rawDirectionLength <= 1e-12) continue;
            rawDirection = rawDirection * (1d / rawDirectionLength);

            var origin = transform.Apply(rawOrigin);
            var transformedDirectionPoint = transform.Apply(rawOrigin + rawDirection);
            var direction = transformedDirectionPoint - origin;
            var directionLength = Math.Sqrt(direction.X * direction.X + direction.Y * direction.Y);
            if (!double.IsFinite(directionLength) || directionLength <= 1e-12) continue;
            direction = direction * (1d / directionLength);

            var rawOffset = new Point2(definition.Offset.X, definition.Offset.Y);
            var offset = transform.Apply(rawOrigin + rawOffset) - origin;
            var normalDistance = Cross(direction, offset);
            if (!double.IsFinite(normalDistance) || Math.Abs(normalDistance) < MinimumHatchLineDistance)
                return false;

            var distances = rings
                .SelectMany(ring => ring)
                .Select(point => Cross(direction, point - origin))
                .ToArray();
            var firstFactor = distances.Min() / normalDistance;
            var lastFactor = distances.Max() / normalDistance;
            if (firstFactor > lastFactor) (firstFactor, lastFactor) = (lastFactor, firstFactor);
            if (!double.IsFinite(firstFactor) || !double.IsFinite(lastFactor) ||
                lastFactor - firstFactor > MaximumHatchSegments ||
                firstFactor < long.MinValue || lastFactor > long.MaxValue)
                return false;
            var firstLine = (long)Math.Ceiling(firstFactor);
            var lastLine = (long)Math.Floor(lastFactor);
            if (lastLine < firstLine) continue;

            var dashes = definition.DashLengths
                .Select(value => (double)value * directionLength)
                .ToArray();
            if (dashes.Any(value => !double.IsFinite(value))) return false;
            for (var lineNumber = firstLine; lineNumber <= lastLine; lineNumber++)
            {
                var lineOrigin = origin + offset * lineNumber;
                var intersections = HatchIntersections(rings, lineOrigin, direction);
                for (var index = 0; index + 1 < intersections.Count; index += 2)
                {
                    AppendPatternSegment(
                        segments,
                        lineOrigin,
                        direction,
                        intersections[index],
                        intersections[index + 1],
                        dashes);
                    if (segments.Count / 2 > MaximumHatchSegments) return false;
                }
            }
        }

        if (segments.Count == 0) return true;
        var projectedSegments = new Point2[segments.Count];
        for (var index = 0; index < segments.Count; index++)
            projectedSegments[index] = ProjectSource(segments[index]);
        if (projectedSegments.Any(point => !double.IsFinite(point.X) || !double.IsFinite(point.Y)))
            return true;

        var projectedBoundary = rings
            .SelectMany(ring => ring)
            .Select(ProjectSource)
            .Where(IsFinite)
            .ToArray();
        var bounds = Bounds2.FromPoints(projectedBoundary);
        if (!bounds.IsFinite) return true;
        _primitives.Add(new CadPrimitive(
            PrimitiveKind.HatchPattern,
            layer,
            color,
            bounds,
            MinimumZoom(bounds),
            projectedSegments,
            Properties: _activeProperties));
        return true;
    }

    private static List<double> HatchIntersections(
        IReadOnlyList<IReadOnlyList<Point2>> rings,
        Point2 lineOrigin,
        Point2 direction)
    {
        var intersections = new List<double>();
        foreach (var ring in rings)
        {
            for (var index = 0; index < ring.Count; index++)
            {
                var start = ring[index];
                var end = ring[(index + 1) % ring.Count];
                var startDistance = Cross(direction, start - lineOrigin);
                var endDistance = Cross(direction, end - lineOrigin);
                // A half-open crossing test counts a shared vertex exactly once.
                if (!((startDistance <= 0 && endDistance > 0) ||
                      (endDistance <= 0 && startDistance > 0)))
                    continue;
                var factor = startDistance / (startDistance - endDistance);
                var point = start + (end - start) * factor;
                intersections.Add(Dot(point - lineOrigin, direction));
            }
        }
        intersections.Sort();
        return intersections;
    }

    private static void AppendPatternSegment(
        List<Point2> output,
        Point2 origin,
        Point2 direction,
        double start,
        double end,
        IReadOnlyList<double> dashes)
    {
        if (end - start <= 1e-12) return;
        var patternLength = dashes.Sum(Math.Abs);
        if (dashes.Count == 0 || patternLength <= 1e-9)
        {
            output.Add(origin + direction * start);
            output.Add(origin + direction * end);
            return;
        }

        var cycleStart = Math.Floor(start / patternLength) * patternLength;
        var cursor = cycleStart;
        while (cursor < end)
        {
            foreach (var dash in dashes)
            {
                var length = Math.Abs(dash);
                if (dash == 0)
                {
                    if (cursor >= start && cursor <= end)
                    {
                        var point = origin + direction * cursor;
                        output.Add(point);
                        output.Add(point);
                    }
                    continue;
                }

                var next = cursor + length;
                if (dash > 0 && next > start && cursor < end)
                {
                    output.Add(origin + direction * Math.Max(cursor, start));
                    output.Add(origin + direction * Math.Min(next, end));
                }
                cursor = next;
                if (cursor >= end) break;
            }
        }
    }

    private static double Dot(Point2 left, Point2 right) => left.X * right.X + left.Y * right.Y;

    private static double Cross(Point2 left, Point2 right) => left.X * right.Y - left.Y * right.X;

    private void AddWipeout(Wipeout wipeout, Affine2 transform, string layer, uint color)
    {
        var ring = new List<Point2>();
        foreach (var vertex in wipeout.ClipBoundaryVertices)
        {
            var localX = vertex.X + 0.5;
            var localY = vertex.Y + 0.5;
            ring.Add(transform.Apply(new Point2(
                wipeout.InsertPoint.X + wipeout.UVector.X * localX + wipeout.VVector.X * localY,
                wipeout.InsertPoint.Y + wipeout.UVector.Y * localX + wipeout.VVector.Y * localY)));
        }
        RemoveRepeatedEndPoint(ring);
        AddPolygon([ring], PrimitiveKind.Wipeout, layer, color);
    }

    private void AddPolygon(
        IReadOnlyList<IReadOnlyList<Point2>> sourceRings,
        PrimitiveKind kind,
        string layer,
        uint color)
    {
        var points = new List<Point2>();
        var boundsPoints = new List<Point2>();
        foreach (var sourceRing in sourceRings)
        {
            if (sourceRing.Count < 3) continue;
            var projectedRing = sourceRing
                .Where(IsFinite)
                .Select(ProjectSource)
                .Where(IsFinite)
                .ToArray();
            if (projectedRing.Length < 3) continue;
            if (points.Count > 0) points.Add(new Point2(double.NaN, double.NaN));
            points.AddRange(projectedRing);
            boundsPoints.AddRange(projectedRing);
        }
        if (boundsPoints.Count < 3) return;
        var bounds = Bounds2.FromPoints(boundsPoints);
        if (!bounds.IsFinite) return;
        _primitives.Add(new CadPrimitive(
            kind,
            layer,
            color,
            bounds,
            MinimumZoom(bounds),
            points,
            true,
            Properties: _activeProperties));
    }

    private static List<Point2> SampleNurbs(
        IReadOnlyList<Point2> controlPoints,
        int degree,
        IReadOnlyList<double> knots,
        IReadOnlyList<double> weights,
        Func<Point2, Point2> map)
    {
        var output = new List<Point2>();
        if (degree < 1 || controlPoints.Count <= degree ||
            knots.Count < controlPoints.Count + degree + 1)
            return output;

        var start = knots[degree];
        var end = knots[knots.Count - degree - 1];
        if (!double.IsFinite(start) || !double.IsFinite(end) || end <= start)
            return output;

        for (var span = degree; span < knots.Count - degree - 1; span++)
        {
            var spanStart = Math.Max(start, knots[span]);
            var spanEnd = Math.Min(end, knots[span + 1]);
            if (spanEnd - spanStart <= 1e-12) continue;
            var first = map(EvaluateNurbs(controlPoints, degree, knots, weights, spanStart));
            var last = map(EvaluateNurbs(controlPoints, degree, knots, weights, spanEnd));
            if (output.Count == 0) output.Add(first);
            SampleNurbsInterval(
                output, controlPoints, degree, knots, weights, map,
                spanStart, spanEnd, first, last, 0);
            if (output.Count >= 2048) break;
        }
        return output;
    }

    private static void SampleNurbsInterval(
        List<Point2> output,
        IReadOnlyList<Point2> controlPoints,
        int degree,
        IReadOnlyList<double> knots,
        IReadOnlyList<double> weights,
        Func<Point2, Point2> map,
        double start,
        double end,
        Point2 first,
        Point2 last,
        int depth)
    {
        var middleParameter = (start + end) * 0.5;
        var middle = map(EvaluateNurbs(controlPoints, degree, knots, weights, middleParameter));
        var chordMiddle = (first + last) * 0.5;
        var deviation = middle - chordMiddle;
        if (depth >= 10 || output.Count >= 2048 ||
            deviation.X * deviation.X + deviation.Y * deviation.Y <= 0.0004)
        {
            AppendConnected(output, last);
            return;
        }
        SampleNurbsInterval(
            output, controlPoints, degree, knots, weights, map,
            start, middleParameter, first, middle, depth + 1);
        SampleNurbsInterval(
            output, controlPoints, degree, knots, weights, map,
            middleParameter, end, middle, last, depth + 1);
    }

    private static Point2 EvaluateNurbs(
        IReadOnlyList<Point2> controls,
        int degree,
        IReadOnlyList<double> knots,
        IReadOnlyList<double> weights,
        double parameter)
    {
        var count = controls.Count;
        var span = parameter >= knots[count]
            ? count - 1
            : FindKnotSpan(count, degree, knots, parameter);
        var x = new double[degree + 1];
        var y = new double[degree + 1];
        var w = new double[degree + 1];
        for (var index = 0; index <= degree; index++)
        {
            var controlIndex = span - degree + index;
            var weight = weights.Count == count ? weights[controlIndex] : 1d;
            x[index] = controls[controlIndex].X * weight;
            y[index] = controls[controlIndex].Y * weight;
            w[index] = weight;
        }
        for (var level = 1; level <= degree; level++)
        for (var index = degree; index >= level; index--)
        {
            var knotIndex = span - degree + index;
            var denominator = knots[knotIndex + degree - level + 1] - knots[knotIndex];
            var alpha = Math.Abs(denominator) < 1e-15
                ? 0d
                : (parameter - knots[knotIndex]) / denominator;
            x[index] = (1 - alpha) * x[index - 1] + alpha * x[index];
            y[index] = (1 - alpha) * y[index - 1] + alpha * y[index];
            w[index] = (1 - alpha) * w[index - 1] + alpha * w[index];
        }
        return Math.Abs(w[degree]) < 1e-15
            ? new Point2(x[degree], y[degree])
            : new Point2(x[degree] / w[degree], y[degree] / w[degree]);
    }

    private static int FindKnotSpan(
        int controlCount,
        int degree,
        IReadOnlyList<double> knots,
        double parameter)
    {
        var low = degree;
        var high = controlCount;
        var middle = (low + high) / 2;
        while (parameter < knots[middle] || parameter >= knots[middle + 1])
        {
            if (parameter < knots[middle]) high = middle;
            else low = middle;
            middle = (low + high) / 2;
        }
        return middle;
    }

    private static void AppendConnected(List<Point2> points, Point2 point)
    {
        if (points.Count == 0)
        {
            points.Add(point);
            return;
        }
        var delta = point - points[^1];
        if (delta.X * delta.X + delta.Y * delta.Y > 1e-20)
            points.Add(point);
    }

    private static void RemoveRepeatedEndPoint(List<Point2> points)
    {
        if (points.Count < 2) return;
        var delta = points[^1] - points[0];
        if (delta.X * delta.X + delta.Y * delta.Y <= 1e-20)
            points.RemoveAt(points.Count - 1);
    }

    private void AddFlattenedCurve(
        XYZ center,
        Point2 firstAxis,
        Point2 secondAxis,
        double startAngle,
        double sweepAngle,
        Affine2 transform,
        string layer,
        uint color)
    {
        var absoluteSweep = Math.Abs(sweepAngle);
        if (!double.IsFinite(absoluteSweep) || absoluteSweep <= 1e-12)
            return;
        sweepAngle = Math.CopySign(Math.Min(absoluteSweep, Math.PI * 2), sweepAngle);

        Point2 ProjectAt(double angle) => SourceRaw(
            center.X + firstAxis.X * Math.Cos(angle) + secondAxis.X * Math.Sin(angle),
            center.Y + firstAxis.Y * Math.Cos(angle) + secondAxis.Y * Math.Sin(angle),
            transform);

        var projectedCenter = SourceRaw(center.X, center.Y, transform);
        var maximumRadius = new[] { 0d, Math.PI / 2, Math.PI, Math.PI * 1.5 }
            .Select(ProjectAt)
            .Select(point => Distance(point, projectedCenter))
            .Where(double.IsFinite)
            .DefaultIfEmpty(0)
            .Max();
        if (maximumRadius <= 1e-9) return;

        // Equivalent in purpose to ezdxf Path.flattening(): subdivide until
        // the projected midpoint is sufficiently close to the chord. Capping
        // the initial span at 90 degrees also makes a full circle observable
        // to the midpoint test. Each point is transformed and projected on
        // its own, so non-uniform INSERT scaling and non-linear CRS projection
        // cannot invalidate a reconstructed center/axis representation.
        var tolerance = Math.Clamp(maximumRadius * 1e-4, 0.005, 0.25);
        var initialSegments = Math.Clamp(
            (int)Math.Ceiling(Math.Abs(sweepAngle) / (Math.PI / 2)),
            1,
            4);
        var points = new List<Point2>();
        var firstAngle = startAngle;
        var firstPoint = ProjectAt(firstAngle);
        if (!IsFinite(firstPoint)) return;
        points.Add(firstPoint);
        for (var index = 0; index < initialSegments; index++)
        {
            var segmentStart = startAngle + sweepAngle * index / initialSegments;
            var segmentEnd = startAngle + sweepAngle * (index + 1) / initialSegments;
            var startPoint = index == 0 ? firstPoint : points[^1];
            var endPoint = ProjectAt(segmentEnd);
            if (!IsFinite(endPoint)) return;
            FlattenCurveSegment(
                ProjectAt,
                segmentStart,
                segmentEnd,
                startPoint,
                endPoint,
                tolerance,
                0,
                points);
        }

        var closed = Math.Abs(sweepAngle) >= Math.PI * 2 - 1e-10;
        if (closed) RemoveRepeatedEndPoint(points);
        AddPath(points, closed, layer, color, pointsAlreadyProjected: true);
    }

    private void AddFlattenedEllipse(Ellipse ellipse, Affine2 transform, string layer, uint color)
    {
        var start = ellipse.StartParameter;
        var end = ellipse.EndParameter;
        while (end <= start) end += Math.PI * 2;
        var major = new Point2(ellipse.MajorAxisEndPoint.X, ellipse.MajorAxisEndPoint.Y);
        var minor = new Point2(-major.Y * ellipse.RadiusRatio, major.X * ellipse.RadiusRatio);
        AddFlattenedCurve(
            ellipse.Center,
            major,
            minor,
            start,
            ellipse.IsFullEllipse ? Math.PI * 2 : end - start,
            transform,
            layer,
            color);
    }

    private static void FlattenCurveSegment(
        Func<double, Point2> projectAt,
        double startAngle,
        double endAngle,
        Point2 start,
        Point2 end,
        double tolerance,
        int depth,
        List<Point2> output)
    {
        const int maximumDepth = 12;
        var middleAngle = (startAngle + endAngle) * 0.5;
        var middle = projectAt(middleAngle);
        if (!IsFinite(middle)) return;
        if (depth >= maximumDepth || PointToSegmentDistance(middle, start, end) <= tolerance)
        {
            AppendConnected(output, end);
            return;
        }
        FlattenCurveSegment(
            projectAt, startAngle, middleAngle, start, middle,
            tolerance, depth + 1, output);
        FlattenCurveSegment(
            projectAt, middleAngle, endAngle, middle, end,
            tolerance, depth + 1, output);
    }

    private static double PointToSegmentDistance(Point2 point, Point2 start, Point2 end)
    {
        var delta = end - start;
        var lengthSquared = delta.X * delta.X + delta.Y * delta.Y;
        if (lengthSquared <= 1e-24) return Distance(point, start);
        var factor = Math.Clamp(
            ((point.X - start.X) * delta.X + (point.Y - start.Y) * delta.Y) /
            lengthSquared,
            0,
            1);
        return Distance(point, start + delta * factor);
    }

    private static double Distance(Point2 first, Point2 second)
    {
        var delta = first - second;
        return Math.Sqrt(delta.X * delta.X + delta.Y * delta.Y);
    }

    private static bool IsFinite(Point2 point) =>
        double.IsFinite(point.X) && double.IsFinite(point.Y);

    private void AddBulgePath(
        IReadOnlyList<(Point2 Point, double Bulge)> vertices,
        bool closed,
        string layer,
        uint color)
    {
        AddPath(SampleBulgePath(vertices, closed), closed, layer, color);
    }

    private static List<Point2> SampleBulgePath(
        IReadOnlyList<(Point2 Point, double Bulge)> vertices,
        bool closed)
    {
        var output = new List<Point2>();
        if (vertices.Count < 2) return output;
        var segmentCount = closed ? vertices.Count : vertices.Count - 1;
        for (var index = 0; index < segmentCount; index++)
        {
            var current = vertices[index];
            var next = vertices[(index + 1) % vertices.Count];
            if (output.Count == 0) output.Add(current.Point);
            if (Math.Abs(current.Bulge) < 1e-10)
            {
                AppendConnected(output, next.Point);
                continue;
            }
            TessellateBulge(current.Point, next.Point, current.Bulge, output);
        }
        // An open polyline may explicitly repeat its first vertex to draw the
        // final segment (the 84C test entity does this). Keep that
        // endpoint unless the entity itself is flagged as closed.
        if (closed) RemoveRepeatedEndPoint(output);
        return output;
    }

    internal static void TessellateBulge(Point2 start, Point2 end, double bulge, List<Point2> output)
    {
        var delta = end - start;
        var chord = Math.Sqrt(delta.X * delta.X + delta.Y * delta.Y);
        if (chord < 1e-12) { output.Add(end); return; }
        // Work relative to the chord, as in the desktop CAD renderer. A
        // shallow bulge can have a center hundreds of kilometres away.
        if (.5 * chord * Math.Abs(bulge) <= .01) { output.Add(end); return; }
        var offset = .25 / bulge - .25 * bulge;
        var normal = new Point2(-delta.Y, delta.X);
        var sweep = 4 * Math.Atan(bulge);
        var radius = chord * double.Hypot(.5, offset);
        if (!double.IsFinite(radius)) { output.Add(end); return; }
        var count = ObjectCurveGeometry.SampleCount(radius, sweep);
        for (var index = 1; index < count; index++)
        {
            var angle = sweep * index / count;
            var sin = Math.Sin(angle);
            var half = Math.Sin(.5 * angle);
            var oneMinusCos = 2 * half * half;
            output.Add(start + delta * (.5 * oneMinusCos + offset * sin) +
                normal * (offset * oneMinusCos - .5 * sin));
        }
        output.Add(end);
    }

    private void AddPath(
        IReadOnlyList<Point2> sourcePoints,
        bool closed,
        string layer,
        uint color,
        bool pointsAlreadyProjected = false,
        CadEntityProperties? properties = null)
    {
        if (sourcePoints.Count < 2) return;
        var points = pointsAlreadyProjected
            ? sourcePoints.Where(IsFinite).ToArray()
            : sourcePoints
                .Where(IsFinite)
                .Select(ProjectSource)
                .Where(IsFinite)
                .ToArray();
        if (points.Length < 2) return;
        var bounds = Bounds2.FromPoints(points);
        if (!bounds.IsFinite) return;
        if (modelPreview && (properties ?? _activeProperties) is { StrokeWidthMeters: > 0 } pen)
            bounds = bounds.Expand(pen.StrokeWidthMeters * (pen.DesktopLineType is 8 or 9 ? 4 : .5));
        _primitives.Add(new CadPrimitive(
            PrimitiveKind.Path,
            layer,
            color,
            bounds,
            MinimumZoom(bounds),
            points,
            closed,
            Properties: properties ?? _activeProperties));
    }

    private CadEntityProperties CreateProperties(
        Entity entity,
        IReadOnlyList<CadGroupPath> groupPath,
        string layer,
        uint color)
    {
        var lineType = entity.GetActiveLineType();
        var pattern = lineType?.Segments
            .Select(segment => segment.Length)
            .ToArray();
        var scale = entity.LineTypeScale;
        var handle = EntityHandle(entity);
        var kmlProperties = CadKmlData.ReadProperties(entity);
        return new CadEntityProperties(
            EntityHandle: handle,
            EntityType: EntityTypeName(entity),
            DisplayProperties: kmlProperties.Count == 0
                ? null
                : new CadEntityDisplayProperties(
                    EntityTypeName(entity),
                    [new CadEntityPropertyGroup("KML", kmlProperties)]),
            Visible: !entity.isHide && _activeProperties?.IsHide != true,
            IsHide: entity.isHide || _activeProperties?.IsHide == true,
            LineWeight: entity.GetActiveLineWeightType().GetLineWeightValue(),
            LineType: lineType?.Name,
            LineTypeScale: double.IsFinite(scale) && scale > 0 ? scale : 1,
            LinePattern: pattern is { Length: > 0 } ? pattern : null,
            IsGroupChild: groupPath.Count > 0,
            GroupKey: groupPath.Count > 0 ? groupPath[0].Handle : null,
            VectorIconId: CadVectorIconData.TryGetIconId(entity, out var iconId) ? iconId : null,
            Name: groupPath.Count > 0 ? groupPath[0].EntityName :
                CadEntityNameData.CanName(entity) ? CadEntityNameData.Read(entity) : null,
            Attachments: null);
    }

    public static CadEntityDisplayProperties BuildDisplayProperties(
        Entity entity,
        string? resolvedLayer = null,
        uint? resolvedColor = null)
    {
        var handle = entity.Handle != 0 ? entity.Handle.ToString("X") : "UNASSIGNED";
        var layer = resolvedLayer ?? entity.Layer?.Name ?? "0";
        var color = resolvedColor ?? ResolveColor(entity, null);
        return BuildDisplayProperties(entity, handle, layer, color);
    }

    public static uint ActiveColor(Entity entity)
    {
        var color = entity.GetActiveColor();
        return 0xff000000u | ((uint)color.R << 16) | ((uint)color.G << 8) | color.B;
    }

    private static CadEntityDisplayProperties BuildDisplayProperties(
        Entity entity,
        string handle,
        string layer,
        uint color)
    {
        var general = entity is Insert
            ? new List<CadEntityPropertyValue>
            {
                Property("Handle", handle),
                Property("Color", FormatEntityColor(entity, color), "color"),
                Property("Layer", layer),
                Property("Visible", !entity.isHide, "boolean"),
                Property("Linetype", entity.LineType?.Name, "lineType", BuildLineTypeOptions(entity)),
                Property("Linetype Scale", entity.LineTypeScale, "lineTypeScale"),
                Property("Line Weight", FormatLineWeight(entity.LineWeight), "lineWeight"),
                Property("Transparency", FormatTransparency(entity.Transparency))
            }
            : new List<CadEntityPropertyValue>
            {
                Property("Handle", handle),
                Property("Type", EntityTypeName(entity)),
                Property("Layer", layer),
                Property("Color", FormatEntityColor(entity, color), "color"),
                Property("Visible", !entity.isHide, "boolean"),
                Property("LineType", entity.LineType?.Name, "lineType", BuildLineTypeOptions(entity)),
                Property("LineTypeScale", entity.LineTypeScale, "lineTypeScale"),
                Property("LineWeight", FormatLineWeight(entity.LineWeight), "lineWeight"),
                Property("Transparency", FormatTransparency(entity.Transparency))
            };

        if (CadEntityNameData.CanName(entity))
            general.Insert(1, Property("Name", CadEntityNameData.Read(entity) ?? string.Empty, "entityName"));

        var groups = new List<CadEntityPropertyGroup>
        {
            new("General", general.Where(property => property.Value is not null || property.Items is not null).ToArray())
        };
        var kmlProperties = CadKmlData.ReadProperties(entity)
            .Where(property => !CadEntityNameData.CanName(entity) ||
                !property.Name.Equals("name", StringComparison.OrdinalIgnoreCase)).ToArray();
        if (kmlProperties.Length > 0)
            groups.Add(new CadEntityPropertyGroup("KML", kmlProperties));
        var customGroups = BuildCustomPropertyGroups(entity);
        if (customGroups.Count > 0)
        {
            groups.AddRange(customGroups);
        }
        else
        {
            var geometry = BuildReflectedProperties(entity)
                .Where(property => !general.Any(item => item.Name.Equals(property.Name, StringComparison.OrdinalIgnoreCase)))
                .ToArray();
            if (geometry.Length > 0)
                groups.Add(new CadEntityPropertyGroup("Geometry", geometry));
        }

        return new CadEntityDisplayProperties(EntityTypeName(entity), groups,
            null);
    }

    private static IReadOnlyList<CadEntityPropertyGroup> BuildCustomPropertyGroups(Entity entity) =>
        entity switch
        {
            Insert insert => BuildInsertPropertyGroups(insert),
            MText text => BuildMTextPropertyGroups(text),
            TextEntity text => BuildTextPropertyGroups(text),
            Ellipse ellipse => BuildEllipsePropertyGroups(ellipse),
            Arc arc => BuildArcPropertyGroups(arc),
            Circle circle when entity is not Arc => BuildCirclePropertyGroups(circle),
            Line line => BuildLinePropertyGroups(line),
            LwPolyline polyline => BuildPolylinePropertyGroups(entity, polyline),
            Polyline2D polyline => BuildPolylinePropertyGroups(entity, polyline),
            Polyline3D polyline => BuildPolylinePropertyGroups(entity, polyline),
            _ => []
        };

    private static IReadOnlyList<CadEntityPropertyGroup> BuildInsertPropertyGroups(Insert insert) =>
    [
        new CadEntityPropertyGroup(
            "Geometry",
            [
                Property("Block Name", insert.Block?.Name ?? string.Empty),
                Property("Position X", insert.InsertPoint.X),
                Property("Position Y", insert.InsertPoint.Y),
                Property("Position Z", insert.InsertPoint.Z),
                Property("Rotation", insert.Rotation),
                Property("Scale X", insert.XScale),
                Property("Scale Y", insert.YScale),
                Property("Scale Z", insert.ZScale),
                Property("Normal X", insert.Normal.X),
                Property("Normal Y", insert.Normal.Y),
                Property("Normal Z", insert.Normal.Z)
            ])
    ];

    private static IReadOnlyList<CadEntityPropertyGroup> BuildMTextPropertyGroups(MText text)
    {
        return
        [
            new CadEntityPropertyGroup(
                "Text",
                [
                    Property("Contents", text.Value),
                    Property("Style", text.Style?.Name ?? string.Empty),
                    Property("Attachment Point", FormatEnumName(text.AttachmentPoint)),
                    Property("Drawing Direction", FormatEnumName(text.DrawingDirection)),
                    Property("Text Height", text.Height),
                    Property("Rotation", text.Rotation),
                    Property("Line Spacing Factor", text.LineSpacing),
                    Property("Defined Width", text.RectangleWidth),
                    Property("Direction X", text.AlignmentPoint.X),
                    Property("Direction Y", text.AlignmentPoint.Y),
                    Property("Direction Z", text.AlignmentPoint.Z)
                ]),
            new CadEntityPropertyGroup(
                "Geometry",
                [
                    Property("Location X", text.InsertPoint.X),
                    Property("Location Y", text.InsertPoint.Y),
                    Property("Location Z", text.InsertPoint.Z)
                ])
        ];
    }

    private static IReadOnlyList<CadEntityPropertyGroup> BuildTextPropertyGroups(TextEntity text)
    {
        var textProperties = new List<CadEntityPropertyValue>
        {
            Property("Contents", text.Value),
            Property("Style", text.Style?.Name),
            Property("Text Height", text.Height),
            Property("Rotation", text.Rotation),
            Property("Width Factor", text.WidthFactor),
            Property("Oblique", text.ObliqueAngle)
        };
        if (CadVectorIconData.TryGetIconId(text, out var iconId))
            textProperties.Add(Property("Icon ID", iconId));
        var geometry = new List<CadEntityPropertyValue>
        {
            Property("Position X", text.InsertPoint.X),
            Property("Position Y", text.InsertPoint.Y),
            Property("Position Z", text.InsertPoint.Z)
        };
        return
        [
            new CadEntityPropertyGroup(
                "Text",
                textProperties.Where(property => property.Value is not null || property.Items is not null).ToArray()),
            new CadEntityPropertyGroup("Geometry", geometry)
        ];
    }

    private static IReadOnlyList<CadEntityPropertyGroup> BuildEllipsePropertyGroups(Ellipse ellipse)
    {
        var majorRadius = ellipse.MajorAxis / 2d;
        var minorRadius = ellipse.MinorAxis / 2d;
        var sweep = NormalizePositiveSweep(ellipse.StartParameter, ellipse.EndParameter);
        return
        [
            new CadEntityPropertyGroup(
                "Geometry",
                [
                    Property("Center X", ellipse.Center.X),
                    Property("Center Y", ellipse.Center.Y),
                    Property("Center Z", ellipse.Center.Z),
                    Property("Major Radius", majorRadius),
                    Property("Minor Radius", minorRadius),
                    Property("Start Angle", ellipse.StartParameter),
                    Property("End Angle", ellipse.EndParameter),
                    Property("Normal X", ellipse.Normal.X),
                    Property("Normal Y", ellipse.Normal.Y),
                    Property("Normal Z", ellipse.Normal.Z),
                    Property("Length", CalculateEllipseArcLength(majorRadius, minorRadius, ellipse.StartParameter, sweep)),
                    Property("Area", Math.Abs(majorRadius * minorRadius * sweep / 2d))
                ])
        ];
    }

    private static IReadOnlyList<CadEntityPropertyGroup> BuildArcPropertyGroups(Arc arc)
    {
        var sweep = NormalizePositiveSweep(arc.StartAngle, arc.EndAngle);
        return
        [
            new CadEntityPropertyGroup(
                "Geometry",
                [
                    Property("Center X", arc.Center.X),
                    Property("Center Y", arc.Center.Y),
                    Property("Center Z", arc.Center.Z),
                    Property("Radius", arc.Radius),
                    Property("Start Angle", arc.StartAngle),
                    Property("End Angle", arc.EndAngle),
                    Property("Normal X", arc.Normal.X),
                    Property("Normal Y", arc.Normal.Y),
                    Property("Normal Z", arc.Normal.Z),
                    Property("Arc Length", arc.Radius * sweep),
                    Property("Total Angle", sweep * 180d / Math.PI),
                    Property("Area", 0)
                ])
        ];
    }

    private static IReadOnlyList<CadEntityPropertyGroup> BuildCirclePropertyGroups(Circle circle)
    {
        var diameter = circle.Radius * 2d;
        var perimeter = Math.PI * diameter;
        var area = Math.PI * circle.Radius * circle.Radius;
        return
        [
            new CadEntityPropertyGroup(
                "Geometry",
                [
                    Property("Center X", circle.Center.X),
                    Property("Center Y", circle.Center.Y),
                    Property("Center Z", circle.Center.Z),
                    Property("Radius", circle.Radius),
                    Property("Normal X", circle.Normal.X),
                    Property("Normal Y", circle.Normal.Y),
                    Property("Normal Z", circle.Normal.Z),
                    Property("Diameter", diameter),
                    Property("Perimeter", perimeter),
                    Property("Area", area)
                ])
        ];
    }

    private static IReadOnlyList<CadEntityPropertyGroup> BuildLinePropertyGroups(Line line) =>
    [
        new CadEntityPropertyGroup(
            "Geometry",
            [
                Property("Start X", line.StartPoint.X),
                Property("Start Y", line.StartPoint.Y),
                Property("Start Z", line.StartPoint.Z),
                Property("End X", line.EndPoint.X),
                Property("End Y", line.EndPoint.Y),
                Property("End Z", line.EndPoint.Z),
                Property("Length", Distance(line.StartPoint, line.EndPoint))
            ])
    ];

    private static IReadOnlyList<CadEntityPropertyGroup> BuildPolylinePropertyGroups(
        Entity entity,
        IPolyline polyline)
    {
        var vertices = ExtractPolylineVertices(polyline);
        var geometry = new List<CadEntityPropertyValue>();
        if (vertices.Count > 0)
        {
            geometry.Add(new CadEntityPropertyValue(
                "Vertices",
                "array",
                vertices.Count.ToString(CultureInfo.InvariantCulture),
                BuildPolylineVertexItems(entity, vertices)));
        }
        geometry.Add(Property("Elevation", polyline.Elevation));
        var length = CalculatePolylineLength(vertices, polyline.IsClosed);
        if (double.IsFinite(length))
            geometry.Add(Property("Length", length));
        if (double.IsFinite(polyline.Thickness) && Math.Abs(polyline.Thickness) > 1e-12)
            geometry.Add(Property("Thickness", polyline.Thickness));

        var groups = new List<CadEntityPropertyGroup>();
        if (geometry.Count > 0)
            groups.Add(new CadEntityPropertyGroup("Geometry", geometry));
        groups.Add(new CadEntityPropertyGroup("Others", [Property("Closed", polyline.IsClosed)]));
        return groups;
    }

    private static IReadOnlyList<PolylineVertexProperty> ExtractPolylineVertices(IPolyline polyline)
    {
        var vertices = new List<PolylineVertexProperty>();

        if (polyline is Polyline2D compact2D && compact2D.HasCompactVertices)
        {
            foreach (var vertex in compact2D.CompactVertices)
            {
                vertices.Add(new PolylineVertexProperty(
                    vertex.Location.X,
                    vertex.Location.Y,
                    vertex.Location.Z,
                    vertex.Bulge,
                    vertex.StartWidth,
                    vertex.EndWidth,
                    vertex.Id == 0 ? null : vertex.Id));
            }
            foreach (var vertex in compact2D.Vertices)
                AppendVertex(vertex);
            return vertices;
        }

        if (polyline is Polyline3D compact3D && compact3D.HasCompactVertices)
        {
            foreach (var vertex in compact3D.CompactVertices)
            {
                vertices.Add(new PolylineVertexProperty(
                    vertex.Location.X,
                    vertex.Location.Y,
                    vertex.Location.Z,
                    vertex.Bulge,
                    vertex.StartWidth,
                    vertex.EndWidth,
                    vertex.Id == 0 ? null : vertex.Id));
            }
            foreach (var vertex in compact3D.Vertices)
                AppendVertex(vertex);
            return vertices;
        }

        foreach (var vertex in polyline.Vertices)
            AppendVertex(vertex);
        return vertices;

        void AppendVertex(IVertex vertex)
        {
            var location = vertex.Location;
            if (location.Dimension < 2) return;
            var x = location[0];
            var y = location[1];
            var z = location.Dimension > 2 ? location[2] : polyline.Elevation;
            var startWidth = 0d;
            var endWidth = 0d;
            int? id = null;
            switch (vertex)
            {
                case LwPolyline.Vertex lwVertex:
                    startWidth = lwVertex.StartWidth;
                    endWidth = lwVertex.EndWidth;
                    id = lwVertex.Id == 0 ? null : lwVertex.Id;
                    break;
                case Vertex cadVertex:
                    startWidth = cadVertex.StartWidth;
                    endWidth = cadVertex.EndWidth;
                    id = cadVertex.Id == 0 ? null : cadVertex.Id;
                    break;
            }

            vertices.Add(new PolylineVertexProperty(
                x,
                y,
                z,
                vertex.Bulge,
                startWidth,
                endWidth,
                id));
        }
    }

    private static IReadOnlyList<IReadOnlyDictionary<string, string?>> BuildPolylineVertexItems(
        Entity entity,
        IReadOnlyList<PolylineVertexProperty> vertices)
    {
        var includeZ = entity is Polyline3D;
        var includeBulge = vertices.Any(vertex => Math.Abs(vertex.Bulge) > 1e-12);
        var includeStartWidth = vertices.Any(vertex => Math.Abs(vertex.StartWidth) > 1e-12);
        var includeEndWidth = vertices.Any(vertex => Math.Abs(vertex.EndWidth) > 1e-12);
        var includeId = vertices.Any(vertex => vertex.Id.HasValue);
        return vertices.Select(vertex =>
        {
            var values = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase)
            {
                ["X"] = FormatNumber(vertex.X),
                ["Y"] = FormatNumber(vertex.Y)
            };
            if (includeZ)
                values["Z"] = FormatNumber(vertex.Z);
            if (includeBulge)
                values["Bulge"] = FormatNumber(vertex.Bulge);
            if (includeStartWidth)
                values["StartWidth"] = FormatNumber(vertex.StartWidth);
            if (includeEndWidth)
                values["EndWidth"] = FormatNumber(vertex.EndWidth);
            if (includeId)
                values["Id"] = vertex.Id?.ToString(CultureInfo.InvariantCulture);
            return (IReadOnlyDictionary<string, string?>)values;
        }).ToArray();
    }

    private static double CalculatePolylineLength(
        IReadOnlyList<PolylineVertexProperty> vertices,
        bool closed)
    {
        if (vertices.Count < 2) return 0;
        var length = 0d;
        var segmentCount = closed ? vertices.Count : vertices.Count - 1;
        for (var index = 0; index < segmentCount; index++)
        {
            var start = vertices[index];
            var end = vertices[(index + 1) % vertices.Count];
            var dx = end.X - start.X;
            var dy = end.Y - start.Y;
            var dz = end.Z - start.Z;
            var chord = Math.Sqrt(dx * dx + dy * dy + dz * dz);
            if (!double.IsFinite(chord)) return double.NaN;
            if (Math.Abs(start.Bulge) <= 1e-12 || chord <= 1e-12)
            {
                length += chord;
                continue;
            }

            var theta = 4d * Math.Atan(Math.Abs(start.Bulge));
            var radius = chord / (2d * Math.Sin(theta / 2d));
            var arcLength = radius * theta;
            if (!double.IsFinite(arcLength)) return double.NaN;
            length += arcLength;
        }
        return length;
    }

    private static double NormalizePositiveSweep(double start, double end)
    {
        var sweep = end - start;
        while (sweep < 0) sweep += Math.PI * 2d;
        return sweep;
    }

    private static double CalculateEllipseArcLength(
        double majorRadius,
        double minorRadius,
        double start,
        double sweep)
    {
        if (!double.IsFinite(majorRadius) ||
            !double.IsFinite(minorRadius) ||
            !double.IsFinite(start) ||
            !double.IsFinite(sweep) ||
            majorRadius <= 0 ||
            minorRadius <= 0 ||
            sweep <= 0)
            return 0;

        const int intervals = 1024;
        var step = sweep / intervals;
        var sum = EllipseSpeed(majorRadius, minorRadius, start) +
                  EllipseSpeed(majorRadius, minorRadius, start + sweep);
        for (var index = 1; index < intervals; index++)
        {
            var t = start + step * index;
            sum += (index % 2 == 0 ? 2d : 4d) * EllipseSpeed(majorRadius, minorRadius, t);
        }
        return sum * step / 3d;
    }

    private static double EllipseSpeed(double majorRadius, double minorRadius, double parameter)
    {
        var sin = Math.Sin(parameter);
        var cos = Math.Cos(parameter);
        return Math.Sqrt(
            majorRadius * majorRadius * sin * sin +
            minorRadius * minorRadius * cos * cos);
    }

    private static double Distance(XYZ start, XYZ end)
    {
        var dx = end.X - start.X;
        var dy = end.Y - start.Y;
        var dz = end.Z - start.Z;
        return Math.Sqrt(dx * dx + dy * dy + dz * dz);
    }

    private static IReadOnlyList<CadEntityPropertyValue> BuildReflectedProperties(Entity entity)
    {
        var result = new List<CadEntityPropertyValue>();
        var type = entity.GetType();
        foreach (var property in type.GetProperties(BindingFlags.Instance | BindingFlags.Public))
        {
            if (!ShouldIncludeDisplayProperty(property)) continue;
            object? value;
            try
            {
                value = property.GetValue(entity);
            }
            catch
            {
                continue;
            }

            if (!TryFormatPropertyValue(value, 0, out var formatted, out var items, out var valueType))
                continue;
            result.Add(new CadEntityPropertyValue(property.Name, valueType, formatted, items));
            if (result.Count >= 80) break;
        }
        return result;
    }

    private static bool ShouldIncludeDisplayProperty(PropertyInfo property)
    {
        if (!property.CanRead || property.GetIndexParameters().Length > 0) return false;
        if (property.Name is
            "Document" or "Owner" or "Reactors" or "ExtendedData" or "XDictionary" or
            "ProxyGeometries" or "Thumbnail" or "Entries" or "Objects" or "Entities")
            return false;
        var propertyType = Nullable.GetUnderlyingType(property.PropertyType) ?? property.PropertyType;
        if (propertyType == typeof(string) || propertyType.IsPrimitive || propertyType.IsEnum ||
            propertyType == typeof(decimal) || propertyType == typeof(XYZ) || propertyType == typeof(XY))
            return true;
        return typeof(IEnumerable).IsAssignableFrom(propertyType);
    }

    private static bool TryFormatPropertyValue(
        object? value,
        int depth,
        out string? formatted,
        out IReadOnlyList<IReadOnlyDictionary<string, string?>>? items,
        out string valueType)
    {
        formatted = null;
        items = null;
        valueType = "string";
        if (value is null) return false;
        switch (value)
        {
            case string text:
                formatted = text;
                return !string.IsNullOrWhiteSpace(text);
            case bool boolean:
                formatted = boolean ? "True" : "False";
                valueType = "boolean";
                return true;
            case Enum enumeration:
                formatted = enumeration.ToString();
                valueType = "enum";
                return true;
            case byte or sbyte or short or ushort or int or uint or long or ulong:
                formatted = Convert.ToString(value, CultureInfo.InvariantCulture);
                valueType = "int";
                return true;
            case float or double or decimal:
                formatted = FormatNumericValue(value);
                valueType = "float";
                return true;
            case XYZ point:
                formatted = FormatPoint(point.X, point.Y, point.Z);
                valueType = "point";
                return true;
            case XY point:
                formatted = FormatPoint(point.X, point.Y, null);
                valueType = "point";
                return true;
            case IEnumerable enumerable when value is not string && depth < 1:
            {
                var dictionaries = new List<IReadOnlyDictionary<string, string?>>();
                var count = 0;
                foreach (var entry in enumerable)
                {
                    count++;
                    if (dictionaries.Count < 50)
                        dictionaries.Add(FormatArrayEntry(entry));
                }
                if (count == 0) return false;
                formatted = $"{count} item{(count == 1 ? string.Empty : "s")}";
                items = dictionaries;
                valueType = "array";
                return true;
            }
            default:
                return false;
        }
    }

    private static IReadOnlyDictionary<string, string?> FormatArrayEntry(object? entry)
    {
        var values = new Dictionary<string, string?>(StringComparer.OrdinalIgnoreCase);
        if (entry is null) return values;
        if (TryFormatPropertyValue(entry, 1, out var simple, out _, out _))
        {
            values["Value"] = simple;
            return values;
        }

        foreach (var property in entry.GetType().GetProperties(BindingFlags.Instance | BindingFlags.Public))
        {
            if (!ShouldIncludeDisplayProperty(property)) continue;
            object? value;
            try
            {
                value = property.GetValue(entry);
            }
            catch
            {
                continue;
            }

            if (TryFormatPropertyValue(value, 1, out var formatted, out _, out _))
                values[property.Name] = formatted;
            if (values.Count >= 16) break;
        }
        return values;
    }

    private static CadEntityPropertyValue Property(
        string name,
        object? value,
        string? type = null,
        IReadOnlyList<string>? options = null) =>
        new(name, type ?? InferType(value), FormatSimpleValue(value), Options: options);

    private static IReadOnlyList<string> BuildLineTypeOptions(Entity entity)
    {
        var options = new List<string>
        {
            LineType.ByLayerName,
            LineType.ByBlockName,
            LineType.ContinuousName
        };
        if (entity.Document?.LineTypes is null)
            return options;
        foreach (var lineType in entity.Document.LineTypes)
        {
            if (string.IsNullOrWhiteSpace(lineType.Name) ||
                options.Contains(lineType.Name, StringComparer.OrdinalIgnoreCase))
                continue;
            options.Add(lineType.Name);
        }
        return options;
    }

    private static string InferType(object? value) =>
        value switch
        {
            null => "string",
            bool => "boolean",
            byte or sbyte or short or ushort or int or uint or long or ulong => "int",
            float or double or decimal => "float",
            _ => "string"
        };

    private static string? FormatSimpleValue(object? value) =>
        value switch
        {
            null => null,
            bool boolean => boolean ? "True" : "False",
            double number => FormatNumber(number),
            float number => FormatNumber(number),
            decimal number => FormatDecimal(number),
            IFormattable formattable => formattable.ToString(null, CultureInfo.InvariantCulture),
            _ => value.ToString()
        };

    private static string FormatNumericValue(object value) =>
        value switch
        {
            double number => FormatNumber(number),
            float number => FormatNumber(number),
            decimal number => FormatDecimal(number),
            _ => Convert.ToString(value, CultureInfo.InvariantCulture) ?? string.Empty
        };

    private static string FormatEntityColor(Entity entity, uint resolvedColor)
    {
        if (entity.BookColor is not null) return $"#{resolvedColor & 0x00ffffff:x6}";
        if (entity.Color.IsByLayer) return "ByLayer";
        if (entity.Color.IsByBlock) return "ByBlock";
        if (!entity.Color.IsTrueColor) return $"ACI:{entity.Color.Index}";
        return $"#{entity.Color.R:x2}{entity.Color.G:x2}{entity.Color.B:x2}";
    }

    private static string FormatLineWeight(LineWeightType lineWeight) =>
        lineWeight switch
        {
            LineWeightType.ByLayer => "ByLayer",
            LineWeightType.ByBlock => "ByBlock",
            LineWeightType.Default => "Default",
            LineWeightType.ByDIPs => "ByDIPs",
            _ => FormatNumber(lineWeight.GetLineWeightValue())
        };

    private static string FormatTransparency(Transparency transparency)
    {
        if (transparency.IsByLayer) return "ByLayer";
        if (transparency.IsByBlock) return "ByBlock";
        return transparency.Value == 0
            ? "Opaque"
            : transparency.Value.ToString(CultureInfo.InvariantCulture);
    }

    private static string FormatEnumName(Enum value) =>
        Regex.Replace(value.ToString(), "([a-z])([A-Z])", "$1 $2");

    private static string FormatPoint(double x, double y, double? z) =>
        z.HasValue
            ? $"{FormatNumber(x)}, {FormatNumber(y)}, {FormatNumber(z.Value)}"
            : $"{FormatNumber(x)}, {FormatNumber(y)}";

    private static string FormatNumber(double value) =>
        value.ToString("0.####", CultureInfo.InvariantCulture);

    private static string FormatDecimal(decimal value) =>
        value.ToString("0.####", CultureInfo.InvariantCulture);

    private static string EntityTypeName(Entity entity) =>
        string.IsNullOrWhiteSpace(entity.ObjectName)
            ? entity.GetType().Name
            : entity.ObjectName;

    private readonly record struct PolylineVertexProperty(
        double X,
        double Y,
        double Z,
        double Bulge,
        double StartWidth,
        double EndWidth,
        int? Id);

    private void ApplyGroupSelectionBounds()
    {
        var boundsByGroup = _primitives
            .Where(primitive => !string.IsNullOrWhiteSpace(primitive.Properties?.GroupKey))
            .GroupBy(primitive => primitive.Properties!.GroupKey!, StringComparer.Ordinal)
            .ToDictionary(
                group => group.Key,
                group => group.Select(primitive => primitive.Bounds).Aggregate((left, right) => left.Union(right)),
                StringComparer.Ordinal);
        var selectionBoundsByGroup = boundsByGroup.ToDictionary(
            pair => pair.Key,
            pair => (IReadOnlyList<Point2>)BoundsCorners(pair.Value),
            StringComparer.Ordinal);
        for (var index = 0; index < _primitives.Count; index++)
        {
            var primitive = _primitives[index];
            var properties = primitive.Properties;
            if (properties?.GroupKey is null || !selectionBoundsByGroup.TryGetValue(properties.GroupKey, out var selectionBounds))
                continue;
            _primitives[index] = primitive with
            {
                Properties = properties with { SelectionBounds = selectionBounds }
            };
        }
    }

    private static IReadOnlyList<Point2> BoundsCorners(Bounds2 bounds) =>
    [
        new Point2(bounds.MinX, bounds.MinY),
        new Point2(bounds.MaxX, bounds.MinY),
        new Point2(bounds.MaxX, bounds.MaxY),
        new Point2(bounds.MinX, bounds.MaxY)
    ];

    private void AddPoint(CadPoint point, Affine2 transform, string layer, uint color)
    {
        var projected = Source(point.Location, transform);
        if (!double.IsFinite(projected.X) || !double.IsFinite(projected.Y)) return;
        var style = CadPointSymbol.FromCad(point, point.Document, layer, p => Source(p, transform));
        if (!double.IsFinite(style.XAxis.X) || !double.IsFinite(style.XAxis.Y) ||
            !double.IsFinite(style.YAxis.X) || !double.IsFinite(style.YAxis.Y)) return;
        var bounds = CadPointSymbol.Bounds(projected, style);
        _primitives.Add(new CadPrimitive(
            PrimitiveKind.Point, layer, color, bounds,
            style.Mode is 0 or 1 ? 16 : MinimumZoom(bounds), [projected],
            Properties: (_activeProperties ?? new CadEntityProperties()) with
            {
                PointStyle = style
            }));
    }

    private void AddVectorIcon(
        TextEntity text,
        string? iconId,
        Affine2 transform,
        string layer,
        uint color)
    {
        var anchor = Source(text.InsertPoint, transform);
        if (!double.IsFinite(anchor.X) || !double.IsFinite(anchor.Y)) return;
        var properties = (_activeProperties ?? new CadEntityProperties()) with
        {
            Text = CleanText(text.Value),
            TextHeight = text.Height,
            Rotation = text.Rotation,
            VectorIconId = iconId
        };
        const double selectionHalfSizeMeters = 0.5;
        _primitives.Add(new CadPrimitive(
            PrimitiveKind.VectorIcon,
            layer,
            color,
            new Bounds2(
                anchor.X - selectionHalfSizeMeters,
                anchor.Y - selectionHalfSizeMeters,
                anchor.X + selectionHalfSizeMeters,
                anchor.Y + selectionHalfSizeMeters),
            0,
            [anchor],
            Text: properties.Text,
            TextHeight: text.Height,
            Rotation: text.Rotation,
            Properties: properties));
    }

    private void AddText(
        string? value,
        XYZ insertPoint,
        double height,
        double rotation,
        Affine2 transform,
        string layer,
        uint color)
    {
        // Model preview uses the export path for CAD pen widths, but needs
        // the full glyph geometry. An anchor-only label has zero height and
        // would be culled at every zoom level.
        var text = CleanText(value);
        if (string.IsNullOrWhiteSpace(text)) return;
        var anchor = Source(insertPoint, transform);
        var cos = Math.Cos(rotation);
        var sin = Math.Sin(rotation);
        var projectedBaselinePoint = SourceRaw(
            insertPoint.X + cos * height,
            insertPoint.Y + sin * height,
            transform);
        var projectedVerticalPoint = SourceRaw(
            insertPoint.X - sin * height,
            insertPoint.Y + cos * height,
            transform);
        var baselineAxis = projectedBaselinePoint - anchor;
        var verticalAxis = projectedVerticalPoint - anchor;
        var projectedHeight = Math.Sqrt(
            verticalAxis.X * verticalAxis.X +
            verticalAxis.Y * verticalAxis.Y);
        if (!double.IsFinite(projectedHeight) || projectedHeight <= 0)
            return;
        var projectedRotation = Math.Atan2(baselineAxis.Y, baselineAxis.X);

        using var measureFont = new SKFont(TextTypeface, (float)projectedHeight);
        using var measurePaint = new SKPaint { IsAntialias = true };
        var glyphBounds = new SKRect();
        measureFont.MeasureText(text, out glyphBounds, measurePaint);
        var padding = projectedHeight * 0.08;
        var localLeft = glyphBounds.Left - padding;
        var localRight = glyphBounds.Right + padding;
        // Skia measures Y downward from the baseline; world coordinates use Y upward.
        var localBottom = -glyphBounds.Bottom - padding;
        var localTop = -glyphBounds.Top + padding;
        var rotationCos = Math.Cos(projectedRotation);
        var rotationSin = Math.Sin(projectedRotation);
        var corners = new[]
        {
            RotateTextCorner(anchor, localLeft, localBottom, rotationCos, rotationSin),
            RotateTextCorner(anchor, localRight, localBottom, rotationCos, rotationSin),
            RotateTextCorner(anchor, localRight, localTop, rotationCos, rotationSin),
            RotateTextCorner(anchor, localLeft, localTop, rotationCos, rotationSin)
        };
        var bounds = ExpandTextBounds(Bounds2.FromPoints(corners), anchor, projectedHeight);
        var properties = (_activeProperties ?? new CadEntityProperties()) with
        {
            SelectionBounds = corners
        };
        _primitives.Add(new CadPrimitive(
            PrimitiveKind.Text, layer, color, bounds, MinimumZoomForTextHeight(projectedHeight), [anchor], false,
            text, projectedHeight, projectedRotation, Properties: properties));
    }

    private void AddMText(
        MText value,
        Affine2 transform,
        string layer,
        uint color)
    {
        var height = ObjectCadText.ImportHeight(value.Height, value.Style.Height);
        var lines = CleanMTextLines(value.PlainText);
        if (lines.Count == 0) return;
        if (!double.IsFinite(height) || height <= 0) return;

        var cos = Math.Cos(value.Rotation);
        var sin = Math.Sin(value.Rotation);
        var lineSpacing = double.IsFinite(value.LineSpacing) && value.LineSpacing is >= 0.25 and <= 4
            ? value.LineSpacing
            : 1.2;
        var layout = MeasureMTextLayout(lines, height, lineSpacing, value.RectangleWidth, value.RectangleHeight);
        var blockLeft = MTextBlockLeft(value.AttachmentPoint, layout.Width);
        var blockTop = MTextBlockTop(value.AttachmentPoint, layout.Height);
        for (var i = 0; i < lines.Count; i++)
        {
            var lineX = blockLeft;
            var lineY = blockTop - layout.FirstLineTop - height * lineSpacing * i;
            var linePoint = new XYZ(
                value.InsertPoint.X + cos * lineX - sin * lineY,
                value.InsertPoint.Y + sin * lineX + cos * lineY,
                value.InsertPoint.Z);
            AddText(lines[i], linePoint, height, value.Rotation, transform, layer, color);
        }
    }

    private static MTextLayout MeasureMTextLayout(
        IReadOnlyList<string> lines,
        double height,
        double lineSpacing,
        double rectangleWidth,
        double rectangleHeight)
    {
        using var font = new SKFont(TextTypeface, (float)height);
        using var paint = new SKPaint { IsAntialias = true };
        var contentLeft = double.PositiveInfinity;
        var contentRight = double.NegativeInfinity;
        var contentTop = double.NegativeInfinity;
        var contentBottom = double.PositiveInfinity;
        for (var i = 0; i < lines.Count; i++)
        {
            var lineOffset = -height * lineSpacing * i;
            var glyphBounds = new SKRect();
            font.MeasureText(lines[i], out glyphBounds, paint);
            contentLeft = Math.Min(contentLeft, glyphBounds.Left);
            contentRight = Math.Max(contentRight, glyphBounds.Right);
            contentTop = Math.Max(contentTop, lineOffset - glyphBounds.Top);
            contentBottom = Math.Min(contentBottom, lineOffset - glyphBounds.Bottom);
        }

        var contentWidth = contentRight > contentLeft ? contentRight - contentLeft : height;
        var contentHeight = contentTop > contentBottom ? contentTop - contentBottom : height;
        var width = double.IsFinite(rectangleWidth) && rectangleWidth > 0
            ? Math.Max(rectangleWidth, contentWidth)
            : contentWidth;
        var blockHeight = double.IsFinite(rectangleHeight) && rectangleHeight > 0
            ? Math.Max(rectangleHeight, contentHeight)
            : contentHeight;
        return new MTextLayout(width, blockHeight, contentTop);
    }

    private static double MTextBlockLeft(AttachmentPointType attachmentPoint, double width) =>
        attachmentPoint switch
        {
            AttachmentPointType.TopCenter or AttachmentPointType.MiddleCenter or AttachmentPointType.BottomCenter => -width / 2,
            AttachmentPointType.TopRight or AttachmentPointType.MiddleRight or AttachmentPointType.BottomRight => -width,
            _ => 0
        };

    private static double MTextBlockTop(AttachmentPointType attachmentPoint, double height) =>
        attachmentPoint switch
        {
            AttachmentPointType.MiddleLeft or AttachmentPointType.MiddleCenter or AttachmentPointType.MiddleRight => height / 2,
            AttachmentPointType.BottomLeft or AttachmentPointType.BottomCenter or AttachmentPointType.BottomRight => height,
            _ => 0
        };

    private static Bounds2 ExpandTextBounds(Bounds2 bounds, Point2 anchor, double height)
    {
        if (!bounds.IsFinite || !double.IsFinite(height) || height <= 0)
            return bounds;
        var padding = height * TextBoundsPaddingFactor;
        return new Bounds2(
            Math.Min(bounds.MinX, anchor.X - padding),
            Math.Min(bounds.MinY, anchor.Y - padding),
            Math.Max(bounds.MaxX, anchor.X + padding),
            Math.Max(bounds.MaxY, anchor.Y + padding));
    }

    private static Point2 RotateTextCorner(
        Point2 anchor,
        double localX,
        double localY,
        double cos,
        double sin) => new(
            anchor.X + localX * cos - localY * sin,
            anchor.Y + localX * sin + localY * cos);

    private Point2 Source(XYZ point, Affine2 transform) => SourceRaw(point.X, point.Y, transform);

    private Point2 SourceRaw(double x, double y, Affine2 transform) =>
        ProjectSource(transform.Apply(new Point2(x, y)));

    private static Point2 ProjectSource(Point2 source) => source;
    private static string CleanText(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return string.Empty;
        return CleanMTextLines(value).FirstOrDefault() ?? string.Empty;
    }

    private static IReadOnlyList<string> CleanMTextLines(string? value)
    {
        if (string.IsNullOrWhiteSpace(value)) return [];

        var text = value
            .Replace("\r\n", "\n", StringComparison.Ordinal)
            .Replace('\r', '\n')
            .Replace("\\P", "\n", StringComparison.OrdinalIgnoreCase)
            .Replace("\\~", " ", StringComparison.Ordinal);

        text = Regex.Replace(text, @"\\U\+([0-9A-Fa-f]{4})", match =>
            char.ConvertFromUtf32(Convert.ToInt32(match.Groups[1].Value, 16)));
        text = Regex.Replace(text, @"\\[A-Za-z][^;{}\\\r\n]*;", string.Empty);
        text = Regex.Replace(text, @"\\[A-Za-z]", string.Empty);
        text = text.Replace("{", string.Empty).Replace("}", string.Empty);

        return text
            .Split('\n', StringSplitOptions.RemoveEmptyEntries | StringSplitOptions.TrimEntries)
            .Where(line => !string.IsNullOrWhiteSpace(line) &&
                !line.Equals("Embedded Object", StringComparison.OrdinalIgnoreCase))
            .ToArray();
    }

    private static string? ResolveAttributeDefinitionValue(AttributeDefinition definition)
    {
        // Some survey/cadastral blocks use group code 1 as a field expression
        // (for example: [KJSM]+' '+[NAME]) and group code 2 as the label that
        // should be drawn. Keep literal defaults unchanged.
        if (!string.IsNullOrWhiteSpace(definition.Tag) &&
            !string.IsNullOrWhiteSpace(definition.Value) &&
            Regex.IsMatch(definition.Value, @"\$?\[[^\[\]\r\n]+\]"))
            return definition.Tag;

        return definition.Value;
    }

    private static int MinimumZoom(Bounds2 bounds)
    {
        var size = Math.Max(bounds.Width, bounds.Height);
        return size > 12000 ? 5 :
            size > 10000 ? 6 :
            size > 8000 ? 7 :
            size > 6000 ? 8 :
            size > 4000 ? 9 :
            size >= 2000 ? 10 :
            size >= 500 ? 11 :
            size >= 100 ? 13 :
            size >= 20 ? 15 : 17;
    }

    private static int MinimumZoomForTextHeight(double height)
    {
        if (!double.IsFinite(height) || height <= 0) return 17;
        const double webMercatorResolutionAtZoom0 = 156543.03392804097;
        var zoom = (int)Math.Ceiling(Math.Log(MinimumTextQueryPixels * webMercatorResolutionAtZoom0 / height, 2));
        return Math.Clamp(zoom, 5, 17);
    }

    private static uint ResolveColor(Entity entity, uint? inherited)
    {
        var color = entity.BookColor?.Color ?? entity.Color;
        if (color.IsByBlock) return inherited ?? 0xffffffffu;
        if (color.IsByLayer && entity.Layer is not null) color = entity.Layer.Color;
        return 0xff000000u | ((uint)color.R << 16) | ((uint)color.G << 8) | color.B;
    }

    internal static void OnNotification(object? sender, NotificationEventArgs args) =>
        Console.Error.WriteLine($"ACadSharp: {args.Message}");

    private sealed record MTextLayout(double Width, double Height, double FirstLineTop);

    private sealed record CadGroupPath(string Handle, string Name, string? EntityName = null);

    private sealed class CadLayerNameComparer : IComparer<string>
    {
        public static CadLayerNameComparer Instance { get; } = new();

        public int Compare(string? left, string? right)
        {
            if (ReferenceEquals(left, right)) return 0;
            if (left is null) return -1;
            if (right is null) return 1;
            if (OperatingSystem.IsWindows()) return StrCmpLogicalW(left, right);
            return StringComparer.Create(
                    System.Globalization.CultureInfo.GetCultureInfo("zh-CN"),
                    ignoreCase: false)
                .Compare(left, right);
        }

        // AutoCAD's layer manager uses the same Windows logical comparison:
        // punctuation first, numeric runs compared as numbers (including the
        // leading-zero tie-break), followed by locale-aware text ordering.
        [DllImport("shlwapi.dll", CharSet = CharSet.Unicode, ExactSpelling = true)]
        private static extern int StrCmpLogicalW(string left, string right);
    }
}

