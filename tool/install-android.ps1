#requires -Version 5.1
[CmdletBinding()]
param([switch]$CheckOnly)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version Latest
$project = Split-Path -Parent $PSScriptRoot
$package = 'dev.syncdesk.sync_everything'

function Find-AndroidTools {
    $roots = @($env:ANDROID_HOME, $env:ANDROID_SDK_ROOT)
    $properties = Join-Path $project 'android\local.properties'
    if (Test-Path -LiteralPath $properties) {
        foreach ($line in Get-Content -LiteralPath $properties) {
            if ($line -match '^sdk\.dir=(.+)$') {
                $roots += $Matches[1].Trim().Replace('\\','\').Replace('\:',':')
            }
        }
    }
    $roots += Join-Path $env:LOCALAPPDATA 'Android\Sdk'
    $adbCommand = Get-Command adb.exe -ErrorAction SilentlyContinue
    if ($adbCommand) { $roots += Split-Path (Split-Path $adbCommand.Source) }
    foreach ($root in ($roots | Select-Object -Unique)) {
        if (!$root) { continue }
        $bridge = Join-Path $root 'platform-tools\adb.exe'
        if (!(Test-Path -LiteralPath $bridge -PathType Leaf)) { continue }
        $versions = Get-ChildItem -LiteralPath (Join-Path $root 'build-tools') -Directory -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -match '^\d+\.\d+\.\d+$' } |
            Sort-Object { [version]$_.Name } -Descending
        foreach ($version in $versions) {
            $reader = Join-Path $version.FullName 'aapt.exe'
            if (Test-Path -LiteralPath $reader -PathType Leaf) {
                return @{ Adb = $bridge; Aapt = $reader }
            }
        }
    }
    throw '找不到 adb 和 aapt。请用 Android Studio 安装 Android SDK Platform-Tools 和 Build-Tools，并设置 ANDROID_HOME。'
}

function Invoke-AndroidTool([string]$File, [string[]]$Arguments, [switch]$AllowFailure) {
    # Windows PowerShell 5.1 also reports normal adb daemon startup on stderr.
    $ErrorActionPreference = 'Continue'
    $lines = & $File @Arguments 2>&1
    $code = $LASTEXITCODE
    $outputText = ($lines | ForEach-Object { $_.ToString() }) -join [Environment]::NewLine
    if ($code -ne 0 -and !$AllowFailure) { throw "$([IO.Path]::GetFileName($File)) 执行失败 ($code) $outputText" }
    return $outputText.Trim()
}

