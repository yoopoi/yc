# Android CAD 运行库

在具有 YiMap Android 运行库使用权限的本地开发环境，先从项目根目录执行

```powershell
.\tool\prepare-android-cad.ps1 -YiMapRoot 'E:\app\yimap-app-v3'
```

脚本只读访问已有的 `build/app/generated/nativeCad` 产物及相应的开源许可，写入本目录下的 `nativeCad`。用 .NET 10 SDK 构建 `bridge/YiMap.NativeCad.csproj`，将生成的 `ACadSharp.dll` 和 `YiMap.NativeCad.dll` 一同写入运行库并更新缓存版本。更新 YiMap 原生产物、解析器或渲染代码后请重新运行。此目录的二进制文件不进入版本库。若未准备运行库，客户端仍可构建，使用 Flutter 预览回退。

Android 和 Windows 共用 `desktop/cad` 下的 ACadSharp、DrawingReader、ReviewDrawing 和 Engine 源码，包含连续 DXF 注释的非递归读取与文字布局修正。Android 编译时启用 `SYNCDESK_ANDROID`，优先使用系统中文字体。JNI 调用由 `bridge/EntryPoints.cs` 处理，未包含桌面命令行入口。图纸在私有 `:cad` 服务进程内解析和渲染。

默认准备 Android ARM64 版本。Gradle 保留 Flutter 其他 ABI，运行时按实际安装的原生库选择。仅使用本地模型空间读图、瓦片和释放接口，不包含 YiMap 应用、签名文件或设备配置。公开分发前请确认 YiMap 原生运行库的分发授权，相关依赖声明随 APK 打包在 `assets/yimap-cad/`。

## 可选 x86_64 原生渲染

在已准备 ARM64 的基础上，Windows 环境可以使用 Android NDK 28.2.13676358 编译同一份 JNI 代码，单独生成 `nativeCadX64`。首次运行需要从 NuGet 获取 Microsoft 的 Android x64 Mono 10.0.15 包，脚本会校验 SHA-256。使用参考工程已有的 SkiaSharp 4.150.1 包。只读图纸按原始模型坐标展示，不加载地图投影动态库。

```powershell
.\tool\prepare-android-cad.ps1 -YiMapRoot 'E:\app\yimap-app-v3' -X64Only
flutter build apk --release
```

可用 `-NdkRoot` 指定其他 NDK 安装位置。两个目录都准备好后，Gradle 自动将两套原生 CAD 组件加入 APK。更新参考运行库后请同时重建两套组件。
