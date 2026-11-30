# 移动端与扫码配对：交付核对

| 核对项 | 本次结果 |
| --- | --- |
| 扩展安装 | 在隔离的 Pi 1.7.0 配置目录中，从交付包执行本地安装，确认新进程的命令列表包含 `/lan`。 |
| 终端配对 | `/lan` 展示临时浮层；Esc 只隐藏浮层。错误令牌、历史翻页和已有连接的条件轮询都不会收起新浮层，新的有效配对会收起浮层并更新状态栏。将半块字符还原为图像，用 Apple Vision 独立解码，普通长度及最长 IPv4 配对链接均能完整还原。 |
| 同一 Pi 会话 | 在真实 Pi 1.7.0 的交互终端先完成一轮对话，再共享到 iOS 模拟器。手机能读到已有历史、发送消息、看到流式回复并停止当前一轮。核对电脑会话记录：只有一个会话，手机消息只出现一次，停止原因是 `aborted`。 |
| 多会话 | 两个独立的局域网测试端点验证了剪贴板配对、未读标记、独立草稿、插话/排队、分屏分别发送及群发。通过手动断开、重新握手和轮换端点凭据，验证了离线分区、重连及扫码更新同一条记录；单条和批量删除、主题切换均通过。 |
| 数据与权限 | iOS 拒绝不匹配的证书指纹和令牌。`/lan off` 关闭监听并撤销旧连接。三页共 87 条可见消息按序返回；不传隐藏思考、系统提示或工具私有参数。 |
| 构建与产物 | TypeScript 类型检查通过。Xcode 工程的 Sources 阶段包含五个 Swift 源文件。用 Xcode 27.1 的 `swiftc` 和对应 SDK 分别编译 arm64 模拟器和设备版本。未签名 IPA 内只有设备可执行文件、Info.plist 和两个图标；Mach-O 平台为 `IOS`，最低版本 17.0，链接项均为 Apple 系统或 Swift 库。 |

**验证范围：** iOS 模拟器通过电脑的局域网接口访问扩展；模型使用本地确定性回复，没有操作用户已有会话。[界面截图](iphone-session.png)来自模拟器的双会话场景。没有使用实体 iPhone 检验相机对屏扫码、跨设备通用剪贴板或真机签名安装，也没有将直接编译表述为 `xcodebuild archive` 成功。

本机记录：`.local/ui-redesign.log`、`.local/multi-redesign.log`、`.local/wire-redesign.log`。测试脚本、夹具和会话记录不随包发布。

## 按移动 TUI 设计稿复验

基线为 `a2229d0`。使用隔离的 Pi 1.7.0 TUI、本地确定性模型、iPhone 14（iOS 17.2，390×844 pt）和 iPhone 17（iOS 26.3.1，402×874 pt）。

| 上轮问题 | 修复后实测 |
| --- | --- |
| 提交中切后台后发送、停止、重连锁住 | 测试端延迟回执 2.8 秒。回到前台仍能看到已收到的消息；发送和停止都可点，手动重试同一草稿只交付一次，断开后重连成功。另测停止请求途中切后台：回到前台正确显示空闲，仍可发送和重连。5 次提交后立即轮换连接，均未出现失效 URLSession 异常。没有自动重发或用重复的消息正文猜测送达。 |
| 摘要漏字段、窄终端丢详情 | 折叠时显示 Todos 1/6、0/3 · 3 active、●2E !6W 和 LSP/Sandbox。展开后按 88 列读取脏组件并恢复终端宽度；116 列改为 40 列，步骤仍在，版本不因纯缩放跳变。已验证编辑器上下组件、页脚、仅隐藏行变化时刷新，以及收起时不额外调用组件渲染。Pi 1.7 不重播观察开始前的发布。 |
| 协议不兼容 | 新 App 通过请求头 `X-PiLAN-Dock: 2` 协商对象格式（`todos/workflow/diagnostics` 是可选短字符串，`statuses` 是字符串数组）；展开期间用 `2-open` 关注详情变化。无该头仍返回旧徽章数组。App 能读取对象、数组和无 Dock 字段的快照，格式间不会误用 ETag。常规轮询仍只带摘要，`?dock=full` 不重传聊天。 |
| 两行卡片的密度、切页记忆 | 390×844、默认字号和键盘关闭时，6 张长回复卡完整可见，折叠摘要条 28 pt。四类输出均可点正文展开/收起，一行短回复展开前后同高。离开再返回仍展开，两会话使用相同消息 ID 时也不串状态；流式段在离屏期间结束能把展开态交给正式回复。 |
| 最长二维码在 80×24 中放不下 | 新链接省掉空路径的一个斜杠，保留完整证书指纹、令牌、纠错和静区。普通及最长地址样例均为 45×23 字符格，另有一行提示；Apple Vision 独立解码与原链接逐字相等。并非设计稿示意的 21×11。 |

