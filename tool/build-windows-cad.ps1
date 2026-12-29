# Builds the isolated CAD reader without a runtime dependency on the user's PC.
$ErrorActionPreference = 'Stop'
$desktop = Join-Path (Split-Path -Parent $PSScriptRoot) 'desktop'
$out = Join-Path $desktop 'bin\cad'
foreach ($path in @($desktop, (Join-Path $desktop 'bin'), $out)) {
    if ((Test-Path -LiteralPath $path) -and
        ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
        throw "Unexpected link in CAD build path. $path"
    }
}
& dotnet.exe publish (Join-Path $desktop 'cad\SyncDesk.Cad.csproj') -c Release -r win-x64 --self-contained true -o $out --nologo
if ($LASTEXITCODE -ne 0) { throw 'CAD helper build failed. The Windows build requires .NET 10 SDK.' }
foreach ($file in @('SyncDesk.Cad.exe', 'libSkiaSharp.dll', 'NOTICE.txt', 'licenses\ACadSharp.txt', 'licenses\CSUtilities.txt',
        'licenses\NetTopologySuite.txt', 'licenses\SkiaSharp.txt', 'licenses\SkiaSharp-THIRD-PARTY-NOTICES.txt',
        'licenses\dotnet\LICENSE.TXT', 'licenses\dotnet\THIRD-PARTY-NOTICES.TXT')) {
    if (-not (Test-Path -LiteralPath (Join-Path $out $file) -PathType Leaf)) {
        throw "Missing Windows CAD helper file. $file"
    }
}
