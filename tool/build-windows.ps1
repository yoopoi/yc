# Windows x64 Flutter portable release. Does not modify the user profile.
[CmdletBinding()]
param([switch] $SkipBuild)
$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$project = (Resolve-Path -LiteralPath (Join-Path $PSScriptRoot '..')).Path
Push-Location -LiteralPath $project
try {
    if (-not $SkipBuild) {
        # The Windows incremental asset cache can retain an outdated icon
        # subset after changing widgets. Bundle the complete icon font.
        & flutter.bat build windows --release --no-tree-shake-icons
        if ($LASTEXITCODE -ne 0) { throw 'Flutter Windows build failed' }
    }
    $release = Join-Path $project 'build\windows\x64\runner\Release'
    $dist = Join-Path $project 'dist'
    $portable = Join-Path $dist 'SyncDesk'
    $stage = Join-Path $project ('.tmp\publish-' + [guid]::NewGuid().ToString('N'))
    $bundle = Join-Path $stage 'SyncDesk'
    $zipName = 'SyncDesk-Windows-x64.zip'
    foreach ($part in @('SyncDesk.exe','data\app.so','flutter_windows.dll','sqlite3.dll','bin\clipboard.exe','bin\thumbnail.exe','bin\SyncDeskPhoto.exe','bin\cad\SyncDesk.Cad.exe')) {
        if (-not (Test-Path -LiteralPath (Join-Path $release $part) -PathType Leaf)) {
            throw "Missing Flutter bundle component $part"
        }
    }
    foreach ($dir in @($dist,$portable,(Join-Path $project '.tmp'),$stage,$release)) {
        $path = [IO.Path]::GetFullPath($dir)
        if (-not $path.StartsWith($project + '\',[StringComparison]::OrdinalIgnoreCase)) { throw "Unexpected path $path" }
        while ($path -ne $project) {
            if ((Test-Path -LiteralPath $path) -and ((Get-Item -LiteralPath $path -Force).Attributes -band [IO.FileAttributes]::ReparsePoint)) {
                throw "Refusing linked path $path"
            }
            $path = Split-Path -Parent $path
        }
    }
    if (Get-Process -Name SyncDesk -ErrorAction SilentlyContinue | Where-Object { $_.Path -eq (Join-Path $portable 'SyncDesk.exe') }) {
        throw 'Exit the running portable SyncDesk before updating.'
    }
    New-Item -ItemType Directory -Force -Path $stage,$dist | Out-Null
    foreach ($file in (Get-ChildItem -LiteralPath $release -Recurse -File -Force)) {
        if ($file.Extension -eq '.pdb') { continue }
        $to = Join-Path $bundle $file.FullName.Substring($release.Length + 1)
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($to)) | Out-Null
        Copy-Item -LiteralPath $file.FullName -Destination $to
    }
    if (Get-ChildItem -LiteralPath $bundle -Recurse -File | Where-Object { $_.Name -match '^(electron.*|chrome_.*|app\.asar|node\.dll|engine\.exe)$' }) {
        throw 'Unexpected runtime in Flutter build output.'
    }
    # The stdio application uses the Windows user bridge, never the live
    # client's database. Build with hooks enabled for this Flutter workspace.
    $cliBuild = Join-Path $stage 'cli'
    & dart.bat build cli --target=bin/syncdesk_mcp.dart --output=$cliBuild
    if ($LASTEXITCODE -ne 0) { throw 'MCP build failed' }
    $mcpName = 'SyncDesk-MCP-x64.zip'
    $mcp = New-Item -ItemType Directory -Path (Join-Path $stage 'SyncDesk-MCP')
    Copy-Item -LiteralPath (Join-Path $cliBuild 'bundle\bin\syncdesk_mcp.exe') -Destination (Join-Path $mcp.FullName 'SyncDeskMcp.exe')
    Copy-Item -LiteralPath (Join-Path $project 'tool\mcp\README.md') -Destination (Join-Path $mcp.FullName 'MCP.md')
    foreach ($name in @('codex.example.toml','mcp.example.json')) {
        Copy-Item -LiteralPath (Join-Path $project "tool\mcp\$name") -Destination $mcp.FullName
    }
    Get-ChildItem -LiteralPath $mcp.FullName -File | Copy-Item -Destination $bundle
    Add-Type -AssemblyName System.IO.Compression.FileSystem
    $mcpArchive = Join-Path $stage $mcpName
    [IO.Compression.ZipFile]::CreateFromDirectory($mcp.FullName,$mcpArchive,[IO.Compression.CompressionLevel]::Optimal,$true)
    $archive = Join-Path $stage $zipName
    [IO.Compression.ZipFile]::CreateFromDirectory($bundle, $archive, [IO.Compression.CompressionLevel]::Fastest, $true)
    $backup = Join-Path $stage 'previous'
    if (Test-Path -LiteralPath $portable) {
        if (-not (Test-Path -LiteralPath (Join-Path $portable 'SyncDesk.exe') -PathType Leaf)) {
            throw 'Destination is not a SyncDesk release'
        }
        Move-Item -LiteralPath $portable -Destination $backup
    }
    try {
        Move-Item -LiteralPath $bundle -Destination $portable
    } catch {
        if (Test-Path -LiteralPath $backup) { Move-Item -LiteralPath $backup -Destination $portable }
        throw
    }
    Move-Item -LiteralPath $archive -Destination (Join-Path $dist $zipName) -Force
    Move-Item -LiteralPath $mcpArchive -Destination (Join-Path $dist $mcpName) -Force
    $checksums = foreach ($name in @('SyncDesk-Android.apk', $zipName, $mcpName)) {
        $path = Join-Path $dist $name
        if (Test-Path -LiteralPath $path -PathType Leaf) { (Get-FileHash -LiteralPath $path -Algorithm SHA256).Hash + '  ' + $name }
    }
    Set-Content -LiteralPath (Join-Path $dist 'SHA256SUMS.txt') -Value $checksums -Encoding Ascii
    Write-Host "Flutter bundle ready at $portable"
    if (Test-Path -LiteralPath $backup) { Write-Host "Previous release preserved at $backup" }
} finally {
    Pop-Location
}
