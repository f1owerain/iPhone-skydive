<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->
# 更新说明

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
