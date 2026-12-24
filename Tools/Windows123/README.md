<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->
# Skydive 123 · Windows 本地签名和安装

**从源码恢复工具包**　先取本目录的所有源码文件，在电脑上运行 `py -3 assemble.py`，或使用 Python 3.11 以上版本运行 `python3 assemble.py`。它只下载并核对 123 版 IPA 和公开的 Windows 依赖，不接触本机签名资料。获得完整工具包后按下方步骤操作即可。现成工具包用户无需执行此命令。仓库只提供脚本与依赖校验值，第三方程序使用其各自许可。

适用于 Windows 10 / 11 x64、已生效的 Apple Developer Program 个人会员和自己的 iPhone。完整工具包包含 EmbeddedVPN 未签名 IPA、签名脚本、离线运行环境与签名程序。**尚未获得 Apple 开发签名，不能点开 IPA 直接安装。** 开发签名仅供列入描述文件的设备测试，过期需重签。不要给不认识的人提供签名、设备授权或订阅。

[构建来源](https://github.com/f1owerain/iPhone-skydive/releases/tag/v0.30.0-123) · [开发者后台](https://developer.apple.com/account/resources/) · [Apple Devices](https://apps.microsoft.com/detail/9np83lwlpz9k) · [规则和限制](https://github.com/f1owerain/iPhone-skydive/blob/v0.30.0-123/Docs/规则隧道.md)

## 1　开始前

- 把整个 ZIP 解压到本机短路径，例如 `C:\Skydive123`。请保留 runtime 文件夹和原始 IPA 名称。请从本次交付获取原件，勿关闭 Windows 防护。若组织策略不允许脚本，请改用 Mac 上的 Xcode。
- 安装 Apple Devices，使用 USB 数据线连接并解锁手机，在电脑与手机上确认信任。找到 iPhone 的标识信息，点序列号切换至 UDID 并复制。若已有开发者注册记录，可核对后复用。不要填序列号、IMEI 或 Apple 账号。
- 在 Apple Developer 账户确认会员已激活、协议已接受、可打开 Certificates, Identifiers & Profiles。开发者账户、设备编号、私钥、密码、证书和描述文件均留在你自己的环境。**只向 Apple 网站提交申请所需信息。不要上传到 GitHub 或发给聊天。**

## 2　生成开发证书

1. 双击 `01-Create-CSR.cmd`。输入邮箱和一个专门保护私钥的新密码，长度不少于 12 字节。输入密码时窗口没有回显，按回车完成。签名时还需要这个密码。
2. 程序会打开 `%LOCALAPPDATA%\SkydiveSigning`。以后也可双击 `Open-Developer-Folder.cmd`。保管好 `developer.encrypted.pem` 和密码，不要将密钥交给任何网站。脚本拒绝覆盖已有密钥。
3. 进入 [Certificates](https://developer.apple.com/account/resources/certificates/list) → ＋ → Software → **Apple Development**。只上传 `developer.certSigningRequest`。下载 Apple 返回的证书，在开发资料目录改名为 `developer.cer`。资源管理器请显示扩展名，避免生成双后缀。不要选择 Distribution 或 Developer ID，也不要撤销仍在使用的其他证书。

## 3　登记 iPhone 和三个标识

在 [Devices](https://developer.apple.com/account/resources/devices/list) → ＋ 登记要使用的 iPhone，粘贴 UDID。再到 [Identifiers](https://developer.apple.com/account/resources/identifiers/list) → ＋ → App IDs → App，依次注册下表三项，全部选择 Explicit。把例子中的 `com.example.myskydive123` 换成你自己的唯一标识。三项都使用同一 Team。更新同一安装时尽量保持原标识，改变团队或包名可能需要重新登录、配对。

| 组件 | 示例 Bundle ID | Capabilities |
| --- | --- | --- |
| 主应用 | com.example.myskydive123 | 勾选 Network Extensions |
| 隧道 | com.example.myskydive123.tunnel | 勾选 Network Extensions |
| 实时活动 | com.example.myskydive123.activity | 无需 Network Extensions |

Network Extensions 若提供子项，须允许 Packet Tunnel。Personal VPN 是另一项能力。若后台看不到相应能力，请核对团队和账号权限。证书本身无法补足权限。

## 4　生成三份描述文件

在 [Profiles](https://developer.apple.com/account/resources/profiles/list) → ＋ → Development → **iOS App Development**。每次选上面的一项标识、第二步生成的证书以及同一台 iPhone。下载后在开发资料目录分别改成以下名称。

| 对应组件 | 文件名 |
| --- | --- |
| 主应用 | app.mobileprovision |
| GlideTunnel | tunnel.mobileprovision |
| SkydiveActivity | activity.mobileprovision |

修改 App ID 能力、证书或设备后，需重新生成受影响的描述文件。不要修改描述文件内容。连同开发证书、加密私钥和申请文件，目录中现在应有六个文件。

## 5　本机签名

双击 `02-Sign-IPA.cmd`，输入第一步的本机私钥密码。先核对原始 IPA、签名工具的 SHA-256 及三份授权资料。程序将匹配你注册的包名及后台任务标识，按各自权限签署主应用、两个扩展和 WebRTC，再检查签名结构、证书和可执行权限。私钥解密后仅由当前进程及本地签名子进程处理。不会要求 Apple ID 密码、验证码或订阅链接。

签名程序成功后，开发资料目录中会出现 `Skydive-123-Development-日期-时间.ipa` 和本地校验记录。请勿分享个人签名包。脚本预检无法替代 iOS 验证 Apple 信任链、描述文件签名和实际安装权限。

## 6　用 USB 安装

签名、生成 CSR 及 USB 安装使用随包的 Python，无需另装。关闭其他设备连接，保持目标 iPhone 解锁。双击 `03-Install-USB.cmd`，选择 Y 后会在个人目录创建独立环境，安装 pymobiledevice3 11.83.1 及依赖，可能耗时几分钟。若附有 usb-wheels 文件夹，工具会在本地按锁定的哈希安装。没有该文件夹时从 PyPI 下载约 75 MB，再验证哈希。签名资料和订阅不参与依赖下载。

脚本会核对最近一次签名包的校验值和 USB 设备。只在希望安装或更新本机应用时输入 `YES`。也可使用能够直接安装已签名 IPA 的工具。请确保安装工具保留签名及两个扩展，避免用免费身份重签。安装失败时保留错误代码，先检查设备授权、证书有效期、团队标识以及 Network Extensions，勿将整个开发资料目录发送给他人。

按 iOS 提示在「设置 → 隐私与安全性 → 开发者模式」开启、重启并确认。若系统提示信任开发者，在「设置 → 通用 → VPN 与设备管理」仅信任你自己的开发身份。允许本地网络、麦克风和蜂窝数据。若原版本使用不同团队签名，iOS 可能拒绝覆盖，先确认数据备份和配对恢复方式。

## 7　使用规则 TUN

1. 保留小火箭联网，先在「设置 → 本机 VPN」预下载准备文件。选择「规则分流 TUN + 本机控制」。选择 Clash 或小火箭，粘贴自己的 HTTPS 订阅链接，点「导入订阅」。选一个允许 UDP 的节点。没有节点时先检查订阅格式和到期时间。
2. 保持「优先使用订阅规则」开启。已识别的 ChatGPT 域名优先使用节点，其他按支持的规则处理。未命中时国内直连，其他走节点。局域网建议直连。DNS 和 IPv6 建议先用默认设置。不同策略组统一到当前节点，远程规则集和脚本不会执行。
3. 结束原有控制后手动点「启动内置 VPN」，核对模式后确认并授权。iOS 可能断开小火箭。此时由 Skydive 的一个隧道同时处理本机回环和外网分流，不需要在小火箭寻找路由开关。若需要保留小火箭，取消启动。
4. 分别检查本机回环和 ChatGPT HTTPS。通过后点「连接手机，暂不共享」，按系统提示完成原生配对，在「手机控制」测试截图、轻点、空白备忘录输入，再测试 ChatGPT 语音。HTTPS 可达仍需账号有权限，语音需网络和节点支持。
5. 保持蜂窝数据开启，关闭 Wi-Fi，在 4G/5G 下重复检测和测试，再切回 Wi-Fi。切网时旧连接可能短暂中断。失败先保留现有配对，查看网络诊断中本机回环和原生失败阶段。需要关闭时先结束控制，再点「停止内置 VPN」。恢复小火箭需另行手动确认。

## 验证边界

本地已验证订阅分流、网络数据包、配置隔离和签名工具的测试流程。Windows 签名程序在 Linux 的 Wine 兼容环境中使用临时测试证书验证。未用真实 Apple 证书或你的订阅，未在实体 Windows 电脑与 iOS 27.3 真机验证安装、VPN、配对、画面、点击、输入、语音和切网。保留原版回环和本机直连路径，无法保证任意外部 VPN 都能共存。

原始 EmbeddedVPN IPA 的 SHA-256 为 `1e0c75790bac5d509ae602b10ec907178ab894fadde705801c4757e5539f5d65`。Windows 离线组件上游和哈希见 DEPENDENCIES.txt。签名程序 rcodesign 的版权和许可见 COPYING.txt。Python 和其他运行库的许可保留于 runtime 目录。
