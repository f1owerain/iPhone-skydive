# 更适合中国宝宝体质的iPhone-skydive
<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->

<img src="Docs/Brand/icon.png" width="100" align="right" alt="蓝绿色罗盘图标">

用中文告诉 Skydive 想做什么，它会根据共享的 iPhone 画面尝试轻点、滑动、输入文字或打开应用。这个社区版本基于 [anandx/skydive-ios](https://github.com/anandx/skydive-ios/tree/42217f274467e1bb375b81fd816a3a921d20c469)，提供简体中文界面、本机连接与外部 VPN 支持、可编辑提示词和本地诊断日志。

**[130 家庭模式](CHANGELOG.md)**　内置 VPN 版可在已配对的手机上点「连接家庭模式」。需要同一家庭网段的电脑提供 HTTP 代理，Wi-Fi 的「配置代理」使用电脑的局域网 IPv4 和端口 17896。请保持「配置 IP」自动。确认后可能断开现用 VPN。主页不会主动发起共享。仅在自己的可信网络使用。下方安装文件及 Windows 签名包仍对应 123。

**[123 版与更新说明](https://github.com/f1owerain/iPhone-skydive/releases/tag/v0.30.0-123)**　·　[Windows 付费开发者签名工具](Tools/Windows123/README.md)　·　[从源码构建](Docs/releasing.md)　·　[Windows 签名安装](Docs/Shadowrocket-安装说明.md)　·　[诊断日志](Docs/诊断日志.md)

> [!WARNING]
> **免费 Apple ID 请选 Personal。** EmbeddedVPN 需要支持网络扩展的签名。内置 VPN 默认关闭，可手动选择[规则分流 TUN 与本机控制](Docs/规则隧道.md)，开启后可能断开小火箭。 可以在 Wi-Fi 或蜂窝数据下尝试连接。已有 Wi-Fi 初始握手中断和仅 5G 下无可用本机地址的失败反馈，两种情况都可能显示 `LINK-01`。目前无法保证与 Shadowrocket 2.2.94 或任意 VPN 共存。请保留已保存的配对，先查看[分阶段排查说明](Docs/诊断日志.md#link-01)。

> [!TIP]
> **推荐使用默认提示词**，即「设置 → 内置提示词 → 手机操作说明」（第三档）。它会告诉模型这是 iPhone，并说明怎么回主屏幕、轻点、滑动和输入文字。第一次使用不用改设置。

## 开始之前

- 需要一台运行 **iOS 27 或更高版本**的 iPhone，开启开发者模式，允许本地网络访问。可使用蜂窝数据或 Wi-Fi。准备一台 Windows 电脑和数据线即可按下方步骤签名。
- 使用小火箭或其他 VPN 时请保留当前连接。本机控制需要可用的 VPN 回环或能通过认证的本机直连。项目不提供代理服务、节点或订阅。
- 需要有 Skydive 访问权限的 ChatGPT 账号和可用网络。第三方 iPhone 客户端的兼容性取决于服务端，安装成功不代表账号已获权限。参阅 [OpenAI 的 Skydive 使用和额度说明](https://help.openai.com/en/articles/20001745-using-skydive-on-mac-and-windows)。

## 第一次安装

1. 从 [123 预发布](https://github.com/f1owerain/iPhone-skydive/releases/tag/v0.30.0-123) 选择对应 IPA，或[自行构建](#从源码构建)。免费账号可尝试复用[上游 TestFlight 版](https://testflight.apple.com/join/wYbNqWHp)的本机隧道。请先看[签名与切换说明](Docs/Shadowrocket-安装说明.md)。
2. 在 Windows 上使用 [Sideloadly](https://sideloadly.io/) 和自己的 Apple 账号进行本地签名。安装后按 iPhone 的系统提示完成信任和开发者模式设置。个人免费签名通常每 7 天需要重新签名。
3. 打开 Skydive 的「设置 → 网络诊断」，允许本地网络权限。分别检查 ChatGPT 的 HTTPS 响应、外部 VPN 回环和 Bonjour 发现结果。即使没有回环，也可以继续尝试本机直连。
4. 在 Skydive 里完成登录，进入「设置 → 手机控制」按引导配对。先运行「测试手机控制」，确认能看到应用内的轻点测试通过。
5. 回到首页，点「开始共享」并批准系统提示。可以先试着说「打开计算器，帮我算 36 加 27」，观察屏幕结果。用完请结束会话。

遇到安装、配对或准备设备的问题，请看[逐步安装说明](Docs/Shadowrocket-安装说明.md)。

## 123 的连接改动

- EmbeddedVPN 支持导入 Clash 和小火箭常见订阅。识别到的 ChatGPT 域名优先走所选节点，订阅规则未命中时国内直连，其他走节点。详见[范围与限制](Docs/规则隧道.md)。独立的 GlideTunnel 扩展含 Mihomo 组件，按 GPL-3.0 分发。

- 「设置 → 本机 VPN」提供手动切换入口，可分开测试本机控制和外网。设备 VPN 可能互相替换，切换前会请求确认。

- 优先检测当前 VPN 的 UDP 和 TCP 本机回环。没有有效回环时，尝试系统公布的本机配对服务，并保留原生身份验证。使用小火箭 2.2.94 时无需寻找旧版路由开关。
- 仅在 VPN 明确提供其他本机回环设备地址时，才修改「设置 → 网络诊断 → 其他 VPN 的回环地址」。普通代理节点或隧道接口地址不能用作设备地址。
- 「设置 → 网络诊断」新增可用网络、已尝试的本机地址数、IPv4 和 IPv6 尝试次数。HTTPS 可达只说明网站有响应，手机控制还需通过配对、画面与触控检查。

详见[历次更新](CHANGELOG.md)。只有 EmbeddedVPN 打包内置扩展。两版都不会自动切换 VPN。

## 社区版功能

| 改动 | 使用时的变化 |
| --- | --- |
| 简体中文界面 | 登录、配对、权限说明、共享引导、快捷指令、通知、实时活动和常见错误提示已汉化。模型回复和语音语言由各自的服务或语音引擎决定。 |
| 外部 VPN 连接 | 并行检查 UDP 和 TCP 回环，优先复用通过验证的现有路径。无有效回环时，尝试 Bonjour 公布的本机地址和端口。自动流程不会启动或切换 VPN。 |
| 四档提示词 | 可在应用里预览、修改、保存。会话使用 Windows 指令格式，移除了上游针对特定应用和回复方式的长篇附加规则。 |
| 边缘点击 | 取消画面顶部 5.5% 和底部 5% 的固定限制，仍检查坐标、设备状态和画面时效。 |
| 操作按钮 | 绑定「启动 Skydive」。已有会话时尽量留在当前应用，暂停时不会自动恢复。新会话仍需打开应用确认共享。 |
| 本地诊断 | 默认开启，滚动保留最近 7 天，最多 100 MB。长按首页顶部的 Skydive 可标记问题，会话结束后手动导出。 |
| 数据处理 | 移除上游新增的 Mixpanel 统计和作者反馈上传功能。公开版使用独立设计的罗盘图标、启动图和中文共享引导。 |

## 四档提示词怎么选

在「设置 → 内置提示词」里选择，点「保存」，从下一次新会话生效。

| 选项 | 手机额外发送给模型的内容 |
| --- | --- |
| ① 不附加提示词 | 省略附加文字。模型可能按电脑界面理解屏幕。 |
| ② 只说明是 iPhone | 只发送「这是一部 iPhone。」 |
| **③ 手机操作说明（默认，推荐）** | 设备、画面尺寸、手势和按键对应关系。配对启动可用时也会说明怎么打开应用。 |
| ④ 自定义 | 只发送你保存的文字。可从第三档点「复制到自定义并编辑」，再补充自己的偏好。 |

想让助手尽量用中文回答，可以复制第三档，在末尾加上「请用简体中文回复。需要我帮忙时，简短说明一次原因，然后等我回应。」文字偏好不会增加本地语音引擎支持的语言。详见[提示词、手机操作与快捷按钮](Docs/Skydive-操作限制与快捷按钮.md)。

## 隐私和安全

> [!IMPORTANT]
> 开始共享后，**屏幕画面和麦克风音频会发送给 OpenAI**，屏幕上弹出的通知也可能被看到。开始前请隐藏敏感通知。涉及付款、账号、删除等重要操作，请先停止共享并亲自核对。点击回执无法证明点中了预期目标。

- 自定义提示词保存在本机。选中自定义模式建立会话时，正文会发送给 OpenAI。请勿填写密码、验证码或密钥。
- 诊断日志记录时间、操作类别、状态和错误码等信息，不保存截图、录音、输入或回复原文、精确点击坐标和密钥。可在「设置 → 诊断日志」中关闭或清空。原有回复历史独立管理。
- 长文字或中文输入可能临时使用剪贴板。异常中断时原内容可能无法恢复。
- 反馈问题时说明版本、iOS 版本、提示词档位和复现步骤即可。**请勿把完整日志、配对文件、签名证书或账号信息发到公开 Issue。**

## 从源码构建

在 Apple 芯片 Mac 上安装 Xcode 27 和 iOS 27 SDK，准备 Git、Python 3、XcodeGen、ripgrep、Rustup 和 Cargo。克隆仓库后执行以下命令。

```sh
git clone --branch v0.30.0-123 --depth 1 https://github.com/f1owerain/iPhone-skydive.git
cd iPhone-skydive
python3 Scripts/codex-preflight.py
bash Scripts/test-route-compatibility.sh
bash Scripts/build-macos.sh both
```

两份产物为 `.build/cell-use-demo-unsigned.ipa`（Personal）和 `.build/embedded-unsigned.ipa`（EmbeddedVPN）。也可 Fork 到自己的公开仓库，在 Actions 中手动运行 **Build Skydive in Simplified Chinese**。工作流只允许公开仓库的 main 分支手动触发，无需填入苹果账号或签名凭据。参见[构建和验证](Docs/releasing.md)。

## 来源与许可

基于 [anandx/skydive-ios 0.30.0 (116)](https://github.com/anandx/skydive-ios/tree/42217f274467e1bb375b81fd816a3a921d20c469)，感谢 [cell-use](https://github.com/Raynan00/cell-use)、[DeviceHub](https://github.com/JaviSoto/device-hub-ios)、[idevice](https://github.com/jkcoxson/idevice)、[WebRTC](https://github.com/stasel/WebRTC)、[Mobile Dive](https://github.com/PallavAg/mobile-dive) 和 [Freefall](https://github.com/colonelpanic8/freefall/blob/main/docs/protocol.md) 等项目。

代码沿用 [Apache-2.0](LICENSE)。请保留 [NOTICE](NOTICE) 与[第三方声明](THIRD_PARTY_NOTICES.md)。本项目由社区独立维护，与 OpenAI、Apple 和 Shadowrocket 无官方关联。产品名称与商标归各权利人所有。
