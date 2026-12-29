namespace CadRasterService;

internal sealed class ObjectSceneVersionException()
    : InvalidOperationException("The requested object scene version has expired.");
