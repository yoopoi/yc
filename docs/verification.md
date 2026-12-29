# SyncDesk 0.2.13 双向获取系统剪贴板

使用独立的 Android API 36 x86_64 模拟器和 Windows Electron 客户端测试。Android 使用模拟器系统剪贴板。Windows 使用便携版应用、服务和原生桥接，测试入口将 WinForms 的系统剪贴板替换为内存中的 DataObject，沿用实际的格式转换和文件暂存代码。未读写用户桌面剪贴板，未在实体设备安装。尚未验证用户 Windows 桌面其他应用的实际粘贴行为。

| 场景 | 结果 |
|---|---|
| 在线设备直达 | [Android 首页](../dist/verification/013-and-home.png)、[Windows 首页](../dist/verification/013-pc-home.png)、[设备详情](../dist/verification/013-and-paired.png)均可一键获取。[剪贴板面板](../dist/verification/013-and-selector.png)可选择来源。 |
| 电脑到手机 | 获取[两行中文](../dist/verification/013-and-textHome.png)，在聊天输入框中长按[粘贴](../dist/verification/013-and-paste.png)，保留换行。 |
| 手机到电脑 | 在手机输入框[修改并复制](../dist/verification/013-and-copy.png)，点击电脑端[获取剪贴板](../dist/verification/013-pc-text.png)，检查内存剪贴板内容一致。 |
| 授权变更 | 手机[关闭指定设备权限](../dist/verification/013-and-off.png)，电脑[读取被拒绝](../dist/verification/013-pc-off.png)。重新开启后恢复，未重新配对。 |
| 图片与文件 | 透明 PNG 往返后逐像素一致。两份[剪贴板文件](../dist/verification/013-and-files.png)可[导入手机](../dist/verification/013-and-import.png)，往返后两个 SHA-256 均一致。见[校验日志](../dist/verification/013-roundtrip.log)。 |

自动化测试包含只读配对、失效连接、权限撤销、拒绝异常内容、重复点击、回连、两台手机经第三台设备中继、墨水屏和窄屏。详见 [Flutter 322 项](../dist/verification/tests-0.2.13.log)、[Windows 29 项](../dist/verification/desktop-0.2.13.log)和[静态分析](../dist/verification/analysis-0.2.13.log)。

交付校验包括 [APK 签名与运行库](../dist/verification/013-apk-verify.log)、[模拟器回读](../dist/verification/013-x64.log)、[Windows ZIP 核心文件](../dist/verification/013-zip-verify.log)及[当前安装包 SHA-256](../dist/SHA256SUMS.txt)。

# SyncDesk 0.2.12 页面大纲与 CAD 图纸

在独立的 Android API 36 模拟器上，分别使用原生 x86_64 和 ARM64 转译运行同一份 APK。电脑使用单独配置的 Windows Electron 窗口，加载便携版内的应用、服务和 CAD 程序。未安装到实体设备。测试用 PDF 正文中的 0.2.11 是样本文档的页脚。

| 场景 | 验证结果 |
|---|---|
| PDF 页面大纲 | Windows 从[第一页](../dist/verification/012-pc-pdf.png)点左侧第三张缩略图，[大纲随当前页滚动](../dist/verification/012-pc-pdf3.png)。Android [跳页](../dist/verification/012-and-pdf3Nat.png)后[收起大纲](../dist/verification/012-and-pdfWide.png)，仍在第三页。 |
| DXF 超过 8 MiB | 以 YiMap 自带的合成街区 DXF 为基础，加入 52,200 条连续注释，总计 10,341,104 字节。Windows [聊天发送](../dist/verification/012-pc-chat.png)后可[直接查看](../dist/verification/012-pc-dxf.png)。手机在 [ARM64](../dist/verification/012-and-dxfArm.png) 和 [x86_64](../dist/verification/012-and-dxfNat.png) 下均能打开，另可[切换图层模式](../dist/verification/012-and-dxfLayers.png)。 |
| 远端图纸 | 在手机浏览[尚未下载的电脑文件](../dist/verification/012-and-remoteArm.png)，点选后看到[读取进度](../dist/verification/012-and-remoteProgressArm.png)和[完整视口](../dist/verification/012-and-remoteDxfArm.png)。 |
| DWG 真实图元 | 从 Windows 打开[同一街区 DWG](../dist/verification/012-pc-dwg.png)，Android 从[全图](../dist/verification/012-and-dwgArm.png)放大、平移到[综合楼和规划二路](../dist/verification/012-and-dwgDetailArm.png)，可辨认中文标注。随后再次打开大 DXF。 |

自动化验证覆盖 5,000 页缩略图列表、32 MiB 以上的流式 DXF 解析、预览会话取消和临时文件清理、连续注释以及中文 TEXT 和 MTEXT 像素检查。详见 [Flutter 310 项](../dist/verification/tests-0.2.12.log)、[Windows 24 项](../dist/verification/desktop-0.2.12.log)及[静态分析](../dist/verification/analysis-0.2.12.log)。

