using System.Text.Json.Serialization;

namespace CadRasterService;

internal sealed record CadEntityProperties(
    string? EntityHandle = null,
    string? EntityType = null,
    CadEntityDisplayProperties? DisplayProperties = null,
    string? Text = null,
    double TextHeight = 0,
    double Rotation = 0,
    double StartAngle = 0,
    double SweepAngle = 0,
    bool Closed = false,
    bool Visible = true,
    double LineWeight = 0,
    string? LineType = null,
    double LineTypeScale = 1,
    IReadOnlyList<double>? LinePattern = null,
    bool IsGroupChild = false,
    string? GroupKey = null,
    IReadOnlyList<Point2>? SelectionBounds = null,
    string? VectorIconId = null,
    CadPointStyle? PointStyle = null,
    string? Name = null,
    string? FontFamily = null,
    IReadOnlyList<string>? Attachments = null,
    [property: System.Text.Json.Serialization.JsonPropertyName("isHide")] bool IsHide = false,
    double StrokeWidthMeters = 0,
    string? VectorIconImage = null,
    string? VectorIconHref = null,
    double? StrokeWidthPixels = null,
    int? TrackStyle = null)
{
    [JsonIgnore] public bool IsCadLine { get; init; }
    [JsonIgnore] public int? DesktopLineType { get; init; }
}

// Axes span one PDSIZE in projected map coordinates, including point rotation
// and INSERT transforms. Keep the POINT anchor as its only geometry vertex.
internal sealed record CadPointStyle(int Mode, Point2 XAxis, Point2 YAxis);

internal sealed record CadEntityDisplayProperties(
    string Type,
    IReadOnlyList<CadEntityPropertyGroup> Groups,
    IReadOnlyList<string>? Attachments = null);

internal sealed record CadEntityPropertyGroup(
    string GroupName,
    IReadOnlyList<CadEntityPropertyValue> Properties);

internal sealed record CadEntityPropertyValue(
    string Name,
    string Type,
    string? Value,
    IReadOnlyList<IReadOnlyDictionary<string, string?>>? Items = null,
    IReadOnlyList<string>? Options = null);

internal readonly record struct CadExportView(Bounds2 Bounds, Point2 Center);

internal enum PrimitiveKind
{
    Path,
    Point,
    Text,
    Arc,
    Circle,
    Ellipse,
    Polygon,
    Wipeout,
    HatchPattern,
    RasterImage,
    VectorIcon
}

internal sealed record CadPrimitive(
    PrimitiveKind Kind,
    string Layer,
    uint Color,
    Bounds2 Bounds,
    int MinZoom,
    IReadOnlyList<Point2>? Points = null,
    bool Closed = false,
    string? Text = null,
    double TextHeight = 0,
    double Rotation = 0,
    double StartAngle = 0,
    double SweepAngle = 0,
    CadEntityProperties? Properties = null,
    System.Text.Json.JsonElement? Fill = null,
    uint? OutlineColor = null,
    bool IsWidePolyline = false,
    Point2? TextXAxis = null,
    Point2? TextYAxis = null,
    StrokeCenterline? Centerline = null);

// Retain the sampled source path of a wide polyline for subpixel selection.
// Its filled outline remains the authoritative rendering and hit geometry.
internal sealed record StrokeCenterline(IReadOnlyList<Point2> Points, bool Closed, double MaximumWidth);
