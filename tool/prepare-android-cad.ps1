param(
    [string]$YiMapRoot = 'E:\app\yimap-app-v3',
    [switch]$X64Only,
    [string]$NdkRoot = "$env:ANDROID_HOME/ndk/28.2.13676358"
)

$ErrorActionPreference = 'Stop'
$source = (Resolve-Path -LiteralPath $YiMapRoot).Path
$generated = Join-Path $source 'build/app/generated/nativeCad'
$destination = Join-Path (Split-Path -Parent $PSScriptRoot) 'vendor/android/nativeCad'

# Import only the reviewed offline CAD payload. Do not run YiMap's build or
# import any app assets, configuration, signing files or deployment artifacts.
$entries = @{}
foreach ($name in @('runtime.zip', 'revision', 'dotnet-license.txt', 'dotnet-notices.txt',
    'proj-license.txt', 'skia-license.txt')) {
    $entries["assets/yimap-cad/$name"] = Join-Path $generated "assets/yimap-cad/$name"
}
foreach ($library in @('mono-component-debugger', 'mono-component-diagnostics_tracing',
    'mono-component-hot_reload', 'mono-component-marshal-ilgen', 'monosgen-2.0',
    'proj', 'SkiaSharp', 'System.Globalization.Native', 'System.IO.Compression.Native',
    'System.Native', 'System.Security.Cryptography.Native.Android', 'yimap_cad_jni')) {
    $path = "jniLibs/arm64-v8a/lib$library.so"
    $entries[$path] = Join-Path $generated $path
}
$entries['classpath/android-crypto.jar'] = Join-Path $generated 'classpath/android-crypto.jar'
$acad = Join-Path $source 'services/native-engine/third_party/ACadSharp'
$entries['assets/yimap-cad/acadsharp-license.txt'] = Join-Path $acad 'LICENSE'
$entries['assets/yimap-cad/csutilities-license.txt'] = Join-Path $acad 'src/CSUtilities/LICENSE'
$entries['assets/yimap-cad/managed-notices.txt'] = Join-Path $PSScriptRoot '../vendor/android/managed-notices.txt'

foreach ($file in $entries.Values) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf) -or (Get-Item -LiteralPath $file).Length -le 0) {
        throw "Missing CAD component: $file"
    }
}
Add-Type -AssemblyName System.IO.Compression.FileSystem
$archive = [IO.Compression.ZipFile]::OpenRead($entries['assets/yimap-cad/runtime.zip'])
try {
    foreach ($item in $archive.Entries) {
        if ($item.FullName -cnotmatch '^([A-Za-z0-9_.-]+\.dll|proj\.(db|ini))$') {
            throw "Unexpected runtime item: $($item.FullName)"
        }
    }
    foreach ($name in @('System.Private.CoreLib.dll', 'YiMap.NativeCad.dll', 'ACadSharp.dll',
        'NetTopologySuite.dll', 'SkiaSharp.dll', 'proj.db')) {
        if (!$archive.GetEntry($name)) { throw "Runtime is missing $name" }
    }
} finally {
    $archive.Dispose()
}
# Build both hosts from the same parser and tile-renderer sources. This
# includes the non-recursive DXF comment reader and model-space text layout.
$bridge = Join-Path $PSScriptRoot '../vendor/android/bridge'
& dotnet.exe build (Join-Path $bridge 'YiMap.NativeCad.csproj') -c Release --nologo
if ($LASTEXITCODE -ne 0) { throw 'CAD viewer build failed. Install .NET 10 SDK.' }
$managed = Join-Path $bridge 'bin/Release/net10.0'
function Set-CadViewer([string]$AssetsPath) {
    $zipPath = Join-Path $AssetsPath 'runtime.zip'
    $payload = [IO.Compression.ZipFile]::Open($zipPath, [IO.Compression.ZipArchiveMode]::Update)
    try {
        foreach ($name in @('ACadSharp.dll', 'YiMap.NativeCad.dll')) {
            $previous = $payload.GetEntry($name)
            $date = $previous.LastWriteTime
            $previous.Delete()
            $assembly = Join-Path $managed $name
            $updated = [IO.Compression.ZipFileExtensions]::CreateEntryFromFile($payload, $assembly, $name)
            $updated.LastWriteTime = $date
        }
    } finally {
        $payload.Dispose()
    }
    $hash = (Get-FileHash -LiteralPath $zipPath).Hash.ToLowerInvariant()
    Set-Content -LiteralPath (Join-Path $AssetsPath 'revision') -Value $hash -Encoding ascii
}
if (!$X64Only) {
    foreach ($item in $entries.GetEnumerator()) {
        $out = Join-Path $destination $item.Key
        [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($out)) | Out-Null
        Copy-Item -LiteralPath $item.Value -Destination $out -Force
    }
    Set-CadViewer (Join-Path $destination 'assets/yimap-cad')
    Write-Output "Prepared Android arm64-v8a CAD runtime in $destination"
    return
}

