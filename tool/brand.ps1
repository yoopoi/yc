# Package the generated, source icon for Flutter and platform launchers.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$root = Split-Path $PSScriptRoot -Parent
$original = [Drawing.Bitmap]::FromFile((Join-Path $root 'assets/brand/syncdesk-fold.png'))
function Export-SyncDeskIcon([int] $Size, [string] $Target = '') {
    $bitmap = [Drawing.Bitmap]::new($Size, $Size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $stream = [IO.MemoryStream]::new()
    try {
        $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
        # Keep a white backplate under the transparent logo on dark launchers.
        $graphics.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
        $tile = [Drawing.Drawing2D.GraphicsPath]::new()
        $radius = [single]($Size * .20)
        $edge = [single]($Size * .01)
        $far = [single]($Size - $edge - 2*$radius)
        try {
            $tile.AddArc($edge,$edge,2*$radius,2*$radius,180,90)
            $tile.AddArc($far,$edge,2*$radius,2*$radius,270,90)
            $tile.AddArc($far,$far,2*$radius,2*$radius,0,90)
            $tile.AddArc($edge,$far,2*$radius,2*$radius,90,90)
            $tile.CloseFigure()
            $graphics.FillPath([Drawing.Brushes]::White,$tile)
            $graphics.SetClip($tile)
        } finally {
            $tile.Dispose()
        }
        $graphics.DrawImage($original, [Drawing.Rectangle]::new(0,0,$Size,$Size))
        $bitmap.Save($stream, [Drawing.Imaging.ImageFormat]::Png)
        if ($Target) {
            [IO.File]::WriteAllBytes((Join-Path $root $Target), $stream.ToArray())
        } else {
            return ,$stream.ToArray()
        }
    } finally {
        $stream.Dispose()
        $graphics.Dispose()
        $bitmap.Dispose()
    }
}
try {
    Export-SyncDeskIcon 192 'assets/brand/syncdesk.png'
    Export-SyncDeskIcon 256 'desktop/icon.png'
    foreach ($entry in @{mdpi=48;hdpi=72;xhdpi=96;xxhdpi=144;xxxhdpi=192}.GetEnumerator()) {
        Export-SyncDeskIcon $entry.Value "android/app/src/main/res/mipmap-$($entry.Key)/ic_launcher.png"
    }
    $sizes = @(16,20,24,32,40,48,64,96,128,256)
    $output = [IO.MemoryStream]::new()
    $writer = [IO.BinaryWriter]::new($output)
    try {
        $writer.Write([uint16]0)
        $writer.Write([uint16]1)
        $writer.Write([uint16]$sizes.Count)
        $offset = 6+16*$sizes.Count
        $pages = @{}
        foreach ($size in $sizes) {
            $pages[$size] = Export-SyncDeskIcon $size
            $writer.Write([byte]($size % 256))
            $writer.Write([byte]($size % 256))
            $writer.Write([uint16]0)
            $writer.Write([uint16]1)
            $writer.Write([uint16]32)
            $writer.Write([uint32]$pages[$size].Length)
            $writer.Write([uint32]$offset)
            $offset += $pages[$size].Length
        }
        foreach ($size in $sizes) { $writer.Write([byte[]]$pages[$size]) }
        $writer.Flush()
        [IO.File]::WriteAllBytes((Join-Path $root 'windows/runner/resources/app_icon.ico'), $output.ToArray())
    } finally {
        $writer.Dispose()
        $output.Dispose()
    }
} finally {
    $original.Dispose()
}
