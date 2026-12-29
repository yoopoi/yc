# 硬传 0.4.0

Android 和 Windows 共用 Flutter 聊天界面及 Dart 传输引擎。Windows x64 使用 Flutter 原生窗口、Win32 文件选择和资源管理器拖放。窗口、配对与传输均在本机运行。

## 0.4.0 更新

- **断线续传（构建 30）**　Wi‑Fi 断开又连回原网时，自动重建失效的监听端口。已经接收的文件即使排队超过 10 分钟，也不会再因等待首个下载进度而超时。手动接收时，待审批列表满了会暂停发送，腾出位置后继续。建议两端一起更新。详见[真机 Wi‑Fi 压测](docs/wifi-stress-build-30.md)。
- **Windows 托盘（构建 29）**　点关闭或按 Alt + F4，硬传收进右下角通知区域，连接和传输继续。单击托盘图标或再次打开程序可恢复窗口。若看不到图标，请展开任务栏的隐藏图标。要完全退出或更新客户端，右键点击硬传图标并选「退出」。系统托盘不可用时，关闭窗口会正常退出。
- **大批量收发（构建 29）**　重连后按接收方分别补发，限制同时下载的文件数量，合并多条回执和队列恢复的写入。大聊天库改用已读位置和未读计数，批量删除好友历史在后台执行。会话列表仅创建可见行，隐藏窗口会暂停界面刷新。详见[压力测试结果和复测命令](docs/stress-build-29.md)。
- **输入区（构建 28）**　点笑脸可连续插入表情。Windows 按 Ctrl + V 或 Shift + Insert，Android 长按输入框选择「粘贴」。复制的文字在光标处插入，图片、视频和文件先加入当前会话的草稿。可以继续编辑、添加或逐个移除附件，每次最多 40 个。点发送后，附件按预览顺序逐条入队，随后发送文字。切换会话保留草稿，退出进程会清理尚未发送的草稿。发送失败时保留未入队内容。
- **截图（构建 28）**　点剪刀图标后，Windows 可拖动框选，按 Esc 或右键取消。Android 每次都要通过系统授权，3 秒后截取一次，部分机型需要手动切回硬传。截图会添加到草稿。
- **全局搜索**　点会话搜索框旁的放大镜，或在框内输入关键词并回车。Windows 可直接按 Ctrl + F。支持搜索本机历史消息和文件名，组合筛选会话、日期和文件类型。点结果定位到原消息，可查看前后记录或回到最新。搜索不会扫描附件正文。
- **聊天记录**　点会话右上角的历史记录图标，查看和搜索本会话的文字与附件。可以按全部文件、图片与视频、文档、最近使用、收藏和链接筛选。支持列表和缩略图视图。长按或点多选，可以批量转发、删除或拖到其他会话。Windows 还可把本机已有的文件拖到桌面或资源管理器。
- **收藏与最近使用**　桌面右键消息，手机长按消息，或在文件页点星标。收藏和文件打开时间保存在本机聊天数据库，更新已有版本时自动升级。缩略图加载不会把文件加入最近使用。删除原消息也会移除对应收藏。
- **图片与视频**　点图片查看大图，原尺寸下左右滑动或按方向键切换同一会话中的图片。放大后拖动可查看细节。GIF 默认自动播放，省电和墨水屏模式显示静帧。聊天卡片只自动播放 8 MiB 以内且画布和帧数在解码限制内的 GIF。视频在系统支持解码时显示封面、时长和播放按钮。Windows 点视频使用默认播放器。
- **文档封面**　PDF 显示首页。Office 优先显示内嵌预览图，支持的文档缺少预览图时使用首页文字或表格生成摘要。无法生成缩略图时保留类型图标。
- **Android 保存与分享**　长按一条已接收的文件消息，选择「保存/分享」，或点消息菜单。Android 10 及以上将图片和视频保存到相册，将其他文件另存到下载目录，均使用「硬传」子目录。Android 7 至 9 使用系统另存窗口。「分享给其他应用」打开系统分享面板。

查看 [0.4.0 联测记录](docs/verification-0.4.0.md)。

## 0.3.8 更新

- Android 在前台监听网络变化。网卡切换后重新检查可用地址，广播端口或某张网卡暂时不可用时自动重试。手动刷新可立即重试，恢复广播时保留可用的数据连接。
- 聊天附件和普通下载在同一次接收中只读取一次已保存的断点来确定续传位置。每次重连都会重新验证断点，完成后仍校验整个文件的 SHA-256。远程目录上传仍分别校验查询和写入请求。
- 离线文字按会话排队。设备重新上线并通过身份验证后按顺序发送，临时失败按设备退避重试。未上线的设备不再触发每两秒一次的全队列扫描。
- Android 系统分享优先将应用内的临时副本直接移动到聊天目录。群发共用一份附件，无法直接移动时回退到复制。入队前异常退出可在启动时恢复待分享文件。来源应用中的原件不受影响。
- 发现、配对和中继协议已加入 macOS、Linux 和 iOS 的设备标识。可安装的客户端仍为 Android 和 Windows。

