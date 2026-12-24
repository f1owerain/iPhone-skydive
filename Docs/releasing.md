<!-- Modified by f1owerain for iPhone-skydive. See CHANGELOG.md. -->
# 从公开源码构建和验证

## 本地构建

在 Apple 芯片 Mac 上使用 Xcode 27、iOS 27 SDK、Python 3、Git、XcodeGen、ripgrep、Rustup 和 Cargo。在仓库根目录先执行 python3 Scripts/codex-preflight.py，再执行 `bash Scripts/build-macos.sh both`。使用 `personal`（默认）只生成免费签名版，`embedded` 只生成内置 VPN 版。内置版用 `project-vpn.yml` 在原工程上增加 GlideTunnel 和两份权限配置。脚本会准备依赖并校验未签名的真机安装包。构建时无需 Apple 签名证书。EmbeddedVPN 的构建脚本会检查 Go 1.26.12，缺少时自动下载并校验官方 Apple 芯片工具链。在生成工程前也可单独运行 `bash Scripts/build-network.sh`。网络库仅构建 iPhone 真机 arm64 版本。

以下脚本供开发者在合适的环境中运行。

- `bash Scripts/test-route-compatibility.sh` 检查 0 / 1 地址筛选、握手中断、直连、路由复用、授权、网络变化与重连。macOS 同时运行 Darwin 本机回环测试。

- python3 Scripts/test-support.py 检查离线诊断分析。
- python3 Scripts/test-bootstrap.py 检查原生依赖补丁。
- bash Scripts/test-session-options.sh 检查四档提示词、偏好保存和快捷指令状态。
- bash Scripts/test-support-log.sh 检查本地日志的轮转、过期、筛选和导出。
- bash Scripts/test-live.sh 检查输入、手势和回执。
- bash Scripts/test-login.sh 使用模拟响应验证授权和会话处理。

## 确认源码版本

123 对应标签 `v0.30.0-123`。建议用全新目录构建。已有较早版本的原生依赖时，请保留该目录及本地改动，避免覆盖固定依赖。Linux 可执行 `bash Scripts/test-linux.sh` 和 `bash Scripts/test-cellular-restart.sh`。完整 iOS 应用仍需 Apple 芯片 Mac 和 Xcode。

## 使用 GitHub Actions

1. 在自己的公开 Fork 中打开 Actions，根据提示启用工作流。
2. 选择 Build Skydive in Simplified Chinese，点 Run workflow，选择 main 分支并勾选确认。工作流只使用标准 xcode-27 运行器，不会自动发布。
3. 完成后从 Artifacts 下载 Skydive-zh-Hans-unsigned，解压检查 Personal 与 EmbeddedVPN 两个未签名 IPA、SHA256SUMS 和 BUILD-INFO.txt。对照提交、Xcode 版本、SDK 及 Swift 版本确认来源。短期构建产物会过期，已发布的版本请在 Releases 中获取。

## 发布检查

确认主程序与各扩展的版本一致。用 `python3 Scripts/check-shadowrocket.py <IPA路径>` 检查免费侧载版，检查内置 VPN 版时追加 `--embedded`。使用同一团队为主程序、实时活动和隧道分别签名。保留许可证和依赖声明。只发布未签名 IPA 与对应的校验文件。勿上传个人签名包、描述文件、密钥、配对记录、开发者镜像、日志或账号资料。

真机仍需本地签名、配对与共享授权。构建通过无法验证不同账号的服务权限、实际网络、系统跳转和触控效果。

## 手动补充预发布附件

先将版本标签（如 `v0.30.0-123`）指向已构建的提交，发布含更新说明的预发布版。在 Actions 中从 main 运行 **Attach verified IPAs to a prerelease**，填写构建号、原 iOS 构建的运行 ID 和归档的 SHA-256（64 位小写十六进制，不含前缀），再勾选确认。请在原始构建归档过期前操作。

此流程在公开仓库的 Ubuntu 运行器上核对标签、构建工作流、提交、归档和两个 IPA 的校验值。它只为本仓库已存在的预发布版补充这四个文件，上传后再次核对摘要。它不会替换已有文件、修改标签、签名或重新编译。iOS 构建工作流继续只读。