交付检查包括 [APK 签名及两套引擎](../dist/verification/012-apk-verify.log)、[ARM64 回读](../dist/verification/012-arm64.log)、[x86_64 回读](../dist/verification/012-x64.log)、[ZIP 内容校验](../dist/verification/012-zip-verify.log)和[安装包 SHA-256](../dist/SHA256SUMS.txt)。模拟器结果不涵盖实体设备性能或全部 CAD 版本、布局和字体。

# SyncDesk 0.2.11 内置 PDF 阅读器

使用 Android API 36 模拟器与独立配置的 Windows Electron 客户端验证。测试文件为带有嵌入式中文字体、图形和不同页码的三页 PDF，以及一份受密码保护的副本。

| 场景 | 验证结果 |
|---|---|
| 阅读电脑上的文件 | 在手机上选择[未下载的 .PDF 文件](../dist/verification/011-and-remote.png)，直接看到[中文第一页](../dist/verification/011-and-page1.png)，[第二页放大到 150%](../dist/verification/011-and-zoom.png)。 |
| 聊天和离线阅读 | 从 Windows [拖入两份附件](../dist/verification/011-sent.png)，电脑打开[第一页](../dist/verification/011-windows1.png)并[翻页放大](../dist/verification/011-windowsZoom.png)。关闭电脑端后，手机在[离线会话](../dist/verification/011-and-offline.png)打开附件，点击页码[跳到第三页](../dist/verification/011-and-offline3.png)。 |
| 加密文件 | 手机上打开受密码保护的文档时显示[具体提示](../dist/verification/011-and-encrypted.png)。 |
| 实体设备 | OPD2511 已覆盖安装版本号 13，[回读 APK 的 SHA-256](../dist/verification/011-install.log)与[发布包](../dist/SHA256SUMS.txt)一致。 |

[Flutter 291 项](../dist/verification/tests-0.2.11.log)和 [Windows 20 项](../dist/verification/desktop-0.2.11.log)测试通过，[静态分析](../dist/verification/analysis-0.2.11.log)无问题。

# SyncDesk 0.2.10 配对、自动接收与终端

使用本机 API 36 安卓模拟器与 Windows x64 Electron 客户端的独立测试配置。Windows 测试进程加载发布目录中的主进程代码、页面、引擎和原生模块。模拟器以虚拟网卡地址发起连接，双方核对同一组六位数字，在电脑配对弹窗勾选远程终端后直接连接。没有给日常使用的设备授予终端权限。

| 场景 | 操作与结果 |
|---|---|
| 配对和重启 | [Windows 首次连接](../dist/verification/010-windows-granted.png)后重启两端，[手机](../dist/verification/010-android-reconnect.png)和[电脑](../dist/verification/010-windows-home.png)均显示已连接，无二次批准。 |
| 会话拖放 | 向独立 Electron 窗口的会话区注入 Chromium 原生文件拖放事件，包含 4 个本地文件。经过 preload、Flutter 和本机拖放凭据校验，[电脑发送](../dist/verification/010-windows-complete.png)后[模拟器自动保存](../dist/verification/010-android-received.png)。[4 项回执](../dist/verification/010-jobs.json)均为 complete。未在真实桌面上操作鼠标。 |
| 本机打开 | 关闭电脑测试客户端，确认[会话显示离线](../dist/verification/010-android-offlineLab.png)，点击文件名可[直接查看 JPG](../dist/verification/010-android-offlineLake.png)。还验证了 [Markdown](../dist/verification/010-android-markdown.png)、[无后缀文本](../dist/verification/010-android-text.png)和两端的原始字节视图（[手机](../dist/verification/010-android-binary.png)、[电脑](../dist/verification/010-windows-pcbytes.png)）。 |
| 免密终端 | 重启后从手机进入远程终端，PowerShell 执行 20+22 回显 42。电脑[在预览页显示终端状态](../dist/verification/010-windows-active.png)，点击断开后手机立即退出会话，再次进入无需输入账户或批准。另在测试引擎上验证撤权后断开，并在自动化测试中验证重连被拒。 |
| 实体设备 | 已在 OPD2511 上安装 0.2.10，版本号 12。回读已安装 APK 的 SHA-256 与发布包相同。[安装记录](../dist/verification/010-install.log)。本次跨端功能联测使用模拟器。 |

[Flutter 283 项测试](../dist/verification/tests-0.2.10.log)和 [Windows 18 项测试](../dist/verification/desktop-0.2.10.log)全部通过。[静态分析](../dist/verification/analysis-0.2.10.log)无问题。已校验 APK v2 签名和 Windows 压缩包的关键文件，见[发布包校验值](../dist/SHA256SUMS.txt)。

# SyncDesk 0.2.7 文件夹自动同步

本机 Android API 36 模拟器运行版本号 9 的 APK，连接 Windows x64 Electron 客户端。PC 测试入口用独立配置和共享目录启动便携版的主进程、Flutter 界面和引擎。通过窗口输入、ADB 和客户端接口操作，使用 PowerShell 和 Android 的 SHA-256 工具独立核对落盘文件。没有使用实体手机、USB 或蓝牙链路。