查看[验证范围、测量结果和未覆盖场景](docs/verification-0.3.8.md)。

## 聊天和文件

- 点击文件卡片直接打开。Windows 上悬停图标可查看说明，文件夹图标会在资源管理器中选中原附件。会话顶部的剪贴板图标用于获取对方设备的剪贴板。
- 长按文字或文件即可选中第一条，也可在右键或消息菜单里点「多选」。点按其他消息增减选择，右上角可全选已加载的消息或清空选择。最多选 100 条，按 Esc 或返回键退出并保留草稿。
- 底部转发图标可把所选内容按聊天原顺序逐条转发给多个会话，最多发送 512 份。目标离线时会自动排队。也可将单条或多条消息拖到其他会话，竖屏聊天中可横向拖动以显示接收人。确认删除只清理本机所选记录和不再使用的聊天附件，保留其他会话、对方收到的副本和已另存的文件。
- Windows 上按住文件卡片，拖出硬传窗口到桌面或资源管理器文件夹即可复制。多选时，全部选中项都需为本机已有的文件。按 Esc 可取消，聊天原件会保留。
- 电脑右键、手机长按好友可修改对方在硬传里的设备名称或删除好友。改名对其他设备可见。确认删除好友后会撤销配对、停止该好友的传输和同步、删除双方这段会话与专属附件，保留其他会话和另存文件。两端均需 0.3.6 或更高版本，离线操作需要再次互通才能送达。
- 聊天中的网页链接由 Windows 默认浏览器或 Android 应用内 WebView 打开。Android 还支持预览不超过 64 MiB 的单文件 HTML，允许内嵌样式和脚本，阻止外部资源读取。明文 HTTP 网页受 Android 网络安全策略限制。
- HEIC、HEIF 和相机 RAW 照片使用系统解码器预览，RAW 也可提取文件内的 JPEG。预览支持 DNG、CR2、CR3、NEF、ARW、RAF、RW2 等扩展名，上限 256 MiB。可用性取决于系统编解码器与文件内嵌预览。预览不会覆盖原文件。Windows 解压时请保留 `bin/SyncDeskPhoto.exe`。

- 「我的本地」始终置顶。文字和文件只保存在当前设备上。Windows 上的同名会话保存到当前电脑。
- 手机竖屏先显示会话列表。平板和电脑宽度足够时显示左右两栏。点加号查找设备，首次连接核对两端的数字并同意。在会话右上角可调整剪贴板、文件写入、自动接收权限或取消配对。
- 进入对方会话后点回形针，Windows 也可以直接拖文件到消息区。每次最多选择 40 个文件。文件夹请先压缩。Windows 用 Enter 发送或保存，Shift + Enter 换行，Ctrl + F 全局搜索。
- 安卓系统分享里选择硬传，可同时勾选本地会话和多台已配对设备。各设备独立排队，离线时保存副本，恢复连接后自动继续。Android 需要让应用保持前台，Windows 可最小化。
- 设置中保留外观、墨水屏和省电模式。可通过「复制聊天目录」定位本机存储。私有目录下的 `messages.sqlite` 和 `Files` 分别保存消息和附件，请一起备份。
- Windows 的音视频交给系统默认播放器。图片、PDF、代码和支持的文档可从消息内预览。PDF 与 CAD 依赖随包附带的 `bin` 辅助程序，不能只复制 exe。
- 配对后双方仍可通过协议访问原先的共享目录。更新不会清空旧聊天、附件或停止原有同步任务。文件管理器、终端和任务页均已从聊天主界面移除。

## 本机 AI 助手

Windows 包内附 `SyncDeskMcp.exe`，也可单独解压 `dist/SyncDesk-MCP-x64.zip`。在「设置 → AI 助手 · MCP」中可启用只读或允许发送。默认关闭，不会自动注册到 Codex。工具、权限与配置示例见[本机 MCP 说明](tool/mcp/README.md)。

应用显示名称已更改为「硬传」。安装包名、程序文件名、数据目录和已有设备身份继续沿用 SyncDesk，更新时无需迁移聊天记录或重新配对。

## 发现和连接

默认监听已启用的局域网网卡。通过 UDP 42371 广播和 UDP 42372 链路本地 IPv6 多播交换发现信息，TCP 42372 传输加密数据。设备重连会验证已有配对身份。不同网段时需要可互通的路由、VPN、USB 网络共享或已配对的中继。Wi-Fi 隔离和防火墙可能阻止自动发现。数据线模式需在 Android 上启用 USB 网络共享，单独开启 USB 调试只用于安装。

