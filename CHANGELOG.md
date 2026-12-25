<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->
# 更新说明

## 0.30.0（126）· 连接助手

- 首页可查看回环、外网、手机控制和上次手动启动结果。预检格式未知时保留未知状态，继续设置手机，拒绝访问的账号仍需重新核验。
- 订阅可自动识别格式。Trojan 强制正常证书验证，保留服务器名称和 UDP 配置。优选只握手，不发送密码，确认前不切换 VPN。
- 新增可选的「看图指导」。仅发送手动选择的静态图片和提问，语音默认关闭。该模式没有手机控制权限。见 [126 操作说明](Docs/126.md)。

## 0.30.0（125）· 节点导入

- 设置里的「本机 VPN」可以在手动切换关闭时检查订阅或临时单节点。成功仅表示格式通过。手动启动仍需单独确认。
- 改进 Trojan 的 TCP 别名、分行 Base64、带引号的 Clash 键和混合条目处理。保留证书验证，不加载外部节点来源或执行脚本。
- 失败时显示固定原因和跳过数量。见[测试步骤与错误编号](Docs/125.md)。

## 0.30.0（124）· 个人测试

- 新装默认沿用当前 VPN。自动连接和结束会话不切换 VPN。本机 VPN 页单独解锁手动切换，切换前仍需确认。无回环时也可尝试直连，连接失败时保留原有配对。
- 设置增加一键授权、三步本机自检、按名称搜索与试开已配对手机上的应用。应用名称不写入日志。默认从桌面查找图标，快速启动按用户设置启用。
- 增加起始画面、说话或打字、会话状态和随机数字练习预览。文字待发内容不写入日志，取消、暂停和断线后不重发。
- 增加单独静音、其他媒体播放时让出朗读、系统允许后的收音恢复。区分服务要求确认、明确阻止和待定状态，恢复时重新获取画面，不重放旧输入。
- [个人测试步骤与限制](Docs/124.md)。源码版本与实际安装版本请分开核对。没有公开发布新的安装包。

## v0.30.0-123 · 可选规则 TUN 与本机控制（预发布）

- EmbeddedVPN 新增「规则分流 TUN + 本机控制」，默认关闭 VPN，只在手动确认后启动。接收 Clash 和小火箭常见 HTTPS 订阅，支持选择节点、查看跳过数量、按需记住或移除。
- 识别到的 ChatGPT 域名优先走选中节点。随后依次匹配支持的订阅规则。没有可用规则或未命中时国内直连、其余走节点。策略组统一映射到当前节点，跳过远程规则集与脚本。
- 可选仅本机控制、仅代理本应用的 ChatGPT 接口、切回小火箭或全局代理。局域网、IPv6、DNS、UDP 及换网后重建连接均可调整。控制地址始终在本机处理，保留原生配对和设备身份验证。
- 保留 Personal 版和原有中文界面。扩展集成 Mihomo 协议适配器，组合扩展按 GPL-3.0 提供。构建脚本固定 Go 工具链及依赖，详见[使用和许可说明](Docs/规则隧道.md)。

本版安装包未签名。付费开发者需为主应用和隧道配置 Packet Tunnel 权限，另签实时活动扩展。开启内置 VPN 可能替换小火箭。实际订阅、iOS 27.3 Wi-Fi 和 4G/5G、配对、截图、点击、输入、语音及网络切换均未经真机验证。没有证据证明所有 LINK-01 已修复。

## v0.30.0-122 · 本机 VPN 与免费侧载版

- 两版都可在切换前手动预下载并校验约 21 MB 的开发者镜像文件，支持取消和复用已校验的文件。首次准备手机时仍可能需要联网。
- 增加「设置 → 本机 VPN」。分开检查回环、ChatGPT HTTPS 以及画面和触控。手动切换需要确认，切换时停止旧的设备发现，已开始的控制需先由用户结束。切回小火箭只发起连接请求。
- **Personal** 保留免费签名支持，复用已签名应用提供的本机回环。**EmbeddedVPN** 包含 GlideTunnel 扩展，主程序和扩展都需要 Packet Tunnel 权限。两个版本使用相同的主程序标识，请按签名条件二选一。
- 有效回环上的短暂传输错误先在回环上重新发现并验证手机。创建会话时再核对当次验证过的设备、服务标识、身份标签和端口。身份验证失败时停止。保留 121 的直连、旧版 VPN 回环及蜂窝数据支持。
- 仅蜂窝数据时提供分步操作提示，不自动开关网络、不替用户启动共享。无可用本机地址、初始握手中断时引导检查回环，保留原配对。

内置 VPN 只回送本机流量，开启后小火箭可能断开。当前网络若只能依靠小火箭访问 ChatGPT，切换后语音可能不可用。上游 TestFlight 隧道复用为实验路径。iOS 27.3 的 Wi-Fi 和纯流量启动、VPN 切换、配对、截图、点击、输入和语音均待真机验证。详见[安装与切换](Docs/Shadowrocket-安装说明.md)。


## v0.30.0-121 · 蜂窝连接与网络诊断（源码预发布）

本次从公开版 119 更新，包含 120 的多地址筛选、连接阶段提示和发现阶段 TCP 超时调整。121 保留社区版罗盘图标、中文界面、四档提示词、实时活动和原有签名配置。

### 连接与重连