# The x86_64 build is optional. Only use the same pinned Mono and Skia versions
# as the reference Android host. Never write to the original build.
$vendor = Split-Path -Parent $destination
$work = Join-Path $vendor '.work'
$target = Join-Path $vendor 'nativeCadX64'
$libraries = Join-Path $target 'jniLibs/x86_64'
$assets = Join-Path $target 'assets/yimap-cad-x64'
$headers = Join-Path $work 'mono-headers'
$compiler = Join-Path $NdkRoot 'toolchains/llvm/prebuilt/windows-x86_64/bin/clang++.exe'
if (!(Test-Path -LiteralPath $compiler)) { throw "Missing NDK clang++: $compiler" }
foreach ($dir in @($libraries, $assets, $headers)) {
    [IO.Directory]::CreateDirectory($dir) | Out-Null
}
$monoPackage = Join-Path $work 'mono-10.0.15-android-x64.nupkg'
if (!(Test-Path -LiteralPath $monoPackage)) {
    $id = 'microsoft.netcore.app.runtime.mono.android-x64'
    Invoke-WebRequest -Uri "https://api.nuget.org/v3-flatcontainer/$id/10.0.15/$id.10.0.15.nupkg" -OutFile $monoPackage -TimeoutSec 180
}
if ((Get-FileHash -LiteralPath $monoPackage).Hash -ne '4C4D96C93B274D57DB24DAA80D3743323CCA75DAEE8934DDED1D3147414C7E65') {
    throw "Invalid Mono x64 runtime package. Check $monoPackage"
}
$skiaPackage = Join-Path $source '.toolchain/android-native/skiasharp-4.150.1-android.nupkg'
if ((Get-FileHash -LiteralPath $skiaPackage).Hash -ne '968642accbcb4faae8c8163bffcd1ba8bfe50f7878dd92bba36522067fcef2f4') {
    throw 'Invalid SkiaSharp Android package.'
}
$skia = [IO.Compression.ZipFile]::OpenRead($skiaPackage)
try {
    $lib = $skia.GetEntry('runtimes/android-x64/native/libSkiaSharp.so')
    [IO.Compression.ZipFileExtensions]::ExtractToFile($lib, (Join-Path $libraries $lib.Name), $true)
} finally {
    $skia.Dispose()
}
$mono = [IO.Compression.ZipFile]::OpenRead($monoPackage)
$arm = [IO.Compression.ZipFile]::OpenRead($entries['assets/yimap-cad/runtime.zip'])
$runtime = Join-Path $assets 'runtime.zip'
$output = [IO.File]::Create($runtime)
$zip = [IO.Compression.ZipArchive]::new($output, [IO.Compression.ZipArchiveMode]::Create)
try {
    foreach ($item in $mono.Entries) {
        if ($item.FullName -match '^runtimes/android-x64/native/lib[\w.-]+\.so$') {
            $out = Join-Path $libraries $item.Name
        } elseif ($item.FullName -match '^runtimes/android-x64/native/include/mono-2.0/([\w/-]+\.h)$') {
            $out = Join-Path $headers $Matches[1]
            [IO.Directory]::CreateDirectory([IO.Path]::GetDirectoryName($out)) | Out-Null
        } else { continue }
        [IO.Compression.ZipFileExtensions]::ExtractToFile($item, $out, $true)
    }
    # Use managed framework assemblies from the x64 package. Only reuse
    # architecture-independent YiMap / NuGet assemblies and PROJ data.
    foreach ($item in $arm.Entries) {
        $name = $item.Name
        if ($name -eq 'System.Private.CoreLib.dll') {
            $selected = $mono.GetEntry("runtimes/android-x64/native/$name")
        } elseif ($name -match '^(System[.]*|Microsoft\.(CSharp|VisualBasic|Win32)|mscorlib|netstandard|WindowsBase)') {
            $selected = $mono.GetEntry("runtimes/android-x64/lib/net10.0/$name")
        } else {
            $selected = $item
        }
        if (!$selected) { throw "Missing x64 assembly: $name" }
        $copy = $zip.CreateEntry($name)
        $copy.LastWriteTime = $selected.LastWriteTime
        $inputStream = $selected.Open()
        $outputStream = $copy.Open()
        try { $inputStream.CopyTo($outputStream) }
        finally { $outputStream.Dispose(); $inputStream.Dispose() }
    }
} finally {
    $zip.Dispose()
    $output.Dispose()
    $mono.Dispose()
    $arm.Dispose()
}
Set-CadViewer $assets
$jni = Join-Path $source 'android/app/src/main/cpp/native_cad_jni.cpp'
$binary = Join-Path $libraries 'libyimap_cad_jni.so'
& $compiler --target=x86_64-linux-android24 -shared -std=c++20 -O2 -fvisibility=hidden -static-libstdc++ `
    -Wall -Wextra -Werror '-Wl,--no-undefined' '-Wl,-z,max-page-size=16384' "-I$headers" `
    "-L$libraries" $jni '-lmonosgen-2.0' -o $binary
if ($LASTEXITCODE -ne 0) { throw 'CAD JNI compilation failed.' }
Write-Output "Prepared optional Android x86_64 CAD runtime in $target"
