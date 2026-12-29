# SyncDesk 架构评审

**建议把直连做成默认路径，把远程可达性和高精度预览做成两项独立能力。** 先用用户已有的组网环境验证异地文件传输，再决定是否运营公网服务。对 Office 和 CAD，先保留快速内容浏览，另外提供可选择的原版式或几何视图。ESP32 优先承担配网和设备接入，需要长期转发大文件时优先测试常在线 PC 或 Linux 小主机。

这份评审区分仓库中的实现和可选后续设计。现有回环测试覆盖协议行为，无法替代手机热点、蓝牙、网关、吞吐和图纸精度的实测。

## 1. 哪些设备今天可以互通

| 场景 | 当前实现 | 限制或下一步 |
|---|---|---|
| 同一局域网 | [Mesh](../lib/engine/mesh.dart) 在多个私有 IPv4 网卡上用 UDP 42371 发现，用 TCP 42372 上的 HTTPS 交换状态和文件。可指定网卡或输入 IP。 | 设备列表优先排列在线 Windows 节点。每台设备自己提供文件服务，无需先选出唯一主机。网络隔离、广播过滤和防火墙都可能影响连接。 |
| 两台手机没有共同 Wi-Fi | [Android 蓝牙](../android/app/src/main/kotlin/dev/syncdesk/sync_everything/BluetoothLink.kt) 提供配对后的 RFCOMM 通道，[热点接口](../android/app/src/main/kotlin/dev/syncdesk/sync_everything/HotspotLink.kt) 可创建或请求加入临时 Wi-Fi。 | 蓝牙适合协商。文件走 IP。创建热点需要 Android 8 及以上，主动请求加入需要 Android 10 及以上。系统可能要求用户确认，热点本身不提供互联网。[Android 本地热点](https://developer.android.com/develop/connectivity/wifi/localonlyhotspot)、[Wi-Fi 网络请求](https://developer.android.com/develop/connectivity/wifi/wifi-bootstrap) |
| 同一台设备连着两个网段 | 在 B 上启用[一跳中继](relay.md)。B 同时直连已配对的 A 和 C，A 和 C 之间另行配对。 | B 能转发 Wi-Fi、以太网、USB 或蓝牙 PAN 上可达的两端。单网卡限定模式会排除其他网段。关闭中继、退到后台或断网会中止相关连接。 |
| 远程设备已通过可路由的虚拟网络互通 | 现有手动连接允许私有 IPv4 及 100.64.0.0/10 等地址，可先验证到对方的应用服务端口是否可达。 | 不自带 VPN 客户端、互联网设备目录、NAT 穿透或公网中继。不能承诺任意网络下自动发现。 |
| 设备离线 | 本地已保存的副本可按本机文件使用。 | 在线浏览和实时中继要求来源在线。若需要微信式离线送达，还需显式选择临时托管节点、保留时限、空间配额和删除方式。 |

蓝牙 PAN 是系统已经建立的 IP 网络，蓝牙 RFCOMM 是应用间的短消息连接。两者依赖不同。Android 加入本地 Wi-Fi 时会为此应用绑定网络，影响新建连接及域名解析，结束时应恢复原绑定。选择承担中继的 B 时要实测能否同时访问两个网段。[Android 网络绑定说明](https://developer.android.com/reference/android/net/ConnectivityManager#bindProcessToNetwork(android.net.Network))

## 2. 跨网络需要解决三个不同的问题

1. **发现谁在线。** 局域网广播只用于附近设备。即使换用 mDNS，发现范围通常仍局限于本地链路。异地自动发现需要一处双方可访问的会合服务，也可以由用户自己的常在线 PC 承担。设备只向已授权联系人发布短期在线状态，不公开设备名、文件名、共享根目录或剪贴板。[RFC 6762](https://www.rfc-editor.org/rfc/rfc6762.html)
2. **找到能用的路径。** 对同一设备同时记录直连地址、用户指定的虚拟网络和可用中继，按网卡限制过滤。先验证身份和可用性，再切换路径。传输期间保留当前可用连接，避免一次广播让长传输重启。失败后用退避重试，区分未发现、已发现但不可达、已连接但未授权。
3. **决定谁可读写。** 继续沿用端点身份、配对和独立写授权。首配时建议额外显示双方可核对的指纹或二维码。设备名和来源 IP 只是显示信息。中继、好友邀请、蓝牙配对均不自动授予文件读取或 SSH 权限。

### 远程连接的可选路线

| 路线 | 优点 | 代价与适用场景 |
|---|---|---|
| 已有虚拟网络 + 手动添加 | 复用当前 HTTPS、Range 和权限。可先用两台真实设备验证家庭宽带与移动网络。 | 用户需要额外组网。以 Tailscale 为例，直接连接、同网设备中继与 DERP 可由组网软件处理。[官方连接类型](https://tailscale.com/docs/reference/connection-types) |
| 自建会合服务 + 双端主动连接受控转发服务 | 网络不允许被动入站时，两端仍可分别建立出站连接。可复用现有内层 TLS、独立配对及流量背压。 | 需要部署、监控与带宽预算。只允许已授权双方、短时会话和固定服务类型，限制并发与流量，禁止任意地址转发。转发 1 GiB 文件意味着 B 约接收 1 GiB、再发出 1 GiB，另有协议开销。 |
| WebRTC 数据通道 + ICE + TURN | 可协商直连，直连失败时再中继。适合大规模用户希望少配置的场景。 | 需要信令、TURN 运维和独立的流适配。不能只将现有 HTTP 的主机地址换成 STUN 地址。需要处理分片、流量控制、取消、重连、随机读取和端点身份绑定。[ICE](https://www.rfc-editor.org/rfc/rfc8445.html)、[TURN](https://www.rfc-editor.org/rfc/rfc8656.html)、[WebRTC 数据通道](https://www.rfc-editor.org/rfc/rfc8831.html) |

建议先验证第一条路线。若要求两端只安装 SyncDesk，就新增第二条路线，并以按文件统计的中继字节、首个响应时间和失败原因决定是否投入第三条。公网会合与公网转发都应由用户选择启用。现有局域网监听器不宜直接映射到公网。

### 现在值得优先处理的风险

- **发现隐私。** 当前广播含稳定的设备 ID 和名称。进入公共 Wi-Fi 时可默认仅响应已配对端，并把公开发现改成限时模式。
- **中继授权。** 当前 B 是总开关，开启后会让所有已配对且直连在线的设备看到彼此的身份摘要。家庭和工作设备共用 B 时，适合改成按设备组或设备对允许。
- **移动端约束。** 只在前台提供手机文件访问。后台暂停后，应立即让在线目录中的租期失效。升级到 Android 17 且目标 API 37 时还需接入局域网运行时权限。[Android 局域网权限](https://developer.android.com/privacy-and-security/local-network-permission)
- **可恢复传输。** 现有临时文件与字节数验证可以避免发布不完整文件。断线恢复还需版本确认、保存偏移与完整性校验，详见[传输与媒体评审](transfer-review.md)。

## 3. ESP32 应该扮演什么角色

现有应用没有可直接烧录的 ESP32 固件，发现流程只接受 Android 和 Windows。建议给资源受限设备单独定义能力表，如只读目录、分段读取、上传到收件箱。先支持一台配对手机读写一个目录，再考虑中继。

| 用法 | 可行路径 | 需要验证 |
|---|---|---|
| 便携局域网 | ESP32 建立临时 SoftAP，两台终端接入后仍通过应用互相配对。 | 测试终端间隔离、广播送达、并发客户端和吞吐。如果手机本身能开热点，比较实际功耗与连接成功率后再决定是否增加硬件。 |
| 给无屏设备配网 | 通过 BLE 或 SoftAP 协商网络，使用设备标签或按键完成首次持有确认。配网成功后停止公开配置入口。[Espressif 配网方案](https://docs.espressif.com/projects/esp-idf/en/stable/esp32/api-reference/provisioning/provisioning.html) | 当前 Android 通道使用经典蓝牙 RFCOMM。原版 ESP32 支持经典蓝牙，ESP32-C3 和 ESP32-S3 支持 BLE，需要另做 GATT 通道。[乐鑫蓝牙支持矩阵](https://docs.espressif.com/projects/esp-idf/en/stable/esp32s3/api-guides/bt-architecture/overview.html) |
| SD 卡收件箱 | 文件按固定上限分块，落盘后回执。限制文件大小、写并发和路径深度，保留恢复记录。 | 测试掉电、拔卡、空间不足和同名冲突。未经授权的手机不能读取其他设备的文件。 |
| 持续大流量中继 | 建议先在 PC 或带网口的 Linux 主机上部署，ESP32 作为实验对照。 | 经典 ESP32 的 Wi-Fi 和蓝牙共享射频资源，AP 与 STA 并行时还有信道约束。不能假设可同时维持两路高速转发。[射频共存](https://docs.espressif.com/projects/esp-idf/en/stable/esp32/api-guides/coexist.html)、[ESP-IDF AP 与 STA 信道说明](https://docs.espressif.com/projects/esp-idf/en/v4.4/esp32/esp-idf-en-v4.4-esp32.pdf#page=2111) |

## 4. 专业文档预览该保留什么、补什么

[当前解析器](../lib/viewers/documents/preview.dart) 优先提取可读内容。远程 Office 一般限 32 MiB，代码取前 2 MiB。APK 分段读取目录和清单。PDF 和 CAD 通过[本机阅读器会话](../lib/engine/viewer_session.dart)按页或按视口分块渲染。远端原生预览的临时文件上限为 512 MiB，本机文件直接读取。文本 DXF 还支持分块解析。

| 文件 | 现状 | 专业查看所需的下一步 |
|---|---|---|
| Word | DOCX 正文、部分标题、表格文本和常见内嵌图片 | 保留快速阅读模式，再提供分页、字体替代提示、页眉页脚和批注。DOC 交给兼容转换器。 |
| Excel | XLSX 工作表切换、基本单元格、公式及缓存值。最多 32 张表，每表 3,000 个有内容的行、前 64 列 | 用按需加载的二维网格保留筛选、冻结、合并、日期和数值格式。标出缓存值，避免用户误以为刚重新计算。PDF 只适合打印布局，不能代替可交互工作表。 |
| PowerPoint | PPTX 可按幻灯片顺序切换，抽取正文、表格和常见图片 | 直接渲染版面，保留母版、坐标、字体和图表。动态播放另设验收。PPT 使用兼容转换器。 |
| CAD | DXF、DWG 复用 YiMap 的模型空间解析和分块渲染。文本 DXF 可切换到二维图层筛选。原生引擎不可用时，DWG 只读内嵌预览图 | 继续验证外部参照、布局、标注、比例和字体。禁用基于缩略图的工程测量。 |

**Office 先做可选择的本地渲染。** 文件所在 PC 可在隔离进程使用 LibreOffice 批量转 PDF，再按需发送页面，兼顾 DOC、XLS、PPT 等旧格式。每项任务使用独立临时目录和用户配置，禁止宏、网络和外部链接，限制内存、时间和输出体积。只有用户允许的可信 PC 才能接收来自手机的文件用于转换，双手机场景保留现有预览和系统打开。用带中文字体、分页、图表、修订及公式的样本比对原生应用结果。[LibreOffice 启动与转换参数](https://help.libreoffice.org/latest/en-US/text/shared/guide/start_parameters.html)

**CAD 优先评估离线 SDK。** 可用 ODA Drawings SDK 在 PC 和 Android 做同一组 DWG、DXF 样本验证，先核对授权、包体、外部参照缺失和中文 SHX 字体。若需要浏览器中的三维模型，可另评估 Autodesk APS 的模型转换与 Viewer。涉及上传的方案需单独明确授权，保密图纸默认留在本地。[ODA Drawings SDK](https://www.opendesign.com/products/drawings)、[Autodesk 模型转换](https://aps.autodesk.com/en/docs/model-derivative/v2/developers_guide/basics/preperation/)

**避免桌面端解析阻塞。** 当前 Electron 界面使用 Flutter Web。Flutter 的 compute 在 Web 上仍运行于当前事件循环，复杂解压与 XML 解析宜移至本机 Dart 服务的隔离进程或 Web Worker。缓存按来源设备、文件版本、渲染引擎版本及参数区分，撤销授权后停止提供派生页面。[Flutter compute 文档](https://api.flutter.dev/flutter/foundation/compute.html)

## 5. 建议的验收顺序

1. **三台实机。** 用手机 A、双网卡电脑 B、手机 C 验证跨网段一跳、恢复直连、取消某端配对和后台暂停。再用两台手机分别承担热点端与加入端，覆盖用户拒绝连接和中途锁屏。
2. **异地。** 分别在同一局域网、家庭宽带与蜂窝网、广播受限网络中记录发现耗时、首次打开耗时、有效吞吐、中继占比和失败原因。用同一批文件比较各条路线。
3. **文档。** 在一台低内存手机和 Windows 桌面，按页比较页数、错位、缺字、数值、图层和几何位置，同时记录首屏时间和内存峰值。只有通过特定格式验收后，才在产品中标记对应的高精度能力。