## 用 USB 一键安装或更新安卓版

用数据线连接手机或平板，开启「开发者选项 → USB 调试」，解锁并允许这台电脑调试。双击项目根目录的 [一键安装最新版.cmd](一键安装最新版.cmd)。若系统要求确认 USB 安装，请在手机上允许。连接多台 USB 设备时，输入要更新的那台的编号。脚本不会更新 Windows 客户端、模拟器或无线调试设备。

脚本从 `dist/SyncDesk-Android.apk` 和 `build/app/outputs/flutter-apk/app-release.apk` 选择本地 `versionCode` 最高的包，同版本优先选择最近生成的包。它不会联网下载或编译源码。覆盖安装会短暂中断连接，保留原有数据，完成后自动启动硬传。已安装相同包或更高版本时跳过，签名不一致时停止。

此入口依赖项目内的 `tool/install-android.ps1` 和本机 Android SDK 的 Platform-Tools、Build-Tools。要放到桌面，请创建快捷方式。只检查设备和版本可运行 `.\一键安装最新版.cmd -CheckOnly`。

## Windows 安装与升级

解压 `dist/SyncDesk-Windows-x64.zip`，在完整的 SyncDesk 目录中启动 `SyncDesk.exe`。当前测试包未做商业签名。新安装和日常更新均不依赖 Electron、Node 或浏览器。

仅从 0.2 系列首次升级时，原账户的 `%APPDATA%\SyncDesk\settings.enc` 需要一次性转换。请先退出两个版本，备份用户配置和 Chats，使用原 Windows 账户运行以下旧版迁移工具。此工具仅供已有旧版环境使用。

```powershell
$old = (Resolve-Path 'desktop/legacy-electron/node_modules/electron/dist/electron.exe').Path
$job = Start-Process -FilePath $old -ArgumentList @('tool/migrate-windows-profile.cjs','--migrate-syncdesk') -WindowStyle Hidden -Wait -PassThru
if ($job.ExitCode -ne 0) { throw '配置迁移未完成' }
```

迁移保留原文件，用 Windows 当前用户的 DPAPI 写入 `settings.dpapi`，不会覆盖已存在的新配置。应用检测到未转换的旧配置时会停止创建新身份。旧版源文件归档在 `desktop/legacy-electron`，不参与构建与打包。历史说明见 [0.2 文档](docs/legacy-0.2.md)。

## 开发与构建

使用 Flutter、Android SDK 和 Windows C++ 桌面工具链。Windows 的 PDF、剪贴板和 CAD 辅助程序使用 .NET Framework 4.x 与 .NET 10 SDK。图标源图和生成说明位于 [assets/brand](assets/brand/prompt.md)。

```powershell
flutter pub get
dart analyze lib test
flutter test
flutter build apk --release
New-Item -ItemType Directory -Force -Path dist | Out-Null
Copy-Item -LiteralPath build/app/outputs/flutter-apk/app-release.apk -Destination dist/SyncDesk-Android.apk -Force
.\tool\build-windows.ps1
```

Windows 脚本会备份原目录，打包 Flutter Release 并生成校验文件。替换便携版本前退出正在使用该目录的客户端。图标源图变化时运行 `tool/brand.ps1` 导出 Android 各密度、Flutter PNG 和 Windows 多尺寸 ICO。

Android 原生 CAD 运行库需要另行准备，步骤见 [Android CAD 运行库](vendor/android/README.md)。未准备时仍可构建，图纸预览使用 Flutter 回退方案。

## macOS 开发入口

当前仓库提供 Android 和 Windows 客户端，尚未创建 macOS Runner。聊天界面从 [lib/main.dart](lib/main.dart) 进入，会话和多选逻辑在 [lib/ui](lib/ui)，网络、离线队列和 SQLite 存储在 [lib/engine](lib/engine)。

平台标识和本机文件操作能力统一定义在 [lib/platforms.dart](lib/platforms.dart)。macOS 原生桥的 `info` 应返回 `platform: "macOS"`。在 `chatFileActions` 数组中按实现情况声明 `drop`（接收拖入）、`dragOut`（拖出）和 `reveal`（在 Finder 中显示）。仅本机桥接返回的能力可以启用这些操作。和新平台配对前，请把 Android 和 Windows 端更新至 0.3.8 或更高版本。

接入新平台时，先查看 [lib/bridge/android.dart](lib/bridge/android.dart) 中的引擎初始化、生命周期和系统调用分发。Windows 实现在 [lib/bridge/windows.dart](lib/bridge/windows.dart)。macOS 需要单独实现应用数据目录、身份凭据存储、局域网访问和文件授权，再接入剪贴板、文件预览和 Finder 拖放。Windows 的 OLE 拖出逻辑仅在 Windows 上启用。
