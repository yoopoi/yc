using ACadSharp;
using ACadSharp.Entities;
using ACadSharp.Tables;
using CSMath;

namespace CadRasterService;

// Shared by the desktop stream and the CAD range-file reader. Keep the cache
// local to the document so repeated INSERTs do not sort the same block again.
internal sealed class CadEntityTraversal
{
    private readonly Dictionary<BlockRecord, Entity[]> orderedBlocks = new();

    public IEnumerable<Entity> Ordered(BlockRecord block)
    {
        if (orderedBlocks.TryGetValue(block, out var cached)) return cached;
        if (block.SortEntitiesTable is not { } table) return block.Entities;
        var handles = new Dictionary<Entity, ulong>();
        foreach (var entry in table)
            if (entry.Entity is not null) handles.TryAdd(entry.Entity, entry.SortHandle);
        return orderedBlocks[block] = block.Entities.OrderBy(e => handles.GetValueOrDefault(e, e.Handle)).ToArray();
    }

    internal static bool IsHiddenAttribute(Entity entity) =>
        entity is AttributeBase attribute && (attribute.Flags & AttributeFlags.Hidden) != 0;

    // ATTDEF is a template. Only constants without a matching instance
    // attribute contribute geometry. ATTRIB uses the parent's coordinates.
    internal static bool IncludeInsertChild(Insert insert, Entity child)
    {
        if (child is not AttributeDefinition definition) return true;
        if ((definition.Flags & AttributeFlags.Constant) == 0) return false;
        foreach (var attribute in insert.Attributes)
            if (string.Equals(attribute.Tag, definition.Tag, StringComparison.OrdinalIgnoreCase)) return false;
        return true;
    }

    // 140C4D7F0 -> 140C76B60 reads CONTEXT_DATA, LEADER and LEADER_LINE.
    // Emit drawing coordinates here. Both consumers apply the enclosing
    // INSERT exactly once and retain the original entity's layer and XData.
    internal static IEnumerable<Entity> LeaderParts(MultiLeader leader)
    {
        if (leader.ContextData is not { } context) yield break;
        foreach (var root in context.LeaderRoots)
        {
            foreach (var line in root.Lines)
            {
                var vertices = new List<XYZ>(line.Points.Count + 1);
                foreach (var point in line.Points)
                    if (vertices.Count == 0 || vertices[^1] != point) vertices.Add(point);
                if (vertices.Count == 0) continue;
                if (vertices[^1] != root.ConnectionPoint) vertices.Add(root.ConnectionPoint);
                if (vertices.Count >= 2) yield return new Leader { Vertices = vertices, Color = leader.LineColor };
            }
            if (root.LandingDistance > 0 && root.Direction != XYZ.Zero)
            {
                var end = root.ConnectionPoint + root.Direction * root.LandingDistance;
                yield return new Leader { Vertices = [root.ConnectionPoint, end], Color = leader.LineColor };
            }
        }
        if (!context.HasTextContents || string.IsNullOrWhiteSpace(context.TextLabel)) yield break;
        var style = context.TextStyle ?? TextStyle.Default;
        // The DXF writer stores group 42 in radians. Some readers apply
        // degree conversion to it. Only undo that when the independent
        // text direction (13/23) confirms the original angle. DWG already
        // carries radians and is unaffected.
        var angle = context.TextRotation;
        var radians = angle * (180d / Math.PI);
        if ((context.Direction.X != 0 || context.Direction.Y != 0) &&
            Math.Abs(Math.IEEERemainder(Math.Atan2(context.Direction.Y, context.Direction.X) - radians, Math.Tau)) < 1e-8)
            angle = radians;
        yield return new MText
        {
            Value = context.TextLabel,
            InsertPoint = context.TextLocation,
            Height = ObjectCadText.ImportHeight(context.TextHeight, style.Height),
            RectangleWidth = Math.Max(0, context.BoundaryWidth),
            AlignmentPoint = new XYZ(Math.Cos(angle), Math.Sin(angle), 0),
            Style = style,
            Color = context.TextColor
        };
    }
}