function Get-LatestApk {
    $candidates = foreach ($relative in @('dist\SyncDesk-Android.apk', 'build\app\outputs\flutter-apk\app-release.apk')) {
        $path = Join-Path $project $relative
        if (!(Test-Path -LiteralPath $path -PathType Leaf)) { continue }
        $meta = Invoke-AndroidTool $tools.Aapt @('dump','badging',$relative)
        if ($meta -notmatch "(?m)^package: name='([^']+)' versionCode='(\d+)' versionName='([^']*)'" -or $Matches[1] -ne $package) {
            throw "无法确认是硬传的安装包，请检查 $path"
        }
        [pscustomobject]@{
            Path = $path
            Relative = $relative
            Code = [long]$Matches[2]
            Name = $Matches[3]
            Modified = (Get-Item -LiteralPath $path).LastWriteTimeUtc
            Published = $relative.StartsWith('dist\')
        }
    }
    $apk = $candidates | Sort-Object Code, Modified, Published -Descending | Select-Object -First 1
    if (!$apk) { throw '没有找到本地安装包。请先生成 dist\SyncDesk-Android.apk 或运行 flutter build apk --release。' }
    $hash = (Get-FileHash -LiteralPath $apk.Path -Algorithm SHA256).Hash
    $sums = Join-Path $project 'dist\SHA256SUMS.txt'
    if ($apk.Published -and (Test-Path -LiteralPath $sums)) {
        $manifest = Get-Content -LiteralPath $sums -Raw
        if (!$manifest -or $manifest -notmatch "(?im)^$hash[ \t]+\*?SyncDesk-Android\.apk\s*$") {
            throw '发布包的 SHA-256 与 dist\SHA256SUMS.txt 不符，已停止。请重新生成完整发布包。'
        }
    }
    $apk | Add-Member -NotePropertyName Hash -NotePropertyValue $hash
    return $apk
}

function Get-UsbDevices {
    $listing = Invoke-AndroidTool $tools.Adb @('devices','-l')
    foreach ($line in ($listing -split '\r?\n')) {
        if ($line -notmatch '^\s*(\S+)\s+(device|offline|unauthorized)\s+(.*)$') { continue }
        $serial = $Matches[1]
        $state = $Matches[2]
        $info = $Matches[3]
        # Windows adb often omits usb: even for a wired phone.
        if ($serial -match '^emulator-|:|_adb-tls-' -or $info -notmatch '\btransport_id:(\d+)') { continue }
        $transport = $Matches[1]
        $model = if ($info -match '\bmodel:(\S+)') { $Matches[1].Replace('_',' ') } else { 'Android' }
        [pscustomobject]@{ Serial = $serial; State = $state; Id = $transport; Model = $model }
    }
}

function Select-UsbDevice {
    $waiting = $false
    $deadline = (Get-Date).AddSeconds(45)
    do {
        $devices = @(Get-UsbDevices)
        if ($devices.Count -gt 0) {
            if ($devices.Count -eq 1) {
                $target = $devices[0]
                if ($target.State -eq 'device') {
                    $serial = Invoke-AndroidTool $tools.Adb @('-d','get-serialno')
                    if ($serial -ne $target.Serial) { throw 'USB 设备已变化，请检查连接后重试。' }
                    return $target
                }
            } else {
                Write-Host '检测到多台设备，请选择要更新的一台。'
                for ($i = 0; $i -lt $devices.Count; $i++) {
                    $item = $devices[$i]
                    Write-Host "  $($i+1). $($item.Model)  $($item.Serial)  $($item.State)"
                }
                $choice = Read-Host '请输入设备编号，直接回车取消'
                if ($choice -notmatch '^[1-9]\d*$' -or [int]$choice -gt $devices.Count) { throw '已取消，未执行安装。' }
                $target = $devices[[int]$choice - 1]
                if ($target.State -ne 'device') { throw '设备离线或未授权。请解锁设备并允许 USB 调试，再重试。' }
                return $target
            }
        }
        if ($CheckOnly -or (Get-Date) -ge $deadline) {
            throw '未找到已授权的 USB 设备。请检查数据线，打开 USB 调试，并在手机上允许这台电脑调试。'
        }
        if (!$waiting) {
            Write-Host '等待 USB 设备（最多 45 秒）。请接上数据线，解锁并允许 USB 调试。' -ForegroundColor Yellow
            $waiting = $true
        }
        Start-Sleep -Seconds 2
    } while ($true)
}

function Get-DeviceVersion {
    $info = Invoke-AndroidTool $tools.Adb ($targetArgs + @('shell','dumpsys','package',$package))
    if ($info -match '\bversionCode=(\d+)') { return [long]$Matches[1] }
    return $null
}

function Get-DeviceApkHash {
    $paths = Invoke-AndroidTool $tools.Adb ($targetArgs + @('shell','pm','path','--user',$userId,$package)) -AllowFailure
    if ($paths -match '(?m)^package:(/data/app/[a-zA-Z0-9+._~=/-]+/base\.apk)\r?$') {
        $sum = Invoke-AndroidTool $tools.Adb ($targetArgs + @('shell','sha256sum',$Matches[1])) -AllowFailure
        if ($sum -match '^([a-f0-9]{64})\s') { return $Matches[1] }
    }
    return $null
}

function Install-SyncDesk {
    Write-Host '硬传  |  安卓 USB 安装' -ForegroundColor Cyan
    $tools = Find-AndroidTools
    $apk = Get-LatestApk
    Write-Host "本地最新版  $($apk.Name)（$($apk.Code)）  $($apk.Path)"
    $device = Select-UsbDevice
    # Pin every operation to this connection. A reconnect must never redirect an install.
    $targetArgs = @('-t', $device.Id)
    $userId = Invoke-AndroidTool $tools.Adb ($targetArgs + @('shell','am','get-current-user'))
    if ($userId -notmatch '^\d+$') { throw '无法确认当前 Android 用户，已停止。' }
    Write-Host "目标设备    $($device.Model)  $($device.Serial)"
    $current = Get-DeviceVersion
    if ($null -ne $current) {
        Write-Host "设备版本号  $current"
        if ($current -gt $apk.Code) {
            Write-Host '设备上的版本更高，已跳过。' -ForegroundColor Green
            return
        }
        if ($current -eq $apk.Code -and (Get-DeviceApkHash) -eq $apk.Hash) {
            Write-Host '已是本地最新版，无需重复安装。' -ForegroundColor Green
            return
        }
    }
    if ($CheckOnly) {
        Write-Host '检查通过。可以安装，检查模式未修改设备。'
        return
    }

    Write-Host '正在安装并保留应用数据。若手机弹出安装提示，请在手机上允许。'
    $result = Invoke-AndroidTool $tools.Adb ($targetArgs + @('install','-r','--user',$userId,$apk.Relative)) -AllowFailure
    if ($result -notmatch '(?m)^Success\s*$') {
        $hint = switch -Regex ($result) {
            'UPDATE_INCOMPATIBLE|INCONSISTENT_CERTIFICATES|signatures do not match' { '签名不一致，请使用与设备上原版签名相同的安装包。'; break }
            'USER_RESTRICTED|INSTALL_CANCELED_BY_USER' { '请在手机上允许通过 USB 安装应用。'; break }
            'INSUFFICIENT_STORAGE' { '请先释放设备存储空间。'; break }
            'VERSION_DOWNGRADE' { '设备上的版本更高，已阻止降级。'; break }
            default { '请检查 USB 连接和手机安装授权。' }
        }
        throw "安装失败。$hint $result"
    }
    if ((Get-DeviceVersion) -ne $apk.Code) { throw '安装后未能确认版本，请检查 USB 连接及手机上的应用信息。' }
    $installedHash = Get-DeviceApkHash
    if ($installedHash -and $installedHash -ne $apk.Hash) { throw '设备上的 APK 与安装包不一致，请重新检查。' }
    Write-Host "安装成功  硬传 $($apk.Name)" -ForegroundColor Green
    $start = Invoke-AndroidTool $tools.Adb ($targetArgs + @('shell','am','start','--user',$userId,'-W','-n',"$package/.MainActivity")) -AllowFailure
    if ($start -notmatch '(?m)^Status: ok') { Write-Warning '未能自动启动，请在设备上打开硬传。' }
}

try {
    # Pass relative APK paths to SDK tools that cannot decode non-ASCII arguments.
    Push-Location -LiteralPath $project
    try { Install-SyncDesk } finally { Pop-Location }
    exit 0
} catch {
    Write-Host $_.Exception.Message -ForegroundColor Red
    exit 1
}
