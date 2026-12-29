# Package choice C from the original design board for Flutter and platform launchers.
$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Drawing
$root = Split-Path $PSScriptRoot -Parent
function Get-YingChuanRibbon {
    $board = [Drawing.Bitmap]::FromFile((Join-Path $root 'docs/brand-options.png'))
    try {
        if ($board.Width -ne 1254 -or $board.Height -ne 1254) {
            throw 'The source dimensions changed. Check the bounds of choice C.'
        }
        # Keep every original ribbon pixel at its original scale. Mask the
        # board and drop shadow just inside the white rounded square.
        $crop = [Drawing.Rectangle]::new(75,646,532,532)
        $tile = [Drawing.Bitmap]::new(532,532,[Drawing.Imaging.PixelFormat]::Format32bppArgb)
        $brush = [Drawing.TextureBrush]::new($board,$crop)
        $path = [Drawing.Drawing2D.GraphicsPath]::new()
        $graphics = [Drawing.Graphics]::FromImage($tile)
        try {
            $path.AddArc(5,2,234,234,180,90)
            $path.AddArc(293,2,234,234,270,90)
            $path.AddArc(293,297,234,234,0,90)
            $path.AddArc(5,297,234,234,90,90)
            $path.CloseFigure()
            $graphics.SmoothingMode = [Drawing.Drawing2D.SmoothingMode]::AntiAlias
            $graphics.FillPath($brush,$path)
        } finally {
            $graphics.Dispose()
            $path.Dispose()
            $brush.Dispose()
        }
        return $tile
    } finally {
        $board.Dispose()
    }
}
function Export-SyncDeskIcon([int] $Size, [string] $Target = '') {
    $bitmap = [Drawing.Bitmap]::new($Size, $Size, [Drawing.Imaging.PixelFormat]::Format32bppArgb)
    $graphics = [Drawing.Graphics]::FromImage($bitmap)
    $stream = [IO.MemoryStream]::new()
    try {
        $graphics.InterpolationMode = [Drawing.Drawing2D.InterpolationMode]::HighQualityBicubic
        $graphics.PixelOffsetMode = [Drawing.Drawing2D.PixelOffsetMode]::HighQuality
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
$original = Get-YingChuanRibbon
try {
    $original.Save((Join-Path $root 'assets/brand/yingchuan-ribbon.png'), [Drawing.Imaging.ImageFormat]::Png)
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