| 场景 | 操作与观察 |
|---|---|
| 选择目录与首次合并 | 从 PC 界面选择[电脑的工作资料](../dist/verification/folders-pick-pc.png)及[手机的手机文档](../dist/verification/folders-pick-android.png)，[新建双向任务并开启同步删除](../dist/verification/folders-config.png)。[初次结果](../dist/verification/folders-initial.png)有 4 个文件、3 个子目录，含空目录、嵌套 PDF 和 PNG。[初次比对](../dist/verification/folders-initial-hashes.log) |
| 外部增量修改 | 修改电脑端项目进展、手机端随笔，并将照片改名为封面。[任务计数](../dist/verification/folders-edits.json)从复制 4 项变为 7 项，并将旧路径移入回收站 1 次。[文件内容核对](../dist/verification/folders-edits-hashes.log)显示未改动的 PDF 摘要保持一致。 |
| 两端离线编辑 | 手机退到后台，[PC 等待重连](../dist/verification/folders-offline.png)。双方分别新增文件，并各自修改同一篇 Markdown 文档。手机回前台后，新增文件自动补齐，[冲突项](../dist/verification/folders-conflict.png)保留两边原有内容等待选择。在[冲突窗口](../dist/verification/folders-choice.png)选择「保留两份」后，[手机目录](../dist/verification/folders-android-both.png)和电脑都出现原文件与冲突副本。[重连比对](../dist/verification/folders-reconnected-hashes.log)确认两个版本的摘要不同，且两端各有一份。 |
| 两种单向任务 | 用运行中 PC 的同步接口添加「推送 → 接收箱」和「接收 ← 备份箱」。[三项任务](../dist/verification/folders-directions.png)独立运行。[结果](../dist/verification/folders-one-way.log)显示来源改动已同步，目标独有的 4 个文件均未反传。 |
| 重启与恢复 | 关闭 PC 客户端，在两端各自写入文件。重启后[三项任务恢复](../dist/verification/folders-restart.json)，[双向目录重新一致](../dist/verification/folders-restart-hashes.log)。 |
| 手机发起和暂停 | 在 Android「传输记录」进入[同步设置](../dist/verification/folders-android-config.png)，[只读电脑](../dist/verification/folders-read-only.png)作为来源。手机创建仅接收任务后[暂停](../dist/verification/folders-android-pause.png)，电脑改动暂未同步。[继续后](../dist/verification/folders-android-resume.png)手机自动更新，[摘要一致且手机独有文件未反传](../dist/verification/folders-android-check.log)。 |
| 大文件续传 | 传输 96 MiB 文件期间手机退到后台，接收路径未出现半成品。恢复后[记录的临时文件长度与最终摘要](../dist/verification/folders-interruption.log)确认完整性。另用 24 MiB 文件再次中断，[进度卡片](../dist/verification/folders-progress.png)显示文件名和已传大小，回前台显示[从 6.2 MB 续传](../dist/verification/folders-resumed.png)，[完整文件校验一致](../dist/verification/folders-resumed.log)。 |
| 最终构建 | 更新两端后，[PC 的 3 个任务](../dist/verification/folders-release.png)和[手机独立创建的任务](../dist/verification/folders-android-final.png)均恢复。再次分别修改两份文件后，[PC 任务](../dist/verification/folders-final.json)无冲突、无异常。[最终核对](../dist/verification/folders-final-hashes.log)包含 9 个文件及 3 个子目录，双方路径和所有文件的 SHA-256 一致。 |

自动化验证共通过 [234 个 Flutter 与 Dart 测试](../dist/verification/tests-0.2.7.log)、[12 个桌面端测试](../dist/verification/desktop-0.2.7.log)，[静态分析](../dist/verification/analysis-0.2.7.log)无问题。包含用两端引擎测试默认共享目录移走后重启、手动重建目录、写入前目标被修改、断点续传期间其他文件插队。重建缺失的默认共享根目录时，应用更换共享标识，旧任务停止，避免空目录触发另一端批量删除。