**传输和耗时：** 静止条件请求 20/20 次为 304，纯转圈/秒表也不触发新版。常规 Dock 增量 159 B，压力样例 214 B 摘要 / 4092 B 详情；测试检查两种表示的大小上限。字节数是未压缩 JSON 正文，不含 HTTP/TLS；聊天文字变化时仍需传会话内容。首次展开和展开期间版本变化各触发一次详情请求，折叠或重开同一版本不额外读取详情。

与基线用同一组 4 个插件 × 16 行、热身后 800 次测量：首次生成详情的 P95 从 0.518 ms 降为 0.029 ms，本次最大 0.128 ms；折叠脏采样 P95 为 0.050 ms。**不能据此签收任何负载下每次都低于 0.3 ms 的硬上限**：12 个插件 × 16 行时有 1 次折叠采样为 0.543 ms。计时仅覆盖 JS 快照调用，不含网络。没有用 Instruments 证明零重排。

**构建与边界：** TypeScript 检查、Swift 模拟器和 arm64 iOS 设备二进制直接编译链接通过；已核对未签名 IPA 的四个文件与设备构建逐字节一致。真实隔离 TUI ↔ App 的历史、发送一次、流式输出、停止、拒绝错误令牌/指纹及撤销共享均复验通过。未测实体 iPhone 对屏扫码、跨设备通用剪贴板和真机签名安装。`xcodebuild` 仍因本机 `IDESimulatorFoundation` / `DVTDownloads` 插件不匹配，未运行到编译阶段；未将直接编译表述为 archive 成功。

本次本地证据：`.local/fix-3RN2cpBo/` 中的 `resume-final.log`、`stop-resume.log`、`separate-fold.log`、`store.log`、`real-e2e.log`、`ui-ref.log`、`density.log`、`qr.log`、`canonical-final.log`、`dock-final.log`、`bench-release.log` 和 `macho.log`。测试夹具不随包发布。

## 0.1.2 选择问卷同步（本机静态/协议验证）

- 使用隔离的 Pi 1.7.0 RPC 进程实际读取 `getAllTools()`；`.local/question-sync/runtime-source.json` 记录的 `ask_user_question.sourceInfo` 是该包的 `index.ts`、`origin: package`、`source: npm:@juicesharp/rpiv-ask-user-question` 和安装根目录；package metadata 版本为 2.16.0。另从安装源码确认工具执行开始事件在扩展 `execute()` 前发出，事件总线订阅随 runtime invalidation 注销。实现只允许来源路径精确为该包 `index.ts` 且版本满足 2.16.0 的顶层调用进入登记；仅 TUI 才可答，RPC 只读。未触发真实模型问卷或实际 TUI/手机问卷 e2e。
- `.local/question-sync/registry-check.mjs` 用断言验证来源门槛、问卷白名单、预览只读、答案 index、同 ID 同 payload 去重、改 payload 冲突、来源结果以及 session 隔离；通过。
- `.local/question-sync/bridge-check.mjs` 对本机 TLS Bridge 验证老客户端不见问卷、协商快照、稳定 ETag/304、问卷 revision 使 ETag 变化、专用答案/回执路由、额外字段拒绝、Origin 拒绝和 Bearer 鉴权；通过。
- TypeScript `tsc --noEmit` 使用本机 TypeScript 5.4.5 通过（项目声明 5.9.3，本工作区未安装该版本）。`scripts/release-v0.1.2.sh --build-only` 用 Xcode 27.1 SDK 编译模拟器与设备目标，并生成未签名 `dist/PiLAN-0.1.2-build6-unsigned.ipa`；连续构建两次摘要一致：`66c882d1ed943a8c57167ae74ba23e28fab4d505abaa8a4dcb642b086dd244ed`。没有运行 `xcodebuild archive`，没有推送 Git 标签/提交或创建 GitHub Release。
- UI/同步状态仍需在隔离 Pi TUI 与 iOS Simulator 上做真实交互验收；未测实体 iPhone、双手机竞争或后台/断网真实网络时序。临时脚本、模拟数据、编译产物只在被忽略的 `.local/question-sync/`。
