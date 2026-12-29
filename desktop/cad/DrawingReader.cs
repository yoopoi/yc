using System.Text;
using ACadSharp;
using ACadSharp.IO;
using ACadSharp.Tables;

namespace YiMap.NativeCad;

// Model-space-only adaptation of DxfDocumentEditor.ReadDocumentForImport.
internal static class DrawingReader
{
    public static CadDocument Open(string path)
    {
        Encoding.RegisterProvider(CodePagesEncodingProvider.Instance);
        using var input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read, 65536);
        CadDocument document;
        switch (Path.GetExtension(path).ToLowerInvariant())
        {
            case ".dxf":
                using (var reader = new DxfReader(input))
                {
                    reader.Configuration.UseCompactPolylineVertices = true;
                    document = reader.Read();
                }
                break;
            case ".dwg":
                var options = new DwgReaderConfiguration
                {
                    ReadSummaryInfo = false,
                    UseCompactPolylineVertices = true
                };
                if (input.Length <= 32L * 1024 * 1024)
                {
                    // DWG R2004 decompression performs many single-byte reads.
                    var data = GC.AllocateUninitializedArray<byte>((int)input.Length);
                    input.ReadExactly(data);
                    using var buffer = new MemoryStream(data, 0, data.Length, false, true);
                    document = DwgReader.Read(buffer, options);
                }
                else document = DwgReader.Read(input, options);
                break;
            default:
                throw new InvalidDataException("仅支持 DWG 和 DXF 文件");
        }
        if (document.RootDictionary is null || document.BlockRecords is null ||
            !document.BlockRecords.Contains(BlockRecord.ModelSpaceName) ||
            !document.BlockRecords.Contains(BlockRecord.PaperSpaceName) ||
            document.Layers is null || document.TextStyles is null ||
            document.LineTypes is null || document.AppIds is null)
            document.CreateDefaults();
        return document;
    }
}