本版本按文件增量传输，修改后的文件传完整新版本。同步删除默认关闭，Android 仅在应用处于前台时参与。操作和冲突规则见[使用说明](../README.md#文件夹自动同步)。

# SyncDesk 0.2.6 目录增量与缩略图

在本机 Android API 36 模拟器安装版本号 8 的 APK，配对同机运行的 Windows x64 Electron 客户端。Windows 端使用便携包的主进程、引擎、原生助手及 Flutter 界面，测试入口使用独立配置和共享目录。以下截图均来自运行中的应用。目录测试没有按 F5。

| 场景 | 操作与观察 |
|---|---|
| 双向浏览 | [PC 双窗格](../dist/verification/thumb-desktop-before.png)左侧为本机，右侧为手机。[手机浏览电脑](../dist/verification/thumb-android-before.png)时，JPEG、PNG、H.264 MP4、双页 PDF、DOCX、XLSX、PPTX 都有实际预览，云朵与未下载状态仍然保留。 |
| Windows 外部操作 | 通过 Windows Shell 的目录接口新建「外部新建」、把「拍摄计划.docx」改为「行程记录.docx」。在应用外移走「应用图标.png」，覆盖「湖畔.jpg」。[手机自动更新后的列表](../dist/verification/thumb-android-after.png)显示了改名、新目录和新图片，旧文件消失。测试没有在可见的资源管理器窗口中操作鼠标。 |
| 手机外部操作 | 用 ADB 在手机共享目录新建「手机新建」，将 PNG 移入该目录，改名「旅途相册.pptx」，另换一张同名 JPG。[PC 两个窗格](../dist/verification/thumb-desktop-after.png)显示各端独立的目录和图片。 |
| 等长覆盖 | 把 Windows 的「色卡.bmp」从[橙色](../dist/verification/thumb-stamp-before.png)改为[青色](../dist/verification/thumb-stamp-after.png)，保留文件名、172854 字节长度和修改时间。手机和[PC](../dist/verification/thumb-desktop-final.png)都换成了新图。[文件校验记录](../dist/verification/thumb-stamp.log) |
| 断线与补查 | 手机退到后台，[PC 右侧显示离线和旧清单](../dist/verification/thumb-offline.png)。此时在 Windows 新增「重连后.png」，在手机将视频改名为「手机短片.mp4」。回前台后[手机补齐新增项](../dist/verification/thumb-android-reconnected.png)，[PC 自动恢复并显示新名称](../dist/verification/thumb-reconnected.png)。 |
| 增量响应 | [实际调用记录](../dist/verification/thumb-delta.json)显示初次收到 9 项，空闲请求无变化，新增文件后仅返回 1 个变化项，未重复发送全量清单。 |
| 缓存管理 | Android「设置 → 文件共享 → 缩略图缓存」从 [20 项、125 KB](../dist/verification/thumb-settings-before.png)清至 [0 项](../dist/verification/thumb-settings-after.png)，共享目录原件仍在。重启 Windows 客户端后原有缓存可用。 |
| 旧版 Office | 通过 [Apache POI 测试文件](https://github.com/apache/poi/tree/trunk/test-data)核验 DOC、XLS 和两个 PPT。[模拟器截图](../dist/verification/thumb-android-legacy.png)显示正文、表格或首张幻灯片标题，文字布局由客户端生成。 |

[193 项 Flutter 测试](../dist/verification/tests-0.2.6.log)与 [12 项 Windows 测试](../dist/verification/desktop-0.2.6.log)通过，[静态分析](../dist/verification/analysis-0.2.6.log)无问题。已验证 Android 测试签名 APK v2，核对 Windows 压缩包中 12 个关键文件，包含缩略图助手。[安装包 SHA-256](../dist/SHA256SUMS.txt)

本次覆盖当前浏览目录的变化和预览缓存。应用不会在后台把远端修改写入本机现有副本。普通模式空闲时约每 1.1 秒请求一次变化。系统漏报时会定期补查，常规 Windows 目录约 30 秒、Android 约 12 秒、不支持监听时约 2.5 秒。若替换文件时保持大小与修改时间完全相同，且没有活跃的系统写入通知，单凭清单无法识别该次替换。不同手机、系统编解码器和网络延迟会影响可用格式与刷新速度。本轮未在实体手机、USB 和蓝牙链路上复测。

# SyncDesk 0.2.5 双窗格、系统拖放与同名处理

在本机 Android API 36 模拟器安装 APK（版本号 7），与 Windows Electron 客户端配对并由手机授权管理目录。测试使用独立配置、独立的电脑目录与模拟器数据。两端交换了真实文件，包含中文名、图片、嵌套文件夹和空目录。

| 场景 | 实测结果 |
|---|---|
| 左右独立标签 | 开启双窗格，先后使用 Ctrl+T、F6、Ctrl+T，打开[左右各两个标签](../dist/verification/panes-tabs.png)。左侧保留电脑根目录和归档，右侧保留手机根目录和另一电脑目录。 |
| 跨窗格拖动 | 从右侧勾选 3 个顶层项目，[悬停切换左侧归档标签](../dist/verification/panes-hover.png)，继续拖入空白区域。[查看完成后的两个窗格](../dist/verification/panes-desktop.png)。归档内 4 个文件通过 SHA-256 校验，空目录保留。 |
| 资源管理器拖入 | 用真实文件路径触发 Electron 的外部拖放入口，一次把文件和文件夹拖到[右侧手机目录](../dist/verification/panes-external-in.png)，两个传输都完成。 |
| 手机拖到 Windows | 从右侧已配对手机标签勾选文件和文件夹，模拟指针越过窗口边界，触发一次性授权、临时目录下载和 Windows Shell 文件夹接收。[原生事件记录](../dist/verification/panes-ole.log)与[落盘校验](../dist/verification/panes-shell.log)显示 3 个文件与原件 SHA-256 相同，中文目录和空文件夹均存在。 |
| 批量保留副本 | [手机拖到电脑](../dist/verification/panes-drag.png)时同时遇到文件夹和文件重名。选择[保留两份并应用到剩余冲突](../dist/verification/panes-conflict.png)，生成[带 (2) 的副本](../dist/verification/panes-keep.png)。[逐文件核对](../dist/verification/panes-local-checks.log)确认原件仍在。 |
| 逐项处理 | 从电脑向手机拖入 2 项，跳过同名文件夹，[确认替换同名文本](../dist/verification/panes-replace.png)，[实际入队 1 项](../dist/verification/panes-mixed.png)。[手机端校验](../dist/verification/panes-android-checks.log)确认新文件与源文件一致，回收站内保留了旧版本，跳过的文件夹内容未变。 |
| 手机端接收 | 电脑主动发送已存在的文件，在模拟器上点「接收」，查看[手机冲突弹窗](../dist/verification/panes-android-conflict.png)。确认默认选项后[两份文件同时存在](../dist/verification/panes-android-result.png)，发送方收到完成回执。[应用内任务记录](../dist/verification/panes-tasks.json) |

验证范围：使用便携版的引擎、Flutter 界面、预加载与 Electron 主进程代码。系统拖入用 Chromium 自动化事件，系统拖出在测试入口中将 OLE 数据对象交给隔离目录的真实 Windows Shell `IDropTarget`。测试没有操作用户的实体鼠标、写入真实桌面或在可见资源管理器窗口里验证完整手势。正式程序使用 `DoDragDrop`，不包含测试目标参数。Windows 接管后的文件冲突由系统处理。拖出需要本机暂存空间，临时副本通常保留 24 小时。

[174 项 Flutter 测试](../dist/verification/tests-0.2.5.log)、[9 项 Windows 原生测试](../dist/verification/desktop-0.2.5.log)和[静态分析](../dist/verification/analysis-0.2.5.log)通过。一次复测时隐藏窗口在首帧前错过按下事件，测试补充等待绘制和断言按下事件后，[连续四轮原生测试](../dist/verification/panes-repeated-native.log)均通过。Android 为测试签名，APK v2 验证通过。Windows 压缩包已核对引擎、界面、原生拖放程序等 10 个文件。[安装包 SHA-256](../dist/SHA256SUMS.txt)

# SyncDesk 0.2.4 文件管理与断线恢复

安装 Android APK（API 36 模拟器，版本号 6），配对本机 Windows Electron 客户端。Windows 使用便携版内的传输引擎、界面与原生桥接，配置和文件都在独立的测试目录内。本次通过模拟器虚拟网络连接，Windows 侧使用已配对的回连通道。

| 检查 | 实测结果 |
|---|---|
| 跨端刷新 | 保持电脑的[手机标签](../dist/verification/refresh-before.png)打开，在 [Android 新建 ProjectNotes](../dist/verification/refresh-android.png)。[电脑自动出现新目录](../dist/verification/refresh-pc.png)，列表重新排序，原来勾选的两项保持不变。 |
| 后台与重连 | 手机返回系统桌面，PC 检测到离线后手动刷新，[旧列表标注离线并隐藏写入命令](../dist/verification/refresh-offline.png)。切换到另一标签再回来，[显示等待连接](../dist/verification/refresh-waiting.png)。手机回到前台后[自动恢复目录与写入操作](../dist/verification/refresh-reconnected.png)。 |
| 双向拖拽 | 使用 Chromium 自动化将本机真实文件与文件夹传入 [Electron 外部拖放入口](../dist/verification/refresh-dropped.png)，检查[手机接收结果](../dist/verification/refresh-received.png)。在 PC 勾选手机上的两项，拖动悬停切换到电脑标签，再放入「归档」。[四个顶层任务](../dist/verification/refresh-tasks.json)全部完成，[三个文件的 SHA-256 一致](../dist/verification/refresh-roundtrip.log)，保留中文路径与空目录。未手动从资源管理器窗口拖鼠标。 |
| 隔离发送选择 | 勾选 main.dart 后回到首页，点击「发送文件」。[新标签从零项开始](../dist/verification/refresh-new-send.png)，[旧标签仍保留 main.dart](../dist/verification/refresh-kept-draft.png)。 |

[149 项 Flutter 测试](../dist/verification/tests-0.2.4.log)、[9 项 Windows 原生测试](../dist/verification/desktop-0.2.4.log)、[静态分析](../dist/verification/analysis-0.2.4.log)通过。另有自动化用例覆盖上传过程中更换接收端共享目录、目录内存在不支持的子项、批量删除部分失败、慢速目录合并刷新、跨标签加载中投放、本机复制遇到 USB 网卡缺失及重启恢复。此次未使用实体手机、USB 线或蓝牙硬件验证链路切换。

Android 测试签名通过 APK v2 校验。Windows 压缩包检查了客户端、传输引擎、SQLite、界面与桥接脚本等文件。[安装包 SHA-256](../dist/SHA256SUMS.txt)

# SyncDesk 0.2.3 多标签与拖拽

使用本机 Android 36 模拟器安装 APK，通过 IP 与 Windows Electron 客户端配对。Windows 使用便携版中的界面、预加载脚本、原生桥接和传输引擎，测试配置与日常数据隔离。客户端内通过 Chromium 自动化执行鼠标拖动和键盘操作。外部拖入以 Windows 上的真实文件路径触发 Electron 的系统拖放入口，没有手动在资源管理器窗口里拖鼠标。两端正式使用时，请先在手机的电脑详情页开启「允许对方管理本机文件」，同时保持手机应用在前台。

| 检查 | 实测结果 |
|---|---|
| 多标签 | [选择设备](../dist/verification/tabs-new.png)，同时打开电脑共享根目录、手机共享根目录、电脑的归档目录。验证 Ctrl+T、Ctrl+Tab 和 Ctrl+W。切回原标签时[之前的勾选仍保留](../dist/verification/tabs-downloaded.png)。 |
| 只读保护 | 手机未授权时显示[目标只读](../dist/verification/tabs-read-only.png)，手机目录保持为空。 |
| 外部文件和文件夹 | 一次拖入文件和文件夹，分别测试[本机目录](../dist/verification/tabs-local-import.png)和[手机目录](../dist/verification/tabs-external-phone.png)。再把两个新项目[放到手机子文件夹](../dist/verification/tabs-drag-target.png)。[手机当前页面](../dist/verification/tabs-android-nested.png)自动刷新，与[电脑端看到的目录](../dist/verification/tabs-pc-nested.png)一致。 |
| 电脑到手机 | 从电脑标签勾选文件夹和 Markdown 文件，拖到手机标签。[Android 自动出现新项目](../dist/verification/tabs-android-auto.png)，无需离开文件页。 |
| 手机到电脑 | 在手机标签[多选 4 项](../dist/verification/tabs-multiselect.png)，拖到[归档标签并悬停切换](../dist/verification/tabs-hover.png)，继续拖入空白处，检查[回传目录](../dist/verification/tabs-roundtrip.png)。6 个文件与原件的 SHA-256 一致，两个空目录均保留。本机拖入的另外两个文件也校验一致。[逐文件校验记录](../dist/verification/tabs-checks.log) |
| 传输记录 | [5 批共 12 个顶层任务](../dist/verification/tabs-jobs.json)全部完成，逐项核对已传字节与总字节。[按设备查看进度](../dist/verification/tabs-records.png) |

[132 项 Flutter 测试](../dist/verification/tests-0.2.3.log)、[9 项 Windows 原生测试](../dist/verification/desktop-0.2.3.log)和[静态分析](../dist/verification/analysis-0.2.3.log)通过。覆盖独立浏览历史、搜索与滚动、列表和网格、鼠标中键和右键、取消和重启恢复、重复名称、越界、未授权写入。拖入批次最多同时传输 3 项，排队恢复通过引擎自动化测试验证。

Android 版本 0.2.3，版本号 5，使用测试证书，已验证 APK v2 签名。Windows ZIP 校验了主程序、传输引擎、SQLite 库、界面和字体清单、主进程、原生桥接及预加载脚本。[安装包 SHA-256](../dist/SHA256SUMS.txt)

---

## SyncDesk 0.2.2 界面和双端联调

这轮使用本机 Android 36 模拟器与 Windows Electron 客户端，Windows 数据保存在隔离的测试目录。通过 IP 配对，核对设备指纹后连接。下列截图来自正在运行的客户端。

| 操作 | 验证结果 |
|---|---|
| 查看设备 | [手机浅色](../dist/verification/ui-android-home.png)、[手机深色](../dist/verification/ui-android-dark.png)、[墨水屏](../dist/verification/ui-android-ink.png)、[电脑浅色](../dist/verification/ui-windows-light.png)与[电脑深色](../dist/verification/ui-windows-home.png)均显示本机容量、已连接设备和最近查看。长设备名适配小屏，打开[设备详情](../dist/verification/ui-android-detail.png)可查看实测 CPU、内存与存储。 |
| 浏览文件 | 手机通过[列表](../dist/verification/ui-android-files.png)和[网格](../dist/verification/ui-android-grid.png)浏览电脑共享目录，预览 Markdown 和 Dart 文件。Windows [列表](../dist/verification/ui-windows-files.png)可显示类型、大小和修改日期。[收起侧栏后](../dist/verification/ui-windows-rail.png)点击路径中的设备名，成功返回共享目录。 |
| 收发消息 | 从 Windows 发送中文文字和一个 140 字节的 Markdown 附件。在 Android 上回复文字并接收文件，升级安装后[手机会话](../dist/verification/ui-android-chat.png)仍显示已保存，[电脑会话](../dist/verification/ui-windows-chat.png)显示对方已接收。 |
| 批量发送 | 电脑[选中两项](../dist/verification/ui-windows-select.png)，在[发送面板](../dist/verification/ui-windows-send.png)确认一台接收设备。手机在墨水屏模式下[分别接收](../dist/verification/ui-android-requests.png)，[手机记录](../dist/verification/ui-android-received.png)与[电脑分组明细](../dist/verification/ui-windows-transfers.png)一致。两项分别完成 140 和 18351 字节。 |
| 反向浏览 | 从 Windows 首页直接浏览[手机共享目录](../dist/verification/ui-windows-remote.png)，在只读权限下打开[手机上的 Markdown 文件](../dist/verification/ui-windows-remote-preview.png)。已确认中文标题和正文正常显示，包括[深色预览](../dist/verification/ui-windows-markdown.png)。 |

[116 项 Flutter 测试](../dist/verification/tests-0.2.2.log)、[8 项 Windows 桥接测试](../dist/verification/desktop-0.2.2.log)和[静态分析](../dist/verification/analysis-0.2.2.log)均通过。自动化界面测试覆盖 320 至 1240 逻辑像素宽度，包括键盘遮挡、同名设备、发送时断线、消息重试、筛选与跨目录导航。

APK 版本 0.2.2，版本号 4，使用测试证书，已验证 v2 签名。便携 ZIP 已对比主程序、传输服务、SQLite 库、入口脚本、界面脚本及字体清单。[两端安装包 SHA-256](../dist/SHA256SUMS.txt)

模拟器可核对墨水屏模式的黑白布局，残影与耗电仍需实体设备实测。本轮没有重新实测物理 USB、蓝牙中继或逐个预览全部文件格式。

---

## SyncDesk 0.2.1 外观与回归

Android 36 模拟器和 Windows Electron 客户端均安装或加载本次构建。Windows 仍使用隔离的测试配置。已核对 APK 的版本号、v2 签名，以及便携 ZIP 中的主程序、传输服务、SQLite 原生库和界面脚本。

| 验证 | 结果 |
|---|---|
| 跟随系统 | 在 Android 模拟器运行时将系统设置从白天切到夜间，界面和系统栏图标随即切换。没有改动电脑的系统外观。 |
| 手动选择 | Android 和 Windows 在深色系统下都能切换到浅色。重启后仍保留手动浅色。Windows 标题栏与页面一起更新。 |
| 墨水屏 | 在系统浅色下手动选深色，打开墨水屏后进入高对比度浅色，关闭后恢复深色。 |
| 深色会话 | 两端重新配对，在聊天里发送文字和 16 MiB 附件。手机接收中途切至后台再回到前台，界面仍在原会话，附件从 6261207 字节恢复，电脑收到 16777216 字节完成回执。 |

- [Android 日间](../dist/verification/theme-android-light.png) · [Android 夜间](../dist/verification/theme-android-dark.png) · [深色设置](../dist/verification/theme-android-settings.png) · [墨水屏](../dist/verification/theme-android-eink.png) · [恢复深色](../dist/verification/theme-android-after-eink.png)
- [Windows 浅色](../dist/verification/theme-windows-light.png) · [Windows 深色](../dist/verification/theme-windows-settings.png) · [Windows 聊天](../dist/verification/theme-windows-chat.png) · [手机接收附件](../dist/verification/theme-android-chat.png) · [进度回执](../dist/verification/theme-transfer.ndjson)
- [100 项 Flutter 测试](../dist/verification/tests-0.2.1.log)和[8 项 Windows 桥接测试](../dist/verification/desktop-0.2.1.log)全部通过。[静态分析](../dist/verification/analysis-0.2.1.log)通过。外观测试覆盖 360 和 1180 两个窗口宽度。文档、视频和 SSH 主要通过自动化回归检查，未逐一进行真机肉眼验收。

---

## SyncDesk 0.2.0 联调与验证

## Windows 客户端和两台 Android 模拟器

2026 年 12 月 27 日，使用 Windows x64、Electron 45.3.3 和两台独立的 Android 36 x86_64 模拟器。两台均安装本次 release APK。Windows 使用隔离的用户数据目录和下载目录，测试程序通过本机 Electron 加载便携包的 main.cjs、界面、SQLite 与已编译服务进程。部分操作通过客户端本地 RPC 发起，页面通过实际点击和截图检查。没有对用户个人设备执行测试。

| 场景 | 观察结果 |
|---|---|
| 配对和群发 | 两个虚拟设备型号相同，指纹不同。电脑同时向两端发出 96 MiB 文件邀请，两台手动接收。桌面端按设备显示不同速度和进度。 |
| 单独中断 | 第一台的 .part 达到 12700850 字节后执行强制关闭，退出后长度为 12790958。再次打开时从已完成校验的 12582912 字节继续，未重复确认。第二台继续传输。 |
| 网卡切换 | 电脑改用「仅 USB 有线」，未接 USB 网卡。两台均进入等待重连。改为绑定 WLAN 后，两台分别从 25243073 和 46770949 字节自动恢复。 |
| 最终结果 | 电脑收到两条完成回执。两份目标文件均为 100663296 字节，三份 SHA-256 一致。两台手机对应的暂存目录均已清空。 |
| 双向聊天 | 电脑断网期间发送中文文字，恢复后手机出现未读消息。手机回复英文文字，电脑收到并显示角标。Windows 向手机发送「交接记录.txt」，手机在会话中接收成功。 |
| 私密导入 | Android 通过系统文件选择器发送 mobile-note.txt，Windows 在聊天页面接收。Windows 的 Chats/Files 副本与手机源文件 SHA-256 一致。Android 的共享目录没有增加这份文件。 |
| 重启 | 手机强制退出后重开，看到两条文字与两条文件消息。退出并重新启动 Windows 客户端，SQLite 同样返回四条消息和正确状态。 |

### 复核材料

- [Windows 每台设备独立进度](../dist/verification/pc-group-progress.png) · [手机等待重连](../dist/verification/android-network-pause.png) · [手机恢复](../dist/verification/android-resume.png) · [桌面完成状态](../dist/verification/pc-transfer-complete.png)
- [Windows 聊天](../dist/verification/pc-chat.png) · [手机重启后的会话](../dist/verification/android-chat-reopened.png) · [桌面重启后的记录](../dist/verification/reopened-chat.json)
- [传输进度与恢复位置](../dist/verification/transfer-log.ndjson) · [双端 SHA-256](../dist/verification/verified-hashes.txt) · [安装包校验值](../dist/SHA256SUMS.txt)

进度日志以 UTC 记录，每行是一次发生变化的状态快照。日志中的 waiting 是发送任务正在等候对方确认或回传接收进度，resumedAt 是最近一次经接收端确认的恢复位置。日志仅保留设备指纹的前八位。

## 自动化测试

- [97 项 Flutter 测试](../dist/verification/tests-0.2.log)、[7 项 Windows 桥接测试](../dist/verification/desktop-0.2.log)通过。[静态分析](../dist/verification/analysis-0.2.log)未发现问题。
- [路由和会话定向测试](../dist/verification/routing-chat.log)使用真实 TLS 回环服务，并模拟网卡列表和直连失效。测试检查 Wi-Fi 切换到 USB、直连切到一跳中继后，从 524288 字节发起范围请求并完成 SHA-256 复核。另验证远程写入、发送端取消和第三台已配对设备无法访问其他会话附件。
- 实体 USB 线、实际蓝牙 PAN、不同厂商硬件切换、跨互联网 NAT 穿透未做实机验证。安装包按测试用途签名。SQLite 数据库文件没有附加口令加密。

---

## 历史记录 · SyncDesk 0.1.0

测试使用 Windows x64、Electron 45.3.3 和独立的 Android 36 x86_64 模拟器。模拟器不复用已有 AVD，也未连接用户真实手机。电脑使用隔离的应用数据与测试文件夹。测试过程中未配置系统 SSH 服务、未改动防火墙。

## 在模拟器上操作的流程

| 操作 | 实际观察 |
|---|---|
| 连接与配对 | 模拟器与电脑不在同一广播域。模拟器连接自带的 AndroidWifi，手动输入 Windows 私网 IPv4，核对身份，输入配对码。配对后可读出 Windows 的设备信息、CPU 负载、内存与磁盘。 |
| 浏览和预览 | 在 Android 文件列表中打开 Windows 的 Markdown 和 PNG。使用测试图样 MP4 和同名 SRT，播放时间实际前进，画面更新并出现中文字幕。 |
| 下载 | 在手机上下载 Windows 的 hello.md，比较两端 SHA-256，结果相同。 |
| 反向粘贴 | 授予手机对电脑目录的写入权限，在手机复制 from-android.txt，进入电脑共享目录粘贴。电脑收到的文件与源文件校验一致。 |
| 单向可达 | 模拟器经过地址转换，Windows 不能直接拨入手机地址。增加经授权的反向通道后，电脑通过客户端本地接口列出手机共享目录并向手机发起接收邀请。 |
| 双向发送 | 电脑发送 welcome.txt，手机手动接受。手机选择 android-out.txt 发往电脑，电脑接受。两次均收到完成回执，分别核对 SHA-256 一致。Windows 侧测试通过隔离的 Electron 实例调用同一套本机接口，手机侧通过屏幕操作。 |
| 前后台 | 手机按 Home 后，电脑列表请求失败，设备随后变为离线。回到手机应用后恢复连接，无须重新配对。 |
| 墨水屏和省电 | 在设置里打开两个开关，界面切换到高对比灰阶。再次启动后保留设置，两个开关可以分别关闭。 |
| 发布包 | 在同一个 AVD 安装 release APK，使用正常启动参数进入首页，设备身份和连接恢复。测试包使用调试证书签名。 |

模拟器最初使用软件图形后端时曾退出。重启隔离 AVD，使用宿主 GPU 和 OpenGLES 后完成联调。真实设备的图形驱动与续航未测。界面截图保存在本地构建输出的 dist/verification 下，只用于核验，未打入安装包。

## 可重复执行的检查

```powershell
flutter analyze --no-pub
flutter test --no-pub --dart-define=REVERSE_SOAK=true --dart-define=PREVIEW_TEST_APK=dist/SyncDesk-Android.apk -r expanded
$env:SYNC_DESK_TEST_ELECTRON='1'
node --test desktop/native.test.cjs
```

- 引擎测试使用独立身份、临时文件夹和真实 HTTPS 回环服务。覆盖双向授权、路径限制、断开重连、文件夹、回执、多个目标、回连和三端一跳中继。
- 蓝牙和 Wi-Fi 热点的两种角色使用模拟的原生通道验证协议状态转换。该项不代表硬件无线链路测试。
- Windows 原生测试在隔离配置目录实际验证系统加密存储。系统剪贴板与文件选择器采用模拟输入。
- 预览和界面测试覆盖图片、视频控制、字幕、文档、代码、APK、CAD、多宽度布局和 SSH 交互。终端测试没有登录真实电脑。

## 待实机确认

多网卡环境已经读取实际网卡信息。自动广播能否穿过具体接入点、指定网卡后拔线、蓝牙 PAN、双机 RFCOMM 配网和热点加入、真实 USB 网络共享与蓝牙中继、端到端 SSH 登录、实体墨水屏刷新率与续航，均需在相应环境验收。当前不能据此承诺任意两个公网网络均可直连。
