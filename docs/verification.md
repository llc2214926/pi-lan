# Pi LAN 交付核对 · 2026-11-28

> 以下为早期 Pi 1.6.1 的历史验证；当前扩展要求 Pi 1.7.0 或更新的正式版。

目标是让 iPhone 在局域网内阅读、继续或停止**电脑上已经运行的 Pi 会话**，而不是在手机上启动第二个代理。

| 要求 | 对应交付 | 实际核验 |
|---|---|---|
| 可安装的 Pi 扩展 | `package.json`、`extension/index.ts` | 用独立的 Pi 配置目录执行 `pi install`；在新的真实 Pi CLI 进程中读取命令列表，确认注册了 `/lan`。没有更改日常使用的全局扩展配置。 |
| 原生 iOS App | `ios/PiLAN.xcodeproj`、`dist/PiLAN-unsigned.ipa` | 对照工程的 Sources Build Phase 核对三个 Swift 文件；以 Apple iOS 及 iOS Simulator SDK 分别编译、链接。模拟器版实际安装并启动；IPA 中为 arm64 `IOS`，不是 `IOSSIMULATOR`，最低版本 17.0。 |
| 同一局域网通讯 | `extension/bridge.ts`、`ios/PiLAN/LANClient.swift` | 扩展监听电脑 `en0` 的私有 IPv4 和随机端口，模拟器 App 通过该地址完成 HTTPS 读写，不使用 localhost 代替对外监听地址。正确证书和令牌通过；错误指纹或令牌均不能读取。 |
| 阅读正在运行的同一会话 | `extension/index.ts`、`ios/PiLAN/SessionView.swift` | 在真实 Pi 交互模式中先发送桌面消息，完成一轮后才输入 `/lan`。App 显示了共享前的历史，并在后续回复未结束时显示流式文本。[模拟器截图](iphone-session.png)取自这次验证。 |
| 从手机发消息和控制 | `pi.sendUserMessage`、`ctx.abort`；App 的「发送」「停止本轮」 | 从 App 的实际输入框发送 `hello from phone`，电脑和 App 都显示同一回复。该 Pi 会话的 JSONL 只有一份、该条用户消息只出现一次。App 停止另一轮后，电脑记录 `stopReason=aborted`。另用生产 Swift 网络客户端验证了运行中补充指令和相同请求编号不重复投递。 |
| 手机只负责通讯 | `LANClient.swift`、IPA 文件表和 Mach-O 链接表 | IPA 仅含应用可执行文件、Info.plist 和图标。检查发布二进制的 26 个动态依赖，均为 Apple 系统或 Swift 库；没有 Pi、Node.js、模型、云端中转或模型密钥。 |

还验证了 `/lan off` 会撤销原连接、两个共享端点的令牌不能互用、关闭一个不会影响另一个；三页共 87 条可见消息按序无遗漏，不会返回测试中的系统提示、隐藏思考和工具私有字段。

**验证范围**：Pi 1.6.1 的真实 `InteractiveMode` 和 `SessionManager`，通过隔离的终端适配器输入按键，模型端使用本地确定性回复；手机端为 iPhone 17 模拟器（iOS 26.3.1）。不是对用户已有会话的接管，也不是实体 iPhone 无线链路实测。

本机 `xcodebuild` 的系统 `DVTDownloads` 组件与 Xcode 27.1 不匹配，未改动系统组件。上述二进制直接用该 Xcode 的 `swiftc`、iOS SDK 和链接器构建；没有宣称 `xcodebuild archive` 或真机签名安装通过。IPA 需用户自行签名。

本机详细证据（不含在分发包内）：`.local/ui-e2e.log`、`.local/wire-e2e.log`、`.local/lifecycle.log`、`.local/qa-67523ef5/records/`、`.local/dist-audit/device-libraries.txt`。