- 允许在蜂窝数据下尝试手机控制，增加本机 DNS-SD 服务查询。无需先关闭蜂窝数据或打开飞行模式。能否建立控制通道仍取决于 iOS 提供的服务与实际网络路径。
- 不按 VPN 品牌限制连接。先验证现有 VPN 能否回送 UDP 或 TCP 探测数据，再尝试本机直连。支持填写 VPN 明确提供的单个私有 IPv4 回环设备地址。默认仍为 `10.7.0.1`。
- 同一条 Bonjour 服务内最多依次尝试 4 个符合条件的本机地址。仅在可重试的传输故障后切换地址。每个候选都需通过原生认证，身份被拒绝时停止。
- 已认证蜂窝会话满足安全条件时，可短时保留底层连接，最长 45 秒。停止共享后释放采集和输入服务。再次开始需用户主动操作，并重新取得画面。网络变化不会触发自动共享或重放输入。
- 「网络诊断」区分初始握手关闭、重置、超时和其他中断，新增可用网络、实际尝试地址数及 IPv4 / IPv6 次数。重建浏览器时保留同轮验证计数。

### 已知问题

已有两类 `LINK-01` 失败反馈。Wi-Fi 下 TCP 连接成功后初始握手仍可能中断。仅 5G 下即使发现 Bonjour 服务，也可能显示「本机地址 / 服务公布地址」为 `0 / 1`。没有有效回环时，后一种情况无法发起本机直连。两者都不足以判定配对已失效。详见[诊断与排查](Docs/诊断日志.md#link-01)。

本版没有内置 VPN 扩展。iOS 27.3 与 Shadowrocket 2.2.94 的共存、旧版回环、其他 VPN、ChatGPT 实时语音、真机配对、截图、点击、输入和切网恢复仍需验证。源码预发布不附 IPA。可按[编译说明](Docs/releasing.md)生成未签名安装包。

## v0.30.0-119 · 本机连接和网络诊断

- 使用小火箭 2.2.94 时可跳过寻找旧版路由开关的步骤。启动和重连时并行检查现有 VPN 的 UDP、TCP 本机回环。仍支持能提供回环的旧版配置。
- 无有效回环时，尝试通过 Bonjour 解析本机的配对服务和端口。直连仅接受本机地址，仍需通过原生配对和设备身份校验。身份验证被拒绝后停止本次连接。
- 在「设置 → 网络诊断」分别查看 ChatGPT 的 HTTPS 可达性、VPN 回环、Bonjour 发现和控制会话状态。自动检测不会打开小火箭或启动内置 VPN。
- 在前台空闲时，网络切换后会重新检查已配对设备。对暂时的传输错误进行有限重试。不会自动重放输入或重新开始屏幕、语音共享。
- 保留公开版罗盘图标、中文引导、四档提示词、签名配置和本地日志。手动构建增加路由测试、提交与工具版本记录，并根据内部版本号命名 IPA。

**真机验证仍待完成。** 当现有 VPN 没有本机回环且 iOS 拒绝直连时，应用会保留当前 VPN 并报告连接失败。参阅[安装与排查](Docs/Shadowrocket-安装说明.md)。

## v0.30.0-118 · 简体中文公开版

基于 [anandx/skydive-ios 0.30.0 (116)](https://github.com/anandx/skydive-ios/tree/42217f274467e1bb375b81fd816a3a921d20c469) 整理发布。

**推荐使用默认提示词**（第三档「手机操作说明」）。希望指定回复语言时，可以将默认说明复制到「自定义」后补充。

### 118 版

- 增加四种会话提示词选项。支持预览、编辑、保存和清除自定义内容。保存后从下次新会话生效。
- 实时会话选择 Windows 指令格式。原先针对各应用和回复方式的长篇附加要求已移除。第三档仅补充设备及操作说明。
- 允许在整个有效画面范围点击和拖动，保留有效坐标、旧画面、重复指令与连接状态检查。
- 快捷指令先检查会话状态。已有会话、正在连接或连续按键时合并重复请求，新共享仍需本人批准。
- 公开版重新设计罗盘图标、启动背景、动画轮廓及共享引导。提供公开仓库手动编译工作流。

### 117 版

- 新增本地诊断日志，默认保留最近 7 天，最多 100 MB。长按首页标志标记问题，按时间范围手动导出。
- 增加点击反馈、画面变化、连接与朗读状态的排查信息和离线分析脚本。诊断日志不自动上传。

### 相对上游 116 的基础改动

- 补充简体中文界面、配对与连接说明、快捷指令、实时活动和系统权限用途说明。
- 使用 Shadowrocket 提供的本机回环，复用现有连接，必要时请求打开小火箭。
- 删除 Mixpanel 统计和上游作者反馈上传通道。实时屏幕和语音仍会在本人批准共享后发送给 OpenAI。

更多使用细节见[安装说明](Docs/Shadowrocket-安装说明.md)、[提示词](Docs/Skydive-操作限制与快捷按钮.md)和[诊断日志](Docs/诊断日志.md)。

---

## 上游 cell-use 历史记录

## 0.1.0-alpha.2

- Optional `CellUseTunnel` SwiftPM product with an embedded packet-tunnel provider
  and host connection controller.
- App-extension template, signing entitlements and standalone iOS host example
  for developers bundling the connection inside their own apps.
- IPv4 route validation, packet checksum/payload tests and unsigned iOS
  app/extension build checks.

## 0.1.0-alpha.1

Initial developer preview, derived from Phone Probe build 20.

- Root `CellUse` Swift package: observation/action protocol, ordered runner,
  bounded input delivery, replay/freshness checks and redacted diagnostics.
- Separate `CellUseRuntime` Apple adapter with native session ownership checks,
  cancellation, screenshots and tap/swipe/US-ASCII input.
- Reference iOS app branded cell-use (build 21), including local VPN routing,
  pairing, ordinary/continued background work and scripted experiments.
- Pinned, checksum-verified DeviceHub/idevice transport patches and build scripts.
- Apache-2.0 original source, retained upstream notices, setup and integration docs.
